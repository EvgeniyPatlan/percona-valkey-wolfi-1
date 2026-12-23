#!/usr/bin/env bash
# Helpers shared by the Jenkins scripts, meant to be sourced after scripts/lib/common.sh (run from the repo root).

# ci_tool <name> [docker-run-args...] -- <cmd args...>: like `tool`, for an image pinned in jenkins/tools.yaml.
ci_tool() { TOOLS_FILE=jenkins/tools.yaml tool "$@"; }

# images_list: the IMAGES of mk/images.mk, in build order.
images_list() {
  # shellcheck disable=SC2016 # $(IMAGES) is for make
  ${MAKE_CMD:-make} --no-print-directory -s -f mk/images.mk -f - print-images <<< 'print-images: ; @echo $(IMAGES)'
}

# image_repo <image>: the registry repository of an image (the distroless image lives in percona-valkey).
image_repo() {
  case $1 in
    percona-valkey | percona-valkey-distroless) echo percona-valkey ;;
    *) echo "$1" ;;
  esac
}

# hub_repo <image>: the Docker Hub repository of an image, in every org (perconalab, percona): the existing valkey and
# valkey-bundle repositories, where the -wolfi suffix keeps our tags apart from the official ones. The distroless
# image shares valkey, told apart by its -distroless tags.
hub_repo() {
  case $1 in
    percona-valkey | percona-valkey-distroless) echo valkey ;;
    percona-valkey-bundle) echo valkey-bundle ;;
    *) die "no Docker Hub repository for image $1" ;;
  esac
}

# series_tag <image> <series>: the moving tag of an image of a series, before the -wolfi suffix: <series>, or
# <series>-distroless for the distroless image (scripts/apko-build.sh).
series_tag() {
  case $1 in
    percona-valkey-distroless) echo "$2-distroless" ;;
    *) echo "$2" ;;
  esac
}

# known_image <image>: 0 if the image is in IMAGES.
known_image() {
  local i
  for i in $(images_list); do [[ $i == "$1" ]] && return 0; done
  return 1
}

# series_list: every release series of the repository (series/<series>/versions.yaml), in version order.
series_list() {
  local f
  for f in series/*/versions.yaml; do
    [[ -f $f ]] || continue
    f=${f#series/}
    echo "${f%/versions.yaml}"
  done | sort -V
}

# registry_login_dir <registry>: a new docker config dir (mode 700, outside the repo) holding a login for <registry>
# from DOCKER_USER + DOCKER_PASS (both unset: anonymous, an empty config). Prints the dir; the caller removes it.
# The password goes only into the file, never onto a command line.
registry_login_dir() {
  local registry=$1 cfg key auth
  if [[ -n ${DOCKER_USER:-} || -n ${DOCKER_PASS:-} ]]; then
    [[ -n ${DOCKER_USER:-} && -n ${DOCKER_PASS:-} ]] || die "set both DOCKER_USER and DOCKER_PASS"
  fi
  cfg=$(mktemp -d) || die "mktemp failed"
  chmod 700 "$cfg" || die "chmod $cfg failed"
  if [[ -n ${DOCKER_USER:-} ]]; then
    case $registry in docker.io | index.docker.io | registry-1.docker.io) key=https://index.docker.io/v1/ ;; *) key=$registry ;; esac
    auth=$(printf '%s:%s' "$DOCKER_USER" "$DOCKER_PASS" | base64 | tr -d '\n')
    (umask 077 && printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$key" "$auth" > "$cfg/config.json") ||
      die "cannot write $cfg/config.json"
  else
    echo '{}' > "$cfg/config.json" || die "cannot write $cfg/config.json"
  fi
  echo "$cfg"
}

# cosign_pub_abs: COSIGN_PUB made absolute; dies unless it names a readable file.
cosign_pub_abs() {
  [[ -n ${COSIGN_PUB:-} && -r $COSIGN_PUB ]] || die "COSIGN_PUB must name the cosign public key (got '${COSIGN_PUB:-}')"
  echo "$(cd "$(dirname "$COSIGN_PUB")" && pwd)/$(basename "$COSIGN_PUB")"
}

# verify_signed <ref> [cosign flags...]: `cosign verify` and `cosign verify-attestation --type spdxjson` of <ref> with
# the key $COSIGN_PUB (absolute), in the cosign container with the docker run args of the array TOOL_RUN (user,
# network, login config). Dies when either fails.
verify_signed() {
  local ref=$1
  shift
  local cosign=(tool cosign "${TOOL_RUN[@]}" -v "$COSIGN_PUB:/keys/cosign.pub:ro" --)
  "${cosign[@]}" verify --key /keys/cosign.pub "$@" --insecure-ignore-tlog "$ref" > /dev/null ||
    die "$ref: cosign verify failed"
  "${cosign[@]}" verify-attestation --type spdxjson --key /keys/cosign.pub "$@" --insecure-ignore-tlog \
    "$ref" > /dev/null || die "$ref: SBOM attestation does not verify"
}

# verify_signed_all <results-dir> <image> <repo> <digest> [cosign flags...]: verify_signed of <repo>@<digest> and, for a
# multi-arch image (<results-dir>/<image>.platforms), of the image of each architecture.
verify_signed_all() {
  local results=$1 image=$2 repo=$3 digest=$4 lines d
  shift 4
  verify_signed "$repo@$digest" "$@"
  lines=$(image_platforms "$results" "$image") || exit 1
  [[ -n $lines ]] || return 0
  # fd 3: the docker runs in the loop must not read the list
  while read -r -u 3 _ d; do verify_signed "$repo@$d" "$@"; done 3<<< "$lines"
}

# read_published <list>: check every line of a published list (publish.sh, promote.sh) and print it back;
# dies on a missing file, an empty list or a bad line. Line: <image> TAB <registry>/<org>/<repo> TAB <digest> TAB
# <tag>[,<tag>...], the repository being the image's Docker Hub one (hub_repo); every line in the same registry.
# A last line without a newline counts like any other.
read_published() {
  local list=$1 image repo digest tags n=0 registry=''
  [[ -s $list ]] || die "no published list $list (or it is empty)"
  while IFS=$'\t' read -r image repo digest tags || [[ -n $image ]]; do
    n=$((n + 1))
    known_image "$image" || die "$list:$n: unknown image '$image'"
    [[ $repo =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]+)?/[a-z0-9]+/[a-z0-9-]+$ && ${repo##*/} == "$(hub_repo "$image")" ]] ||
      die "$list:$n: bad repository '$repo' for $image"
    [[ -z $registry || ${repo%%/*} == "$registry" ]] || die "$list:$n: $repo is not in $registry: one registry per list"
    registry=${repo%%/*}
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "$list:$n: bad digest '$digest'"
    [[ $tags =~ ^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$ ]] || die "$list:$n: bad tags '$tags'"
    printf '%s\t%s\t%s\t%s\n' "$image" "$repo" "$digest" "$tags"
  done < "$list"
}
