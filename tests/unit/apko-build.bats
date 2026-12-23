#!/usr/bin/env bats

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  TMP=$BATS_TEST_TMPDIR
  mkdir -p "$TMP/img" "$TMP/kd"
  for n in percona-valkey percona-valkey-bundle percona-valkey-distroless; do
    printf 'contents:\n  packages:\n    - percona-valkey=@@valkey_version@@\n' > "$TMP/img/$n.apko.yaml.tmpl"
  done
  touch "$TMP/kd/valkey-wolfi-dev.rsa.pub"
  # fixture `docker load` tarballs (manifest.json + one gzipped layer): a clean server tree, and one with a shell
  mkfix() { # mkfix <name> <extra cmd in the layer root>
    local d="$TMP/fix-$1"
    mkdir -p "$d/root/usr/bin" "$d/root/etc" && touch "$d/root/usr/bin/valkey-server" "$d/root/etc/valkey.conf"
    (cd "$d/root" && eval "$2")
    tar -C "$d/root" -czf "$d/layer.tar.gz" .
    printf '[{"Config":"sha256:c","RepoTags":["x"],"Layers":["layer.tar.gz"]}]' > "$d/manifest.json"
    # the OCI index of the tarball: one image per architecture (INDEX_PLATFORMS: "<arch>=<digest> ...")
    python3 -I -c 'import json, sys
ms = [{"digest": d, "platform": {"os": "linux", "architecture": a}} for a, d in (x.split("=") for x in sys.argv[1].split())]
print(json.dumps({"schemaVersion": 2, "manifests": ms}))' "${INDEX_PLATFORMS:-amd64=$ARCH_DIGEST}" > "$d/index.json"
    tar -C "$d" -cf "$TMP/$1.tar" manifest.json index.json layer.tar.gz
  }
  DIGEST=sha256:$(printf 'a%.0s' {1..64}) ARCH_DIGEST=sha256:$(printf 'b%.0s' {1..64})
  ARM_DIGEST=sha256:$(printf 'c%.0s' {1..64})
  mkfix clean true
  mkfix shell 'ln -s busybox usr/bin/sh'
  INDEX_PLATFORMS="amd64=$ARCH_DIGEST arm64=$ARM_DIGEST" mkfix multi true
  export FIXTURE_TAR="$TMP/clean.tar"
  # stub docker: records every call; `apko lock` writes the --output file, `apko publish` writes --image-refs.
  cat > "$TMP/docker" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TMP/calls"
args=("\$@")
for ((i = 0; i < \${#args[@]}; i++)); do
  case \${args[i]} in
    # \`apko build <cfg> <tag> <out.tar>\`: the image tarball
    */image.tar) cp "\$FIXTURE_TAR" "\${args[i]}" ;;
    --output) printf '{"contents":{"packages":[%s]}}\n' "\${LOCK_PKGS:-}" > "\${args[i+1]}" ;;
    # like apko: the per-arch image first, the index last
    --image-refs) for t in \${STUB_REFS-x}; do for a in \${STUB_ARCH_DIGESTS:-$ARCH_DIGEST}; do echo "localhost:5003/img@\$a"; done; echo "localhost:5003/img@$DIGEST"; done > "\${args[i+1]}" ;;
  esac
done
exit "\${STUB_RC:-0}"
STUB
  chmod +x "$TMP/docker"
  export DOCKER="$TMP/docker" IMAGES_DIR="$TMP/img" RENDER_DIR="$TMP/rendered" OUT_IMAGES="$TMP/out-images"
  export RUN_LOCK_DIR="$TMP/run-locks" RESULTS_DIR="$TMP/results" KEY_DIR="$TMP/kd" APK_PUBKEY="$TMP/kd/valkey-wolfi-dev.rsa.pub" APK_REPO="$TMP/repo"
  export REPRO_GIT_COMMIT=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$TMP/repo/x86_64"
}

