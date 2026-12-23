#!/usr/bin/env bash
# publish.sh <org> <suffix> [image...]: copy built, signed images from the local registry to Docker Hub.
#
# For each image (default: all of mk/images.mk IMAGES): the index digest of $OUT/results/<image>.digest ($OUT is
# out/<series>, SERIES chooses the series) and every tag
# the local registry gives that digest; each tag is pushed as <tag><suffix> to $DEST_REGISTRY/<org>/<hub repo> (hub_repo
# in lib.sh: valkey or valkey-bundle, the existing repositories) with
# `oras copy -r`, which keeps the digest and copies the referrers (the cosign signature and the SBOM attestation
# bundles). Then, against the pushed digest: every pushed tag must resolve to it, `cosign verify` and
# `cosign verify-attestation --type spdxjson` must pass with $COSIGN_PUB (also checked on the local image before
# anything is pushed). Any failure stops the script. Each image pushed and verified is added to
# $RESULTS_DIR/published-<org>.tsv (image, repository, digest, tags; read by scan-published.sh and promote.sh).
#
# <org>    one of $ALLOWED_ORGS (default "percona perconalab")
# <suffix> -wolfi, optionally followed by -<word> (e.g. -wolfi-ci): never empty, so the official tags are never written
# Env: COSIGN_PUB (required: public key the images were signed with), SRC_REGISTRY (localhost:5003),
#      DEST_REGISTRY (docker.io), DOCKER_USER + DOCKER_PASS (registry login; both unset = anonymous, for tests),
#      DEST_PLAIN_HTTP=1 (a plain-HTTP destination, tests only), RESULTS_DIR ($OUT/results), DRY_RUN=1 (print the
#      plan, push nothing), CURL (curl).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# >= 2)) || die "usage: publish.sh <org> <suffix> [image...]"
org=$1 suffix=$2
shift 2
allowed=" ${ALLOWED_ORGS:-percona perconalab} "
[[ $allowed == *" $org "* ]] || die "org $org is not one of:$allowed"
[[ $suffix =~ ^-wolfi(-[a-z0-9]+)*$ ]] || die "bad suffix '$suffix': must be -wolfi or -wolfi-<word>"
src=${SRC_REGISTRY:-localhost:5003}
dest=${DEST_REGISTRY:-docker.io}
results=${RESULTS_DIR:-$OUT/results}
curl_cmd=${CURL:-curl}
images=("$@")
((${#images[@]})) || read -r -a images <<< "$(images_list)"
for i in "${images[@]}"; do known_image "$i" || die "unknown image: $i"; done

list=$results/published-$org.tsv
if [[ ${DRY_RUN:-0} != 1 ]]; then
  COSIGN_PUB=$(cosign_pub_abs)
  mkdir -p "$results"
  : > "$list"
fi

# Registry login, only inside the tool containers: a throwaway docker config outside the repo, removed on exit.
cfg=$(registry_login_dir "$dest")
trap 'rm -rf "${cfg:?}"' EXIT
TOOL_RUN=(--user "$(id -u):$(id -g)" -e HOME=/tmp --network host -v "$cfg:/tmp/.docker:ro")
oras_http=(--from-plain-http)
resolve_http=() cosign_http=()
if [[ ${DEST_PLAIN_HTTP:-0} == 1 ]]; then
  oras_http+=(--to-plain-http)
  resolve_http=(--plain-http)
  cosign_http=(--allow-http-registry)
fi

# local_tags <repo> <digest>: the tags of <repo> in the local registry that point at <digest> (cosign's sha256-* tags
# are skipped).
local_tags() {
  local repo=$1 digest=$2 t got
  for t in $("$curl_cmd" -fsS "http://$src/v2/$repo/tags/list" | python3 -I -c \
    'import json, sys; print(" ".join(json.load(sys.stdin).get("tags") or []))'); do
    [[ $t == sha256-* ]] && continue
    got=$("$curl_cmd" -fsS -o /dev/null -I -w '%header{docker-content-digest}' \
      -H 'Accept: application/vnd.oci.image.index.v1+json' -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
      -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
      -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' "http://$src/v2/$repo/manifests/$t")
    [[ $got == "$digest" ]] && echo "$t"
  done
  return 0
}

for i in "${images[@]}"; do
  df=$results/$i.digest
  [[ -s $df ]] || die "no digest file $df (build and sign $i first)"
  digest=$(head -n1 "$df")
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "bad digest in $df"
  repo=$(image_repo "$i")
  mapfile -t tags < <(local_tags "$repo" "$digest")
  ((${#tags[@]})) || die "$i: no tag in $src/$repo points at $digest"
  out=()
  for t in "${tags[@]}"; do out+=("$t$suffix"); done
  target=$dest/$org/$(hub_repo "$i")
  log_info "$i: $src/$repo@$digest -> $target:{$(IFS=,; echo "${out[*]}")}"
  [[ ${DRY_RUN:-0} == 1 ]] && continue

  # Nothing unsigned leaves the build host: the source must verify before the copy, the destination after it.
  verify_signed_all "$results" "$i" "$src/$repo" "$digest" --allow-http-registry
  ci_tool oras "${TOOL_RUN[@]}" -- copy -r "${oras_http[@]}" "$src/$repo@$digest" "$target:$(IFS=,; echo "${out[*]}")"
  for t in "${out[@]}"; do
    got=$(ci_tool oras "${TOOL_RUN[@]}" -- resolve "${resolve_http[@]}" "$target:$t")
    [[ $got == "$digest" ]] || die "$target:$t resolves to $got, expected $digest"
  done
  verify_signed_all "$results" "$i" "$target" "$digest" "${cosign_http[@]}"
  printf '%s\t%s\t%s\t%s\n' "$i" "$target" "$digest" "$(IFS=,; echo "${out[*]}")" >> "$list"
  log_info "$i: published and verified $target@$digest"
done
