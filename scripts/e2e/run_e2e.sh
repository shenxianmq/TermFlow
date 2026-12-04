#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

TIER="all"
REPORT_PATH=""
REBUILD_APP=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tier)
            TIER="${2:-}"
            shift 2
            ;;
        --report)
            REPORT_PATH="${2:-}"
            shift 2
            ;;
        --rebuild-app)
            REBUILD_APP=true
            shift
            ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--tier 1|2|3|4|bench|all] [--report <json_path>] [--rebuild-app]
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

case "${TIER}" in
    1|2|3|4|bench|all) ;;
    *)
        echo "Invalid --tier '${TIER}'. Expected: 1|2|3|4|bench|all" >&2
        exit 2
        ;;
esac

export E2E_TMP_ROOT
E2E_TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/termflow-e2e.XXXXXX")"
export E2E_SCRATCH_PATH="${E2E_SCRATCH_PATH:-${TMPDIR:-/tmp}/termflow-e2e-swiftpm-build}"
export E2E_DATA_DIR="${E2E_TMP_ROOT}/data"
export E2E_EPHEMERAL_ROOT="${E2E_TMP_ROOT}/ephemeral"
export E2E_KNOWN_HOSTS="${E2E_TMP_ROOT}/known_hosts"
export E2E_SSHD_PRIMARY="${E2E_TMP_ROOT}/sshd-primary"
export E2E_SSHD_BASTION="${E2E_TMP_ROOT}/sshd-bastion"
mkdir -p "${E2E_DATA_DIR}" "${E2E_EPHEMERAL_ROOT}"
: > "${E2E_KNOWN_HOSTS}"

if [[ -z "${REPORT_PATH}" ]]; then
    REPORT_PATH="${E2E_TMP_ROOT}/e2e-report.json"
fi

PRIMARY_PORT=""
BASTION_PORT=""

cleanup() {
    set +e
    trap - EXIT INT TERM
    if [[ -n "${E2E_SSHD_PRIMARY:-}" && -d "${E2E_SSHD_PRIMARY}" ]]; then
        "${SSHD_FIXTURE}" stop "${E2E_SSHD_PRIMARY}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${E2E_SSHD_BASTION:-}" && -d "${E2E_SSHD_BASTION}" ]]; then
        "${SSHD_FIXTURE}" stop "${E2E_SSHD_BASTION}" >/dev/null 2>&1 || true
    fi
    # Kill any stray processes referencing our E2E_TMP_ROOT
    if [[ -n "${E2E_TMP_ROOT:-}" ]]; then
        if pkill -TERM -f "${E2E_TMP_ROOT}" >/dev/null 2>&1; then
            sleep 0.6
            pkill -KILL -f "${E2E_TMP_ROOT}" >/dev/null 2>&1 || true
        fi
    fi
    if [[ -n "${E2E_TMP_ROOT:-}" && -d "${E2E_TMP_ROOT}" ]]; then
        rm -rf "${E2E_TMP_ROOT}"
    fi
}
trap cleanup EXIT INT TERM

echo "==> TermFlow Opaque-Box E2E Suite (tier=${TIER})"
echo "    Temp Root: ${E2E_TMP_ROOT}"

if [[ "${REBUILD_APP}" == "true" ]]; then
    echo "==> Rebuilding TermFlow.app via scripts/build-app.sh..."
    "${PROJECT_ROOT}/scripts/build-app.sh"
fi

if [[ ! -x "${APP_BUNDLE}/Contents/MacOS/TermFlow" ]]; then
    echo "Error: TermFlow.app executable not found at ${APP_BUNDLE}/Contents/MacOS/TermFlow" >&2
    exit 1
fi

SSH_BEFORE="$(snapshot_ssh_dir)"
APP_SUPPORT_BEFORE="$(snapshot_app_support_dir)"

export E2E_PRIMARY_ENV_JSON
E2E_PRIMARY_ENV_JSON="$("${SSHD_FIXTURE}" start "${E2E_SSHD_PRIMARY}")"
export E2E_BASTION_ENV_JSON
E2E_BASTION_ENV_JSON="$("${SSHD_FIXTURE}" start "${E2E_SSHD_BASTION}")"

