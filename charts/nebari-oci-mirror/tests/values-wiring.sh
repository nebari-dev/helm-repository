#!/usr/bin/env bash
# Render examples/nebari-values.yaml and check the wiring an operator relies on, and that the
# README's values table and chart/values.yaml list the same values.
# Needs helm, jq and yq (mikefarah).
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f examples/nebari-values.yaml ] || fail "examples/nebari-values.yaml does not exist"

render() { helm template mirror chart/ -n oci-mirror -f examples/nebari-values.yaml; }
out=$(render)
docs=$(printf '%s\n' "$out" | yq -o=json '.' | jq -s '.')

# The NetworkPolicy admits exactly the example's two caller namespaces on the pod port.
callers=$(jq -c '[.[] | select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.ports[0].port == 5000)
  | .from[].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]] | sort' <<<"$docs")
[ "$callers" = '["javo-apps","nebi"]' ] || fail "NetworkPolicy callers are $callers"

# Pod Identity: egress to the agent, and no static keys anywhere in the pod.
cidrs=$(jq -c '[.[] | select(.kind == "NetworkPolicy") | .spec.egress[] | .to[]?.ipBlock.cidr]' <<<"$docs")
jq -e 'index("169.254.170.23/32") and index("fd00:ec2::23/128")' <<<"$cidrs" >/dev/null \
  || fail "no egress to the EKS Pod Identity agent (IPv4 and IPv6): $cidrs"
deploy=$(jq -c '.[] | select(.kind == "Deployment")' <<<"$docs")
jq -e '[.spec.template.spec.containers[] | .env[]?.name] | map(select(test("ACCESSKEY|SECRETKEY"))) | length == 0' \
  <<<"$deploy" >/dev/null || fail "static S3 keys wired with podIdentity"

# S3 storage under the release's own prefix, and the registry image pinned by digest.
cfg=$(jq -r '.[] | select(.kind == "ConfigMap") | .data["config.yml"]' <<<"$docs")
grep -q 'rootdirectory: "/oci-mirror/mirror"' <<<"$cfg" || fail "rootdirectory is not /oci-mirror/mirror"
jq -e '.spec.template.spec.containers[0].image | test("@sha256:[0-9a-f]{64}$")' <<<"$deploy" >/dev/null \
  || fail "registry image is not pinned by digest"

# GitOps-safe: a second render is byte-identical.
[ "$out" = "$(render)" ] || fail "two renders differ"

# README values table <-> values.yaml. Leaves are scalars, empty maps and lists; maps the chart
# passes through whole (resources, nodeSelector, affinity, ...) count as one value.
whole=(resources nodeSelector affinity tolerations callers serviceAccount.annotations
  networkPolicy.egress.upstreamCIDRs networkPolicy.egress.extra)
# Leaves outside the whole-value keys, plus each whole-value key values.yaml actually has.
leaves=$(yq -o=json chart/values.yaml | jq -r --argjson whole "$(printf '%s\n' "${whole[@]}" | jq -R . | jq -s .)" '
  . as $root
  | ([paths(type != "object" or length == 0) | map(tostring) | join(".")]
     | map(select(. as $p | ($whole | any(. as $w | $p == $w or ($p | startswith($w + "."))) | not))))
    + ($whole | map(select(. as $w | $root | getpath($w | split(".")) != null)))
  | .[]' | sort -u)
documented=$(grep -oE '^\| `[a-zA-Z0-9.]+` \|' README.md | sed -E 's/^\| `([^`]+)` \|/\1/' | sort -u)
missing=$(comm -23 <(printf '%s\n' "$leaves") <(printf '%s\n' "$documented"))
[ -z "$missing" ] || fail "values not in the README table: $(echo $missing)"
extra=$(comm -13 <(printf '%s\n' "$leaves") <(printf '%s\n' "$documented"))
[ -z "$extra" ] || fail "README table lists values the chart does not have: $(echo $extra)"

echo "PASS: values wiring"
