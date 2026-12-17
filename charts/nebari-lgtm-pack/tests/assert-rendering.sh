#!/usr/bin/env bash
# Template-rendering assertions for both Mimir modes (monolithic default,
# distributed opt-in). Uses `helm template` and `yq`, no cluster required.
# Prerequisites: helm dependency update chart; mikefarah yq v4 on PATH
set -euo pipefail

command -v yq >/dev/null || { echo "yq (mikefarah v4) is required: https://github.com/mikefarah/yq" >&2; exit 1; }

CHART="$(cd "$(dirname "$0")/.." && pwd)"

fail() { echo "ASSERT FAIL: $1" >&2; exit 1; }

# assert_contains <var-name> <pattern> <message>
assert_contains() {
  if ! grep -q -- "$2" <<<"${!1}"; then fail "$3"; fi
}

# assert_not_contains <var-name> <pattern> <message>
assert_not_contains() {
  if grep -q -- "$2" <<<"${!1}"; then fail "$3"; fi
}

echo "== rendering default (monolithic) mode =="
DEFAULT_OUT="$(helm template test "$CHART" --namespace default --set nebariapp.enabled=false)"

echo "== rendering distributed mode =="
DIST_OUT="$(helm template test "$CHART" --namespace default --set nebariapp.enabled=false \
  --set mimir-distributed.enabled=true)"

# --- Mode toggle: exactly one Mimir topology renders per mode ---
assert_not_contains DEFAULT_OUT 'name: test-mimir-ingester' \
  "default mode must not render mimir-distributed components"
assert_contains DIST_OUT 'name: test-mimir-ingester' \
  "distributed mode must render mimir-distributed components"
assert_contains DIST_OUT 'name: test-mimir-gateway' \
  "distributed mode must render the mimir gateway"

# --- Monolithic Mimir (default) ---
assert_contains DEFAULT_OUT 'serviceName: test-mimir$' \
  "default mode must render the monolithic Mimir StatefulSet"
assert_contains DEFAULT_OUT 'name: test-mimir-config' \
  "default mode must render the monolithic Mimir ConfigMap"
assert_contains DEFAULT_OUT 'compactor_blocks_retention_period: 30d' \
  "monolithic config must bound retention (issue #22)"
assert_contains DEFAULT_OUT 'checksum/config' \
  "monolithic StatefulSet must roll on config changes"
assert_contains DEFAULT_OUT 'rule_path: /data/ruler' \
  "monolithic ruler workdir must be on the data volume (startup crash otherwise)"
assert_not_contains DIST_OUT 'serviceName: test-mimir$' \
  "distributed mode must not render the monolithic StatefulSet"

# --- Grafana image: pinned, because the subchart default gets no security fixes ---
assert_not_contains DEFAULT_OUT 'image: "\?docker.io/grafana/grafana:12\.3\.' \
  "Grafana must not fall back to the subchart's unsupported 12.3 image"
assert_contains DEFAULT_OUT 'image: "\?docker.io/grafana/grafana:[0-9]' \
  "Grafana must render a versioned image"

# --- Distributed mode: shared object store, no filesystem "buckets" ---
assert_contains DIST_OUT 'name: test-minio' \
  "distributed mode must deploy the bundled MinIO"
assert_not_contains DIST_OUT 'image: "\?quay.io/minio/' \
  "bundled MinIO must not use quay.io/minio images (no longer publicly pullable)"
assert_contains DIST_OUT 'image: "\?pgsty/silo:' \
  "bundled MinIO must use the pgsty/silo image"
assert_contains DIST_OUT 'bucket_name: mimir-tsdb' \
  "distributed blocks storage must point at the MinIO bucket"
assert_not_contains DIST_OUT 'dir: /data/mimir-blocks' \
  "distributed mode must not use filesystem blocks storage (issue #22)"
assert_contains DIST_OUT 'compactor_blocks_retention_period: 30d' \
  "distributed config must bound retention (issue #22)"

