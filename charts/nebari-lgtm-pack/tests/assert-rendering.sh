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

# --- Each dependency comes from the repository that maintains it ---
# Grafana Labs moved its open-source charts to grafana-community. The grafana and
# tempo charts left in grafana/helm-charts are deprecated, and grafana/loki from
# 7.1 is the Grafana Enterprise Logs chart.
expected_repos="grafana=https://grafana-community.github.io/helm-charts
kube-state-metrics=https://prometheus-community.github.io/helm-charts
loki=https://grafana-community.github.io/helm-charts
mimir-distributed=https://grafana.github.io/helm-charts
prometheus-node-exporter=https://prometheus-community.github.io/helm-charts
promtail=https://grafana.github.io/helm-charts
tempo=https://grafana-community.github.io/helm-charts"
for file in Chart.yaml Chart.lock; do
  repos="$(yq -N '.dependencies[] | .name + "=" + .repository' "$CHART/$file" | sort)"
  [ "$repos" = "$expected_repos" ] || fail "${file}: each dependency must come from the repository that maintains it, got: ${repos//$'\n'/, }"
done
# subchart_tgz <chart>: the one archive helm dependency update fetched for it.
subchart_tgz() {
  local found=("$CHART"/charts/"$1"-[0-9]*.tgz)
  [ -e "${found[0]}" ] || fail "no archive for subchart $1 in charts/: run helm dependency update"
  [ "${#found[@]}" -eq 1 ] || fail "more than one archive for subchart $1 in charts/: ${found[*]##*/}"
  echo "${found[0]}"
}
# What helm dependency update fetched: no deprecated chart, and Loki's open-source chart.
# Promtail is deprecated with no successor chart; lgtm-pack#35 removes it.
for tgz in "$CHART"/charts/*.tgz; do
  # The archive's top directory is the chart's name, whatever its version looks like.
  name="$(tar tzf "$tgz" | awk -F/ 'NR == 1 { print $1 }')"
  meta="$(tar xzOf "$tgz" "${name}/Chart.yaml")"
  if [ "$name" != promtail ] && [ "$(yq '.deprecated // false' <<<"$meta")" != "false" ]; then
    fail "${name}: the fetched chart is deprecated"
  fi
  # The Grafana Enterprise Logs chart has an `enterprise` block; the open-source chart removed it.
  if [ "$name" = loki ] && [ "$(tar xzOf "$tgz" loki/values.yaml | yq 'has("enterprise")')" != "false" ]; then
    fail "loki: the fetched chart is the Grafana Enterprise Logs chart"
  fi
done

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

# --- Grafana image: not the subchart's default distroless build ---
# The admin password hook runs /bin/sh, and the distroless image has no shell.
assert_contains DEFAULT_OUT 'image: "\?docker.io/grafana/grafana:[0-9]' \
  "Grafana must render a versioned image"
assert_not_contains DEFAULT_OUT 'image: "\?docker.io/grafana/grafana:.*distroless' \
  "Grafana must not run the distroless image: the admin password hook needs a shell"
# A tag ahead of the subchart's appVersion (a security fix) is fine; one behind it is not.
grafana_tag="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec.containers[] | select(.name == "grafana") | .image | sub(".*:", "")' <<<"$DEFAULT_OUT")"
grafana_app="$(tar xzOf "$(subchart_tgz grafana)" grafana/Chart.yaml | yq '.appVersion')"
[ "$(printf '%s\n%s\n' "$grafana_app" "$grafana_tag" | sort -V | head -n 1)" = "$grafana_app" ] \
  || fail "Grafana's image ${grafana_tag} must not be older than the grafana subchart's appVersion ${grafana_app}"

# --- Loki: a single-member ring gains nothing from aborting a failed memberlist join ---
# The subchart aborts after ten failed joins, about four minutes, and its memberlist
# Service lists only Ready pods, so a slow start would crash-loop the shared Loki.
abort="$(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data."config.yaml"' <<<"$DEFAULT_OUT" | yq '.memberlist.abort_if_cluster_join_fails')"
[ "$abort" = "false" ] || fail "the shared Loki must not abort when it cannot join memberlist, got [${abort}]"

# --- Services this chart's datasources, collector override and Promtail point at ---
# service_ports <var-name> <service-name>: its ports, sorted, on one line.
service_ports() {
  yq -N "select(.kind == \"Service\" and .metadata.name == \"$2\") | .spec.ports[].port" <<<"${!1}" | sort -n | xargs
}
for want in "test-grafana:80" "test-loki:3100" "test-tempo:3200" "test-tempo:4317"; do
  ports=" $(service_ports DEFAULT_OUT "${want%%:*}") "
  [[ "$ports" == *" ${want##*:} "* ]] || fail "Service ${want%%:*} must expose port ${want##*:}, got [${ports# }]"
done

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
# One exception (spec Q42): while Promtail runs, logs also sets
# receivers: [otlp], which drops NIC's filelog so no line is shipped twice.
# relay_of <var-name>: the override's relay.yaml
relay_of() { yq 'select(.kind == "ConfigMap" and .metadata.name == "opentelemetry-collector-overrides") | .data."relay.yaml"' <<<"${!1}"; }
# pipeline_keys <var-name> <pipeline>: sorted keys of one override pipeline
pipeline_keys() { relay_of "$1" | yq ".service.pipelines.$2 | keys | sort | join(\",\")"; }
promtail_objects() { yq -N 'select((.metadata.name // "") | test("promtail")) | .kind + "/" + .metadata.name' <<<"${!1}"; }

OFF_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set promtail.enabled=false)"
NULL_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set promtail.enabled=null)"
# Helm's "Condition path 'promtail.enabled' ... returned non-bool value" warning is expected here.
STR_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set-string promtail.enabled=false)"

for mode_out in DEFAULT_OUT DIST_OUT NULL_OUT STR_OUT; do
  [ "$(pipeline_keys "$mode_out" logs)" = "exporters,receivers" ] || fail "${mode_out}: logs must set exporters and receivers while Promtail is on"
  [ "$(relay_of "$mode_out" | yq '.service.pipelines.logs.receivers | join(",")')" = "otlp" ] || fail "${mode_out}: logs receivers must be exactly [otlp] while Promtail is on"
done
for mode_out in DEFAULT_OUT DIST_OUT NULL_OUT STR_OUT OFF_OUT; do
  for p in traces metrics; do [ "$(pipeline_keys "$mode_out" $p)" = "exporters" ] || fail "${mode_out}: $p must set only exporters (issue #30)"; done
done
[ "$(pipeline_keys OFF_OUT logs)" = "exporters" ] || fail "promtail.enabled=false: logs must set only exporters"
[ -z "$(promtail_objects OFF_OUT)" ] || fail "promtail.enabled=false must render no Promtail objects, got: $(promtail_objects OFF_OUT | xargs)"
for mode_out in NULL_OUT STR_OUT; do
  [ "$(yq -N 'select(.kind == "ClusterRoleBinding" and .roleRef.name == "test-promtail-discovery") | .subjects[0].name' <<<"${!mode_out}")" = "test-promtail" ] \
    || fail "${mode_out}: Promtail, its discovery role and binding must stay when promtail.enabled is unset or not a bool"
  [ -n "$(yq -N 'select(.kind == "DaemonSet" and .metadata.name == "test-promtail") | .metadata.name' <<<"${!mode_out}")" ] || fail "${mode_out}: Promtail DaemonSet must render"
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

# --- No component can read Secrets through RBAC ---
# A pod that can list Secrets hands every credential in reach to whoever takes
# it over, and Grafana is on a public hostname.
# Matched with test(), because yq treats "*" in == as a wildcard.
secret_readers() {
  yq -N 'select(.kind == "ClusterRole" or .kind == "Role") | select((.rules // []) | any_c((.resources // []) | any_c(test("^(secrets|[*])$")))) | .kind + "/" + .metadata.name' <<<"${!1}"
}
for mode_out in DEFAULT_OUT DIST_OUT; do
  readers="$(secret_readers "$mode_out")"
  [ -z "$readers" ] || fail "${mode_out}: no role may grant access to Secrets, got: ${readers//$'\n'/, }"
done

# Nor through permissions that lead to them: changing workloads, running commands in pods, minting
# tokens, taking on other roles, or a binding to a role the chart does not define.
indirect_readers() {
  yq -N 'select(.kind == "ClusterRole" or .kind == "Role") | select((.rules // []) | any_c(((.resources // []) | any_c(test("^(nodes/proxy|pods/exec|pods/attach|serviceaccounts/token|.*/[*])$"))) or ((.verbs // []) | any_c(test("^(bind|escalate|impersonate|[*])$"))))) | .kind + "/" + .metadata.name' <<<"${!1}"
}
for mode_out in DEFAULT_OUT DIST_OUT; do
  readers="$(indirect_readers "$mode_out")"
  readers+="$(yq -N 'select(.kind == "ClusterRole" or .kind == "Role") | select(.metadata.name != "test-nebari-lgtm-pack-otel-rollout") | select((.rules // []) | any_c((.verbs // []) | any_c(test("^(create|update|patch|delete|deletecollection)$")))) | .kind + "/" + .metadata.name' <<<"${!mode_out}")"
  [ -z "$readers" ] || fail "${mode_out}: no role may grant a way around its own permissions, got: ${readers//$'\n'/, }"
  foreign="$(comm -13 \
    <(yq -N 'select(.kind == "ClusterRole" or .kind == "Role") | .kind + "/" + .metadata.name' <<<"${!mode_out}" | sort -u) \
    <(yq -N 'select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding") | .roleRef.kind + "/" + .roleRef.name' <<<"${!mode_out}" | sort -u))"
  [ -z "$foreign" ] || fail "${mode_out}: bindings must use roles from this chart, got: ${foreign//$'\n'/, }"
