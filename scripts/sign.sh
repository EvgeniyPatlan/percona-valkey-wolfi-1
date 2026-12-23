#!/usr/bin/env bash
# sign.sh <sign|verify> <percona-valkey|percona-valkey-bundle|percona-valkey-distroless>
# sign:   cosign sign + cosign attest --type spdxjson (the apko SBOM) of the published index digest
#         (out/results/<name>.digest, $REGISTRY/<repo>@<digest>), key $KEY_DIR/cosign.key (COSIGN_PASSWORD from env).
# verify: cosign verify + verify-attestation with $KEY_DIR/cosign.pub.
# A multi-arch image (<name>.platforms in the results dir, from apko-build.sh): the signature is recursive, and the
# image of each architecture is attested with its own SBOM (sbom-<x86_64|aarch64>.spdx.json) and verified as well.
# Plain-HTTP local registry: --allow-http-registry. No transparency log: an empty signing config
# (keys/cosign-signing-config.json) stops cosign 3 from uploading to the public Rekor; verify ignores the tlog.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/keys.sh
. "$here/lib/keys.sh"
cd "$here/.."

(($# == 2)) || die "usage: sign.sh <sign|verify> <image>"
mode=$1 name=$2
case $name in
  percona-valkey | percona-valkey-distroless) repo=percona-valkey ;;
  percona-valkey-bundle) repo=$name ;;
  *) die "unknown image: $name" ;;
esac
case $mode in sign | verify) ;; *) die "unknown mode: $mode (sign|verify)" ;; esac

registry=${REGISTRY:-localhost:5003}
digest_file=${RESULTS_DIR:-$OUT/results}/$name.digest
[[ -s $digest_file ]] || die "no digest file $digest_file (make image-$name first)"
digest=$(head -n1 "$digest_file")
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "bad digest in $digest_file"
ref=$registry/$repo@$digest
# the images of a multi-arch index (apko-build.sh wrote them at publish): each is signed and attested as well
plines=$(image_platforms "${RESULTS_DIR:-$OUT/results}" "$name") || exit 1

[[ -d $KEY_DIR ]] || die "no key dir $KEY_DIR (make keys)"
KEY_DIR=$(cd "$KEY_DIR" && pwd)
export COSIGN_PASSWORD=${COSIGN_PASSWORD-}
cosign=(tool cosign --user "$(id -u):$(id -g)" -e HOME=/tmp -e COSIGN_PASSWORD --network host)

# Release key dir: cosign.pub must match the committed keys/cosign.pub (copied there by `make keys`).
if [[ $KEY_DIR == "$(cd "$DEFAULT_KEY_DIR" 2>/dev/null && pwd || echo "$DEFAULT_KEY_DIR")" ]]; then
  pub=${COSIGN_PUBKEY:-keys/cosign.pub}
  [[ -r $pub ]] || die "no committed public key $pub (copy $KEY_DIR/cosign.pub there and commit it)"
  cmp -s "$pub" "$KEY_DIR/cosign.pub" || die "$KEY_DIR/cosign.pub differs from the committed $pub"
fi

if [[ $mode == sign ]]; then
  [[ -r $KEY_DIR/cosign.key ]] || die "no cosign key: $KEY_DIR/cosign.key (make keys)"
  sbom_dir=${OUT_IMAGES:-$OUT/images}/$name
  # predicate <sbom file>: its path as the container sees it (inside the repo: relative to /work, else mounted)
  predicate() {
    [[ -s $1 ]] || die "no SBOM $1"
    local f
    f=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
    if [[ $f == "$PWD"/* ]]; then
      echo "${f#"$PWD"/}"
    else
      echo "$f"
    fi
  }
  sbom=$sbom_dir/sbom-index.spdx.json
  if [[ ! -s $sbom ]]; then
    shopt -s nullglob
    cands=("$sbom_dir"/sbom-*.spdx.json)
    shopt -u nullglob
    ((${#cands[@]} == 1)) || die "no unique SBOM in $sbom_dir (expected sbom-index.spdx.json)"
    sbom=${cands[0]}
  fi
  sbom=$(predicate "$sbom")
  children=()
  if [[ -n $plines ]]; then
    while read -r p d; do
      # assigned first: a failing $(...) inside an array assignment would not stop the script
      child_sbom=$(predicate "$sbom_dir/sbom-$(apk_arch "$p").spdx.json")
      children+=("$d" "$child_sbom")
    done <<< "$plines"
  fi
  [[ $sbom == /* ]] && cosign+=(-v "$(dirname "$sbom"):$(dirname "$sbom"):ro")
  cosign+=(-v "$KEY_DIR/cosign.key:/keys/cosign.key:ro")
  common=(--key /keys/cosign.key --allow-http-registry --yes --signing-config keys/cosign-signing-config.json)
  recursive=()
  ((${#children[@]} == 0)) || recursive=(--recursive)
  log_info "signing $ref${recursive:+ and the image of each architecture}"
  "${cosign[@]}" -- sign "${common[@]}" "${recursive[@]}" "$ref"
  log_info "attesting SBOM $sbom"
  "${cosign[@]}" -- attest "${common[@]}" --type spdxjson --predicate "$sbom" "$ref"
  for ((i = 0; i < ${#children[@]}; i += 2)); do
    log_info "attesting SBOM ${children[i + 1]} on $registry/$repo@${children[i]}"
    "${cosign[@]}" -- attest "${common[@]}" --type spdxjson --predicate "${children[i + 1]}" "$registry/$repo@${children[i]}"
  done
  log_info "signed $name: $ref"
else
  [[ -r $KEY_DIR/cosign.pub ]] || die "no cosign public key: $KEY_DIR/cosign.pub"
  cosign+=(-v "$KEY_DIR/cosign.pub:/keys/cosign.pub:ro")
  common=(--key /keys/cosign.pub --allow-http-registry --insecure-ignore-tlog)
  refs=("$ref")
  if [[ -n $plines ]]; then
    while read -r _ d; do refs+=("$registry/$repo@$d"); done <<< "$plines"
  fi
  for r in "${refs[@]}"; do
    rc=0
    log_info "verifying $r"
    "${cosign[@]}" -- verify "${common[@]}" "$r" || rc=1
    "${cosign[@]}" -- verify-attestation "${common[@]}" --type spdxjson "$r" >/dev/null || rc=1
    if ((rc)); then die "verification FAILED for $r"; fi
  done
  log_info "verified $name: signature and SBOM attestation"
fi