# --- Mode-aware endpoints ---
assert_contains DEFAULT_OUT 'url: http://test-mimir:8080/prometheus' \
  "default datasource must point at the monolithic Mimir service"
assert_contains DEFAULT_OUT 'endpoint: http://test-mimir.default.svc.cluster.local:8080/otlp' \
  "default OTel exporter must point at the monolithic Mimir service"
assert_not_contains DEFAULT_OUT 'test-mimir-gateway' \
  "default mode must not reference the distributed gateway anywhere"
assert_contains DIST_OUT 'url: http://test-mimir-gateway:80/prometheus' \
  "distributed datasource must point at the mimir gateway"
assert_contains DIST_OUT 'endpoint: http://test-mimir-gateway.default.svc.cluster.local:80/otlp' \
  "distributed OTel exporter must point at the mimir gateway"

# --- OTel override pipelines set only exporters (issue #30) ---
# The collector replaces lists when merging --config files, so restating
# processors or receivers here would clobber NIC's rendered lists (and drop
# the k8sattributes processor its kubernetesAttributes preset injects).
for mode_out in DEFAULT_OUT DIST_OUT; do
  OVERRIDE_RELAY="$(yq 'select(.kind == "ConfigMap" and .metadata.name == "opentelemetry-collector-overrides") | .data."relay.yaml"' <<<"${!mode_out}")"
  [ -n "$OVERRIDE_RELAY" ] || fail "${mode_out}: opentelemetry-collector-overrides ConfigMap must render relay.yaml"
  for pipeline in logs traces metrics; do
    keys="$(yq ".service.pipelines.${pipeline} | keys | join(\",\")" <<<"$OVERRIDE_RELAY")"
    [ "$keys" = "exporters" ] || fail "${mode_out}: override pipeline ${pipeline} must set only exporters, got [${keys}] (issue #30)"
  done
done

# --- StatefulSet claim templates name their apiVersion and kind ---
# The API server adds both to a stored claim template. Argo CD's server-side
# apply diff does not add them back to the rendered one, so a template
# without them shows its StatefulSet OutOfSync forever.
for mode_out in DEFAULT_OUT DIST_OUT; do
  missing="$(yq -N 'select(.kind == "StatefulSet") | select([.spec.volumeClaimTemplates[]? | select(.apiVersion != "v1" or .kind != "PersistentVolumeClaim")] | length > 0) | .metadata.name' <<<"${!mode_out}")"
  [ -z "$missing" ] || fail "${mode_out}: volumeClaimTemplates must set apiVersion v1 and kind PersistentVolumeClaim in: ${missing//$'\n'/, }"
done

# --- Grafana admin password (issue #11) ---
# No install may come up with a password that is published in this repo.
# secret_password <var-name> <secret-name>: decoded admin password, or "".
secret_password() {
  yq -N "select(.kind == \"Secret\" and .metadata.name == \"$2\") | .data.\"admin-password\" // \"\"" <<<"${!1}" | base64 -d
}

for mode_out in DEFAULT_OUT DIST_OUT; do
  password="$(secret_password "$mode_out" test-grafana-admin)"
  [ "${#password}" -ge 32 ] || fail "${mode_out}: test-grafana-admin must hold a generated password of 32+ characters"
done
[ "$(secret_password DEFAULT_OUT test-grafana-admin)" != "$(secret_password DIST_OUT test-grafana-admin)" ] \
  || fail "the generated Grafana admin password must differ between installs"

known="$(yq -N 'select(.kind == "Secret") | select(.data."admin-password" == "YWRtaW4=") | .metadata.name' <<<"$DEFAULT_OUT")"
[ -z "$known" ] || fail "default render must not contain the password \"admin\", found in Secret: ${known}"

# Every container that signs in must read the new Secret. The old one
# (<release>-grafana) holds "admin" on clusters installed before this change.
refs="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec | [.containers[], .initContainers[]] | .[].env[]? | select(.valueFrom.secretKeyRef.key == "admin-password") | .valueFrom.secretKeyRef.name' <<<"$DEFAULT_OUT" | sort -u)"
[ "$refs" = "test-grafana-admin" ] || fail "Grafana must read its admin password only from test-grafana-admin, got [${refs}]"

