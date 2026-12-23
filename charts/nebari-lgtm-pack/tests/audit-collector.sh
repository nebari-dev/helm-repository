#!/usr/bin/env bash
# The audit collector against the audit event format's test events, in Docker.
#
# Renders the chart with two v1 sources, runs the collector image and config
# the chart renders, and posts every test event in chart/tests/audit/format-v1.json
# and the cases chart/tests/audit/cases.py adds:
#   1. beside a Loki stand-in answering 200: the file's answer for each event,
#      each reject counted and logged under its app and rule;
#   2. with the stand-in answering 500, 503 and 400, and with nothing listening:
#      the sender gets 400 only for the 400;
#   3. beside a real Loki (the audit Loki's image and rendered config): what is
#      stored, its body and structured metadata, one entry for an exact repeat,
#      two for a changed field, and a 400 for an event Loki refuses.
# After each step no event field value may be in the collector's log. The one
# exception is the audit Loki's refusal, which may name the refused event's
# time and app.
#
# Usage: audit-collector.sh            run everything
#        audit-collector.sh --copy-only check only the test events' hash
# Prerequisites: helm dependency update chart; docker, helm, mikefarah yq 4.53.2 or later,
# jq, curl, python3, and sha256sum or shasum on PATH. Runs on bash 3.2 or later.
set -euo pipefail
export LC_ALL=C

TESTS="$(cd "$(dirname "$0")" && pwd)"
CHART="$(cd "$TESTS/.." && pwd)"
DATA="$TESTS/audit"
NAME=lgtm-pack-audit-collector-test
NET="$NAME-net"
STANDIN_IMAGE=docker.io/library/python:3.15-slim

fail() { echo "FAIL: $1" >&2; exit 1; }
step() { echo "== $1 =="; }
# sha256sum, or macOS's shasum -a 256, which prints the same.
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# --- The test events are the copy recorded in the README ---
expected_sha="$(sed -n 's/^sha256: `\([0-9a-f]\{64\}\)`$/\1/p' "$DATA/README.md")"
actual_sha="$(sha256 "$DATA/format-v1.json" | cut -d' ' -f1)"
[ -n "$expected_sha" ] || fail "chart/tests/audit/README.md records no sha256 for format-v1.json"
[ "$actual_sha" = "$expected_sha" ] || fail "chart/tests/audit/format-v1.json is not the copy recorded in chart/tests/audit/README.md (sha256 ${actual_sha}, recorded ${expected_sha}): copy the file from Tapas and record its commit and hash in the README"
echo "format-v1.json is the recorded copy (sha256 ${actual_sha})"
[ "${1:-}" = "--copy-only" ] && exit 0

for tool in docker helm yq jq curl python3; do
  command -v "$tool" >/dev/null || fail "$tool is required"
done
command -v sha256sum >/dev/null || command -v shasum >/dev/null || fail "sha256sum or shasum is required"

# Everything the script starts, by name; also what an interrupted run left.
remove_containers() {
  docker rm -f "$NAME-collector" "$NAME-standin" "$NAME-closed" "$NAME-loki" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
WORK="$(mktemp -d)"
trap 'remove_containers; rm -rf "$WORK"' EXIT
remove_containers

# --- Render: two v1 sources, the audit Loki on ---
step "rendering"
helm template t "$CHART" --namespace monitoring \
  --set nebariapp.enabled=false --set grafana.adminPassword=fixed \
  --set audit.enabled=true \
  --set-json 'audit.sources=[{"namespace":"tapas","app":"tapas","format":"v1","port":4318},{"namespace":"other","app":"other","format":"v1","port":4319}]' \
  >"$WORK/render.yaml"
mkdir -p "$WORK/collector" "$WORK/loki" "$WORK/loki-runtime" "$WORK/cases-standin" "$WORK/cases-loki"
yq 'select(.kind == "ConfigMap" and .metadata.name == "t-audit-collector") | .data."config.yaml"' "$WORK/render.yaml" >"$WORK/collector/config.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "audit-loki") | .data."config.yaml"' "$WORK/render.yaml" >"$WORK/loki/config.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "t-audit-loki-runtime") | .data."runtime-config.yaml"' "$WORK/render.yaml" >"$WORK/loki-runtime/runtime-config.yaml"
COLLECTOR_IMAGE="$(yq 'select(.kind == "DaemonSet" and .metadata.name == "t-audit-collector") | .spec.template.spec.containers[0].image' "$WORK/render.yaml")"
LOKI_IMAGE="$(yq 'select(.kind == "StatefulSet" and .metadata.name == "t-audit-loki") | .spec.template.spec.containers[] | select(.name == "loki") | .image' "$WORK/render.yaml")"
ENDPOINT="$(yq '.exporters."otlp_http/audit-loki".logs_endpoint' "$WORK/collector/config.yaml")"
# The audit Loki's name in the cluster, given to the containers that stand in
# for it, so that the collector runs its rendered config unchanged.
LOKI_HOST="$(sed -E 's|^http://([^:/]+):3100/otlp/v1/logs$|\1|' <<<"$ENDPOINT")"
[ -s "$WORK/collector/config.yaml" ] && [ -s "$WORK/loki/config.yaml" ] && [ -s "$WORK/loki-runtime/runtime-config.yaml" ] \
  || fail "the render has no collector config, audit Loki config or audit Loki runtime config"
