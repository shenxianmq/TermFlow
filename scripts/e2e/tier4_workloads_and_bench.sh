#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

setup_standalone_e2e_context

REPORT_OUT="${1:-${E2E_TMP_ROOT}/tier4-report.json}"
MODE="${2:-tier4}" # tier4 or bench
SWIFT_OUT="${E2E_TMP_ROOT}/tier4-swift.json"

echo "==> Running Tier 4 Workloads & Objective Performance Benchmarks (mode=${MODE})..."
set +e
"${E2E_HARNESS_BIN}" "${MODE}" \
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
python3 - "${APP_BUNDLE}" "${PROJECT_ROOT}" "${E2E_TMP_ROOT}" "${SCRIPT_DIR}/common.sh" "${SWIFT_OUT}" "${REPORT_OUT}" "${MODE}" "${MOCK_RESPONDERS}" <<'PY'
import json, os, subprocess, sys, time, uuid

app_bundle, project_root, tmp_root, common_sh, swift_out, report_out, mode, mock_responders = sys.argv[1:9]

swift_data = {"results": [], "benchmarks": {}}
if os.path.isfile(swift_out):
    with open(swift_out, "r", encoding="utf-8") as fh:
        swift_data = json.load(fh)
elif mode != "bench":
    swift_data["results"].insert(0, {
        "id": "T4-SWIFT-HARNESS",
        "group": "Workload",
        "features": [],
        "passed": False,
        "durationMs": 0.0,
        "detail": f"Swift tier4 harness failed to emit report at {swift_out}",
    })

results = list(swift_data.get("results", []))
benchmarks = dict(swift_data.get("benchmarks") or {})

