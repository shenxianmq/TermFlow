#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

setup_standalone_e2e_context

REPORT_OUT="${1:-${E2E_TMP_ROOT}/tier1-report.json}"
SWIFT_OUT="${E2E_TMP_ROOT}/tier1-swift.json"
APP_OUT="${E2E_TMP_ROOT}/tier1-app.json"

echo "==> Running Tier 1 Feature Coverage (47 tests across F-A..F-H)..."
set +e
"${E2E_HARNESS_BIN}" tier1 \
    --sshd-env "${E2E_PRIMARY_ENV_JSON}" \
    --bastion-env "${E2E_BASTION_ENV_JSON}" \
    --tmp-root "${E2E_TMP_ROOT}" \
    --data-dir "${E2E_DATA_DIR}" \
    --ephemeral-root "${E2E_EPHEMERAL_ROOT}" \
    --known-hosts "${E2E_KNOWN_HOSTS}" \
    --project-root "${PROJECT_ROOT}" \
    --mock-responders "${MOCK_RESPONDERS}" \
    --app-bundle "${APP_BUNDLE}" \
    --report "${SWIFT_OUT}"
SWIFT_RC=$?
set -e

set +e
python3 - "${APP_BUNDLE}" "${E2E_TMP_ROOT}" "${SCRIPT_DIR}/common.sh" "${SWIFT_OUT}" "${REPORT_OUT}" <<'PY'
import json, os, subprocess, sys, time

app_bundle, tmp_root, common_sh, swift_out, report_out = sys.argv[1:6]
app_results = []

def run_case(cid, features, fn):
    t0 = time.monotonic()
    try:
        detail = fn()
        ms = (time.monotonic() - t0) * 1000.0
        print(f"  [PASS] {cid:<10s} ({ms:.1f} ms) — {detail}")
        app_results.append({"id": cid, "group": "F-H", "features": features, "passed": True, "durationMs": ms, "detail": detail})
    except Exception as exc:
        ms = (time.monotonic() - t0) * 1000.0
        print(f"  [FAIL] {cid:<10s} ({ms:.1f} ms) — {exc}")
        app_results.append({"id": cid, "group": "F-H", "features": features, "passed": False, "durationMs": ms, "detail": str(exc)})

def t1_fh_03():
    if not os.path.isdir(app_bundle):
        raise RuntimeError(f"TermFlow.app not found at {app_bundle}")
    plist = os.path.join(app_bundle, "Contents", "Info.plist")
    r1 = subprocess.run(["plutil", "-lint", plist], capture_output=True, text=True)
    if r1.returncode != 0:
        raise RuntimeError(f"plutil -lint failed: {r1.stderr}")
    r2 = subprocess.run(["codesign", "--verify", "--deep", "--strict", app_bundle], capture_output=True, text=True)
    if r2.returncode != 0:
        raise RuntimeError(f"codesign verify failed: {r2.stderr}")
    bid = subprocess.check_output(["defaults", "read", plist, "CFBundleIdentifier"], text=True).strip()
    if bid != "com.shenxian.termflow":
        raise RuntimeError(f"Unexpected CFBundleIdentifier: {bid}")

    icns = os.path.join(app_bundle, "Contents", "Resources", "TermFlow.icns")
    if not os.path.isfile(icns):
        raise RuntimeError(f"Missing icon at {icns}")
    chk = subprocess.run(["bash", "-c", f'source "{common_sh}" && check_icon_bounds "{icns}"'], capture_output=True, text=True)
    if chk.returncode != 0:
        raise RuntimeError(f"Icon bounds check failed: {chk.stdout} {chk.stderr}")

    data_dir = os.path.join(tmp_root, "t1fh03-data")
    eph_dir = os.path.join(tmp_root, "t1fh03-eph")
    os.makedirs(data_dir, exist_ok=True)
    seed_export = os.path.join(tmp_root, "t1fh03-seed.json")
    with open(seed_export, "w", encoding="utf-8") as fh:
        json.dump({"hosts": [{"label": "AppSmokeHost", "address": "127.0.0.1", "username": "ops"}], "snippets": []}, fh)
    imp_script = os.path.join(os.path.dirname(os.path.dirname(common_sh)), "import-termius-export.py")
    subprocess.run(["python3", imp_script, seed_export, "--vault", os.path.join(data_dir, "vault.json")], check=True)
    smoke = subprocess.run(["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{data_dir}" "{eph_dir}" "vaults"'], capture_output=True, text=True)
    if smoke.returncode != 0:
        raise RuntimeError(f"Isolated app smoke failed: {smoke.stdout} {smoke.stderr}")
    with open(os.path.join(data_dir, "vault.json"), "r", encoding="utf-8") as fh:
        loaded_v = json.load(fh)
    if not any(h.get("label") == "AppSmokeHost" for h in loaded_v.get("hosts", [])):
        raise RuntimeError("Seeded vault.json lost AppSmokeHost after TermFlow.app launch")
    return f"plutil, codesign, icon bounds, isolated launch ok ({smoke.stdout.strip()})"

def t1_fh_06():
    data_dir = os.path.join(tmp_root, "t1fh06-data")
    eph_dir = os.path.join(tmp_root, "t1fh06-eph")
    smoke = subprocess.run(["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{data_dir}" "{eph_dir}" "vaults"'], capture_output=True, text=True)
    if smoke.returncode != 0:
        raise RuntimeError(f"SIGTERM bounded exit failed: {smoke.stdout} {smoke.stderr}")
    info = json.loads(smoke.stdout.strip())
    if info["sigterm_exit_s"] > 3.0 or info["exit_code"] != 0:
        raise RuntimeError(f"SIGTERM SLA missed: {info}")
    if os.path.isdir(eph_dir) and any("askpass" in x.lower() for x in os.listdir(eph_dir)):
        raise RuntimeError(f"Orphan askpass directory left in {eph_dir}")
    return f"SIGTERM exit in {info['sigterm_exit_s']}s (<=3.0s), exit 0, 0 orphans"

run_case("T1-FH-03", ["#18", "#23"], t1_fh_03)
run_case("T1-FH-06", ["#18", "#16"], t1_fh_06)

swift_data = {"results": []}
if os.path.isfile(swift_out):
    with open(swift_out, "r", encoding="utf-8") as fh:
        swift_data = json.load(fh)
else:
    app_results.insert(0, {
        "id": "T1-SWIFT-HARNESS",
        "group": "F-A..F-H",
        "features": [],
        "passed": False,
        "durationMs": 0.0,
        "detail": f"Swift tier1 harness failed to emit report at {swift_out}",
    })

all_results = swift_data.get("results", []) + app_results
passed = sum(1 for r in all_results if r.get("passed"))
failed = len(all_results) - passed
merged = {
    "tier": "tier1",
    "timestamp": swift_data.get("timestamp", ""),
    "total": len(all_results),
    "passed": passed,
    "failed": failed,
    "results": all_results,
}
with open(report_out, "w", encoding="utf-8") as fh:
    json.dump(merged, fh, indent=2)
sys.exit(0 if failed == 0 else 1)
PY
MERGE_RC=$?
set -e

if [[ "${SWIFT_RC}" -ne 0 || "${MERGE_RC}" -ne 0 ]]; then
    exit 1
fi
