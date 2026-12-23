#!/usr/bin/env bats
# jenkins/: the job scripts with stubbed docker/curl, and the consistency of the jobs with the Makefile.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  export DOCKER_LOG=$BATS_TEST_TMPDIR/docker.log
  : > "$DOCKER_LOG"
  export DOCKER=$BATS_TEST_TMPDIR/docker
  cat > "$DOCKER" <<'S'
#!/usr/bin/env bash
# records every call (one line), fails on demand: FAIL_ON=<substring of the call>
printf '%s\n' "$*" >> "$DOCKER_LOG"
cat > /dev/null 2>&1 < /dev/stdin &
if [[ -n ${FAIL_ON:-} && "$*" == *"$FAIL_ON"* ]]; then exit 1; fi
case "$*" in
  *" resolve "*) echo "${RESOLVE_DIGEST:-sha256:$(printf 'b%.0s' {1..64})}" ;;
  *" s3 ls "*) [[ ${S3_HAS:-0} == 1 ]] || exit 1 ;;
  *"du -sk"*) echo "4 x" ;;
esac
exit 0
S
  chmod +x "$DOCKER"
  DIGEST=sha256:$(printf 'b%.0s' {1..64})
}

# --- changed.sh ---------------------------------------------------------------------------------------------------

@test "changed: images are the BUILD image lines of a build.sh plan" {
  plan=$'BUILD package percona-valkey (inputs changed)\nSKIP  image percona-valkey-bundle (up to date)\nBUILD image percona-valkey (inputs changed)\nBUILD image percona-valkey-distroless (digest not in localhost:5003)'
  run "$ROOT/jenkins/scripts/changed.sh" images <<< "$plan"
  [ "$status" -eq 0 ]
  [ "$output" = $'percona-valkey\npercona-valkey-distroless' ]
}

@test "changed: tests are deduplicated and in phase-b order" {
  run "$ROOT/jenkins/scripts/changed.sh" tests percona-valkey-bundle percona-valkey-distroless percona-valkey percona-valkey-bundle
  [ "$status" -eq 0 ]
  [ "$output" = $'test-valkey\ntest-bundle\ntest-upgrade' ]
  # the distroless image has no upgrade suite of its own
  run "$ROOT/jenkins/scripts/changed.sh" tests percona-valkey-distroless
  [ "$output" = test-valkey ]
  run "$ROOT/jenkins/scripts/changed.sh" tests nope
  [ "$status" -ne 0 ]
}

@test "changed: every image has suites, and every phase-b suite belongs to an image" {
  cd "$ROOT"
  . scripts/lib/common.sh
  . jenkins/scripts/lib.sh
  # shellcheck disable=SC2046
  run jenkins/scripts/changed.sh tests $(images_list)
  [ "$status" -eq 0 ]
  phase_b=$(grep '^phase-b:' Makefile | tr ' ' '\n' | grep '^test-' | grep -v '^test-unit$')
  [ "$output" = "$phase_b" ]
}

# --- publish.sh ---------------------------------------------------------------------------------------------------