[ "$LOKI_HOST" != "$ENDPOINT" ] || fail "unexpected audit Loki endpoint in the collector config"
[ -n "$COLLECTOR_IMAGE" ] && [ -n "$LOKI_IMAGE" ] || fail "the render has no collector or audit Loki image"
echo "collector ${COLLECTOR_IMAGE}, audit Loki ${LOKI_IMAGE}"
chmod -R a+rX "$WORK"

docker network create "$NET" >/dev/null

# show_log <container>: its log, printed before the EXIT trap removes it.
# Called only on a startup failure, before any event is sent, so it holds no
# event value.
show_log() {
  echo "--- log of $1 ---" >&2
  docker logs "$1" >&2 2>&1 || true
  echo "--- end of log of $1 ---" >&2
}

# host_port <container> <port>: the 127.0.0.1 port Docker published it on.
# Run in $(...), where fail cannot end the script, so the caller checks it.
host_port() { docker port "$1" "$2/tcp" 2>/dev/null | sed -n 's/^127\.0\.0\.1://p' | head -n1; }

# published <container> <port>: host_port, or fail with the container's log.
published() {
  local port
  port="$(host_port "$1" "$2" || true)"
  if [ -z "$port" ]; then
    show_log "$1"
    fail "$1 has no published port for $2: it did not start"
  fi
  echo "$port"
}

# wait_for <url> <what> <container>: until the URL answers 200, for at most
# 120 s; otherwise print the container's log and fail.
wait_for() {
  local i
  for i in $(seq 1 120); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$1" || true)" = 200 ] && return 0
    sleep 1
  done
  show_log "$3"
  fail "$2 did not become ready"
}

start_collector() {
  docker rm -f "$NAME-collector" >/dev/null 2>&1 || true
  docker run -d --name "$NAME-collector" --network "$NET" \
    --read-only --user 10001:10001 --cap-drop ALL --security-opt no-new-privileges \
    -v "$WORK/collector:/conf:ro" \
    -p 127.0.0.1::4318 -p 127.0.0.1::4319 -p 127.0.0.1::8888 -p 127.0.0.1::13133 \
    "$COLLECTOR_IMAGE" --config=/conf/config.yaml >/dev/null
  local health
  PORT_tapas="$(published "$NAME-collector" 4318)" || exit 1
  PORT_other="$(published "$NAME-collector" 4319)" || exit 1
  METRICS="http://127.0.0.1:$(published "$NAME-collector" 8888)/metrics" || exit 1
  health="$(published "$NAME-collector" 13133)" || exit 1
  wait_for "http://127.0.0.1:${health}/" "the collector" "$NAME-collector"
  # What it logs before any event: words a value check cannot blame on one.
  docker logs "$NAME-collector" >>"$WORK/baseline.log" 2>&1
}

# save_collector_log: append what the running collector has logged to
# $WORK/collector.log, which the value checks read.
save_collector_log() { docker logs "$NAME-collector" >>"$WORK/collector.log" 2>&1 || true; }

# post <app> <request file>: the sender's HTTP status.
post() {
  local port_var="PORT_$1"
  curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
    -H 'Content-Type: application/json' --data-binary "@$2" \
    "http://127.0.0.1:${!port_var}/v1/logs"
}

# sent: the collector's sent_log_records per exporter, "exporter count" lines.
sent() {
  curl -sf "$METRICS" \
    | sed -n 's/^otelcol_exporter_sent_log_records{exporter="\([^"]*\)"[^}]*} \([0-9]*\)$/\1 \2/p' \
    | sort
}

check_log() {
  save_collector_log
  python3 -I "$DATA/cases.py" logcheck "$1" "$WORK/collector.log" "$WORK/baseline.log" \
    || fail "the collector logged an event field value (step: $2)"
}

# ---------------------------------------------------------------------------
step "1. every case beside a Loki stand-in answering 200"
docker run -d --name "$NAME-standin" --network "$NET" --network-alias "$LOKI_HOST" \
  -v "$DATA:/standin:ro" -p 127.0.0.1::3100 \
  "$STANDIN_IMAGE" python3 -I /standin/loki-standin.py >/dev/null
STANDIN="http://127.0.0.1:$(published "$NAME-standin" 3100)" || exit 1
wait_for "$STANDIN/control/count" "the Loki stand-in" "$NAME-standin"
start_collector