@test "server image: apko lock, build and publish with arch, lockfile, repo and keyring" {
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  lock="$TMP/img/percona-valkey.lock.json"
  [ -f "$lock" ]
  grep -E -- ' lock .*--arch x86_64' "$TMP/calls"
  grep -E -- " lock .*--output $lock" "$TMP/calls"
  for verb in build publish; do
    line=$(grep -E -- " $verb " "$TMP/calls")
    [[ $line == *"--arch x86_64"* ]]
    [[ $line == *"--lockfile $TMP/run-locks/percona-valkey.lock.json"* ]]
    [[ $line == *"--repository-append $TMP/repo"* ]]
    [[ $line == *"--keyring-append $APK_PUBKEY"* ]]
    [[ $line == *"--sbom-path $TMP/out-images/percona-valkey"* ]]
    [[ $line == *"$TMP/rendered/percona-valkey.apko.yaml"* ]]
  done
  grep -E -- ' build .*/image\.tar' "$TMP/calls"
}

@test "architectures: IMAGE_ARCHS for lock, build and publish (default ARCH); an unknown one is refused" {
  IMAGE_ARCHS=x86_64,aarch64 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  for verb in lock build publish; do
    grep -E -- " $verb .*--arch x86_64,aarch64( |$)" "$TMP/calls"
  done
  : > "$TMP/calls"
  ARCH=aarch64 RELOCK=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  for verb in lock build publish; do
    grep -E -- " $verb .*--arch aarch64( |$)" "$TMP/calls"
  done
  for bad in arm64 x86_64,arm64 'x86_64 aarch64' x86_64,x86_64 ''; do
    IMAGE_ARCHS=$bad run "$ROOT/scripts/apko-build.sh" percona-valkey
    [ "$status" -ne 0 ]
    [[ $output == *"bad IMAGE_ARCHS"* ]]
  done
}

@test "platforms: the per-architecture digests of a published multi-arch index go to <results>/<name>.platforms" {
  echo stale > "$TMP/results/percona-valkey.platforms" 2>/dev/null || { mkdir -p "$TMP/results"; echo stale > "$TMP/results/percona-valkey.platforms"; }
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  # one architecture: no platforms file (scanned and signed as before)
  [ ! -e "$TMP/results/percona-valkey.platforms" ]
  FIXTURE_TAR=$TMP/multi.tar STUB_ARCH_DIGESTS="$ARCH_DIGEST $ARM_DIGEST" IMAGE_ARCHS=x86_64,aarch64 \
    run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/results/percona-valkey.platforms")" = "linux/amd64 $ARCH_DIGEST
linux/arm64 $ARM_DIGEST" ]
}

@test "platforms: an image of the tarball that publish did not push fails the build" {
  FIXTURE_TAR=$TMP/multi.tar IMAGE_ARCHS=x86_64,aarch64 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
  [[ $output == *"$ARM_DIGEST"*"not among the published"* ]]
  [ ! -e "$TMP/results/percona-valkey.platforms" ]
}

@test "multi-arch: a lock file without packages of a requested architecture is refused (relock)" {
  LOCK_PKGS='{"name":"tzdata","version":"1-r0","architecture":"x86_64","url":"https://x/tzdata.apk"}' \
    RELOCK=1 run "$ROOT/scripts/apko-build.sh" percona-valkey --no-publish
  [ "$status" -eq 0 ]
  IMAGE_ARCHS=x86_64,aarch64 run "$ROOT/scripts/apko-build.sh" percona-valkey --no-publish
  [ "$status" -ne 0 ]
  [[ $output == *"no packages for aarch64"*"relock"* ]]
}

@test "digest of the published index (not the per-arch image) is written to the results dir" {
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/results/percona-valkey.digest")" = "$DIGEST" ]
  [[ $output == *"$DIGEST"* ]]
}

