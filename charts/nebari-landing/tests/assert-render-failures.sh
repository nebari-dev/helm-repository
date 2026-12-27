#!/usr/bin/env bash
# Asserts that unsafe value combinations fail `helm template` with a clear
# message instead of rendering a broken manifest. Run from the repo root after
# `helm dependency build charts/nebari-landing`.
set -euo pipefail

CHART="${CHART:-charts/nebari-landing}"
failures=0

# expect_render_failure <description> <expected message substring> <helm args...>
expect_render_failure() {
  local description="$1" expected="$2"
  shift 2
  local output
  if output="$(helm template nebari-landing "$CHART" --namespace nebari-system "$@" 2>&1)"; then
    echo "FAIL: ${description}: render succeeded, expected failure" >&2
    failures=$((failures + 1))
    return
  fi
  if [[ "$output" != *"$expected"* ]]; then
    echo "FAIL: ${description}: render failed without the expected message" >&2
    echo "  expected substring: ${expected}" >&2
    echo "  got: ${output}" >&2
    failures=$((failures + 1))
    return
  fi
  echo "ok: ${description}"
}

# helm template (and ArgoCD) cannot use lookup(), so enabling the webapi egress
# policy without API-server CIDRs must fail instead of cutting off the watcher.
expect_render_failure \
  "webapi NetworkPolicy enabled without Kubernetes API CIDRs" \
  "webapi.networkPolicy.enabled=true requires webapi.networkPolicy.egress.kubernetesAPI.cidrs" \
  --set webapi.networkPolicy.enabled=true

# Only the generic "-system" rule can be lifted, one namespace at a time.
expect_render_failure \
  "health checks allowed in an always-protected namespace" \
  'must not include "kube-system"' \
  --set 'webapi.healthCheckAllowedSystemNamespaces={kube-system}'
expect_render_failure \
  "health check allowlist entry that is not a -system namespace" \
  '"team-a" is not a namespace ending in "-system"' \
  --set 'webapi.healthCheckAllowedSystemNamespaces={team-a}'
expect_render_failure \
  "health check allowlist that is not a list" \
  "must be a list of namespaces" \
  --set webapi.healthCheckAllowedSystemNamespaces=pack-system

# The webapi and the prober each check the target, so both must get the list.
allowed="$(helm template nebari-landing "$CHART" --namespace nebari-system \
  --set 'webapi.healthCheckAllowedSystemNamespaces={a-system,b-system}' \
  | grep -A1 'name: HEALTH_CHECK_ALLOWED_SYSTEM_NAMESPACES' | grep -c 'value: "a-system,b-system"' || true)"
if [[ "$allowed" != 2 ]]; then
  echo "FAIL: health check allowlist: set on ${allowed} of the 2 Deployments that need it" >&2
  failures=$((failures + 1))
else
  echo "ok: health check allowlist reaches the webapi and the prober"
fi

if ((failures > 0)); then
  exit 1
fi
