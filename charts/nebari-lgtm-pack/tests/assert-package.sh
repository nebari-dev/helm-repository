#!/usr/bin/env bash
# The packaged chart renders what the chart's folder renders. `helm package`
# writes every dependency to charts/<chart name>/, so a chart can render well
# from its folder and lose a dependency once it is packaged. No cluster needed.
# Prerequisites: helm dependency update chart; mikefarah yq 4.53.2 or later on PATH
set -euo pipefail

command -v yq >/dev/null || { echo "yq (mikefarah 4.53.2 or later) is required: https://github.com/mikefarah/yq" >&2; exit 1; }

CHART="$(cd "$(dirname "$0")/.." && pwd)"

fail() { echo "ASSERT FAIL: $1" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

helm package "$CHART" --destination "$work" >/dev/null
package="$(ls "$work"/*.tgz)"
files="$(tar tzf "$package" | LC_ALL=C sort)"
twice="$(uniq -d <<<"$files" | sed -n 1,3p)"
[ -z "$twice" ] || fail "the package holds a file twice: two dependencies share a chart name: ${twice//$'\n'/, }"
if grep -q '^nebari-lgtm-pack/audit-loki-chart/' <<<"$files"; then
  fail "the package must hold the audit Loki's chart once, under charts/lokiAudit"
fi
# Argo CD unpacks the package and renders the folder.
mkdir "$work/unpacked"
tar xzmf "$package" -C "$work/unpacked"

# objects <file>: every object but the chart tests, which the chart's own
# .helmignore (tests/) drops from the subcharts of an unpacked package.
objects() {
  yq -N 'select(.kind != null and .metadata.annotations."helm.sh/hook" != "test") | .kind + "/" + .metadata.name' "$1" | LC_ALL=C sort
}

# The admin password is fixed so that every render holds the same.
common=(--namespace default --set nebariapp.enabled=false --set grafana.adminPassword=fixed-for-diff)
audit=(--set audit.enabled=true
  --set audit.route.hostname=audit.example.com --set audit.route.issuer=https://keycloak.example.com/realms/nebari
  --set 'audit.sources[0].namespace=tapas,audit.sources[0].app=tapas,audit.sources[0].format=v1,audit.sources[0].port=4318')
cases=("defaults" "distributed Mimir" "audit on")
for case in "${cases[@]}"; do
  case "$case" in
    defaults) args=("${common[@]}") ;;
    "distributed Mimir") args=("${common[@]}" --set mimir-distributed.enabled=true) ;;
    "audit on") args=("${common[@]}" "${audit[@]}") ;;
  esac
  echo "== ${case}: folder, package, unpacked package =="
  helm template test "$CHART" "${args[@]}" > "$work/folder.yaml"
  helm template test "$package" "${args[@]}" > "$work/package.yaml" || fail "${case}: the package must render"
  helm template test "$work/unpacked/nebari-lgtm-pack" "${args[@]}" > "$work/unpacked.yaml" || fail "${case}: the unpacked package must render"
  diff "$work/folder.yaml" "$work/package.yaml" >/dev/null || fail "${case}: the package must render what the folder renders"
  diff <(objects "$work/folder.yaml") <(objects "$work/unpacked.yaml") || fail "${case}: the unpacked package must render the folder's objects"
done
# The last case has audit on: the package really holds the audit Loki.
objects "$work/package.yaml" | grep -qx 'StatefulSet/test-audit-loki' || fail "audit.enabled=true must render the audit Loki from the package"

echo "PASS: the packaged chart renders what its folder renders"
