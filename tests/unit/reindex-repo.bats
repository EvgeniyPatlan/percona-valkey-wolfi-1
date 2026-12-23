#!/usr/bin/env bats

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  T=$BATS_TEST_TMPDIR
  mkdir -p "$T/kd" "$T/repo/aarch64"
  touch "$T/kd/valkey-wolfi-dev.rsa" "$T/repo/aarch64/a-1-r0.apk" "$T/repo/aarch64/b-2-r0.apk"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/calls"\n' "$T" > "$T/docker"
  chmod +x "$T/docker"
  export DOCKER=$T/docker KEY_DIR=$T/kd APK_REPO=$T/repo ARCH=aarch64
}

@test "reindex-repo: one signed index over every apk of the architecture" {
  run "$ROOT/scripts/reindex-repo.sh"
  [ "$status" -eq 0 ]
  grep -q -- "-v $T/kd:/keys:ro .*melange.* index --arch aarch64 --signing-key /keys/valkey-wolfi-dev.rsa --output $T/repo/aarch64/APKINDEX.tar.gz $T/repo/aarch64/a-1-r0.apk $T/repo/aarch64/b-2-r0.apk" "$T/calls"
}

@test "reindex-repo: no apks, no key or an argument fails" {
  rm "$T/repo/aarch64/"*.apk
  run "$ROOT/scripts/reindex-repo.sh"
  [ "$status" -ne 0 ]
  [[ $output == *"no apks in"* ]]
  touch "$T/repo/aarch64/a-1-r0.apk"
  rm "$T/kd/valkey-wolfi-dev.rsa"
  run "$ROOT/scripts/reindex-repo.sh"
  [ "$status" -ne 0 ]
  [[ $output == *"signing key not found"* ]]
  run "$ROOT/scripts/reindex-repo.sh" x
  [ "$status" -ne 0 ]
}