@test "reproducible inputs: build date from source_date_epoch, no VCS autodetect, revision annotation" {
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  epoch=$(grep '^source_date_epoch' "$ROOT/series/9.1/versions.yaml" | tr -dc 0-9)
  date=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)
  for verb in build publish; do
    line=$(grep -E -- " $verb " "$TMP/calls")
    [[ $line == *"SOURCE_DATE_EPOCH=$epoch"* ]]
    [[ $line == *"--build-date $date"* ]]
    [[ $line == *"--vcs=false"* ]]
    [[ $line == *"--annotations org.opencontainers.image.revision:$REPRO_GIT_COMMIT"* ]]
  done
}

@test "existing lock file is used, not regenerated; RELOCK=1 regenerates it" {
  echo '{"keep":1}' > "$TMP/img/percona-valkey.lock.json"
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  run grep -E -- ' lock ' "$TMP/calls"; [ "$status" -ne 0 ]
  grep -q keep "$TMP/img/percona-valkey.lock.json"
  RELOCK=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  grep -E -- ' lock ' "$TMP/calls"
  run grep -q keep "$TMP/img/percona-valkey.lock.json"; [ "$status" -ne 0 ]
}

@test "own packages: build and publish use a copy of the lock with their entries refreshed from the built apks" {
  # a committed lock whose entry for the locally built package is stale (an older build-input commit)
  python3 -I - "$TMP/repo/x86_64/percona-valkey-9.9.1-r0.apk" << 'EOF2'
import gzip, io, sys, tarfile
def member(n, data):
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w") as t:
        i = tarfile.TarInfo(n); i.size = len(data); t.addfile(i, io.BytesIO(data))
    return gzip.compress(b.getvalue(), mtime=0)
open(sys.argv[1], "wb").write(member(".SIGN.RSA.k.rsa.pub", b"s") +
    member(".PKGINFO", b"pkgname = percona-valkey\npkgver = 9.9.1-r0\narch = x86_64\n") + member("x", b"d"))
EOF2
  cat > "$TMP/img/percona-valkey.lock.json" << EOF2
{"contents":{"packages":[{"name":"percona-valkey","url":"$TMP/repo/x86_64/percona-valkey-9.9.1-r0.apk","version":"9.9.1-r0","architecture":"x86_64","signature":{"range":"bytes=0-1","checksum":"sha1-AA=="},"control":{"range":"bytes=2-3","checksum":"sha1-AA=="},"data":{"range":"bytes=4-5","checksum":"sha256-AA=="},"checksum":"Q1stale"}]}}
EOF2
  cp "$TMP/img/percona-valkey.lock.json" "$TMP/committed"
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  cmp "$TMP/img/percona-valkey.lock.json" "$TMP/committed"
  grep -q '"checksum": "Q1' "$TMP/run-locks/percona-valkey.lock.json"
  run grep -q Q1stale "$TMP/run-locks/percona-valkey.lock.json"; [ "$status" -ne 0 ]
  # a version the lock does not have is not refreshed: relock
  sed -i 's/"version":"9.9.1-r0"/"version":"9.9.0-r0"/' "$TMP/img/percona-valkey.lock.json"
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
  [[ $output == *"relock"* ]]
}

@test "--no-publish builds the tarball only and writes no digest" {
  run "$ROOT/scripts/apko-build.sh" percona-valkey --no-publish
  [ "$status" -eq 0 ]
  grep -E -- ' build ' "$TMP/calls"
  run grep -E -- ' publish ' "$TMP/calls"; [ "$status" -ne 0 ]
  [ ! -e "$TMP/results/percona-valkey.digest" ]
}

@test "publish runs on the host network (registry on localhost)" {
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  grep -E -- '--network host .* publish ' "$TMP/calls"
}

@test "distroless image: a shell or apk-tools in the lock file fails the build" {
  LOCK_PKGS='{"name":"wolfi-baselayout"},{"name":"busybox"}' run "$ROOT/scripts/apko-build.sh" percona-valkey-distroless
  [ "$status" -ne 0 ]
  [[ $output == *busybox* ]]
  run grep -E -- ' (build|publish) ' "$TMP/calls"; [ "$status" -ne 0 ]
  # the same package is fine in the drop-in image
  LOCK_PKGS='{"name":"busybox"}' run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
}

