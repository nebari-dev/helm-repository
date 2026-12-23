#!/usr/bin/env bash
# The Keycloak reader (the audit's format keycloak source), in Docker.
#
# Renders the chart with a v1 source and a format keycloak source for the
# namespace keycloak, and runs the Keycloak reader's image, config, arguments,
# user and mounts the chart renders, on a node folder this script writes as
# the kubelet does (root's files, containerd's log format). Keycloak's pods
# are NIC's, the chart's default: keycloak-keycloakx-<n>, container keycloak.
# The Keycloak lines are those of chart/tests/audit/keycloak-lines.txt, each
# with what it must give.
#   1. beside the audit Loki (its image and rendered config): each event line
#      stored once with the fields its expectation names, every other line
#      ignored or recorded as rejected, the same lines in two other
#      namespaces (one whose name starts with keycloak) not read, nor in a
#      sidecar of Keycloak's pod or another pod of its namespace, nor a
#      kubelet's temporary file of a rotated log, a line the audit Loki refuses
#      (400) dropped and counted while the others are stored, and a Keycloak
#      line written while another Keycloak pod has a partial line open stored
#      on its own;
#   2. a reader restart: nothing is sent again, nothing is skipped;
#   3. the audit Loki gone (a closed port, then a stand-in answering 503) for
#      longer than the exporter's default retry limit of 5 minutes, with a
#      restart in the middle: once it is back, every line is stored once;
#      the alert on a stuck reader (nebari-audit-keycloak-stuck, its rendered
#      expression evaluated by Prometheus on the reader's metrics) fires
#      during the outage, and is quiet while the reader delivers, before the
#      outage and after it; the alert on readers that find no Keycloak log
#      (nebari-audit-keycloak-no-log) is quiet in all of these, and fires for a
#      reader whose source names no pod on the node, but not beside a reader
#      that reads one;
#   4. a stand-in that answers 500, then 400, to one request: that event is
#      dropped and counted by status, the others and the next ones are stored;
#      429, 502 and 504 are retried.
# After each step, no marker (a username, email, session or token of the
# lines) may be in the audit Loki or in the reader's log, no stored field
# value in the reader's log, and no warning that lines of different files
# may be joined.
#
# Usage: audit-keycloak.sh
# Prerequisites: helm dependency update chart; docker, helm, mikefarah yq 4.53.2 or later,
# jq, curl and python3 on PATH. Runs on bash 3.2 or later. Takes about 12 minutes.
set -euo pipefail
export LC_ALL=C

TESTS="$(cd "$(dirname "$0")" && pwd)"
CHART="$(cd "$TESTS/.." && pwd)"
DATA="$TESTS/audit"
LINES="$DATA/keycloak-lines.txt"
NAME=lgtm-pack-audit-keycloak-test
NET="$NAME-net"
STANDIN_IMAGE=docker.io/library/python:3.15-slim
# Evaluates the alert expressions on the reader's metrics, as Mimir would.
PROM_IMAGE=docker.io/prom/prometheus:v3.5.0
APP=keycloak
EXPORTER="otlp_http/audit-loki.${APP}"

fail() { echo "FAIL: $1" >&2; exit 1; }
step() { echo "== $1 =="; }

for tool in docker helm yq jq curl python3; do
  command -v "$tool" >/dev/null || fail "$tool is required"
done

