#!/usr/bin/env bash
# Fail the image before publish when a scanner goes silent.
# Mirrors skillward's src/scanners/mod.rs argv. Semgrep and gitleaks add local
# probe rules because their upstream rules do not flag every fixture payload.
set -euo pipefail

IMAGE="${1:?usage: smoke-test.sh <image>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURE="${ROOT}/fixtures/malicious"
SMOKE_RULES="${ROOT}/smoke-rules"
OUT="$(mktemp -d)"
chmod 777 "${OUT}"
trap 'rm -rf "${OUT}"' EXIT

# Same isolation flags skillward applies at scan time.
run() {
  docker run --rm \
    --network=none --read-only --cap-drop=ALL --security-opt=no-new-privileges \
    --pids-limit=512 --memory=2g --tmpfs /tmp:rw,size=256m \
    -v "${FIXTURE}:/scan:ro" -v "${SMOKE_RULES}:/smoke-rules:ro" -v "${OUT}:/out:rw" \
    "${IMAGE}" "$@"
}

fail=0
sarif_count() {
  jq '[.runs[]?.results[]?] | length' "$1"
}

json_findings_count() {
  jq '[.findings[]?] | length' "$1"
}

check_valid_sarif() {
  local name="$1" file="$2"
  local path="${OUT}/${file}" count
  if [ ! -s "${path}" ]; then
    echo "FAIL ${name}: no report at /out/${file}" >&2
    fail=1
    return
  fi
  if ! count="$(sarif_count "${path}")"; then
    echo "FAIL ${name}: invalid SARIF at /out/${file}" >&2
    fail=1
    return
  fi
  echo "ok   ${name} → ${file} (${count} findings)"
}

check_sarif() {
  local name="$1" file="$2"
  local path="${OUT}/${file}" count
  check_valid_sarif "${name}" "${file}"
  [ -s "${path}" ] || return
  count="$(sarif_count "${path}")"
  if [ "${count}" -lt 1 ]; then
    echo "FAIL ${name}: SARIF has no findings at /out/${file}" >&2
    fail=1
  fi
}

check_json_findings() {
  local name="$1" file="$2"
  local path="${OUT}/${file}" count
  if [ ! -s "${path}" ]; then
    echo "FAIL ${name}: no report at /out/${file}" >&2
    fail=1
    return
  fi
  if ! count="$(json_findings_count "${path}")"; then
    echo "FAIL ${name}: invalid JSON at /out/${file}" >&2
    fail=1
    return
  fi
  echo "ok   ${name} → ${file} (${count} findings)"
  if [ "${count}" -lt 1 ]; then
    echo "FAIL ${name}: JSON has no findings at /out/${file}" >&2
    fail=1
  fi
}

run skillspector scan /scan --no-llm --format sarif --output /out/skillspector.sarif || true
check_sarif skillspector skillspector.sarif

run cc-audit check /scan --format sarif --output /out/cc-audit.sarif || true
check_sarif cc-audit cc-audit.sarif

run aguara scan /scan --format sarif -o /out/aguara-scan.sarif || true
check_sarif aguara-scan aguara-scan.sarif

run aguara check /scan --format json -o /out/aguara-check.json || true
check_json_findings aguara-check aguara-check.json

run skill-scanner scan /scan --format sarif --output /out/cisco.sarif || true
check_sarif cisco cisco.sarif

run agent-audit scan /scan --format sarif --output /out/agent-audit.sarif || true
check_sarif agent-audit agent-audit.sarif

run semgrep --config /rules/llm-security --sarif --output /out/semgrep.sarif \
  --metrics=off --disable-version-check /scan || true
check_valid_sarif semgrep-vendored-rules semgrep.sarif
run semgrep --config /smoke-rules/semgrep.yml --sarif --output /out/semgrep-smoke.sarif \
  --metrics=off --disable-version-check /scan || true
check_sarif semgrep-smoke semgrep-smoke.sarif

run trivy fs /scan --scanners vuln,misconfig,secret --skip-db-update --skip-check-update --offline-scan \
  --cache-dir /opt/trivy-cache --format sarif --output /out/trivy.sarif || true
check_sarif trivy trivy.sarif

run gitleaks dir /scan --report-format sarif --report-path /out/gitleaks.sarif \
  --no-banner --exit-code 0 || true
check_valid_sarif gitleaks-default-rules gitleaks.sarif
run gitleaks dir /scan --config /smoke-rules/gitleaks.toml --report-format sarif \
  --report-path /out/gitleaks-smoke.sarif --no-banner --exit-code 0 || true
check_sarif gitleaks-smoke gitleaks-smoke.sarif

# ramparts reports to stdout.
if run ramparts skills scan /scan --format sarif > "${OUT}/ramparts.sarif" 2>/dev/null; then :; fi
check_sarif ramparts ramparts.sarif

if [ "${fail}" -ne 0 ]; then
  echo "smoke test FAILED — a scanner emitted no findings" >&2
  exit 1
fi
echo "smoke test passed — all scanner probes emit findings"