done

# Our copy of the collectors must follow the subchart when it is bumped.
collectors() { yq "$1 | .[]" | grep -v '^secrets$' | sort; }
diff <(tar xzOf "$(subchart_tgz kube-state-metrics)" kube-state-metrics/values.yaml | collectors .collectors) \
     <(collectors '.["kube-state-metrics"].collectors' < "$CHART/values.yaml") \
  || fail "kube-state-metrics.collectors must be the subchart's list without secrets"

# Monolithic Mimir runs the same release as the mimir-distributed subchart.
[ "$(yq '.mimir.image.tag' < "$CHART/values.yaml")" = "$(tar xzOf "$(subchart_tgz mimir-distributed)" mimir-distributed/Chart.yaml | yq '.appVersion')" ] \
  || fail "mimir.image.tag must be the mimir-distributed subchart's appVersion"

# Grafana still needs ConfigMaps in every namespace, bound to the account it uses.
configmap_binding() {
  yq -N 'select(.kind == "ClusterRoleBinding" and .roleRef.name == "test-grafana-configmaps") | .subjects[0].name' <<<"${!1}"
}
[ "$(configmap_binding DEFAULT_OUT)" = "test-grafana" ] \
  || fail "Grafana's service account must be bound to the ConfigMap reader role"
SA_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.serviceAccount.name=custom-sa)"
[ "$(configmap_binding SA_OUT)" = "custom-sa" ] \
  || fail "the ConfigMap reader role must follow grafana.serviceAccount.name"

