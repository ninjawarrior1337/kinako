#!/usr/bin/env bash
# Refresh metallb-system/metallb-native.yaml from the latest stable MetalLB release.
# The whole manifest is replaced so images, CRDs and RBAC always move together.
# Minor and patch releases are applied; a new major version fails for manual review.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
manifest=metallb-system/metallb-native.yaml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "::error::$*" >&2; exit 1; }
crds() { awk '/^---/ {crd = 0} /^kind: CustomResourceDefinition$/ {crd = 1} crd && /^  name: / {print $2}' "$1" | sort; }

current=$(sed -nE 's|^ *image: quay\.io/metallb/speaker:v([0-9.]+)$|\1|p' "$manifest")
[[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "cannot read the current version from $manifest"

# Skips prereleases, drafts and the separate metallb-chart-* releases.
auth=()
[[ -z ${GH_TOKEN:-} ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
latest=$(curl -fsSL --retry 5 ${auth[@]+"${auth[@]}"} \
  'https://api.github.com/repos/metallb/metallb/releases?per_page=50' |
  jq -r '.[] | select((.prerelease or .draft) | not) | .tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | .[1:]' |
  sort -V | tail -n 1)
[[ -n $latest ]] || fail "no stable MetalLB release found"

echo "current=$current latest=$latest"
if [[ $(printf '%s\n' "$current" "$latest" | sort -V | tail -n 1) == "$current" ]]; then
  echo "Already up to date"
  exit 0
fi
[[ ${latest%%.*} == "${current%%.*}" ]] || fail "MetalLB v$latest is a new major version (running v$current); upgrade it manually"

git clone -q --depth 1 -c advice.detachedHead=false -b "v$latest" https://github.com/metallb/metallb "$tmp/src"
new=$tmp/src/config/manifests/metallb-native.yaml

for image in controller speaker; do
  grep -qE "^ *image: quay\.io/metallb/$image:v${latest//./\\.}$" "$new" || fail "the manifest does not use $image v$latest"
  curl -fsSL --retry 5 -o /dev/null "https://quay.io/v2/metallb/$image/manifests/v$latest" || fail "image $image:v$latest is not published"
done

# Flux prunes: a CRD missing from the manifest would be deleted along with its resources.
crds "$manifest" > "$tmp/old-crds"
crds "$new" > "$tmp/new-crds"
[[ -s $tmp/old-crds ]] || fail "no CRDs found in $manifest"
removed=$(comm -23 "$tmp/old-crds" "$tmp/new-crds")
[[ -z $removed ]] || fail "v$latest removes CRDs, review manually: $removed"

cp "$new" "$manifest"
kubectl kustomize metallb-system > /dev/null
echo "Updated MetalLB v$current -> v$latest"
[[ -z ${GITHUB_OUTPUT:-} ]] || echo "version=$latest" >> "$GITHUB_OUTPUT"
