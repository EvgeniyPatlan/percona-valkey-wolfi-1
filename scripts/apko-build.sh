#!/usr/bin/env bash
# apko-build.sh <name> [--no-publish]
# Assembles image <name> (images/<name>.apko.yaml.tmpl) from the local signed apk repo with apko:
#   1. render the template with the version file -> out/rendered/images/<name>.apko.yaml
#   2. lock: images/<name>.lock.json pins every package (url + checksum). An existing lock file is used as is
#      (commit it); it is (re)generated only when missing or with RELOCK=1. The build uses a copy,
#      out/locks/<name>.lock.json (RUN_LOCK_DIR), in which the entries of our own packages (the local apk repo) are
#      recomputed from the apks of this run: their .PKGINFO records the build-input commit, so a commit to the
#      build scripts changes their checksums but not their contents. Name and version must still match the lock.
#      A changed dependency of our packages (depends in a melange recipe) is not seen this way: relock after one.
#   3. apko build -> out/images/<name>/image.tar (docker load) + SBOMs out/images/<name>/sbom-*.spdx.json
#   4. apko publish -> $REGISTRY (default localhost:5003) with the tags below; the index digest is written to
#      out/results/<name>.digest (compare runs with `scripts/verify-repro.sh images`), the digest of each architecture's
#      image to out/results/<name>.platforms ("linux/amd64 sha256:..." lines; scans and signatures are per architecture).
# IMAGE_ARCHS (default ARCH): x86_64 and/or aarch64, comma-separated; two make a multi-arch image.
# Tags: percona-valkey:<series>, :<version> (as the official :9.1 / :9.1.5; + :<version>-<BUILD_ID> when set);
# percona-valkey-bundle the same in its own repository; the distroless image is the percona-valkey repository with a
# -distroless suffix (9.1-distroless, 9.1.5-distroless). The series with image_latest "true" in its versions.yaml
# (one series: 9.2) also tags latest (latest-distroless for the distroless image).
# Reproducible inputs: build date from source_date_epoch, VCS autodetection off, the revision annotation is the last
# commit that touched the build inputs or images/*.tmpl (<sha>-dirty when those have uncommitted changes; RELEASE=1
# refuses that unless ALLOW_DIRTY=1).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/keys.sh
. "$here/lib/keys.sh"
cd "$here/.."

usage() { die "usage: apko-build.sh <percona-valkey|percona-valkey-bundle|percona-valkey-distroless> [--no-publish]"; }
(($#)) || usage
name=$1
shift
publish=1
while (($#)); do
  case $1 in
    --no-publish) publish=0; shift ;;
    *) usage ;;
  esac
done
[[ $name =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "bad image name: $name"

version_file=$VERSION_FILE
v() { vars_get "$version_file" "$1"; }
# forbid: packages that must not end up in the image (regex on package names, checked against the lock file
# before building). distroless=1: after the build the image's file list must not contain a shell or apk either.
shells='busybox[a-z0-9-]*|bash|dash|toybox|mksh|zsh|oksh|[a-z0-9-]*-binsh|apk-tools[a-z0-9-]*'
interpreters='perl[a-z0-9-]*|python[a-z0-9.-]*|nodejs[a-z0-9.-]*'
# the modules and the entrypoint scripts (the distroless image has neither; the server image no module)
modules='percona-valkey-(json|bloom|search|ldap|audit|bundle)'
scripts='percona-valkey-docker-scripts[a-z0-9-]*'
forbid='' distroless=0 epoch_key=source_date_epoch suffix=''
series=$(v valkey_series) full=$(v valkey_version)
case $name in
  # drop-in for percona/valkey: server, sentinel, tools and docker-entrypoint.sh; no module, no interpreter
  percona-valkey) repo_name=percona-valkey forbid="$modules|percona-valkey-docker-scripts-bundle|$interpreters" ;;
  # drop-in for percona/valkey-bundle: the above plus the modules and bundle-docker-entrypoint.sh
  percona-valkey-bundle) repo_name=percona-valkey-bundle full=$(v bundle_version) forbid="$interpreters" ;;
  # distroless: valkey-server/-sentinel and the tools only; no shell, interpreter, entrypoint script or module
  percona-valkey-distroless) repo_name=percona-valkey suffix=-distroless distroless=1
    forbid="$shells|$interpreters|$scripts|$modules|percona-valkey-compat-redis[a-z0-9-]*" ;;
  *) die "unknown image: $name" ;;
esac