# A sidecar that also watches Secrets would fail without permission to, so this
# covers the ones that are off by default too.
SIDECARS_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.sidecar.alerts.enabled=true \
  --set grafana.sidecar.plugins.enabled=true --set grafana.sidecar.notifiers.enabled=true)"
watched="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-grafana") | .spec.template.spec | [.containers[], .initContainers[]] | .[].env[]? | select(.name == "RESOURCE") | .value' <<<"$SIDECARS_OUT" | sort | uniq -c | xargs)"
[ "$watched" = "5 configmap" ] || fail "all five Grafana sidecars must watch only ConfigMaps, got [${watched}]"

# Upstream's RBAC stays available for anyone who opts back in, without ours.
OPTIN_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set grafana.rbac.create=true)"
assert_not_contains OPTIN_OUT 'name: test-grafana-configmaps' \
  "grafana.rbac.create=true must replace the ConfigMap reader role"

# Installs that had narrowed or turned off the subchart's RBAC keep that.
NAMESPACED_OUT="$(helm template test "$CHART" --namespace default --set nebariapp.enabled=false --set grafana.rbac.namespaced=true \
  --set 'grafana.rbac.extraRoleRules[0].apiGroups[0]=' --set 'grafana.rbac.extraRoleRules[0].resources[0]=events' --set 'grafana.rbac.extraRoleRules[0].verbs[0]=list')"