# Everything the script starts, by name; also what an interrupted run left.
remove_containers() {
  docker rm -f "$NAME-reader" "$NAME-standin" "$NAME-closed" "$NAME-loki" "$NAME-prom" "$NAME-reader-none" "$NAME-prom-none" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
WORK="$(mktemp -d)"
# The node folder is root's, as on a node: removed by root.
cleanup() {
  remove_containers
  docker run --rm -v "$WORK:/work" "$STANDIN_IMAGE" rm -rf /work/node >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
remove_containers

# --- Render: a v1 source and a keycloak source, the audit Loki on ---
step "rendering"
helm template t "$CHART" --namespace monitoring \
  --set nebariapp.enabled=false --set grafana.adminPassword=fixed \
  --set audit.enabled=true \
  --set-json "audit.sources=[{\"namespace\":\"tapas\",\"app\":\"tapas\",\"format\":\"v1\",\"port\":4318},{\"namespace\":\"keycloak\",\"app\":\"${APP}\",\"format\":\"keycloak\"}]" \
  >"$WORK/render.yaml"
mkdir -p "$WORK/reader" "$WORK/loki" "$WORK/loki-runtime" "$WORK/plans" "$WORK/node"
yq 'select(.kind == "ConfigMap" and .metadata.name == "t-audit-keycloak-reader") | .data."config.yaml"' "$WORK/render.yaml" >"$WORK/reader/config.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "audit-loki") | .data."config.yaml"' "$WORK/render.yaml" >"$WORK/loki/config.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "t-audit-loki-runtime") | .data."runtime-config.yaml"' "$WORK/render.yaml" >"$WORK/loki-runtime/runtime-config.yaml"
ds='select(.kind == "DaemonSet" and .metadata.name == "t-audit-keycloak-reader") | .spec.template.spec'
READER_IMAGE="$(yq "$ds | .containers[0].image" "$WORK/render.yaml")"
LOKI_IMAGE="$(yq 'select(.kind == "StatefulSet" and .metadata.name == "t-audit-loki") | .spec.template.spec.containers[] | select(.name == "loki") | .image' "$WORK/render.yaml")"
READER_ARGS=()
while IFS= read -r arg; do READER_ARGS+=("$arg"); done < <(yq "$ds | .containers[0].args[]" "$WORK/render.yaml")
READER_USER="$(yq "$ds | .securityContext.runAsUser" "$WORK/render.yaml"):$(yq "$ds | .securityContext.runAsGroup" "$WORK/render.yaml")"
mount_of() { yq "$ds | .containers[0].volumeMounts[] | select(.name == \"$1\") | .mountPath" "$WORK/render.yaml"; }
PODS_MOUNT="$(mount_of pod-logs)"
POSITIONS_MOUNT="$(mount_of positions)"
ENDPOINT="$(yq ".exporters.\"${EXPORTER}\".logs_endpoint" "$WORK/reader/config.yaml")"
LOKI_HOST="$(sed -E 's|^http://([^:/]+):3100/otlp/v1/logs$|\1|' <<<"$ENDPOINT")"
[ -s "$WORK/reader/config.yaml" ] && [ -s "$WORK/loki/config.yaml" ] && [ -s "$WORK/loki-runtime/runtime-config.yaml" ] \
  || fail "the render has no Keycloak reader config, audit Loki config or audit Loki runtime config"
[ "$LOKI_HOST" != "$ENDPOINT" ] || fail "unexpected audit Loki endpoint for ${EXPORTER}: ${ENDPOINT}"
[ "$PODS_MOUNT" = /var/log/pods ] || fail "the reader must mount the node's pod logs at /var/log/pods, got [${PODS_MOUNT}]"
[ -n "$POSITIONS_MOUNT" ] && [ "$POSITIONS_MOUNT" != null ] || fail "the reader must mount a position folder"
echo "Keycloak reader ${READER_IMAGE} as ${READER_USER} with ${READER_ARGS[*]}, audit Loki ${LOKI_IMAGE}"
chmod -R a+rX "$WORK"

docker network create "$NET" >/dev/null

# The node: the pod log files of Keycloak, of the same pod name in namespace
# other, and in keycloak-other, whose name starts with keycloak.
KC_LOG="var/log/pods/keycloak_keycloak-keycloakx-0_7d0c5e1a-0000-4000-8000-000000000001/keycloak/0.log"
OTHER_LOG="var/log/pods/other_keycloak-keycloakx-0_7d0c5e1a-0000-4000-8000-000000000002/keycloak/0.log"
PREFIX_LOG="var/log/pods/keycloak-other_keycloak-keycloakx-0_7d0c5e1a-0000-4000-8000-000000000003/keycloak/0.log"
# The kubelet compresses a rotated log into <name>.tmp, then renames it .gz.
TMP_LOG="var/log/pods/keycloak_keycloak-keycloakx-0_7d0c5e1a-0000-4000-8000-000000000001/keycloak/0.log.20261222-085600.tmp"
# Another Keycloak pod on the node, which is read.
KC1_LOG="var/log/pods/keycloak_keycloak-keycloakx-1_7d0c5e1a-0000-4000-8000-000000000004/keycloak/0.log"
# A sidecar of Keycloak's pod, and another pod of its namespace with a
# container of the same name: neither is Keycloak, so neither is read.
SIDECAR_LOG="var/log/pods/keycloak_keycloak-keycloakx-0_7d0c5e1a-0000-4000-8000-000000000001/sidecar/0.log"
POD_LOG="var/log/pods/keycloak_realm-setup-x7k2p_7d0c5e1a-0000-4000-8000-000000000005/keycloak/0.log"

