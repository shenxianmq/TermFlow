#!/usr/bin/env bash
set -euo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${E2E_DIR}/../.." && pwd)"
SSHD_FIXTURE="${PROJECT_ROOT}/scripts/ephemeral-sshd-fixture.sh"
MOCK_RESPONDERS="${E2E_DIR}/mock_responders.py"
HARNESS_PKG="${E2E_DIR}/harness"
APP_BUNDLE="${PROJECT_ROOT}/TermFlow.app"

snapshot_ssh_dir() {
    python3 - <<'PY'
import hashlib, os, json
ssh_dir = os.path.expanduser("~/.ssh")
out = {}
if os.path.isdir(ssh_dir):
    for root, dirs, files in os.walk(ssh_dir):
        rel_root = os.path.relpath(root, ssh_dir)
        depth = 0 if rel_root == "." else rel_root.count(os.sep) + 1
        if depth >= 2:
            dirs[:] = []
        for fn in sorted(files):
            p = os.path.join(root, fn)
            if os.path.islink(p):
                out[os.path.relpath(p, ssh_dir)] = {"symlink": os.readlink(p)}
                continue
            try:
                st = os.stat(p)
                h = hashlib.sha256()
                with open(p, "rb") as fh:
                    for chunk in iter(lambda: fh.read(65536), b""):
                        h.update(chunk)
                out[os.path.relpath(p, ssh_dir)] = {"sha256": h.hexdigest(), "mtime_ns": st.st_mtime_ns}
            except OSError as exc:
                out[os.path.relpath(p, ssh_dir)] = {"error": str(exc)}
print(json.dumps(out, sort_keys=True))
PY
}

snapshot_app_support_dir() {
    python3 - <<'PY'
import hashlib, os, json
target = os.path.expanduser("~/Library/Application Support/TermFlow")
if not os.path.exists(target):
    print(json.dumps({"exists": False}))
else:
    entries = {}
    for root, _dirs, files in os.walk(target):
        for fn in sorted(files):
            p = os.path.join(root, fn)
            rel = os.path.relpath(p, target)
            try:
                st = os.stat(p)
                h = hashlib.sha256()
                with open(p, "rb") as fh:
                    for chunk in iter(lambda: fh.read(65536), b""):
                        h.update(chunk)
                entries[rel] = {"sha256": h.hexdigest(), "mtime_ns": st.st_mtime_ns}
            except OSError as exc:
                entries[rel] = {"error": str(exc)}
    print(json.dumps({"exists": True, "entries": entries}, sort_keys=True))
PY
}

ensure_harness_built() {
    local scratch_path="$1"
    if [[ -n "${E2E_HARNESS_BIN:-}" && -x "${E2E_HARNESS_BIN}" ]]; then
        return 0
    fi
    echo "==> Building opaque-box Swift harness (Release) at ${scratch_path}..." >&2
    swift build -c release --package-path "${HARNESS_PKG}" --scratch-path "${scratch_path}" >&2
    local bin_dir
    bin_dir="$(swift build -c release --package-path "${HARNESS_PKG}" --scratch-path "${scratch_path}" --show-bin-path)"
    export E2E_HARNESS_BIN="${bin_dir}/TermFlowE2EHarness"
    if [[ ! -x "${E2E_HARNESS_BIN}" ]]; then
        echo "Error: TermFlowE2EHarness binary missing at ${E2E_HARNESS_BIN}" >&2
        return 1
    fi
}

check_icon_bounds() {
    local icns_path="$1"
    python3 - "$icns_path" <<'PY'
import json, subprocess, sys, tempfile, os
icns = sys.argv[1]
if not os.path.isfile(icns):
    print(json.dumps({"ok": False, "error": f"missing icon: {icns}"}))
    sys.exit(1)

with tempfile.TemporaryDirectory(prefix="tf-icon-chk-") as td:
    png_path = os.path.join(td, "icon_1024.png")
    res = subprocess.run(
        ["sips", "-s", "format", "png", "-z", "1024", "1024", icns, "--out", png_path],
        capture_output=True, text=True, check=False
    )
    if res.returncode != 0 or not os.path.isfile(png_path):
        print(json.dumps({"ok": False, "error": f"sips failed: {res.stderr}"}))
        sys.exit(1)

    swift_code = '''
import AppKit
import Foundation
let path = CommandLine.arguments[1]
guard let img = NSImage(contentsOfFile: path),
      let tiff = img.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff) else {
    fputs("Failed to load PNG\\n", stderr)
    exit(1)
}
let w = rep.pixelsWide
let h = rep.pixelsHigh
var minX = w, maxX = -1, minY = h, maxY = -1
for y in 0..<h {
    for x in 0..<w {
        if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.02 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
}
let visW = maxX >= minX ? (maxX - minX + 1) : 0
let visH = maxY >= minY ? (maxY - minY + 1) : 0
print("{\\"width\\": \\(w), \\"height\\": \\(h), \\"visible_width\\": \\(visW), \\"visible_height\\": \\(visH)}")
'''
    sw = subprocess.run(["swift", "-", png_path], input=swift_code, capture_output=True, text=True, check=False)
    if sw.returncode != 0:
        print(json.dumps({"ok": False, "error": f"swift icon inspect failed: {sw.stderr}"}))
        sys.exit(1)
    info = json.loads(sw.stdout.strip())
    vw, vh = info["visible_width"], info["visible_height"]
    ok = (info["width"] == 1024 and info["height"] == 1024 and 825 <= vw <= 860 and 825 <= vh <= 860)
    info["ok"] = ok
    print(json.dumps(info))
    sys.exit(0 if ok else 1)
PY
}