[ "$(yq -N 'select(.metadata.name == "test-grafana-configmaps") | .kind + ":" + (.metadata.namespace // "cluster")' <<<"$NAMESPACED_OUT" | xargs)" = "Role:default RoleBinding:default" ] \
  || fail "grafana.rbac.namespaced=true must limit Grafana to its own namespace"
[ "$(yq -N 'select(.metadata.name == "test-grafana-configmaps" and .kind == "Role") | .rules[].resources[]' <<<"$NAMESPACED_OUT" | xargs)" = "configmaps events" ] \
  || fail "grafana.rbac.extraRoleRules must be kept"
# The subchart ignores extraRoleRules unless namespaced, so they must not start to count.
UNUSED_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false \
  --set 'grafana.rbac.extraRoleRules[0].apiGroups[0]=' --set 'grafana.rbac.extraRoleRules[0].resources[0]=events' --set 'grafana.rbac.extraRoleRules[0].verbs[0]=list')"
[ -z "$(yq -N 'select(.kind == "Role" and .metadata.name == "test-grafana-configmaps") | .metadata.name' <<<"$UNUSED_OUT")" ] \
  || fail "grafana.rbac.extraRoleRules must have no effect without grafana.rbac.namespaced"
NO_RBAC_OUT="$(helm template test "$CHART" --set nebariapp.enabled=false --set rbac.grafana.create=false --set rbac.promtail.create=false)"
[ -z "$(yq -N 'select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding") | select(.subjects[0].name | test("grafana|promtail")) | .metadata.name' <<<"$NO_RBAC_OUT")" ] \
  || fail "rbac.<component>.create=false must leave Grafana and Promtail without RBAC"
[ "$(yq -N 'select(.kind == "ClusterRoleBinding" and .roleRef.name == "test-promtail-discovery") | .subjects[0].name' <<<"$DEFAULT_OUT")" = "test-promtail" ] \
  || fail "Promtail's service account must be bound to its discovery role"

if reuse_err="$(helm template test "$CHART" --set nebariapp.enabled=false --set rbac.defaultsLoaded=null \
  --set rbac.grafana.create=false --set rbac.promtail.create=false 2>&1 >/dev/null)"; then
  fail "an upgrade that reuses values from before 0.3.1 must not render"
fi
grep -q 'reset-then-reuse-values' <<<"$reuse_err" || fail "the error for reused values must say what to do, got: ${reuse_err}"

echo "== rendering with the development values =="
DEV_OUT="$(helm template test "$CHART" --values "$CHART/../dev/values.yaml")"
[ -n "$(secret_password DEV_OUT test-grafana-admin)" ] || fail "dev/values.yaml must render an admin password"

echo "== rendering with all Mimir disabled =="
NO_MIMIR_OUT="$(helm template test "$CHART" --namespace default --set nebariapp.enabled=false \
  --set mimir.enabled=false)"
assert_not_contains NO_MIMIR_OUT 'name: Mimir' \
  "with no Mimir enabled, the Grafana Mimir datasource must be omitted"

echo "All rendering assertions passed."