# plan <name> <base ns> [N,N,...]: the lines to write, with what each must give.
plan() { python3 -I "$DATA/keycloak.py" plan "$LINES" "$WORK/plans/$1" "$2" "${3:-}" >/dev/null; chmod a+r "$WORK/plans/$1".*; }
# append <plan> <log file>: the plan's lines at the end of the file, written by
# root with the kubelet's modes (folders 0750, files 0640).
append() {
  docker run --rm --user 0:0 -v "$WORK/node:/node" -v "$WORK/plans:/plans:ro" "$STANDIN_IMAGE" \
    sh -c 'umask 027; mkdir -p "$(dirname "/node/$2")"; cat "/plans/$1.cri" >>"/node/$2"' sh "$1" "$2"
}
docker run --rm --user 0:0 -v "$WORK/node:/node" "$STANDIN_IMAGE" sh -c 'umask 027; mkdir -p /node/var/log/pods /node/positions'

show_log() {
  echo "--- log of $1 ---" >&2
  docker logs "$1" >&2 2>&1 || true
  echo "--- end of log of $1 ---" >&2
}
host_port() { docker port "$1" "$2/tcp" 2>/dev/null | sed -n 's/^127\.0\.0\.1://p' | head -n1; }
published() {
  local port
  port="$(host_port "$1" "$2" || true)"
  if [ -z "$port" ]; then
    show_log "$1"
    fail "$1 has no published port for $2: it did not start"
  fi
  echo "$port"
}
wait_for() {
  local i
  for i in $(seq 1 120); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$1" || true)" = 200 ] && return 0
    sleep 1
  done
  show_log "$3"
  fail "$2 did not become ready"
}

# save_reader_log: append what the running reader has logged to
# $WORK/reader.log, which the checks read.
save_reader_log() { docker logs "$NAME-reader" >>"$WORK/reader.log" 2>&1 || true; }

# start_reader: as the DaemonSet runs it, on the node folder. A restart is
# a new container on the same folders, as a new pod on the node is.
start_reader() {
  if docker inspect "$NAME-reader" >/dev/null 2>&1; then
    docker stop -t 30 "$NAME-reader" >/dev/null
    save_reader_log
    docker rm "$NAME-reader" >/dev/null
  fi
  docker run -d --name "$NAME-reader" --network "$NET" \
    --read-only --user "$READER_USER" --cap-drop ALL --security-opt no-new-privileges \
    -v "$WORK/reader:/conf:ro" \
    -v "$WORK/node/var/log/pods:${PODS_MOUNT}:ro" -v "$WORK/node/positions:${POSITIONS_MOUNT}" \
    -p 127.0.0.1::8888 -p 127.0.0.1::13133 \
    "$READER_IMAGE" "${READER_ARGS[@]}" >/dev/null
  local health
  METRICS="http://127.0.0.1:$(published "$NAME-reader" 8888)/metrics" || exit 1
  health="$(published "$NAME-reader" 13133)" || exit 1
  wait_for "http://127.0.0.1:${health}/" "the reader" "$NAME-reader"
  docker logs "$NAME-reader" >>"$WORK/baseline.log" 2>&1
}

