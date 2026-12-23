#!/usr/bin/env bash
# scan-published.sh <published-list>: trivy scan of the images publish.sh or promote.sh pushed, by digest, as they are
# in the registry (the list: published-<org>.tsv, see read_published in lib.sh), each with its OpenVEX document
# ($SERIES_DIR/vex/<image>.openvex.json). Exit 1 when trivy reports, for any image, a finding at TRIVY_SEVERITY
# that the VEX document does not cover (or cannot scan it); every image is scanned either way.
# Reports: $RESULTS_DIR/published-cve-<image>-trivy.json; a multi-arch image ($RESULTS_DIR/<image>.platforms, from
# apko-build.sh) is scanned once per architecture: published-cve-<image>-<amd64|arm64>-trivy.json.
# Env: TRIVY_SEVERITY (default every severity: UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL), RESULTS_DIR ($OUT/results),
#      SCAN_CACHE (out/cache), DOCKER_USER + DOCKER_PASS (optional registry login, against pull limits).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# == 1)) || die "usage: scan-published.sh <published-list>"
severity=${TRIVY_SEVERITY:-UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL}
sev='(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL)'
[[ $severity =~ ^$sev(,$sev)*$ ]] || die "bad TRIVY_SEVERITY '$severity'"
lines=$(read_published "$1")
vexdir=$PWD/$SERIES_DIR/vex
while IFS=$'\t' read -r image _ _ _; do
  [[ -r $vexdir/$image.openvex.json ]] || die "no VEX document $vexdir/$image.openvex.json"
done <<< "$lines"

results=${RESULTS_DIR:-$OUT/results}
cache=${SCAN_CACHE:-out/cache}
mkdir -p "$results" "$cache/trivy"
results=$(cd "$results" && pwd)
cache=$(cd "$cache" && pwd)
registry=$(head -n1 <<< "$lines" | cut -f2 | cut -d/ -f1)
cfg=$(registry_login_dir "$registry")
trap 'rm -rf "${cfg:?}"' EXIT
run=(--user "$(id -u):$(id -g)" -e HOME=/tmp -e DOCKER_CONFIG=/docker-config -v "$cfg:/docker-config:ro"
  -v "$results:$results" -v "$cache:$cache" -v "$vexdir:$vexdir:ro")

rc=0
while IFS=$'\t' read -r -u 3 image repo digest _; do
  # a multi-arch image (<results>/<image>.platforms): one scan per architecture, reports named after it
  plines=$(image_platforms "$results" "$image") || exit 1
  platforms=("")
  [[ -z $plines ]] || mapfile -t platforms <<< "$plines"
  for pl in "${platforms[@]}"; do
    platform=${pl%% *} plat=() tag=$image label=$image
    if [[ -n $platform ]]; then
      plat=(--platform "$platform")
      label="$image ($platform)"
      ((${#platforms[@]} == 1)) || tag=$image-${platform#*/}
    fi
    out=$results/published-cve-$tag-trivy.json
    log_info "trivy ($severity): $repo@$digest ${platform:-}(vex $SERIES_DIR/vex/$image.openvex.json)"
    if tool trivy "${run[@]}" -- image --config "" --ignorefile "" --cache-dir "$cache/trivy" "${plat[@]}" \
      --severity "$severity" --exit-code 1 --vex "$vexdir/$image.openvex.json" --format json --output "$out" \
      "$repo@$digest"; then
      log_info "$label: no CVE findings"
    else
      log_warn "$label: CVE findings (or scan error), see $out"
      python3 -I - "$out" <<'PY' || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit(0)
for r in d.get("Results") or []:
    for v in r.get("Vulnerabilities") or []:
        print(f'  {v.get("Severity")} {v.get("VulnerabilityID")} {v.get("PkgName")} {v.get("InstalledVersion")} -> {v.get("FixedVersion") or "no fix"}')
PY
      rc=1
    fi
  done
done 3<<< "$lines"
((rc == 0)) || die "CVE findings in the published images"
log_info "published images: no CVE findings at $severity"
