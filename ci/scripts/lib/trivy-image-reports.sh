# shellcheck shell=bash
# Reports + gate for one Trivy IMAGE scan (MCO-64). Sourced by scan-image-digest.sh and
# container-build-publish.sh, after tool-images.sh (needs TRIVY_IMAGE).
#
# The caller writes the full scan, once, to $IMAGE_REPORT_DIR/<name>.json: every severity, ignore
# file NOT applied (accepted CVEs stay visible). image_scan_reports then derives everything from
# that one file, so the registry is read once per platform, and the gate and the reports can
# never disagree:
#
#   <name>.json       full scan, machine-readable (all severities, accepted CVEs included)
#   <name>.txt        same as a table
#   <name>.html       same as an HTML page (Trivy's contrib/html.tpl)
#   <name>.sarif      ignore file applied, all severities: for GitHub code scanning
#   <name>-gate.txt   gate result: HIGH/CRITICAL not accepted in the ignore file (also printed)
#
#   image_scan_reports <name> [filter args, e.g. --ignorefile /workspace/.trivyignore.yaml]
#   returns 0 if the gate passes, 1 if it fails
#
# Env:
#   IMAGE_REPORT_DIR   repo-relative report dir (default image-scan; uploaded as a CI artifact)
#   HOST_WORKSPACE     repo path as the Docker host sees it (default $PWD; Jenkins DooD)

IMAGE_REPORT_DIR="${IMAGE_REPORT_DIR:-image-scan}"

# trivy convert in a container: no network, CI user (reports stay deletable by the runner),
# repo read-only. It only reads the JSON and writes reports.
image_report_convert() {
  local ws="${HOST_WORKSPACE:-$PWD}"
  docker run --rm --network none \
    --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "${ws}:/workspace:ro" \
    -v "${ws}/${IMAGE_REPORT_DIR}:/report" \
    -w /report \
    "${TRIVY_IMAGE}" convert "$@"
}

image_scan_reports() {
  local name="$1"; shift
  local json="/report/${name}.json" rc=0
  [ -s "${IMAGE_REPORT_DIR}/${name}.json" ] || { echo "No scan result: ${IMAGE_REPORT_DIR}/${name}.json" >&2; return 2; }
  # --ignorefile "": never pick up a stray .trivyignore for the full reports.
  image_report_convert --scanners vuln,secret --ignorefile "" --format table \
    --output "/report/${name}.txt" "${json}"
  image_report_convert --ignorefile "" --format template --template "@/contrib/html.tpl" \
    --output "/report/${name}.html" "${json}"
  image_report_convert --ignorefile "" "$@" --format sarif --output "/report/${name}.sarif" "${json}"
  # shellcheck disable=SC2054  # "HIGH,CRITICAL" is one argument
  image_report_convert --scanners vuln,secret --ignorefile "" "$@" --severity HIGH,CRITICAL \
    --exit-code 1 --format table --output "/report/${name}-gate.txt" "${json}" || rc=$?
  cat "${IMAGE_REPORT_DIR}/${name}-gate.txt" 2>/dev/null || true
  return "${rc}"
}