PRIMARY_PORT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "${E2E_PRIMARY_ENV_JSON}")"
BASTION_PORT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "${E2E_BASTION_ENV_JSON}")"

ensure_harness_built "${E2E_SCRATCH_PATH}"

T1_JSON="${E2E_TMP_ROOT}/tier1-report.json"
T2_JSON="${E2E_TMP_ROOT}/tier2-report.json"
T3_JSON="${E2E_TMP_ROOT}/tier3-report.json"
T4_JSON="${E2E_TMP_ROOT}/tier4-report.json"

SUITE_RC=0

if [[ "${TIER}" == "1" || "${TIER}" == "all" ]]; then
    if ! "${SCRIPT_DIR}/tier1_features.sh" "${T1_JSON}"; then
        SUITE_RC=1
    fi
fi

if [[ "${TIER}" == "2" || "${TIER}" == "all" ]]; then
    if ! "${SCRIPT_DIR}/tier2_boundaries.sh" "${T2_JSON}"; then
        SUITE_RC=1
    fi
fi

if [[ "${TIER}" == "3" || "${TIER}" == "all" ]]; then
    if ! "${SCRIPT_DIR}/tier3_pairwise.sh" "${T3_JSON}"; then
        SUITE_RC=1
    fi
fi

if [[ "${TIER}" == "4" || "${TIER}" == "all" ]]; then
    if ! "${SCRIPT_DIR}/tier4_workloads_and_bench.sh" "${T4_JSON}" "tier4"; then
        SUITE_RC=1
    fi
elif [[ "${TIER}" == "bench" ]]; then
    if ! "${SCRIPT_DIR}/tier4_workloads_and_bench.sh" "${T4_JSON}" "bench"; then
        SUITE_RC=1
    fi
fi

# Stop ephemeral sshds before final safety invariant check
"${SSHD_FIXTURE}" stop "${E2E_SSHD_PRIMARY}" >/dev/null 2>&1 || true
"${SSHD_FIXTURE}" stop "${E2E_SSHD_BASTION}" >/dev/null 2>&1 || true

SSH_AFTER="$(snapshot_ssh_dir)"
APP_SUPPORT_AFTER="$(snapshot_app_support_dir)"

SSH_UNTOUCHED=true
if [[ "${SSH_BEFORE}" != "${SSH_AFTER}" ]]; then
    SSH_UNTOUCHED=false
    echo "CRITICAL SAFETY VIOLATION: ~/.ssh/ was modified during E2E run!" >&2
    SUITE_RC=1
fi

APP_SUPPORT_UNTOUCHED=true
if [[ "${APP_SUPPORT_BEFORE}" != "${APP_SUPPORT_AFTER}" ]]; then
    APP_SUPPORT_UNTOUCHED=false
    echo "CRITICAL SAFETY VIOLATION: ~/Library/Application Support/TermFlow was modified during E2E run!" >&2
    SUITE_RC=1
fi

ORPHAN_COUNT="$(python3 - "${E2E_TMP_ROOT}" "${PRIMARY_PORT}" "${BASTION_PORT}" "${APP_BUNDLE}" <<'PY'
import os, subprocess, sys
tmp_root, p1, p2, app_bundle = sys.argv[1:5]
scoped_app_bin = os.path.join(app_bundle, "Contents", "MacOS", "TermFlow")
my_pid = str(os.getpid())
parent_pid = str(os.getppid())
out = subprocess.check_output(["ps", "-eo", "pid,ppid,comm,command"], text=True)
orphans = 0
for line in out.splitlines()[1:]:
    parts = line.strip().split(None, 3)
    if len(parts) < 4:
        continue
    pid_s, ppid_s, comm, cmd = parts
    if pid_s in (my_pid, parent_pid) or ppid_s == my_pid:
        continue
    base = os.path.basename(comm)
    if base == "ps" or ("run_e2e.sh" in cmd and base in ("bash", "zsh", "sh")):
        continue
    if (
        tmp_root in cmd
        or scoped_app_bin in cmd
        or (p1 and f"Port {p1}" in cmd)
        or (p2 and f"Port {p2}" in cmd)
    ):
        sys.stderr.write(f"ORPHAN: pid={pid_s} comm={comm} cmd={cmd}\n")
        orphans += 1
print(orphans)
PY
)"