@test "publish output without a digest fails" {
  STUB_REFS="" run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
  [ ! -e "$TMP/results/percona-valkey.digest" ]
}

@test "failing apko fails the script" {
  STUB_RC=3 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
}

@test "unknown image, bad name, missing key and no args fail" {
  run "$ROOT/scripts/apko-build.sh" nope
  [ "$status" -eq 1 ]
  run "$ROOT/scripts/apko-build.sh" '../x'
  [ "$status" -eq 1 ]
  run "$ROOT/scripts/apko-build.sh"
  [ "$status" -eq 1 ]
  APK_PUBKEY="$TMP/kd/missing.pub" run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 1 ]
  [ ! -e "$TMP/calls" ]
}

# mkgit_img <dir>: repo whose first commit touches a build input (series/9.1/images/*.tmpl)
mkgit_img() {
  mkdir -p "$1/series/9.1/images"
  git -C "$1" init -q
  echo t > "$1/series/9.1/images/percona-valkey.apko.yaml.tmpl"
  git -C "$1" add -A
  git -C "$1" -c user.email=a@b -c user.name=a commit -q -m x
}

@test "dirty build inputs: revision annotation is <sha>-dirty; RELEASE=1 refuses it unless ALLOW_DIRTY=1" {
  unset REPRO_GIT_COMMIT
  g="$TMP/git"
  mkgit_img "$g"
  sha=$(git -C "$g" rev-parse HEAD)
  touch "$g/series/9.1/images/new.apko.yaml.tmpl"
  BUILD_GIT_DIR="$g" run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  grep -q -- "org.opencontainers.image.revision:$sha-dirty" "$TMP/calls"
  BUILD_GIT_DIR="$g" RELEASE=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 1 ]
  BUILD_GIT_DIR="$g" RELEASE=1 ALLOW_DIRTY=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
}

@test "revision annotation: the git dir is BUILD_GIT_DIR; a GIT_REPO URL (the Jenkins job parameter) is ignored" {
  unset REPRO_GIT_COMMIT
  g="$TMP/git"
  mkgit_img "$g"
  sha=$(git -C "$g" rev-parse HEAD)
  BUILD_GIT_DIR="$g" GIT_REPO=https://github.com/example/percona-valkey-wolfi.git \
    run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  grep -q -- "org.opencontainers.image.revision:$sha " "$TMP/calls"
}

@test "revision annotation: last build-input commit; lock files and docs neither dirty it nor move it" {
  unset REPRO_GIT_COMMIT
  g="$TMP/git"
  mkgit_img "$g"
  sha=$(git -C "$g" rev-parse HEAD)
  mkdir -p "$g/docs"
  echo l > "$g/series/9.1/images/percona-valkey.lock.json"; echo d > "$g/docs/x.md"
  git -C "$g" add -A
  git -C "$g" -c user.email=a@b -c user.name=a commit -q -m "chore: image lock files"
  touch "$g/series/9.1/images/percona-valkey-distroless.lock.json" "$g/docs/y.md"
  echo '{}' > "$TMP/img/percona-valkey.lock.json"   # RELEASE=1 needs a committed lock in IMAGES_DIR
  BUILD_GIT_DIR="$g" RELEASE=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  grep -q -- "org.opencontainers.image.revision:$sha " "$TMP/calls"
}

@test "distroless: a shell file in the image fails the build even if no package name matched" {
  FIXTURE_TAR="$TMP/shell.tar" run "$ROOT/scripts/apko-build.sh" percona-valkey-distroless --no-publish
  [ "$status" -ne 0 ]
  [[ $output == *"usr/bin/sh"* ]]
  run "$ROOT/scripts/apko-build.sh" percona-valkey-distroless --no-publish
  [ "$status" -eq 0 ]
  # the file check applies to the distroless image only
  FIXTURE_TAR="$TMP/shell.tar" run "$ROOT/scripts/apko-build.sh" percona-valkey --no-publish
  [ "$status" -eq 0 ]
}