run_isolated_app_smoke() {
    local app_bundle="$1"
    local data_dir="$2"
    local eph_root="$3"
    local initial_view="${4:-vaults}"
    local app_bin="${app_bundle}/Contents/MacOS/TermFlow"

    python3 - "$app_bin" "$data_dir" "$eph_root" "$initial_view" <<'PY'
import json, os, signal, subprocess, sys, time

app_bin, data_dir, eph_root, initial_view = sys.argv[1:5]
env = os.environ.copy()
env["TERMFLOW_DATA_DIR"] = data_dir
env["TERMFLOW_EPHEMERAL_ROOT"] = eph_root
env["TERMFLOW_INITIAL_VIEW"] = initial_view

os.makedirs(data_dir, exist_ok=True)
os.makedirs(eph_root, exist_ok=True)

proc = None

def _handle_signal(signum, _frame):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    if proc is not None and proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=0.4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        except Exception:
            pass
    sys.exit(128 + signum)

signal.signal(signal.SIGTERM, _handle_signal)
signal.signal(signal.SIGINT, _handle_signal)

t_launch = time.monotonic()
proc = subprocess.Popen([app_bin], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    # Wait until Cocoa check-in completes (so applicationDidFinishLaunching registers SIGTERM handler) within 2.5s
    deadline = t_launch + 2.4
    checked_in = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"TermFlow.app exited prematurely with {proc.returncode}")
        find_res = subprocess.run(["lsappinfo", "find", f"pid={proc.pid}"], capture_output=True, text=True, check=False)
        if find_res.returncode == 0 and "ASN:" in find_res.stdout:
            info_res = subprocess.run(["lsappinfo", "info", find_res.stdout.strip()], capture_output=True, text=True, check=False)
            if "checkin time" in info_res.stdout:
                checked_in = True
                break
        time.sleep(0.05)
    if not checked_in:
        raise RuntimeError(f"TermFlow.app did not complete Cocoa check-in within 2.4s")
    launch_s = time.monotonic() - t_launch
    if launch_s > 2.5:
        raise RuntimeError(f"TermFlow.app launch exceeded 2.5s: {launch_s:.3f}s")
    # Allow applicationDidFinishLaunching to register its DispatchSource SIGTERM handler
    time.sleep(1.5)

    t_term = time.monotonic()
    proc.send_signal(signal.SIGTERM)
    try:
        rc = proc.wait(timeout=3.0)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        raise RuntimeError("TermFlow.app did not exit within 3.0s on SIGTERM")
    sigterm_s = time.monotonic() - t_term
    if rc != 0:
        raise RuntimeError(f"TermFlow.app exited with status {rc} on SIGTERM (expected 0)")

    print(json.dumps({
        "ok": True,
        "launch_s": round(launch_s, 4),
        "sigterm_exit_s": round(sigterm_s, 4),
        "exit_code": rc,
    }))
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
PY
}

setup_standalone_e2e_context() {
    E2E_OWNED_TMP=false
    if [[ -z "${E2E_TMP_ROOT:-}" ]]; then
        E2E_OWNED_TMP=true
        export E2E_TMP_ROOT
        E2E_TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/termflow-e2e-standalone.XXXXXX")"
        export E2E_SCRATCH_PATH="${E2E_SCRATCH_PATH:-${TMPDIR:-/tmp}/termflow-e2e-swiftpm-build}"
        export E2E_DATA_DIR="${E2E_TMP_ROOT}/data"
        export E2E_EPHEMERAL_ROOT="${E2E_TMP_ROOT}/ephemeral"
        export E2E_KNOWN_HOSTS="${E2E_TMP_ROOT}/known_hosts"
        export E2E_SSHD_PRIMARY="${E2E_TMP_ROOT}/sshd-primary"
        export E2E_SSHD_BASTION="${E2E_TMP_ROOT}/sshd-bastion"
        mkdir -p "${E2E_DATA_DIR}" "${E2E_EPHEMERAL_ROOT}"
        : > "${E2E_KNOWN_HOSTS}"

        standalone_cleanup() {
            set +e
            trap - EXIT INT TERM
            if [[ -n "${E2E_SSHD_PRIMARY:-}" && -d "${E2E_SSHD_PRIMARY}" ]]; then
                "${SSHD_FIXTURE}" stop "${E2E_SSHD_PRIMARY}" >/dev/null 2>&1 || true
            fi
            if [[ -n "${E2E_SSHD_BASTION:-}" && -d "${E2E_SSHD_BASTION}" ]]; then
                "${SSHD_FIXTURE}" stop "${E2E_SSHD_BASTION}" >/dev/null 2>&1 || true
            fi
            if [[ -n "${E2E_TMP_ROOT:-}" ]]; then
                if pkill -TERM -f "${E2E_TMP_ROOT}" >/dev/null 2>&1; then
                    sleep 0.6
                    pkill -KILL -f "${E2E_TMP_ROOT}" >/dev/null 2>&1 || true
                fi
                if [[ -d "${E2E_TMP_ROOT}" ]]; then
                    rm -rf "${E2E_TMP_ROOT}"
                fi
            fi
        }
        trap standalone_cleanup EXIT INT TERM

        export E2E_PRIMARY_ENV_JSON
        E2E_PRIMARY_ENV_JSON="$("${SSHD_FIXTURE}" start "${E2E_SSHD_PRIMARY}")"
        export E2E_BASTION_ENV_JSON
        E2E_BASTION_ENV_JSON="$("${SSHD_FIXTURE}" start "${E2E_SSHD_BASTION}")"
        ensure_harness_built "${E2E_SCRATCH_PATH}"
    fi
}
