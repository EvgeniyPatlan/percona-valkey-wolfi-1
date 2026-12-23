#!/usr/bin/env bash
# promote.sh <published-list> <org>: copy images that are already in a registry (the list publish.sh wrote, e.g.
# published-perconalab.tsv; see read_published in lib.sh) to <org> in the same registry, without rebuilding them:
# the same digest under the same tags, with `oras copy -r`, which also copies the referrers (the cosign signature and
# the SBOM attestation bundles). Every source must pass `cosign verify` and `verify-attestation --type spdxjson` with
# $COSIGN_PUB before any image is copied; after each copy every tag must resolve to the digest at the destination,
# and the destination must verify the same way. Any failure stops the script; a rerun copies again (the copy is
# idempotent). Each promoted image is added to $RESULTS_DIR/published-<org>.tsv.
#
# <org>  one of $ALLOWED_ORGS (default "percona perconalab"), not the org the list was published to
# Tags must end in -wolfi, so the official tags are never written and CI tags (-wolfi-ci) never promoted.
# Env: COSIGN_PUB (required), DOCKER_USER + DOCKER_PASS (registry login; both unset = anonymous, for tests),
#      RESULTS_DIR ($OUT/results).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# == 2)) || die "usage: promote.sh <published-list> <org>"
org=$2
allowed=" ${ALLOWED_ORGS:-percona perconalab} "
[[ $allowed == *" $org "* ]] || die "org $org is not one of:$allowed"
COSIGN_PUB=$(cosign_pub_abs)
lines=$(read_published "$1")
while IFS=$'\t' read -r image repo _ tags; do
  [[ $(cut -d/ -f2 <<< "$repo") != "$org" ]] || die "$image: $repo is already in $org"
  IFS=, read -r -a ts <<< "$tags"
  for t in "${ts[@]}"; do [[ $t == *-wolfi ]] || die "$image: tag '$t' does not end in -wolfi"; done
done <<< "$lines"
registry=$(head -n1 <<< "$lines" | cut -f2 | cut -d/ -f1)

results=${RESULTS_DIR:-$OUT/results}
list=$results/published-$org.tsv
mkdir -p "$results"
: > "$list"
cfg=$(registry_login_dir "$registry")
trap 'rm -rf "${cfg:?}"' EXIT
TOOL_RUN=(--user "$(id -u):$(id -g)" -e HOME=/tmp --network host -v "$cfg:/tmp/.docker:ro")

# all sources first: a failed verification leaves the destination untouched
while IFS=$'\t' read -r -u 3 image src digest _; do
  verify_signed_all "$results" "$image" "$src" "$digest"
  log_info "$image: $src@$digest verified"
done 3<<< "$lines"

while IFS=$'\t' read -r -u 3 image src digest tags; do
  target=$registry/$org/${src##*/}
  log_info "$image: $src@$digest -> $target:{$tags}"
  ci_tool oras "${TOOL_RUN[@]}" -- copy -r "$src@$digest" "$target:$tags"
  IFS=, read -r -a ts <<< "$tags"
  for t in "${ts[@]}"; do
    got=$(ci_tool oras "${TOOL_RUN[@]}" -- resolve "$target:$t")
    [[ $got == "$digest" ]] || die "$target:$t resolves to $got, expected $digest"
  done
  verify_signed_all "$results" "$image" "$target" "$digest"
  printf '%s\t%s\t%s\t%s\n' "$image" "$target" "$digest" "$tags" >> "$list"
  log_info "$image: promoted and verified $target@$digest"
done 3<<< "$lines"