@test "distroless: no image tarball after build fails" {
  FIXTURE_TAR=/nonexistent run "$ROOT/scripts/apko-build.sh" percona-valkey-distroless --no-publish
  [ "$status" -ne 0 ]
}

@test "RELEASE=1 with no committed lock file fails unless RELOCK=1" {
  RELEASE=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 1 ]
  [ ! -e "$TMP/calls" ]
  [ ! -e "$TMP/img/percona-valkey.lock.json" ]
  RELEASE=1 RELOCK=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  [ -f "$TMP/img/percona-valkey.lock.json" ]
  # with the lock file present, RELEASE=1 builds from it
  rm -f "$TMP/calls"
  RELEASE=1 run "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  run grep -E -- ' lock ' "$TMP/calls"; [ "$status" -ne 0 ]
}


@test "tags: series and full version, -distroless suffix in the same repository; registry overridable" {
  ver=$(grep '^valkey_version:' "$ROOT/series/9.1/versions.yaml" | cut -d'"' -f2)
  series=$(grep '^valkey_series:' "$ROOT/series/9.1/versions.yaml" | cut -d'"' -f2)
  REGISTRY=reg.example:5001 run "$ROOT/scripts/apko-build.sh" percona-valkey-distroless
  [ "$status" -eq 0 ]
  line=$(grep -E -- ' publish ' "$TMP/calls")
  [[ $line == *"reg.example:5001/percona-valkey:$series-distroless"* ]]
  [[ $line == *"reg.example:5001/percona-valkey:$ver-distroless"* ]]
  run "$ROOT/scripts/apko-build.sh" percona-valkey
  line=$(grep -E -- ' publish ' "$TMP/calls" | tail -n1)
  [[ $line == *"localhost:5003/percona-valkey:$series "* ]]
  [[ $line == *"localhost:5003/percona-valkey:$ver "* ]]
  run bash -c "grep -o 'percona-valkey:[^ ]*' <<<'$line' | grep -q -- -distroless"; [ "$status" -ne 0 ]
}

@test "latest: the series with image_latest true tags latest (latest-distroless), the others do not" {
  run env SERIES=9.2 SERIES_DIR="$ROOT/series/9.2" "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  [[ $(grep -E -- ' publish ' "$TMP/calls" | tail -n1) == *"localhost:5003/percona-valkey:latest "* ]]
  run env SERIES=9.2 SERIES_DIR="$ROOT/series/9.2" "$ROOT/scripts/apko-build.sh" percona-valkey-distroless
  [[ $(grep -E -- ' publish ' "$TMP/calls" | tail -n1) == *"localhost:5003/percona-valkey:latest-distroless "* ]]
  run env SERIES=9.2 SERIES_DIR="$ROOT/series/9.2" "$ROOT/scripts/apko-build.sh" percona-valkey-bundle
  [[ $(grep -E -- ' publish ' "$TMP/calls" | tail -n1) == *"localhost:5003/percona-valkey-bundle:latest "* ]]
  : > "$TMP/calls"
  run env SERIES=9.1 SERIES_DIR="$ROOT/series/9.1" "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -eq 0 ]
  run grep -E -- ' publish .*:latest' "$TMP/calls"; [ "$status" -ne 0 ]
}