# Absolute paths under $PWD are made relative: the container sees $PWD only as /work (its cwd).
rel() { if [[ $1 == "$PWD"/* ]]; then printf '%s\n' "${1#"$PWD"/}"; else printf '%s\n' "$1"; fi; }
images_dir=$(rel "${IMAGES_DIR:-$SERIES_DIR/images}")
tmpl=$images_dir/$name.apko.yaml.tmpl
lock=$images_dir/$name.lock.json
# the lock the build uses: the committed one with the entries of our own packages refreshed (lib/apk-lock-refresh.py)
run_lock=$(rel "${RUN_LOCK_DIR:-$OUT/locks}")/$name.lock.json
rendered=$(rel "${RENDER_DIR:-$OUT/rendered/images}")/$name.apko.yaml
out=$(rel "${OUT_IMAGES:-$OUT/images}")/$name
results=$(rel "${RESULTS_DIR:-$OUT/results}")
apk_repo=$(rel "${APK_REPO:-$OUT/repo}")
cache=$(rel "${APKO_CACHE:-$OUT/apko-cache}")
APK_PUBKEY=$(rel "$APK_PUBKEY")
registry=${REGISTRY:-localhost:5003}
# the image's architectures, comma-separated, each once (default: ARCH). Several make one multi-arch image (an index
# of one image per architecture, from <apk repo>/<arch>/), and the lock file pins the packages of each.
archs=${IMAGE_ARCHS-$ARCH}
[[ $archs =~ ^(x86_64|aarch64)(,(x86_64|aarch64))?$ && $archs != x86_64,x86_64 && $archs != aarch64,aarch64 ]] ||
  die "bad IMAGE_ARCHS '$archs' (x86_64 and/or aarch64, comma-separated, each once)"
[[ -r $tmpl ]] || die "no image template: $tmpl"
[[ -r $APK_PUBKEY ]] || die "public key not found: $APK_PUBKEY (run make keys)"
[[ -d $apk_repo ]] || die "apk repo not found: $apk_repo (build the packages first)"

# build date: the commit time of the component (epoch_key above)
epoch=$(v "${epoch_key:-source_date_epoch}")
build_date=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)

# revision annotation: the last commit that touched the build inputs or the image templates (build_commit in
# lib/common.sh); committing images/*.lock.json or docs does not change it, so the image digest stays reproducible.
commit=$(build_commit "$SERIES_DIR/images/*.tmpl") || die "cannot determine the build-input commit (see above)"

latest=$(v image_latest) || die "no image_latest in $version_file"
[[ $latest == true || $latest == false ]] || die "bad image_latest '$latest' in $version_file: must be true or false"

tags=("$registry/$repo_name:$series$suffix")
[[ $full == "$series" ]] || tags+=("$registry/$repo_name:$full$suffix")
[[ $latest == false ]] || tags+=("$registry/$repo_name:latest$suffix")
if [[ -n ${BUILD_ID:-} ]]; then
  [[ $BUILD_ID =~ ^[A-Za-z0-9._-]+$ ]] || die "bad BUILD_ID: $BUILD_ID"
  tags+=("$registry/$repo_name:$full-$BUILD_ID$suffix")
fi

"$here/render.sh" "$tmpl" "$version_file" "$rendered"
mkdir -p "$out" "$results" "$cache" "$(dirname "$run_lock")"

# Paths outside $PWD are mounted at the same path. apko runs as the calling user (it needs no privileges:
# file owners in the layers come from the apks and the config, not from the host).
mounts=()
for p in "$images_dir" "$rendered" "$out" "$results" "$apk_repo" "$cache" "$APK_PUBKEY" "$run_lock"; do
  if [[ $p == /* && $p != "$PWD"/* ]]; then
    if [[ -d $p ]]; then mounts+=(-v "$p:$p"); else mounts+=(-v "$(dirname "$p"):$(dirname "$p")"); fi
  fi
done
run_apko() {
  tool apko -u "$(id -u):$(id -g)" -e HOME=/tmp -e "SOURCE_DATE_EPOCH=$epoch" "${mounts[@]}" "$@"
}
common=(--arch "$archs" --repository-append "$apk_repo" --keyring-append "$APK_PUBKEY" --cache-dir "$cache")

if [[ ! -f $lock && ${RELEASE:-} == 1 && ${RELOCK:-} != 1 ]]; then
  die "RELEASE=1: no committed lock file $lock (create it with RELOCK=1 / make images-lock and commit it)"
fi
if [[ ! -f $lock || ${RELOCK:-} == 1 ]]; then
  log_info "locking $name -> $lock"
  run_apko -- lock "$rendered" "${common[@]}" --output "$lock"
fi
[[ -s $lock ]] || die "lock file missing or empty: $lock"
# a lock that pins packages must pin them for every architecture asked for (the committed locks may be x86_64 only)
missing=$(python3 -I - "$lock" "$archs" <<'PY'
import json, sys
pkgs = json.load(open(sys.argv[1])).get("contents", {}).get("packages") or []
have = {p["architecture"] for p in pkgs if p.get("architecture")}
print(" ".join(a for a in sys.argv[2].split(",") if have and a not in have))
PY
) || die "cannot read $lock"
[[ -z $missing ]] || die "$lock has no packages for $missing: relock (RELOCK=1, IMAGE_ARCHS=$archs) and commit it"
# Our own packages are rebuilt in every run and their .PKGINFO records the build-input commit, so their committed
# checksums go stale with any commit to the build scripts; the Wolfi packages stay pinned as committed.
python3 -I "$here/lib/apk-lock-refresh.py" "$lock" "$run_lock" || die "cannot refresh $lock"
if [[ -n $forbid ]]; then
  bad=$(grep -oE "\"name\": *\"($forbid)\"" "$run_lock" | sed -E 's/.*"([^"]+)"$/\1/' | sort -u | tr '\n' ' ' || true)
  [[ -z $bad ]] || die "$name must not contain: $bad(see $lock; a runtime dependency pulls it in)"
fi

img_args=("${common[@]}" --lockfile "$run_lock" --sbom-path "$out" --build-date "$build_date" --vcs=false
  --annotations "org.opencontainers.image.revision:$commit")

log_info "building $name (SOURCE_DATE_EPOCH=$epoch, revision $commit)"
rm -f "$out/image.tar"
run_apko -- build "$rendered" "${tags[0]}" "$out/image.tar" "${img_args[@]}"

# image_files <image.tar>: every path in every layer of a `docker load` tarball (manifest.json "Layers"), no leading ./
image_files() {
  local tarball=$1 layer
  [[ -s $tarball ]] || die "no image tarball: $tarball"
  local layers
  layers=$(tar -xOf "$tarball" manifest.json | grep -oE '"Layers": *\[[^]]*\]' | grep -oE '"[^"]+"' | tr -d '"' | grep -v '^Layers$') \
    || die "no layers in $tarball/manifest.json"
  for layer in $layers; do
    tar -xOf "$tarball" "$layer" | tar -tzf - | sed -E 's#^\./##; s#/$##' || die "cannot list layer $layer of $tarball"
  done
}
if ((distroless)); then
  files=$(image_files "$out/image.tar")
  hits=$(grep -xE '(usr/)?s?bin/(sh|ash|bash|dash|busybox|apk|mksh|zsh|oksh)' <<<"$files" | sort -u | tr '\n' ' ' || true)
  [[ -z $hits ]] || die "$name is distroless but the image contains: $hits"
  log_info "distroless check: no shell or apk in $out/image.tar"
fi

if ((publish)); then
  refs=$out/image-refs.txt
  rm -f "$refs"
  log_info "publishing $name: ${tags[*]}"
  run_apko --network host -- publish "$rendered" "${tags[@]}" "${img_args[@]}" --image-refs "$refs"
  [[ -s $refs ]] || die "apko publish wrote no image refs ($refs)"
  # apko writes the per-arch image refs first and the index (what the tags point at) last
  digest=$(tail -n1 "$refs" | grep -oE '@sha256:[0-9a-f]{64}$' | cut -c2- || true)
  [[ -n $digest ]] || die "no index digest in $refs: $(tail -n1 "$refs")"
  # a multi-arch index: its per-architecture images, as the tarball has them; each must be one publish pushed.
  # A single-architecture image has no .platforms file: it is scanned and signed as before.
  rm -f "$results/$name.platforms"
  if [[ $archs == *,* ]]; then
  python3 -I - "$out/image.tar" "$refs" > "$results/$name.platforms.tmp" <<'PY' ||
import json, sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    index = json.load(t.extractfile("index.json"))
refs = open(sys.argv[2]).read().split()
for m in index["manifests"]:
    p, d = m.get("platform") or {}, m["digest"]
    if not any(r.endswith("@" + d) for r in refs):
        sys.exit(f"{d} ({p.get('os')}/{p.get('architecture')}) of the image tarball is not among the published refs")
    print(f"{p['os']}/{p['architecture']} {d}")
PY
    { rm -f "$results/$name.platforms.tmp"; die "$name: the published images do not match the tarball (see above)"; }
  mv "$results/$name.platforms.tmp" "$results/$name.platforms"
  fi
  printf '%s\n' "$digest" > "$results/$name.digest"
  log_info "published $name: index $digest"
  printf '%s\n' "$digest"
fi