def run_bm05_and_wl05():
    plist = os.path.join(app_bundle, "Contents", "Info.plist")
    r_pl = subprocess.run(["plutil", "-lint", plist], capture_output=True, text=True)
    pl_ok = (r_pl.returncode == 0)

    r_cs = subprocess.run(["codesign", "--verify", "--deep", "--strict", app_bundle], capture_output=True, text=True)
    cs_ok = (r_cs.returncode == 0)

    bundle_icns = os.path.join(app_bundle, "Contents", "Resources", "TermFlow.icns")
    pkg_icns = os.path.join(project_root, "Packaging", "TermFlow.icns")
    target_icns = bundle_icns if os.path.isfile(bundle_icns) else pkg_icns
    chk = subprocess.run(["bash", "-c", f'source "{common_sh}" && check_icon_bounds "{target_icns}"'], capture_output=True, text=True)
    icon_ok = (chk.returncode == 0)

    # BM-05: 3 idle cold launch + SIGTERM cycles AND 1 active sftp-autoconnect SIGTERM cycle
    launch_times = []
    sigterm_times = []
    bm05_err = None
    for cycle in range(3):
        d = os.path.join(tmp_root, f"bm05-data-{cycle}")
        e = os.path.join(tmp_root, f"bm05-eph-{cycle}")
        sm = subprocess.run(["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{d}" "{e}" "vaults"'], capture_output=True, text=True)
        if sm.returncode != 0:
            bm05_err = f"cycle {cycle}: {sm.stdout} {sm.stderr}"
            break
        info = json.loads(sm.stdout.strip())
        launch_times.append(info["launch_s"])
        sigterm_times.append(info["sigterm_exit_s"])

    if bm05_err is None:
        stall_ready = os.path.join(tmp_root, "bm05-stall.ready.json")
        if os.path.exists(stall_ready):
            os.remove(stall_ready)
        stall_proc = subprocess.Popen(
            ["/usr/bin/python3", mock_responders, "tcp-stall", "--ready-file", stall_ready],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline and not os.path.isfile(stall_ready):
                if stall_proc.poll() is not None:
                    raise RuntimeError(f"tcp-stall exited early with {stall_proc.returncode}")
                time.sleep(0.02)
            if not os.path.isfile(stall_ready):
                raise RuntimeError("tcp-stall did not write ready file")
            with open(stall_ready, "r", encoding="utf-8") as fh:
                stall_port = int(json.load(fh)["port"])

            d_active = os.path.join(tmp_root, "bm05-data-active")
            e_active = os.path.join(tmp_root, "bm05-eph-active")
            os.makedirs(d_active, exist_ok=True)
            os.makedirs(e_active, exist_ok=True)
            now_iso = "2026-12-03T00:00:00Z"
            with open(os.path.join(d_active, "vault.json"), "w", encoding="utf-8") as fh:
                json.dump({
                    "schemaVersion": 1,
                    "groups": [],
                    "hosts": [{
                        "id": str(uuid.uuid4()).upper(),
                        "label": "BM05-Stall-Host",
                        "hostname": "127.0.0.1",
                        "port": stall_port,
                        "username": "e2e",
                        "authMethod": "sshAgent",
                        "tags": [],
                        "keepAliveSeconds": 30,
                        "compression": False,
                        "isFavorite": False,
                        "notes": "",
                        "createdAt": now_iso,
                        "updatedAt": now_iso,
                    }],
                    "keys": [],
                    "snippets": [],
                    "portForwards": [],
                    "settings": {},
                }, fh, indent=2)

            sm_act = subprocess.run(
                ["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{d_active}" "{e_active}" "sftp-autoconnect"'],
                capture_output=True,
                text=True,
            )
            if sm_act.returncode != 0:
                bm05_err = f"active sftp-autoconnect cycle: {sm_act.stdout} {sm_act.stderr}"
            else:
                act_info = json.loads(sm_act.stdout.strip())
                launch_times.append(act_info["launch_s"])
                sigterm_times.append(act_info["sigterm_exit_s"])
        except Exception as exc:
            bm05_err = f"active sftp-autoconnect setup: {exc}"
        finally:
            if stall_proc.poll() is None:
                stall_proc.terminate()
                try:
                    stall_proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    stall_proc.kill()
                    stall_proc.wait()

    # Check orphan processes referencing tmp_root or this build's TermFlow.app (excluding self & outer wrappers)
    ps_out = subprocess.check_output(["ps", "-eo", "pid,ppid,comm,command"], text=True)
    my_pid = str(os.getpid())
    parent_pid = str(os.getppid())
    scoped_app_bin = os.path.join(app_bundle, "Contents", "MacOS", "TermFlow")
    orphan_count = 0
    for line in ps_out.splitlines()[1:]:
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        pid_s, ppid_s, comm, cmd = parts
        if pid_s in (my_pid, parent_pid) or ppid_s == my_pid:
            continue
        base = os.path.basename(comm)
        if base == "ps" or (("tier4_workloads_and_bench.sh" in cmd or "run_e2e.sh" in cmd) and base in ("bash", "zsh", "sh")):
            continue
        if (tmp_root in cmd) or (scoped_app_bin in cmd):
            sys.stderr.write(f"ORPHAN(BM05): pid={pid_s} comm={comm} cmd={cmd}\n")
            orphan_count += 1

    max_launch = max(launch_times) if launch_times else 99.0
    max_sigterm = max(sigterm_times) if sigterm_times else 99.0
    bm05_passed = (bm05_err is None and pl_ok and cs_ok and icon_ok and max_launch <= 2.5 and max_sigterm <= 3.0 and orphan_count == 0)
    benchmarks["bm05"] = {
        "launch_s": round(max_launch, 4),
        "sigterm_exit_s": round(max_sigterm, 4),
        "codesign": cs_ok and pl_ok,
        "icon_bounds_ok": icon_ok,
        "orphan_procs": orphan_count,
        "passed": bm05_passed,
    }
    status_tag = "PASS" if bm05_passed else "FAIL"
    print(f"  [BM-05] launch={max_launch:.3f}s, sigterm={max_sigterm:.3f}s, codesign={cs_ok}, icon={icon_ok}, orphans={orphan_count} -> {status_tag}" + (f" ({bm05_err})" if bm05_err else ""))

    if mode != "bench":
        # T4-WL-05: Daily Workspace Persistence & Clean Shutdown across relaunch
        t0 = time.monotonic()
        wl05_passed = True
        wl05_detail = ""
        try:
            if not (pl_ok and cs_ok and icon_ok):
                raise RuntimeError(f"Bundle validation failed (plutil={pl_ok}, codesign={cs_ok}, icon={icon_ok})")
            wl_data = os.path.join(tmp_root, "wl05-data")
            wl_eph = os.path.join(tmp_root, "wl05-eph")
            os.makedirs(wl_data, exist_ok=True)
            vpath = os.path.join(wl_data, "vault.json")
            with open(vpath, "w", encoding="utf-8") as fh:
                json.dump({
                    "schemaVersion": 1,
                    "groups": [],
                    "hosts": [],
                    "keys": [],
                    "snippets": [],
                    "portForwards": [],
                    "settings": {
                        "themeId": "tokyo-night",
                        "appearanceMode": "dark",
                        "fontFamily": "Menlo",
                        "fontSize": 13.5,
                        "lineHeight": 1.3,
                        "cursorStyle": "block",
                        "inlineSnippetsEnabled": True,
                        "inlineSnippetMinChars": 2,
                        "inlineSnippetMaxResults": 8,
                        "snippetEnterBehavior": "insertOnly",
                        "defaultShell": "/bin/zsh",
                    },
                }, fh, indent=2)
            # Launch 1 with seeded settings -> SIGTERM
            sm1 = subprocess.run(["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{wl_data}" "{wl_eph}" "vaults"'], capture_output=True, text=True)
            if sm1.returncode != 0:
                raise RuntimeError(f"Launch 1 failed: {sm1.stdout} {sm1.stderr}")

            # Relaunch 2 with same TERMFLOW_DATA_DIR & verify persisted settings survive SIGTERM
            sm2 = subprocess.run(["bash", "-c", f'source "{common_sh}" && run_isolated_app_smoke "{app_bundle}" "{wl_data}" "{wl_eph}" "vaults"'], capture_output=True, text=True)
            if sm2.returncode != 0:
                raise RuntimeError(f"Relaunch 2 failed: {sm2.stdout} {sm2.stderr}")
            with open(vpath, "r", encoding="utf-8") as fh:
                vjson2 = json.load(fh)
            s2 = vjson2.get("settings", {})
            if s2.get("themeId") != "tokyo-night" or abs(float(s2.get("lineHeight", 0)) - 1.3) > 0.01 or s2.get("snippetEnterBehavior") != "insertOnly":
                raise RuntimeError(f"Settings did not survive relaunch: {s2}")
            info2 = json.loads(sm2.stdout.strip())
            wl05_detail = f"Tokyo Night / 1.3 / insertOnly survived relaunch & SIGTERM ({info2['sigterm_exit_s']}s)"
            print(f"  [PASS] {'T4-WL-05':<10s} ({(time.monotonic()-t0)*1000:.1f} ms) — {wl05_detail}")
        except Exception as exc:
            wl05_passed = False
            wl05_detail = str(exc)
            print(f"  [FAIL] {'T4-WL-05':<10s} ({(time.monotonic()-t0)*1000:.1f} ms) — {wl05_detail}")

        results.append({
            "id": "T4-WL-05",
            "group": "Workload",
            "features": ["#1", "#2", "#11", "#16", "#18", "#23", "#27"],
            "passed": wl05_passed,
            "durationMs": (time.monotonic() - t0) * 1000.0,
            "detail": wl05_detail,
        })

run_bm05_and_wl05()

passed = sum(1 for r in results if r.get("passed"))
failed = len(results) - passed
bench_ok = all(b.get("passed", False) for b in benchmarks.values()) if benchmarks else True

out_payload = {
    "tier": mode,
    "timestamp": swift_data.get("timestamp", ""),
    "total": len(results),
    "passed": passed,
    "failed": failed,
    "results": results,
    "benchmarks": benchmarks,
}
with open(report_out, "w", encoding="utf-8") as fh:
    json.dump(out_payload, fh, indent=2)
sys.exit(0 if (failed == 0 and bench_ok) else 1)
PY
PY_RC=$?
set -e

if [[ "${SWIFT_RC}" -ne 0 || "${PY_RC}" -ne 0 ]]; then
    exit 1
fi
