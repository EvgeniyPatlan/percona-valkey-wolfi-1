#!/usr/bin/env bash
# reindex-repo.sh: rebuild and sign APKINDEX.tar.gz of $OUT/repo/$ARCH from every apk in it (melange index), with
# KEY_DIR's apk key; for apks built in separate jobs and copied together (.github/workflows/arm64-trial.yaml).
# Env: KEY_DIR, APK_KEY_NAME (lib/keys.sh), APK_REPO ($OUT/repo), ARCH (x86_64), DOCKER.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/keys.sh
. "$here/lib/keys.sh"
cd "$here/.."

(($# == 0)) || die "usage: reindex-repo.sh"
dir=${APK_REPO:-$OUT/repo}/$ARCH
shopt -s nullglob
apks=("$dir"/*.apk)
((${#apks[@]})) || die "no apks in $dir"
[[ -r $KEY_DIR/$APK_KEY_NAME.rsa ]] || die "signing key not found: $KEY_DIR/$APK_KEY_NAME.rsa"
KEY_DIR=$(cd "$KEY_DIR" && pwd) # docker -v needs an absolute host path
log_info "indexing ${#apks[@]} apks in $dir"
tool melange -v "$KEY_DIR:/keys:ro" -- index --arch "$ARCH" --signing-key "/keys/$APK_KEY_NAME.rsa" \
  --output "$dir/APKINDEX.tar.gz" "${apks[@]}"