# An existing database ignores the Secret, so the hook has to replace "admin".
hook="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec.containers[] | select(.name == "grafana") | .lifecycle.postStart.exec.command | join(" ")' <<<"$DEFAULT_OUT")"
grep -q '/api/user/password' <<<"$hook" || fail "Grafana must replace a stored \"admin\" password in a postStart hook"
grep -q '"http://localhost:$port"' <<<"$hook" && grep -q 'GF_SERVER_HTTP_PORT:-3000}' <<<"$hook" \
  || fail "the password hook must call Grafana on port 3000 by default"
PORT_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false \
  --set 'grafana.grafana\.ini.server.http_port=3001' --set 'grafana.grafana\.ini.server.protocol=https')"
grep -q 'GF_SERVER_HTTP_PORT:-3001}' <<<"$PORT_OUT" && grep -q 'GF_SERVER_PROTOCOL:-https}' <<<"$PORT_OUT" \
  || fail "the password hook must follow Grafana's configured port and protocol"
if yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec.containers[] | select(.name == "grafana-sc-dashboard") | .env[].name' <<<"$DEFAULT_OUT" | grep -q '^REQ_URL$'; then
  fail "the dashboard sidecar must not ask Grafana to reload: that needs the admin password"
fi
PERSIST_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.persistence.enabled=true)"
yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec.initContainers[] | select(.name == "init-chown-data") | .securityContext.capabilities.add[]' <<<"$PERSIST_OUT" \
  | grep -q '^DAC_OVERRIDE$' || fail "init-chown-data needs DAC_OVERRIDE, or a persistent Grafana cannot restart"

# The datasource sidecar watches forever, so as a plain init container it would
# keep Grafana from ever starting.
policy="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec.initContainers[] | select(.name == "grafana-init-sc-datasources") | .restartPolicy' <<<"$DEFAULT_OUT")"
[ "$policy" = "Always" ] || fail "the datasource init container must be a native sidecar (restartPolicy Always), got [${policy}]"

EXPLICIT_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.adminPassword=chosen-by-user)"
[ "$(secret_password EXPLICIT_OUT test-grafana-admin)" = "chosen-by-user" ] \
  || fail "grafana.adminPassword must be used when set"

BYO_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.admin.existingSecret=my-secret)"
assert_not_contains BYO_OUT 'name: test-grafana-admin$' \
  "a user-supplied grafana.admin.existingSecret must replace the generated Secret"

# assert_render_fails <message> <expected error> <helm args...>
assert_render_fails() {
  local message="$1" expected="$2" out; shift 2
  if out="$(helm template test "$CHART" --set nebariapp.enabled=false "$@" 2>&1)"; then fail "$message"; fi
  grep -q -- "$expected" <<<"$out" || fail "${message} (failed for another reason: ${out})"
}
assert_render_fails "grafana.adminPassword=admin must be refused" \
  'grafana.adminPassword must not be "admin"' --set grafana.adminPassword=admin
assert_render_fails "an empty grafana.admin.existingSecret must be refused" \
  'grafana.admin.existingSecret must not be empty' --set grafana.admin.existingSecret=

assert_render_fails "Kubernetes without native sidecars must be refused" \
  'incompatible with Kubernetes' --kube-version 1.28.0

echo "== rendering with the development values =="
DEV_OUT="$(helm template test "$CHART" --values "$CHART/../dev/values.yaml")"
[ -n "$(secret_password DEV_OUT test-grafana-admin)" ] || fail "dev/values.yaml must render an admin password"

echo "== rendering with all Mimir disabled =="
NO_MIMIR_OUT="$(helm template test "$CHART" --namespace default --set nebariapp.enabled=false \
  --set mimir.enabled=false)"
assert_not_contains NO_MIMIR_OUT 'name: Mimir' \
  "with no Mimir enabled, the Grafana Mimir datasource must be omitted"

echo "All rendering assertions passed."