if [[ "${ORPHAN_COUNT}" -ne 0 ]]; then
    echo "CRITICAL SAFETY VIOLATION: ${ORPHAN_COUNT} orphan processes remain!" >&2
    SUITE_RC=1
fi

# Aggregate JSON report
mkdir -p "$(dirname "${REPORT_PATH}")"
python3 - "${REPORT_PATH}" "${T1_JSON}" "${T2_JSON}" "${T3_JSON}" "${T4_JSON}" "${SSH_UNTOUCHED}" "${APP_SUPPORT_UNTOUCHED}" "${ORPHAN_COUNT}" "${SUITE_RC}" <<'PY'
import datetime as dt, json, os, sys

report_path, t1_p, t2_p, t3_p, t4_p, ssh_ok_s, app_ok_s, orphans_s, suite_rc_s = sys.argv[1:10]
ssh_ok = (ssh_ok_s == "true")
app_ok = (app_ok_s == "true")
orphans = int(orphans_s)
suite_rc = int(suite_rc_s)

def load_opt(p):
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as fh:
            return json.load(fh)
    return None

t1 = load_opt(t1_p)
t2 = load_opt(t2_p)
t3 = load_opt(t3_p)
t4 = load_opt(t4_p)

def summarize(d):
    if not d:
        return None
    return {"total": d.get("total", 0), "passed": d.get("passed", 0), "failed": d.get("failed", 0)}

defects = []
for name, d in [("tier1", t1), ("tier2", t2), ("tier3", t3), ("tier4", t4)]:
    if not d:
        continue
    for r in d.get("results", []):
        if not r.get("passed"):
            defects.append({
                "tier": name,
                "id": r.get("id"),
                "group": r.get("group"),
                "features": r.get("features"),
                "detail": r.get("detail"),
            })

bench_raw = (t4 or {}).get("benchmarks") or {}
bm_map = {}
if "bm01" in bench_raw and bench_raw["bm01"]:
    bm_map["BM-01_pty_echo_latency_ms"] = bench_raw["bm01"]
if "bm02" in bench_raw and bench_raw["bm02"]:
    bm_map["BM-02_pty_5mb_burst"] = bench_raw["bm02"]
if "bm03" in bench_raw and bench_raw["bm03"]:
    bm_map["BM-03_subdir_completion_ms"] = bench_raw["bm03"]
if "bm04" in bench_raw and bench_raw["bm04"]:
    bm_map["BM-04_snippet_5000_match_ms"] = bench_raw["bm04"]
if "bm05" in bench_raw and bench_raw["bm05"]:
    bm_map["BM-05_app_lifecycle"] = bench_raw["bm05"]

verdict = "PASS" if (suite_rc == 0 and ssh_ok and app_ok and orphans == 0 and len(defects) == 0) else "FAIL"

payload = {
    "timestamp": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "mode": "opaque-box-e2e",
    "verdict": verdict,
    "tiers": {
        "tier1_feature_coverage": summarize(t1),
        "tier2_boundary_corner": summarize(t2),
        "tier3_pairwise": summarize(t3),
        "tier4_workloads": summarize(t4),
    },
    "benchmarks": bm_map,
    "safety_invariants": {
        "ssh_dir_untouched": ssh_ok,
        "user_data_dir_untouched": app_ok,
        "zero_orphan_processes": (orphans == 0),
    },
    "feature_coverage_count": 28,
    "defects": defects,
}
with open(report_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)

print("\n==================== E2E SUMMARY ====================")
print(f"Verdict: {verdict}")
for label, s in payload["tiers"].items():
    if s is not None:
        print(f"  {label:<26s}: {s['passed']}/{s['total']} passed (failed={s['failed']})")
for bname, bval in bm_map.items():
    print(f"  {bname:<26s}: {'PASS' if bval.get('passed') else 'FAIL'} {bval}")
print(f"  Safety (~/.ssh untouched)  : {ssh_ok}")
print(f"  Safety (AppSupport untch)  : {app_ok}")
print(f"  Safety (0 orphan procs)    : {orphans == 0}")
if defects:
    print("  Defects:")
    for df in defects:
        print(f"    - [{df['tier']}] {df['id']}: {df['detail']}")
print(f"Report written to: {report_path}")
print("=====================================================")
PY

exit "${SUITE_RC}"