# metric <name> <label="value">...: the sum of the running reader's series
# of that name with those labels (0 when there is none).
metric() {
  local name="$1" out; shift
  out="$(curl -sf "$METRICS" | grep -E "^${name}\{" || true)"
  for label in "$@"; do out="$(grep -F "$label" <<<"$out" || true)"; done
  awk '{ s += $NF } END { print s + 0 }' <<<"$out"
}
sent() { metric otelcol_exporter_sent_log_records "exporter=\"${EXPORTER}\""; }
dropped() { metric otelcol_exporter_send_failed_log_records "exporter=\"${EXPORTER}\"" 'error_permanent="true"'; }
# dropped_by_status: "error_type=count" for each status the dropped events got.
dropped_by_status() {
  curl -sf "$METRICS" | grep -E '^otelcol_exporter_send_failed_log_records\{' | grep -F "exporter=\"${EXPORTER}\"" \
    | grep -F 'error_permanent="true"' | sed -E 's/.*error_type="([^"]*)".* ([0-9]+)$/\1=\2/' | sort | xargs
}

# wait_until <seconds> <what> <command...>: until the command succeeds.
wait_until() {
  local limit="$1" what="$2" i; shift 2
  for i in $(seq 1 "$limit"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  "$@" || true
  fail "$what"
}

query() {
  curl -sfG "$LOKI/loki/api/v1/query_range" \
    -H 'X-Loki-Response-Encoding-Flags: categorize-labels' \
    --data-urlencode 'query={app=~".+"}' \
    --data-urlencode "start=$((now_ns - 86400 * 1000000000))" \
    --data-urlencode "end=$(( $(date +%s) * 1000000000 + 3600 * 1000000000))" \
    --data-urlencode 'limit=5000' --data-urlencode 'direction=forward' >"$WORK/loki.json"
}
# stored <plan>...: the audit Loki holds exactly the plans' stored lines.
stored() { query && python3 -I "$DATA/keycloak.py" compare "$APP" "$WORK/loki.json" "$@"; }
plans() { for p in "$@"; do printf '%s\n' "$WORK/plans/$p.json"; done; }

check_private() {
  save_reader_log
  python3 -I "$DATA/keycloak.py" markers "$LINES" "$WORK/loki.json" "$WORK/reader.log" \
    || fail "a marker was stored or logged (step: $1)"
  all_plans=()
  while IFS= read -r p; do all_plans+=("$p"); done < <(plans "${PLANNED[@]}")
  python3 -I "$DATA/keycloak.py" logcheck "$WORK/reader.log" "$WORK/baseline.log" "${all_plans[@]}" \
    || fail "the reader logged a stored field value (step: $1)"
  ! grep -qE 'other_keycloak-keycloakx-0|keycloak-other_keycloak-keycloakx-0|/sidecar/|realm-setup' "$WORK/reader.log" \
    || fail "the reader opened a log of another namespace, pod or container (step: $1)"
  ! grep -q 'source_identifier' "$WORK/reader.log" \
    || fail "the reader warned that lines of different files may be joined (step: $1)"
}
PLANNED=()

# ---------------------------------------------------------------------------
step "1. every line beside the audit Loki"
docker run -d --name "$NAME-loki" --network "$NET" --network-alias "$LOKI_HOST" \
  --user 10001:10001 --read-only --tmpfs /var/loki:uid=10001 --tmpfs /tmp:uid=10001 \
  -v "$WORK/loki:/etc/loki/config:ro" -v "$WORK/loki-runtime:/etc/loki/runtime-config:ro" \
  -p 127.0.0.1::3100 \
  "$LOKI_IMAGE" -config.file=/etc/loki/config/config.yaml -target=all >/dev/null
LOKI="http://127.0.0.1:$(published "$NAME-loki" 3100)" || exit 1
wait_for "$LOKI/ready" "the audit Loki" "$NAME-loki"
start_reader

# Prometheus scrapes the reader every 5 s under the job Mimir stores for it
# (<namespace>/<service.name>: NIC's collector adds the pod's namespace), and
# evaluates the stuck alert's rendered expression.
JOB="monitoring/$(yq '.service.telemetry.resource."service.name"' "$WORK/reader/config.yaml")"
# rule_expr <uid>: the rendered rule's query.
rule_expr() {
  yq 'select(.kind == "ConfigMap" and .metadata.name == "t-nebari-lgtm-pack-audit-alerts") | .data[]' "$WORK/render.yaml" \
    | RULE="$1" yq '.groups[].rules[] | select(.uid == strenv(RULE)) | .data[] | select(.refId == "A") | .model.expr'
}
STUCK_EXPR="$(rule_expr nebari-audit-keycloak-stuck)"
[ -n "$STUCK_EXPR" ] && [ "$STUCK_EXPR" != null ] || fail "the render has no rule nebari-audit-keycloak-stuck"
NO_LOG_EXPR="$(rule_expr nebari-audit-keycloak-no-log)"
[ -n "$NO_LOG_EXPR" ] && [ "$NO_LOG_EXPR" != null ] || fail "the render has no rule nebari-audit-keycloak-no-log"
# prom_config <folder> <container>...: scrape these readers.
prom_config() {
  local dir="$1" targets="" c; shift
  for c in "$@"; do targets="${targets:+$targets, }\"$c:8888\""; done
  mkdir -p "$dir"
  printf 'global: {scrape_interval: 5s}\nscrape_configs:\n  - job_name: %s\n    static_configs: [{targets: [%s]}]\n' "$JOB" "$targets" >"$dir/prometheus.yml"
  chmod -R a+rX "$dir"
}
# start_prom <container> <config folder>
start_prom() {
  docker run -d --name "$1" --network "$NET" --tmpfs /prometheus:uid=65534 \
    -v "$2:/etc/prometheus:ro" -p 127.0.0.1::9090 \
    "$PROM_IMAGE" --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus >/dev/null
}
prom_config "$WORK/prom" "$NAME-reader"
start_prom "$NAME-prom" "$WORK/prom"
PROM="http://127.0.0.1:$(published "$NAME-prom" 9090)" || exit 1
wait_for "$PROM/-/ready" "Prometheus" "$NAME-prom"
# stuck_values: the stuck alert's query now, one value per app ("[]" when it
# has no series).
stuck_values() { curl -sfG "$PROM/api/v1/query" --data-urlencode "query=${STUCK_EXPR}" | jq -c '[.data.result[] | .value[1] | tonumber]'; }
# stuck_quiet: it has a series, and none is above 0 (the alert's threshold).
stuck_quiet() { local v; v="$(stuck_values)"; [ "$v" != "[]" ] && [ "$(jq '[.[] | select(. > 0)] | length' <<<"$v")" = 0 ]; }
# no_log_values <Prometheus>: the no-log alert's query now ("[]" without a
# series). It fires below 1, and needs a series to fire.
no_log_values() { curl -sfG "$1/api/v1/query" --data-urlencode "query=${NO_LOG_EXPR}" | jq -c '[.data.result[] | .value[1] | tonumber]'; }
no_log_quiet() { local v; v="$(no_log_values "$1")"; [ "$v" != "[]" ] && [ "$(jq '[.[] | select(. < 1)] | length' <<<"$v")" = 0 ]; }
no_log_fires() { [ "$(no_log_values "$1" | jq '[.[] | select(. < 1)] | length')" -gt 0 ]; }
stuck_fires() { [ "$(stuck_values | jq '[.[] | select(. > 0)] | length')" -gt 0 ]; }

now_ns="$(date +%s)000000000"
base_ns=$((now_ns - 600 * 1000000000))
# One sign-in stamped 400 days ago, which the audit Loki refuses with a 400,
# written in the same read as the rest.
# STORE3: three lines of the realm mkrealm that are stored, by number.
STORE3="$(awk '/^#= /{ e = $2; next } /^#/{ next } { n++; if (e == "store" && /realmName="mkrealm"/ && c < 3) { printf "%s%d", (c ? "," : ""), n; c++ } }' "$LINES")"
[ "$(tr ',' '\n' <<<"$STORE3" | wc -l)" = 3 ] || fail "keycloak-lines.txt must have three stored lines of the realm mkrealm"
plan old.dropped $((now_ns - 400 * 86400 * 1000000000)) "${STORE3%%,*}"
plan step1 "$base_ns"
plan other $((base_ns + 60 * 1000000000))
plan prefix $((base_ns + 120 * 1000000000))
plan tmp.dropped $((base_ns + 180 * 1000000000)) "$STORE3"
plan sidecar.dropped $((base_ns + 240 * 1000000000)) "$STORE3"
plan pod.dropped $((base_ns + 300 * 1000000000)) "$STORE3"
cat "$WORK/plans/old.dropped.cri" "$WORK/plans/step1.cri" >"$WORK/plans/step1-all.cri"
append step1-all "$KC_LOG"
append other "$OTHER_LOG"
append prefix "$PREFIX_LOG"
append tmp.dropped "$TMP_LOG"
append sidecar.dropped "$SIDECAR_LOG"
append pod.dropped "$POD_LOG"
PLANNED=(step1)
want_stored="$(jq '[.[] | select(.expect.kind == "store")] | length' "$WORK/plans/step1.json")"
wait_until 60 "the audit Loki does not hold the lines of step 1" stored "$(plans step1)"
# The lines in the other namespaces were in the folder before the first read.
sleep 5
stored "$(plans step1)"
[ "$(curl -sf "$LOKI/loki/api/v1/label/app/values" | jq -c '.data')" = "[\"${APP}\"]" ] \
  || fail "only app ${APP} may be stored"
[ "$(sent)" = "$want_stored" ] || fail "the reader sent $(sent) events, expected ${want_stored}"
[ "$(dropped)" = 1 ] || fail "the line the audit Loki refused must be dropped and counted once, got $(dropped)"
echo "the refused line: dropped and counted as $(dropped_by_status)"
for rule in $(yq '.connectors."routing/keycloak".table[].pipelines[0]' "$WORK/reader/config.yaml" | sed "s|^logs/${APP}\.||"); do
  want=0
  [ "$rule" = keycloak.unparsed ] && want="$(jq '[.[] | select(.expect.kind == "reject")] | length' "$WORK/plans/step1.json")"
  got="$(metric otelcol_exporter_sent_log_records "exporter=\"debug/${APP}.${rule}\"")"
  [ "$got" = "$want" ] || fail "rule ${rule}: ${got} rejects, expected ${want}"
done
echo "${want_stored} events stored, $(jq '[.[] | select(.expect.kind == "ignore")] | length' "$WORK/plans/step1.json") lines ignored, $(jq '[.[] | select(.expect.kind == "reject")] | length' "$WORK/plans/step1.json") rejected by keycloak.unparsed; the other namespaces, the sidecar, the other pod and the temporary file not read"
# A line the format does not know is counted where the Keycloak rejects alert
# looks: the rendered rule's job ends in the reader's service.name, and its
# selector and labels applied to the reader's series.
job="$(yq '.service.telemetry.resource."service.name"' "$WORK/reader/config.yaml")"
python3 -I - "$(yq 'select(.kind == "ConfigMap" and .metadata.name == "t-nebari-lgtm-pack-audit-alerts") | .data[]' "$WORK/render.yaml" \
  | yq -o json -I0 '.groups[].rules[] | select(.uid == "nebari-audit-keycloak-rejects") | .data[] | select(.refId == "A") | .model.expr')" \
  "debug/${APP}.keycloak.unparsed" "$APP" keycloak.unparsed "$job" <<'PY' || fail "the Keycloak rejects alert does not select the keycloak.unparsed count of job ${job} as app ${APP}, rule keycloak.unparsed"
import json, re, sys
expr, exporter, app, rule, job = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
sel = re.search(r'otelcol_exporter_sent_log_records\{job=~"\(\.\+/\)\?%s",exporter=~"([^"]+)"\}' % re.escape(job), expr).group(1)
labels = dict((name, re.sub("^(?:%s)$" % rx.replace("\\\\", "\\"), repl.replace("$1", r"\1"), exporter))
              for name, repl, rx in re.findall(r'"(app|rule)", "(\$1)", "exporter", "([^"]+)"', expr))
sys.exit(0 if re.fullmatch(sel, exporter) and labels == {"app": app, "rule": rule} else 1)
PY
[ "$(metric otelcol_exporter_sent_log_records "exporter=\"debug/${APP}.keycloak.unparsed\"")" -gt 0 ] \
  || fail "the lines the format does not know must be counted"
echo "the lines in a format the reader does not know: counted by debug/${APP}.keycloak.unparsed of job ${job}, which nebari-audit-keycloak-rejects reads"

# A Keycloak line written while another Keycloak pod has a partial line open
# (containerd's P, the first 16 KiB of a longer line) is stored on its own,
# and the rest of that line, when it comes, is not read as an event.
long="$(head -c 16384 /dev/zero | tr '\0' x)"
printf '%s stdout P %s\n' "$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)" "$long" >"$WORK/plans/sidecar-p.cri"
printf '%s stdout F %s\n' "$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)" "the end of the long line" >"$WORK/plans/sidecar-f.cri"
chmod a+r "$WORK/plans/sidecar-p.cri" "$WORK/plans/sidecar-f.cri"
plan partial "$(( $(date +%s) - 30 ))000000000" "${STORE3%%,*}"
append sidecar-p "$KC1_LOG"
# Read within the reader's 200 ms poll; a partial line is held up to 5 s.
sleep 1
append partial "$KC_LOG"
PLANNED+=(partial)
wait_until 30 "a Keycloak line written while another Keycloak pod had a partial line open was not stored" stored $(plans step1 partial)
append sidecar-f "$KC1_LOG"
sleep 3
stored $(plans step1 partial) || fail "the end of another pod's partial line was stored"
[ "$(sent)" = $((want_stored + 1)) ] || fail "the reader sent $(sent) events, expected $((want_stored + 1))"
echo "a Keycloak line beside another Keycloak pod's partial line: stored on its own"
check_private "1"

# ---------------------------------------------------------------------------
step "2. a reader restart repeats and skips nothing"
docker stop -t 30 "$NAME-reader" >/dev/null
plan step2 "$(date +%s)000000000" "$STORE3"
append step2 "$KC_LOG"
PLANNED+=(step2)
start_reader
wait_until 60 "after a restart the audit Loki does not hold the lines written while it was down" stored $(plans step1 partial step2)
sleep 3
[ "$(sent)" = 3 ] || fail "after a restart the reader sent $(sent) events, expected only the 3 new ones"
[ "$(dropped)" = 0 ] || fail "after a restart nothing may be dropped, got $(dropped)"
echo "after the restart: 3 sent, the ${want_stored} before not sent again"
wait_until 30 "the stuck alert must have the reader's queue to read" stuck_quiet
stuck_quiet || fail "the stuck alert must be quiet while the reader delivers, got $(stuck_values)"
echo "while the reader delivers, the stuck alert is quiet: $(stuck_values)"
wait_until 30 "the no-log alert must be quiet while the reader has Keycloak's log open" no_log_quiet "$PROM"
echo "while the reader has Keycloak's log open, the no-log alert is quiet: $(no_log_values "$PROM")"
# A reader whose source names no pod on the node (pod nope-), on the same node
# folder with a position folder of its own. A Prometheus of its own first
# scrapes only this reader, then the reader above too, as on two nodes.
mkdir -p "$WORK/reader-none"
helm template t "$CHART" --namespace monitoring \
  --set nebariapp.enabled=false --set grafana.adminPassword=fixed --set audit.enabled=true \
  --set-json "audit.sources=[{\"namespace\":\"keycloak\",\"app\":\"${APP}\",\"format\":\"keycloak\",\"pod\":\"nope-\"}]" \
  | yq 'select(.kind == "ConfigMap" and .metadata.name == "t-audit-keycloak-reader") | .data."config.yaml"' >"$WORK/reader-none/config.yaml"
grep -q '/var/log/pods/keycloak_nope-\*_\*/keycloak/' "$WORK/reader-none/config.yaml" || fail "the reader of pod nope- must read only that pod's logs"
chmod -R a+rX "$WORK/reader-none"
docker run -d --name "$NAME-reader-none" --network "$NET" \
  --read-only --user "$READER_USER" --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs "${POSITIONS_MOUNT}" \
  -v "$WORK/reader-none:/conf:ro" -v "$WORK/node/var/log/pods:${PODS_MOUNT}:ro" \
  "$READER_IMAGE" "${READER_ARGS[@]}" >/dev/null
prom_config "$WORK/prom-none" "$NAME-reader-none"
start_prom "$NAME-prom-none" "$WORK/prom-none"
PROM_NONE="http://127.0.0.1:$(published "$NAME-prom-none" 9090)" || exit 1
wait_for "$PROM_NONE/-/ready" "the second Prometheus" "$NAME-prom-none"
wait_until 60 "the no-log alert must fire for a reader whose source names no pod on the node" no_log_fires "$PROM_NONE"
echo "for a reader whose source names no pod on the node, the no-log alert fires: $(no_log_values "$PROM_NONE")"
prom_config "$WORK/prom-none" "$NAME-reader-none" "$NAME-reader"
docker kill -s HUP "$NAME-prom-none" >/dev/null
wait_until 60 "the no-log alert must be quiet when one of two readers has Keycloak's log open" no_log_quiet "$PROM_NONE"
echo "beside a reader that has it open, the no-log alert is quiet: $(no_log_values "$PROM_NONE")"
docker rm -f "$NAME-prom-none" "$NAME-reader-none" >/dev/null
check_private "2"

# ---------------------------------------------------------------------------
step "3. the audit Loki gone for longer than the default retry limit"
docker network disconnect "$NET" "$NAME-loki"
docker run -d --name "$NAME-closed" --network "$NET" --network-alias "$LOKI_HOST" \
  "$STANDIN_IMAGE" sleep 3600 >/dev/null
outage_start="$(date +%s)"
plan step3 "$(date +%s)000000000" "$STORE3"
append step3 "$KC_LOG"
PLANNED+=(step3)
sleep 150
[ "$(dropped)" = 0 ] && [ "$(sent)" = 3 ] || fail "with nothing listening the reader gave up on an event (dropped $(dropped), sent $(sent))"
echo "$(( $(date +%s) - outage_start )) s with the port closed: nothing dropped"
docker rm -f "$NAME-closed" >/dev/null
docker run -d --name "$NAME-standin" --network "$NET" --network-alias "$LOKI_HOST" -e STANDIN_STATUS=503 \
  -v "$DATA:/standin:ro" -p 127.0.0.1::3100 \
  "$STANDIN_IMAGE" python3 -I /standin/loki-standin.py >/dev/null
STANDIN="http://127.0.0.1:$(published "$NAME-standin" 3100)" || exit 1
wait_for "$STANDIN/control/count" "the Loki stand-in" "$NAME-standin"
while [ $(( $(date +%s) - outage_start )) -lt 340 ]; do sleep 5; done
[ "$(dropped)" = 0 ] && [ "$(sent)" = 3 ] || fail "after $(( $(date +%s) - outage_start )) s of failures the reader gave up on an event (dropped $(dropped), sent $(sent))"
[ "$(curl -sf "$STANDIN/control/count")" -gt 0 ] || fail "the reader did not retry against the stand-in answering 503"
echo "$(( $(date +%s) - outage_start )) s without the audit Loki, $(curl -sf "$STANDIN/control/count") requests answered 503: nothing dropped"
stuck_fires || fail "after $(( $(date +%s) - outage_start )) s without the audit Loki the stuck alert must fire, got $(stuck_values)"
echo "the stuck alert fires: $(stuck_values)"
no_log_quiet "$PROM" || fail "without the audit Loki the no-log alert must stay quiet: the reader has Keycloak's log open, got $(no_log_values "$PROM")"
echo "the no-log alert stays quiet: $(no_log_values "$PROM")"
# A restart in the middle of the outage: the new reader reads the same lines again.
start_reader
sleep 15
[ "$(dropped)" = 0 ] || fail "after a restart during the outage the reader dropped $(dropped)"
[ "$(curl -sf "$METRICS" | awk '/^otelcol_fileconsumer_open_files[ {]/ { s += $NF } END { print (s >= 1) }')" = 1 ] \
  || fail "a reader started during an outage must count Keycloak's log as open, or the no-log alert would fire too"
docker rm -f "$NAME-standin" >/dev/null
docker network connect --alias "$LOKI_HOST" "$NET" "$NAME-loki"
# Docker publishes the port again on reconnecting, maybe on another host port.
LOKI="http://127.0.0.1:$(published "$NAME-loki" 3100)" || exit 1
wait_until 120 "after the outage the audit Loki does not hold every line once" stored $(plans step1 partial step2 step3)
[ "$(dropped)" = 0 ] || fail "after the outage nothing may be dropped, got $(dropped)"
echo "after $(( $(date +%s) - outage_start )) s and a restart, every line of the outage is stored once"
wait_until 60 "once the reader delivers again the stuck alert must be quiet" stuck_quiet
echo "once it delivers again, the stuck alert is quiet: $(stuck_values)"
check_private "3"

# ---------------------------------------------------------------------------
step "4. an answer that is final drops that event only"
docker network disconnect "$NET" "$NAME-loki"
docker run -d --name "$NAME-standin" --network "$NET" --network-alias "$LOKI_HOST" \
  -v "$DATA:/standin:ro" -p 127.0.0.1::3100 \
  "$STANDIN_IMAGE" python3 -I /standin/loki-standin.py >/dev/null
STANDIN="http://127.0.0.1:$(published "$NAME-standin" 3100)" || exit 1
wait_for "$STANDIN/control/count" "the Loki stand-in" "$NAME-standin"
start_reader
k=0
# requests_are <n>: the stand-in has had n requests.
requests_are() { [ "$(curl -sf "$STANDIN/control/count")" = "$1" ]; }
for status in 500 400 429 502 504; do
  k=$((k + 1))
  before_requests="$(curl -sf "$STANDIN/control/count")"
  before_dropped="$(dropped)"
  curl -sf "$STANDIN/control/once/${status}" >/dev/null
  plan "step4-${status}" "$(( $(date +%s) * 1000000000 + k * 1000000 ))" "$STORE3"
  append "step4-${status}" "$KC_LOG"
  case "$status" in
    500|400)
      # Three requests, one event each: the first is refused for good, the two others stored.
      wait_until 60 "stand-in ${status}: expected 3 requests" requests_are $((before_requests + 3))
      sleep 2
      [ "$(curl -sf "$STANDIN/control/count")" = $((before_requests + 3)) ] || fail "stand-in ${status}: a refused event was sent again"
      [ "$(dropped)" = $((before_dropped + 1)) ] || fail "stand-in ${status}: expected one event dropped and counted, got $(( $(dropped) - before_dropped ))"
      [ "$(curl -sf "$STANDIN/control/records" | jq length)" = 1 ] || fail "stand-in ${status}: each request must hold one event"
      echo "stand-in ${status}: that event dropped and counted; dropped so far by status: $(dropped_by_status), the two others sent"
      ;;
    *)
      # Four requests: the first answered ${status} and tried again.
      wait_until 90 "stand-in ${status}: expected the refused event to be tried again" requests_are $((before_requests + 4))
      [ "$(dropped)" = "$before_dropped" ] || fail "stand-in ${status}: the event must be retried, not dropped"
      echo "stand-in ${status}: retried, nothing dropped"
      ;;
  esac
done
# The next lines are stored.
before_requests="$(curl -sf "$STANDIN/control/count")"
before_dropped="$(dropped)"
plan step4-next "$(date +%s)000000000" "${STORE3%,*}"
append step4-next "$KC_LOG"
wait_until 60 "the lines after the refusals were not sent" requests_are $((before_requests + 2))
[ "$(dropped)" = "$before_dropped" ] || fail "the lines after the refusals must be stored"
echo "the next lines are sent"
PLANNED+=(step4-500 step4-400 step4-429 step4-502 step4-504 step4-next)
check_private "4"

echo "The Keycloak reader passed every step."