python3 -I "$DATA/cases.py" build "$DATA/format-v1.json" "$WORK/cases-standin" >"$WORK/cases-standin.tsv"
# One line per reject, "<app>.<rule>": a file, not an associative array, so
# the script runs on bash 3.2 (macOS).
: >"$WORK/rejected"
total=0
while IFS=$'\t' read -r n app expect name; do
  before="$(sent)"
  count_before="$(curl -sf "$STANDIN/control/count")"
  code="$(post "$app" "$WORK/cases-standin/$n.json")"
  [ "$code" = 200 ] || fail "case ${n} (${name}): the sender got ${code}, expected 200"
  after="$(sent)"
  count_after="$(curl -sf "$STANDIN/control/count")"
  # The one exporter whose count moved, and by how much.
  moved="$(join -a2 -e0 -o 0,1.2,2.2 <(echo "$before") <(echo "$after") | awk '$3 != $2 { print $1, $3 - $2 }')"
  if [ "$expect" = store ] || [ "$expect" = batch ]; then
    [ "$((count_after - count_before))" = 1 ] || fail "case ${n} (${name}): expected stored, the stand-in got $((count_after - count_before)) requests"
    # The records that reached the stand-in carry exactly the fields the case
    # kept: no attribute for a field it left out, none empty.
    if [ "$expect" = store ]; then
      members="$(jq -c --arg n "$n" '[.[] | select(.n == $n)]' "$WORK/cases-standin/cases.json")"
      want="otlp_http/audit-loki 1"
    else
      members="$(jq -c --arg n "$n" '(.[] | select(.n == $n) | .members) as $m | [.[] | select(.n as $x | $m | index($x))]' "$WORK/cases-standin/cases.json")"
      want="$(jq -r '([.[] | select(.expect == "store")] | "otlp_http/audit-loki \(length)"), (.[] | select(.expect != "store") | .expect) ' <<<"$members" \
        | awk -v app="$app" 'NR == 1 { print; next } { n["debug/" app "." $0]++ } END { for (k in n) print k, n[k] }' | sort)"
      for rule in $(jq -r '.[] | select(.expect != "store") | .expect' <<<"$members"); do
        echo "${app}.${rule}" >>"$WORK/rejected"
      done
    fi
    got_records="$(curl -sf "$STANDIN/control/records" | jq -c '[.[] | {keys, empty}] | sort')"
    want_records="$(jq -c '[.[] | select(.expect == "store") | {keys: .attributes, empty: []}] | sort' <<<"$members")"
    [ "$got_records" = "$want_records" ] || fail "case ${n} (${name}): the records that reached the stand-in do not carry exactly the kept fields (got keys $(jq -c '[.[] | {keys: (.keys | length), empty}]' <<<"$got_records"))"
  else
    want="debug/${app}.${expect} 1"
    [ "$count_after" = "$count_before" ] || fail "case ${n} (${name}): expected rejected by ${expect}, but it reached the stand-in"
    echo "${app}.${expect}" >>"$WORK/rejected"
  fi
  [ "$moved" = "$want" ] || fail "case ${n} (${name}): expected [${want}], the counts moved [${moved//$'\n'/, }]"
  total=$((total + 1))
done <"$WORK/cases-standin.tsv"
echo "${total} cases gave their expected answer"
[ "$(awk -F'\t' '$3 == "store"' "$WORK/cases-standin.tsv" | wc -l)" -ge 18 ] || fail "fewer stored cases than the format's valid events"

# Each reject is logged as one line naming debug/<app>.<rule>, as many as were rejected.
save_collector_log
while read -r count key; do
  lines="$(grep -c "\"otelcol.component.id\":\"debug/${key}\"" "$WORK/collector.log" || true)"
  [ "$lines" = "$count" ] || fail "debug/${key}: ${lines} log lines for ${count} rejects"
done < <(sort "$WORK/rejected" | uniq -c)
rules_seen="$(sort -u "$WORK/rejected" | sed 's/^tapas\.//' | sort | xargs)"
rules_all="$(yq -o json '.connectors."routing/tapas".table[].pipelines[0]' "$WORK/collector/config.yaml" | tr -d '"' | sed 's|^logs/tapas\.||' | sort | xargs)"
[ "$rules_seen" = "$rules_all" ] || fail "not every rule was exercised: got [${rules_seen}], the config has [${rules_all}]"
echo "every one of the $(wc -w <<<"$rules_all") rules rejected at least one case and logged each reject"
check_log "$WORK/cases-standin" "1"
rm -f "$WORK/collector.log"