mk_results() { # <image...>
  export RESULTS_DIR=$BATS_TEST_TMPDIR/results
  mkdir -p "$RESULTS_DIR"
  for i in "$@"; do echo "$DIGEST" > "$RESULTS_DIR/$i.digest"; done
  export CURL=$BATS_TEST_TMPDIR/curl
  cat > "$CURL" <<S
#!/usr/bin/env bash
case "\$*" in
  */tags/list*) echo '{"tags":["9.1","9.1.3","old","sha256-$(printf 'b%.0s' {1..64})"]}' ;;
  */manifests/old) echo sha256:$(printf 'c%.0s' {1..64}) ;;
  */manifests/*) echo $DIGEST ;;
esac
S
  chmod +x "$CURL"
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
}

@test "publish: refuses an org outside the list, an empty or other suffix, an unknown image" {
  run "$ROOT/jenkins/scripts/publish.sh" someorg -wolfi
  [ "$status" -ne 0 ]
  [[ $output == *"not one of"* ]]
  run "$ROOT/jenkins/scripts/publish.sh" perconalab ""
  [ "$status" -ne 0 ]
  run "$ROOT/jenkins/scripts/publish.sh" perconalab -latest
  [ "$status" -ne 0 ]
  run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi nope
  [ "$status" -ne 0 ]
  [[ $output == *"unknown image"* ]]
}

@test "publish: needs the digest file and the public key" {
  mk_results
  run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
  [[ $output == *"no digest file"* ]]
  mk_results percona-valkey-bundle
  COSIGN_PUB=$BATS_TEST_TMPDIR/missing run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
  [[ $output == *COSIGN_PUB* ]]
}


# mk_platforms <image>: <results>/<image>.platforms of a multi-arch image (amd64 digest d..., arm64 digest e...)
mk_platforms() {
  AMD=sha256:$(printf 'd%.0s' {1..64}) ARM=sha256:$(printf 'e%.0s' {1..64})
  printf 'linux/amd64 %s\nlinux/arm64 %s\n' "$AMD" "$ARM" > "$RESULTS_DIR/$1.platforms"
}

@test "publish: a multi-arch image: the image of each architecture is verified on both sides too" {
  mk_results percona-valkey-bundle
  mk_platforms percona-valkey-bundle
  run "$ROOT/jenkins/scripts/publish.sh" percona -wolfi percona-valkey-bundle
  [ "$status" -eq 0 ]
  for d in "$AMD" "$ARM"; do
    grep -q " verify --key .*localhost:5003/percona-valkey-bundle@$d" "$DOCKER_LOG"
    grep -q " verify-attestation .*docker.io/percona/valkey-bundle@$d" "$DOCKER_LOG"
  done
  FAIL_ON="docker.io/percona/valkey-bundle@$ARM" run "$ROOT/jenkins/scripts/publish.sh" percona -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
}

@test "publish: only the tags of the digest, suffixed; verify the source, copy, resolve, verify the target" {
  mk_results percona-valkey-bundle
  run "$ROOT/jenkins/scripts/publish.sh" percona -wolfi percona-valkey-bundle
  [ "$status" -eq 0 ]
  copy=$(grep -n ' copy -r ' "$DOCKER_LOG")
  [[ $copy == *"localhost:5003/percona-valkey-bundle@$DIGEST docker.io/percona/valkey-bundle:9.1-wolfi,9.1.3-wolfi"* ]]
  [[ $copy != *old* && $copy != *sha256-b* ]]
  first_verify=$(grep -n ' verify --key' "$DOCKER_LOG" | head -n1)
  [[ $first_verify == *"localhost:5003/percona-valkey-bundle@$DIGEST"* ]]
  [ "${first_verify%%:*}" -lt "${copy%%:*}" ]
  grep -q " resolve docker.io/percona/valkey-bundle:9.1-wolfi" "$DOCKER_LOG"
  grep -q " verify-attestation --type spdxjson .*docker.io/percona/valkey-bundle@$DIGEST" "$DOCKER_LOG"
}

@test "publish: nothing is pushed when the local image does not verify" {
  mk_results percona-valkey-bundle
  FAIL_ON="verify --key /keys/cosign.pub --allow-http-registry" run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
  run grep -q ' copy -r ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

@test "publish: a tag that resolves to another digest fails" {
  mk_results percona-valkey-bundle
  RESOLVE_DIGEST=sha256:$(printf 'd%.0s' {1..64}) run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
  [[ $output == *"resolves to"* ]]
}

@test "publish: the password is never on a command line, the login config is removed" {
  mk_results percona-valkey-bundle
  export TMPDIR=$BATS_TEST_TMPDIR/tmp
  mkdir -p "$TMPDIR"
  DOCKER_USER=bot DOCKER_PASS=S3CRETPASS run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -eq 0 ]
  run grep -q S3CRETPASS "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  [[ $output != *S3CRETPASS* ]]
  [ -z "$(ls -A "$TMPDIR")" ]
  DOCKER_USER=bot run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -ne 0 ]
}

@test "publish: DRY_RUN prints the plan and runs no container" {
  mk_results percona-valkey-bundle
  DRY_RUN=1 run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ "$status" -eq 0 ]
  [[ $output == *"docker.io/perconalab/valkey-bundle:{9.1-wolfi,9.1.3-wolfi}"* ]]
  [ ! -s "$DOCKER_LOG" ]
}

@test "publish: records what it pushed for the scan and the promotion, never in a dry run" {
  mk_results percona-valkey-bundle percona-valkey
  run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle percona-valkey
  [ "$status" -eq 0 ]
  printf -v want 'percona-valkey-bundle\tdocker.io/perconalab/valkey-bundle\t%s\t9.1-wolfi,9.1.3-wolfi\npercona-valkey\tdocker.io/perconalab/valkey\t%s\t9.1-wolfi,9.1.3-wolfi' "$DIGEST" "$DIGEST"
  [ "$(cat "$RESULTS_DIR/published-perconalab.tsv")" = "$want" ]
  rm "$RESULTS_DIR/published-perconalab.tsv"
  DRY_RUN=1 run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey-bundle
  [ ! -e "$RESULTS_DIR/published-perconalab.tsv" ]
}

@test "publish: the distroless image goes from the local percona-valkey to the same Docker Hub valkey as the server" {
  mk_results percona-valkey percona-valkey-distroless
  run "$ROOT/jenkins/scripts/publish.sh" perconalab -wolfi percona-valkey percona-valkey-distroless
  [ "$status" -eq 0 ]
  [ "$(grep -c " copy -r .*localhost:5003/percona-valkey@$DIGEST docker.io/perconalab/valkey:" "$DOCKER_LOG")" -eq 2 ]
  printf -v want 'percona-valkey\tdocker.io/perconalab/valkey\t%s\t9.1-wolfi,9.1.3-wolfi\npercona-valkey-distroless\tdocker.io/perconalab/valkey\t%s\t9.1-wolfi,9.1.3-wolfi' "$DIGEST" "$DIGEST"
  [ "$(cat "$RESULTS_DIR/published-perconalab.tsv")" = "$want" ]
  # the list is accepted downstream, both lines in the one repository
  run "$ROOT/jenkins/scripts/scan-published.sh" "$RESULTS_DIR/published-perconalab.tsv"
  [ "$status" -eq 0 ]
  [ "$(grep -c " image .* docker.io/perconalab/valkey@$DIGEST" "$DOCKER_LOG")" -eq 2 ]
}

# --- scan-published.sh / promote.sh -------------------------------------------------------------------------------

mk_published() { # <org> <image...>: a published-<org>.tsv as publish.sh writes it
  local org=$1 i
  shift
  export RESULTS_DIR=$BATS_TEST_TMPDIR/results
  mkdir -p "$RESULTS_DIR"
  TSV=$RESULTS_DIR/published-$org.tsv
  : > "$TSV"
  for i in "$@"; do
    printf '%s\tdocker.io/%s/%s\t%s\t9.1-wolfi,9.1.3-wolfi\n' "$i" "$org" "$(cd "$ROOT" && . scripts/lib/common.sh && . jenkins/scripts/lib.sh && hub_repo "$i")" "$DIGEST" >> "$TSV"
  done
}

@test "scan-published: trivy on every pushed digest with its VEX, all severities by default" {
  mk_published perconalab percona-valkey percona-valkey-distroless
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -eq 0 ]
  [ "$(grep -c ' image ' "$DOCKER_LOG")" -eq 2 ]
  line=$(grep ' image ' "$DOCKER_LOG" | tail -n1)
  [[ $line == *"--severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL --exit-code 1"* ]]
  [[ $line == *"--vex $ROOT/series/9.1/vex/percona-valkey-distroless.openvex.json"* ]]
  [[ $line == *"--ignorefile "* ]]
  [[ $line == *" docker.io/perconalab/valkey@$DIGEST" ]]
  TRIVY_SEVERITY=HIGH,CRITICAL run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  grep ' image ' "$DOCKER_LOG" | tail -n1 | grep -q -- '--severity HIGH,CRITICAL '
}

@test "scan-published: a multi-arch image is scanned per platform, reports per architecture" {
  mk_published perconalab percona-valkey
  mk_platforms percona-valkey
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -eq 0 ]
  [ "$(grep -c ' image ' "$DOCKER_LOG")" -eq 2 ]
  grep ' image ' "$DOCKER_LOG" | grep -q -- "--platform linux/amd64 "
  grep ' image ' "$DOCKER_LOG" | grep -q -- "--platform linux/arm64 "
  grep -q -- "--output $RESULTS_DIR/published-cve-percona-valkey-arm64-trivy.json" "$DOCKER_LOG"
  FAIL_ON="--platform linux/arm64" run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  [[ $output == *"percona-valkey (linux/arm64): CVE findings"* ]]
}

@test "scan-published: a finding fails the scan, every image is still scanned" {
  mk_published perconalab percona-valkey percona-valkey-bundle
  FAIL_ON="/valkey@" run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  [[ $output == *"percona-valkey: CVE findings"* ]]
  grep -q "/valkey-bundle@$DIGEST" "$DOCKER_LOG"
}

@test "scan-published: refuses a malformed list and a bad severity" {
  mk_published perconalab percona-valkey
  printf 'percona-valkey\tdocker.io/perconalab/valkey\tsha256:nope\t9.1-wolfi\n' > "$TSV"
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  mk_published perconalab percona-valkey
  TRIVY_SEVERITY='HIGH;rm' run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  run "$ROOT/jenkins/scripts/scan-published.sh" "$BATS_TEST_TMPDIR/missing.tsv"
  [ "$status" -ne 0 ]
  [ ! -s "$DOCKER_LOG" ]
}

@test "hub_repo: the images go to the existing Docker Hub repositories valkey and valkey-bundle" {
  hub() { (cd "$ROOT" && . scripts/lib/common.sh && . jenkins/scripts/lib.sh && hub_repo "$1"); }
  [ "$(hub percona-valkey)" = valkey ]
  [ "$(hub percona-valkey-distroless)" = valkey ]
  [ "$(hub percona-valkey-bundle)" = valkey-bundle ]
  # a list naming the local repository (the old Docker Hub name) is refused
  mk_published perconalab percona-valkey
  printf 'percona-valkey\tdocker.io/perconalab/percona-valkey\t%s\t9.1-wolfi\n' "$DIGEST" > "$TSV"
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  [[ $output == *"bad repository"* ]]
}

@test "promote: verify the source, copy the same digest under the same tags, resolve, verify the target" {
  mk_published perconalab percona-valkey-bundle
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
  run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -eq 0 ]
  copy=$(grep -n ' copy -r ' "$DOCKER_LOG")
  [[ $copy == *" docker.io/perconalab/valkey-bundle@$DIGEST docker.io/percona/valkey-bundle:9.1-wolfi,9.1.3-wolfi"* ]]
  [[ $copy != *plain-http* ]]
  first_verify=$(grep -n ' verify --key' "$DOCKER_LOG" | head -n1)
  [[ $first_verify == *"docker.io/perconalab/valkey-bundle@$DIGEST"* ]]
  [ "${first_verify%%:*}" -lt "${copy%%:*}" ]
  grep -q " resolve docker.io/percona/valkey-bundle:9.1.3-wolfi" "$DOCKER_LOG"
  grep -q " verify-attestation --type spdxjson .*docker.io/percona/valkey-bundle@$DIGEST" "$DOCKER_LOG"
  printf -v want 'percona-valkey-bundle\tdocker.io/percona/valkey-bundle\t%s\t9.1-wolfi,9.1.3-wolfi' "$DIGEST"
  [ "$(cat "$RESULTS_DIR/published-percona.tsv")" = "$want" ]
}

@test "promote: a multi-arch image: the image of each architecture is verified on both sides too" {
  mk_published perconalab percona-valkey-bundle
  mk_platforms percona-valkey-bundle
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
  run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -eq 0 ]
  for d in "$AMD" "$ARM"; do
    grep -q " verify --key .*docker.io/perconalab/valkey-bundle@$d" "$DOCKER_LOG"
    grep -q " verify-attestation .*docker.io/percona/valkey-bundle@$d" "$DOCKER_LOG"
  done
}

@test "promote: nothing is copied when the source does not verify; a moved tag fails" {
  mk_published perconalab percona-valkey-bundle
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
  FAIL_ON="verify --key /keys/cosign.pub --insecure-ignore-tlog docker.io/perconalab" run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -ne 0 ]
  run grep -q ' copy -r ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  RESOLVE_DIGEST=sha256:$(printf 'd%.0s' {1..64}) run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -ne 0 ]
  [[ $output == *"resolves to"* ]]
}

@test "promote: refuses another org, the same org, a tag without -wolfi, a missing key" {
  mk_published perconalab percona-valkey
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
  run "$ROOT/jenkins/scripts/promote.sh" "$TSV" someorg
  [ "$status" -ne 0 ]
  [[ $output == *"not one of"* ]]
  run "$ROOT/jenkins/scripts/promote.sh" "$TSV" perconalab
  [ "$status" -ne 0 ]
  printf 'percona-valkey\tdocker.io/perconalab/valkey\t%s\t9.1,9.1.3-wolfi\n' "$DIGEST" > "$TSV"
  run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -ne 0 ]
  [[ $output == *"-wolfi"* ]]
  mk_published perconalab percona-valkey
  COSIGN_PUB=$BATS_TEST_TMPDIR/missing run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -ne 0 ]
  [ ! -s "$DOCKER_LOG" ]
}

@test "promote: the password is never on a command line, the login config is removed" {
  mk_published perconalab percona-valkey
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub TMPDIR=$BATS_TEST_TMPDIR/tmp
  echo PUB > "$COSIGN_PUB"
  mkdir -p "$TMPDIR"
  DOCKER_USER=bot DOCKER_PASS=S3CRETPASS run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -eq 0 ]
  run grep -q S3CRETPASS "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "published list: a last line without a newline still counts; one registry per list" {
  mk_published perconalab percona-valkey percona-valkey-bundle
  printf '%s' "$(cat "$TSV")" > "$TSV.nonl" && mv "$TSV.nonl" "$TSV"
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -eq 0 ]
  grep -q "/valkey-bundle@$DIGEST" "$DOCKER_LOG"
  mk_published perconalab percona-valkey percona-valkey-bundle
  sed -i '2s|docker.io/|ghcr.io/|' "$TSV"
  : > "$DOCKER_LOG"
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  [[ $output == *"one registry"* ]]
  sed -i '2s|ghcr.io/|-x.io/|' "$TSV"
  run "$ROOT/jenkins/scripts/scan-published.sh" "$TSV"
  [ "$status" -ne 0 ]
  [ ! -s "$DOCKER_LOG" ]
}

@test "promote: every source is verified before anything is copied" {
  mk_published perconalab percona-valkey percona-valkey-bundle
  export COSIGN_PUB=$BATS_TEST_TMPDIR/cosign.pub
  echo PUB > "$COSIGN_PUB"
  FAIL_ON="docker.io/perconalab/valkey-bundle@" run "$ROOT/jenkins/scripts/promote.sh" "$TSV" percona
  [ "$status" -ne 0 ]
  run grep -q ' copy -r ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

# --- install-keys.sh ----------------------------------------------------------------------------------------------

@test "install-keys: checks its inputs before writing anything" {
  export HOME=$BATS_TEST_TMPDIR/home
  run "$ROOT/jenkins/scripts/install-keys.sh" install ci
  [ "$status" -ne 0 ]
  [[ $output == *APK_KEY_FILE* ]]
  echo 'not a key' > "$BATS_TEST_TMPDIR/k"
  APK_KEY_FILE=$BATS_TEST_TMPDIR/k COSIGN_KEY_FILE=$BATS_TEST_TMPDIR/k run "$ROOT/jenkins/scripts/install-keys.sh" install ci
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.config/valkey-wolfi-ci" ]
  run "$ROOT/jenkins/scripts/install-keys.sh" install frob
  [ "$status" -ne 0 ]
}

@test "install-keys: never overwrites an existing key dir, never a dir inside the repo; release only in the default dir" {
  export HOME=$BATS_TEST_TMPDIR/home
  printf -- '-----BEGIN RSA PRIVATE KEY-----\n' > "$BATS_TEST_TMPDIR/apk"
  printf -- '-----BEGIN ENCRYPTED SIGSTORE PRIVATE KEY-----\n' > "$BATS_TEST_TMPDIR/cos"
  export APK_KEY_FILE=$BATS_TEST_TMPDIR/apk COSIGN_KEY_FILE=$BATS_TEST_TMPDIR/cos
  mkdir -p "$HOME/.config/valkey-wolfi-ci"
  run "$ROOT/jenkins/scripts/install-keys.sh" install ci
  [ "$status" -ne 0 ]
  [[ $output == *"already exists"* ]]
  KEY_DIR=$ROOT/out/unit-keys-$$ run "$ROOT/jenkins/scripts/install-keys.sh" install ci
  [ "$status" -ne 0 ]
  [[ $output == *"inside the repo"* ]]
  [ ! -e "$ROOT/out/unit-keys-$$" ]
  KEY_DIR=$BATS_TEST_TMPDIR/elsewhere run "$ROOT/jenkins/scripts/install-keys.sh" install release
  [ "$status" -ne 0 ]
  [[ $output == *"default key dir"* ]]
}

@test "install-keys: clean removes only a dir it created" {
  export HOME=$BATS_TEST_TMPDIR/home
  mkdir -p "$HOME/.config/valkey-wolfi"
  echo real > "$HOME/.config/valkey-wolfi/cosign.key"
  run "$ROOT/jenkins/scripts/install-keys.sh" clean release
  [ "$status" -eq 0 ]
  [ -s "$HOME/.config/valkey-wolfi/cosign.key" ]
  mkdir -p "$HOME/.config/valkey-wolfi-ci"
  : > "$HOME/.config/valkey-wolfi-ci/.installed-by-jenkins"
  run "$ROOT/jenkins/scripts/install-keys.sh" clean ci
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.config/valkey-wolfi-ci" ]
}

# --- cache.sh -----------------------------------------------------------------------------------------------------

@test "cache: rejects a bad CACHE_URL and entries outside the repo" {
  CACHE_URL=/tmp/x run "$ROOT/jenkins/scripts/cache.sh" save sources
  [ "$status" -ne 0 ]
  export CACHE_URL=s3://bucket/prefix
  for e in /etc ../x 'a b' volume:bad/name; do
    run "$ROOT/jenkins/scripts/cache.sh" save "$e"
    [ "$status" -ne 0 ]
  done
  run "$ROOT/jenkins/scripts/cache.sh" frob sources
  [ "$status" -ne 0 ]
}

@test "cache: save goes to .partial and is renamed only after tar and upload succeed" {
  export CACHE_URL=s3://bucket/prefix
  d=out/unit-cache-$$
  mkdir -p "$ROOT/$d"
  echo x > "$ROOT/$d/f"
  run "$ROOT/jenkins/scripts/cache.sh" save "$d"
  [ "$status" -eq 0 ]
  grep -q " s3 cp - s3://bucket/prefix/out-unit-cache-$$.tar.zst.partial" "$DOCKER_LOG"
  grep -q " s3 mv s3://bucket/prefix/out-unit-cache-$$.tar.zst.partial s3://bucket/prefix/out-unit-cache-$$.tar.zst" "$DOCKER_LOG"
  : > "$DOCKER_LOG"
  FAIL_ON='s3 cp -' run "$ROOT/jenkins/scripts/cache.sh" save "$d"
  rm -rf "${ROOT:?}/$d"
  [ "$status" -eq 0 ]
  [[ $output == *"cache save failed"* ]]
  run grep -q ' s3 mv ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  grep -q " s3 rm s3://bucket/prefix/out-unit-cache-$$.tar.zst.partial" "$DOCKER_LOG"
}

@test "cache: restore skips a missing object, keeps a present entry, wipes a failed extraction" {
  export CACHE_URL=s3://bucket/prefix
  run "$ROOT/jenkins/scripts/cache.sh" restore out/unit-cache-none-$$
  [ "$status" -eq 0 ]
  [[ $output == *"skipped"* ]]
  run "$ROOT/jenkins/scripts/cache.sh" restore scripts
  [ "$status" -eq 0 ]
  [[ $output == *"already present"* ]]
  S3_HAS=1 FAIL_ON='zstd -dcq' run "$ROOT/jenkins/scripts/cache.sh" restore out/unit-cache-bad-$$
  [ "$status" -eq 0 ]
  [[ $output == *"restore failed"* ]]
  grep -q -- "--entrypoint rm .* -rf /work/out/unit-cache-bad-$$" "$DOCKER_LOG"
}

@test "cache: root-owned dirs are archived as root, others as the user" {
  export CACHE_URL=s3://bucket/prefix CACHE_ROOT_OWNED=out/unit-root-$$
  mkdir -p "$ROOT/out/unit-root-$$" "$ROOT/out/unit-user-$$"
  touch "$ROOT/out/unit-root-$$/f" "$ROOT/out/unit-user-$$/f"
  run "$ROOT/jenkins/scripts/cache.sh" save "out/unit-root-$$" "out/unit-user-$$"
  rm -rf "${ROOT:?}/out/unit-root-$$" "${ROOT:?}/out/unit-user-$$"
  [ "$status" -eq 0 ]
  run grep -E -- "--user [0-9]+:[0-9]+ .*tar --numeric-owner -cf - .* out/unit-root-$$" "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  grep -E -q -- "--user $(id -u):$(id -g) .*tar --numeric-owner -cf - .* out/unit-user-$$" "$DOCKER_LOG"
}

# --- locks.sh -----------------------------------------------------------------------------------------------------

@test "locks: stash takes only generated lock files, unstash never replaces a committed one" {
  t=$BATS_TEST_TMPDIR/repo
  mkdir -p "$t/jenkins/scripts" "$t/scripts/lib" "$t/series/9.1/images" "$t/series/9.2/images"
  cp "$ROOT/jenkins/scripts/locks.sh" "$t/jenkins/scripts/"
  cp "$ROOT/scripts/lib/common.sh" "$t/scripts/lib/"
  cd "$t"
  git init -q . && git config user.email t@example.com && git config user.name t
  i=series/9.1/images
  echo committed > $i/a.lock.json && git add $i/a.lock.json && git commit -qm a
  echo generated > $i/b.lock.json
  echo other > series/9.2/images/c.lock.json
  run jenkins/scripts/locks.sh stash
  [ "$status" -eq 0 ]
  [ "$(ls out/9.1/ci-locks)" = b.lock.json ]
  echo stale > out/9.1/ci-locks/a.lock.json
  rm $i/b.lock.json
  run jenkins/scripts/locks.sh unstash
  [ "$status" -eq 0 ]
  [ "$(cat $i/a.lock.json)" = committed ]
  [ "$(cat $i/b.lock.json)" = generated ]
  # another series stashes into its own dir
  SERIES=9.2 run jenkins/scripts/locks.sh stash
  [ "$status" -eq 0 ]
  [ "$(ls out/9.2/ci-locks)" = c.lock.json ]
}

# --- series.sh ----------------------------------------------------------------------------------------------------

@test "series: every series/<series>/ with a versions.yaml, in version order" {
  t=$BATS_TEST_TMPDIR/repo
  mkdir -p "$t/jenkins/scripts" "$t/scripts/lib" "$t/series/9.10" "$t/series/9.2" "$t/series/9.1" "$t/series/x"
  cp "$ROOT/jenkins/scripts/series.sh" "$ROOT/jenkins/scripts/lib.sh" "$t/jenkins/scripts/"
  cp "$ROOT/scripts/lib/common.sh" "$t/scripts/lib/"
  touch "$t/series/9.10/versions.yaml" "$t/series/9.2/versions.yaml" "$t/series/9.1/versions.yaml"
  run "$t/jenkins/scripts/series.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '9.1\n9.2\n9.10')" ]
}

# --- preflight.sh -------------------------------------------------------------------------------------------------

@test "preflight: lists every failed check, passes when all pass" {
  export DF_CMD="echo 500"
  run "$ROOT/jenkins/scripts/preflight.sh" incremental
  [ "$status" -eq 0 ]
  [[ $output == *"OK    docker runs privileged"* && $output == *"OK    at least 150 GB free"* ]]
  DF_CMD="echo 20" VERSION_FILE=$BATS_TEST_TMPDIR/missing.yaml run "$ROOT/jenkins/scripts/preflight.sh" incremental
  [ "$status" -ne 0 ]
  [[ $output == *"FAIL  at least 150 GB free"* && $output == *"FAIL  version file"* ]]
  run "$ROOT/jenkins/scripts/preflight.sh" frob
  [ "$status" -ne 0 ]
}

@test "preflight: a missing host tool fails, and the release lock-file check never passes on an empty image list" {
  export DF_CMD="echo 500"
  run "$ROOT/jenkins/scripts/preflight.sh" incremental
  for t in make git curl python3; do [[ $output == *"OK    host tool $t"* ]]; done
  MAKE_CMD=$BATS_TEST_TMPDIR/no-make run "$ROOT/jenkins/scripts/preflight.sh" release
  [ "$status" -ne 0 ]
  [[ $output == *"FAIL  host tool make"* ]]
  [[ $output == *"FAIL  image list (make)"* ]]
  run env MAKE_CMD="$BATS_TEST_TMPDIR/no-make" RELOCK=true "$ROOT/jenkins/scripts/preflight.sh" release
  [[ $output != *"image list"* ]]
}

# --- the jobs -----------------------------------------------------------------------------------------------------

@test "jobs: each JJB file points at its groovy file, no parameter is interpolated into a shell step" {
  for y in "$ROOT"/jenkins/valkey-wolfi-*.yml; do
    g=$(sed -n 's/^ *script-path: //p' "$y")
    [ "$g" = "jenkins/$(basename "$y" .yml).groovy" ]
    [ -f "$ROOT/$g" ]
  done
  run grep -nE 'sh +"[^"]*\$\{params' "$ROOT"/jenkins/*.groovy
  [ "$status" -ne 0 ]
}

@test "jobs: the release job never publishes from a relock or without PUBLISH, and drops BUILD_ID" {
  g=$ROOT/jenkins/valkey-wolfi-release.groovy
  grep -q "when { expression { params.PUBLISH && !params.RELOCK } }" "$g"
  grep -q "booleanParam(name: 'PUBLISH', defaultValue: false" "$g"
  grep -q "unset BUILD_ID; make tools-pull && RELEASE=1 make all" "$g"
  # shellcheck disable=SC2016 # literal text in the file
  grep -q 'publish.sh "$DOCKER_ORG" -wolfi' "$g"
  grep -q 'publish.sh perconalab -wolfi-ci' "$ROOT/jenkins/valkey-wolfi-incremental.groovy"
}

@test "jobs: the release job offers every series and only those; the incremental job goes through all of them" {
  want=$(cd "$ROOT" && jenkins/scripts/series.sh | sed "s/.*/'&'/" | paste -sd, | sed 's/,/, /g')
  grep -qF "choice(name: 'SERIES', choices: [$want]" "$ROOT/jenkins/valkey-wolfi-release.groovy"
  g=$ROOT/jenkins/valkey-wolfi-incremental.groovy
  grep -q "jenkins/scripts/series.sh" "$g"
  # every per-series step loops over SERIES_LIST or the <series>:<image> pairs, none runs for the default series only
  run grep -E "sh '(scripts/build\.sh|make report|jenkins/scripts/locks\.sh)" "$g"
  [ "$status" -ne 0 ]
}