@test "latest: image_latest is required, true or false, and true in exactly one series (9.2)" {
  run grep -l '^image_latest: "true"$' "$ROOT"/series/*/versions.yaml
  [ "$status" -eq 0 ]
  [ "$output" = "$ROOT/series/9.2/versions.yaml" ]
  for f in "$ROOT"/series/*/versions.yaml; do grep -Eq '^image_latest: "(true|false)"$' "$f"; done
  mkdir -p "$TMP/s"
  grep -v '^image_latest:' "$ROOT/series/9.2/versions.yaml" > "$TMP/s/versions.yaml"
  run env SERIES_DIR="$TMP/s" "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
  [[ $output == *"image_latest"* ]]
  sed 's/^image_latest: .*/image_latest: "yes"/' "$ROOT/series/9.2/versions.yaml" > "$TMP/s/versions.yaml"
  run env SERIES_DIR="$TMP/s" "$ROOT/scripts/apko-build.sh" percona-valkey
  [ "$status" -ne 0 ]
  [[ $output == *"image_latest"* ]]
}

@test "bundle image: its own repository, series and bundle version tags (+ BUILD_ID), the server's commit time" {
  vf=$ROOT/series/9.1/versions.yaml
  v=$(grep '^bundle_version:' "$vf" | cut -d'"' -f2)
  series=$(grep '^valkey_series:' "$vf" | cut -d'"' -f2)
  epoch=$(grep '^source_date_epoch:' "$vf" | cut -d'"' -f2)
  BUILD_ID=7 run "$ROOT/scripts/apko-build.sh" percona-valkey-bundle
  [ "$status" -eq 0 ]
  line=$(grep -E -- ' publish ' "$TMP/calls")
  [[ $line == *"localhost:5003/percona-valkey-bundle:$series "* ]]
  [[ $line == *"localhost:5003/percona-valkey-bundle:$v "* ]]
  [[ $line == *"localhost:5003/percona-valkey-bundle:$v-7"* ]]
  [ "$(grep -o "localhost:5003/percona-valkey-bundle:[^ ]*" <<< "$line" | sort -u | wc -l)" -eq 3 ]
  [[ $line == *"--build-date $(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)"* ]]
}

# reject <image> <package>: the lock file holding <package> fails the build; accept: it builds
reject() {
  : > "$TMP/calls"; rm -f "$TMP/img/$1.lock.json"
  LOCK_PKGS="{\"name\":\"$2\"}" run "$ROOT/scripts/apko-build.sh" "$1" --no-publish
  [ "$status" -ne 0 ] || { echo "$1 accepted $2"; return 1; }
  [[ $output == *"must not contain: $2"* ]]
}
accept() {
  rm -f "$TMP/img/$1.lock.json"
  LOCK_PKGS="{\"name\":\"$2\"}" run "$ROOT/scripts/apko-build.sh" "$1" --no-publish
  [ "$status" -eq 0 ] || { echo "$1 rejected $2: $output"; return 1; }
}

@test "package rules: the server image has no module, no bundle entrypoint, no interpreter; the bundle has them" {
  for p in percona-valkey-json percona-valkey-bloom percona-valkey-search percona-valkey-ldap percona-valkey-audit \
    percona-valkey-bundle percona-valkey-docker-scripts-bundle python-3.13 nodejs-24 perl; do
    reject percona-valkey "$p"
  done
  for p in bash busybox setpriv percona-valkey-docker-scripts percona-valkey-sentinel percona-valkey-tools; do
    accept percona-valkey "$p"
  done
  for p in percona-valkey-json percona-valkey-search percona-valkey-bundle percona-valkey-docker-scripts-bundle bash; do
    accept percona-valkey-bundle "$p"
  done
  reject percona-valkey-bundle python-3.13
}

@test "package rules: the distroless image has no shell, interpreter, entrypoint script, module or redis names" {
  for p in busybox bash wolfi-base-binsh apk-tools nodejs-24 python-3.10 percona-valkey-docker-scripts \
    percona-valkey-docker-scripts-bundle percona-valkey-json percona-valkey-bundle percona-valkey-compat-redis; do
    reject percona-valkey-distroless "$p"
  done
  for p in percona-valkey percona-valkey-sentinel percona-valkey-tools libsystemd; do
    accept percona-valkey-distroless "$p"
  done
}