# ---------------------------------------------------------------------------
step "2. the sender's answer when the store fails"
ONE="$WORK/cases-standin/001.json"
for answer in 500 503 400; do
  curl -sf "$STANDIN/control/$answer" >/dev/null
  code="$(post tapas "$ONE")"
  if [ "$answer" = 400 ]; then
    [ "$code" = 400 ] || fail "the stand-in answered 400, the sender got ${code}, expected 400"
  else
    [ "$code" != 400 ] && [ "$code" != 200 ] || fail "the stand-in answered ${answer}, the sender got ${code}, expected a status that is not 400"
  fi
  echo "stand-in ${answer}: sender ${code}"
done
docker rm -f "$NAME-standin" >/dev/null
# Something answers at the audit Loki's name, with nothing on its port.
docker run -d --name "$NAME-closed" --network "$NET" --network-alias "$LOKI_HOST" \
  "$STANDIN_IMAGE" sleep 3600 >/dev/null
save_collector_log
start_collector
code="$(post tapas "$ONE")"
[ "$code" != 400 ] && [ "$code" != 200 ] || fail "with the port closed the sender got ${code}, expected a status that is not 400"
echo "closed port: sender ${code}"
check_log "$WORK/cases-standin" "2"
rm -f "$WORK/collector.log"
docker rm -f "$NAME-closed" >/dev/null

# ---------------------------------------------------------------------------
step "3. every case beside a real Loki"
docker run -d --name "$NAME-loki" --network "$NET" --network-alias "$LOKI_HOST" \
  --user 10001:10001 --read-only --tmpfs /var/loki:uid=10001 --tmpfs /tmp:uid=10001 \
  -v "$WORK/loki:/etc/loki/config:ro" -v "$WORK/loki-runtime:/etc/loki/runtime-config:ro" \
  -p 127.0.0.1::3100 \
  "$LOKI_IMAGE" -config.file=/etc/loki/config/config.yaml -target=all >/dev/null
LOKI="http://127.0.0.1:$(published "$NAME-loki" 3100)" || exit 1
wait_for "$LOKI/ready" "the audit Loki" "$NAME-loki"
start_collector

now_ns="$(date +%s)000000000"
base_ns=$((now_ns - 3600 * 1000000000))
python3 -I "$DATA/cases.py" build "$DATA/format-v1.json" "$WORK/cases-loki" "$base_ns" >"$WORK/cases-loki.tsv"
total=0
while IFS=$'\t' read -r n app expect name; do
  code="$(post "$app" "$WORK/cases-loki/$n.json")"
  if [ "$expect" = refused ]; then
    [ "$code" = 400 ] || fail "case ${n} (${name}): the sender got ${code}, expected the audit Loki's 400"
  else
    [ "$code" = 200 ] || fail "case ${n} (${name}): the sender got ${code}, expected 200"
  fi
  total=$((total + 1))
done <"$WORK/cases-loki.tsv"
echo "${total} cases posted"

# What the audit Loki holds: the stored cases, once per body, nothing else.
query() {
  curl -sfG "$LOKI/loki/api/v1/query_range" \
    -H 'X-Loki-Response-Encoding-Flags: categorize-labels' \
    --data-urlencode 'query={app=~".+"}' \
    --data-urlencode "start=$((base_ns - 86400 * 1000000000))" \
    --data-urlencode "end=$((now_ns + 3600 * 1000000000))" \
    --data-urlencode 'limit=5000' --data-urlencode 'direction=forward' >"$WORK/loki.json"
}
ok=""
for _ in $(seq 1 30); do
  query
  if python3 -I "$DATA/cases.py" compare "$WORK/cases-loki" "$WORK/loki.json" >"$WORK/compare.txt"; then ok=1; break; fi
  sleep 1
done
cat "$WORK/compare.txt"
[ -n "$ok" ] || fail "the audit Loki does not hold what the cases expect"
labels="$(curl -sf "$LOKI/loki/api/v1/labels" | jq -c '.data')"
[ "$labels" = '["app"]' ] || fail "the audit Loki's index labels must be only app, got ${labels}"
apps="$(curl -sfG "$LOKI/loki/api/v1/label/app/values" | jq -c '.data')"
[ "$apps" = '["other","tapas"]' ] || fail "the stored apps must be other and tapas, got ${apps}"
check_log "$WORK/cases-loki" "3"
# The audit Loki's refusal is logged once, as Loki words it (the exception to
# "no field value": it may name the refused event's time and app).
refusals="$(jq -R 'fromjson? | select(.level == "error" and ."otelcol.component.id" == "otlp_http/audit-loki" and ((.error // "") | contains("HTTP Status Code 400")))' "$WORK/collector.log" | jq -s length)"
[ "$refusals" = "$(awk -F'\t' '$3 == "refused"' "$WORK/cases-loki.tsv" | wc -l)" ] \
  || fail "the collector logged the audit Loki's refusal ${refusals} times, expected once per refused case"
echo "the audit Loki's refusal logged ${refusals} time(s), with no other field value"

echo "The audit collector passed every case."
