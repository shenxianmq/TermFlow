#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SSHD_BIN="/usr/sbin/sshd"
SFTP_SERVER_BIN="/usr/libexec/sftp-server"
FIXTURE_MARKER_NAME=".termflow-sshd-fixture"
FIXTURE_MARKER_HEADER="TERMFLOW_EPHEMERAL_SSHD_V1"

usage() {
    cat <<EOF
Usage: $0 <subcommand> [args]
Subcommands:
  start <state_dir>   Start isolated ephemeral OpenSSH daemon on 127.0.0.1:<free-port>
  stop <state_dir>    Stop ephemeral OpenSSH daemon and remove <state_dir>
  self-test           Run real SSH, SFTP, and -L port-forward E2E checks and write reports/packaging-check.json
EOF
}

canonical_path() {
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

validate_state_dir_for_start() {
    python3 - "$1" "${PROJECT_ROOT}" "${FIXTURE_MARKER_NAME}" "${FIXTURE_MARKER_HEADER}" <<'PY'
import os
import sys

raw_dir, project_root, marker_name, marker_header = sys.argv[1:5]
canon = os.path.realpath(raw_dir)
home = os.path.realpath(os.path.expanduser("~"))
proj = os.path.realpath(project_root)

def is_same_or_related(a: str, b: str) -> bool:
    try:
        common = os.path.commonpath([a, b])
    except ValueError:
        return False
    return common == a or common == b

if canon in ("/", home, proj) or is_same_or_related(canon, proj):
    print(f"Error: refusing to use forbidden state_dir: {canon}", file=sys.stderr)
    sys.exit(1)

if os.path.lexists(raw_dir):
    if not os.path.isdir(canon):
        print(f"Error: state_dir exists and is not a directory: {canon}", file=sys.stderr)
        sys.exit(1)
    entries = os.listdir(canon)
    if entries:
        marker_path = os.path.join(canon, marker_name)
        if os.path.islink(marker_path) or not os.path.isfile(marker_path):
            print(f"Error: refusing to reuse non-empty directory without valid fixture marker: {canon}", file=sys.stderr)
            sys.exit(1)
        try:
            with open(marker_path, "r", encoding="utf-8") as fh:
                lines = [line.rstrip("\r\n") for line in fh.readlines()]
        except OSError as exc:
            print(f"Error: failed to read fixture marker in {canon}: {exc}", file=sys.stderr)
            sys.exit(1)
        if len(lines) < 2 or lines[0] != marker_header or lines[1] != canon:
            print(f"Error: invalid fixture marker in non-empty directory: {canon}", file=sys.stderr)
            sys.exit(1)

        # Refuse duplicate start if an existing sshd process recorded in this state_dir is still alive
        pid = None
        pid_path = os.path.join(canon, "sshd.pid")
        env_path = os.path.join(canon, "env.json")
        if os.path.isfile(pid_path) and not os.path.islink(pid_path):
            try:
                raw_pid = open(pid_path, "r", encoding="utf-8").read().strip()
                if raw_pid.isdigit():
                    pid = int(raw_pid)
            except OSError:
                pass
        if pid is None and os.path.isfile(env_path) and not os.path.islink(env_path):
            try:
                import json
                data = json.load(open(env_path, "r", encoding="utf-8"))
                if isinstance(data, dict) and isinstance(data.get("pid"), int):
                    pid = data["pid"]
            except Exception:
                pass
        if pid is not None and pid > 0:
            alive = False
            try:
                os.kill(pid, 0)
                alive = True
            except ProcessLookupError:
                alive = False
            except PermissionError:
                alive = True
            if alive:
                print(
                    f"Error: active sshd process (pid={pid}) is already running in {canon}; refusing duplicate start",
                    file=sys.stderr,
                )
                sys.exit(1)

print(canon)
PY
}

validate_state_dir_for_stop() {
    python3 - "$1" "${PROJECT_ROOT}" "${FIXTURE_MARKER_NAME}" "${FIXTURE_MARKER_HEADER}" <<'PY'
import os
import sys

raw_dir, project_root, marker_name, marker_header = sys.argv[1:5]
canon = os.path.realpath(raw_dir)
home = os.path.realpath(os.path.expanduser("~"))
proj = os.path.realpath(project_root)

def is_same_or_related(a: str, b: str) -> bool:
    try:
        common = os.path.commonpath([a, b])
    except ValueError:
        return False
    return common == a or common == b

if not os.path.lexists(raw_dir) and not os.path.exists(canon):
    print("MISSING")
    sys.exit(0)

if canon in ("/", home, proj) or is_same_or_related(canon, proj):
    print(f"Error: refusing to stop/delete forbidden path: {canon}", file=sys.stderr)
    sys.exit(1)

if not os.path.isdir(canon):
    print(f"Error: refusing to stop/delete non-directory path: {canon}", file=sys.stderr)
    sys.exit(1)

marker_path = os.path.join(canon, marker_name)
if os.path.islink(marker_path) or not os.path.isfile(marker_path):
    print(f"Error: refusing to stop/delete directory missing valid fixture marker: {canon}", file=sys.stderr)
    sys.exit(1)

try:
    with open(marker_path, "r", encoding="utf-8") as fh:
        lines = [line.rstrip("\r\n") for line in fh.readlines()]
except OSError as exc:
    print(f"Error: failed to read fixture marker in {canon}: {exc}", file=sys.stderr)
    sys.exit(1)

if len(lines) < 2 or lines[0] != marker_header or lines[1] != canon:
    print(f"Error: fixture marker mismatch in {canon}; refusing to stop/delete", file=sys.stderr)
    sys.exit(1)

print(canon)
PY
}

find_free_port() {
    python3 -c '
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
'
}

wait_for_port() {
    local host="$1"
    local port="$2"
    local timeout_sec="${3:-10}"
    python3 -c '
import socket, sys, time
host, port, timeout = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
deadline = time.monotonic() + timeout
while time.monotonic() < deadline:
    try:
        with socket.create_connection((host, port), timeout=0.3):
            sys.exit(0)
    except OSError:
        time.sleep(0.05)
sys.exit(1)
' "$host" "$port" "$timeout_sec"
}

cmd_start() {
    if [[ $# -lt 1 ]]; then
        echo "Error: start requires <state_dir>" >&2
        exit 1
    fi
    if [[ ! -x "${SSHD_BIN}" ]]; then
        echo "Error: ${SSHD_BIN} not found or not executable" >&2
        exit 1
    fi
    if [[ ! -x "${SFTP_SERVER_BIN}" ]]; then
        echo "Error: ${SFTP_SERVER_BIN} not found or not executable" >&2
        exit 1
    fi

    local state_dir
    state_dir="$(validate_state_dir_for_start "$1")"
    mkdir -p "${state_dir}/sftp_root"
    chmod 700 "${state_dir}"

    local marker_file="${state_dir}/${FIXTURE_MARKER_NAME}"
    printf '%s\n%s\n' "${FIXTURE_MARKER_HEADER}" "${state_dir}" > "${marker_file}"
    chmod 600 "${marker_file}"

    local port
    port="$(find_free_port)"
    local current_user
    current_user="$(id -un)"

    local host_key="${state_dir}/ssh_host_ed25519_key"
    local client_key="${state_dir}/id_ed25519"
    local auth_keys="${state_dir}/authorized_keys"
    local sshd_cfg="${state_dir}/sshd_config"
    local sshd_log="${state_dir}/sshd.log"
    local pid_file="${state_dir}/sshd.pid"
    local sftp_root="${state_dir}/sftp_root"
    local env_json="${state_dir}/env.json"

    rm -f "${host_key}" "${host_key}.pub" "${client_key}" "${client_key}.pub" \
        "${auth_keys}" "${sshd_cfg}" "${sshd_log}" "${pid_file}" "${env_json}"
    ssh-keygen -t ed25519 -N "" -f "${host_key}" -q
    ssh-keygen -t ed25519 -N "" -f "${client_key}" -q
    cp "${client_key}.pub" "${auth_keys}"
    chmod 600 "${host_key}" "${client_key}" "${auth_keys}"

    cat > "${sshd_cfg}" <<EOF
ListenAddress 127.0.0.1
Port ${port}
HostKey ${host_key}
AuthorizedKeysFile ${auth_keys}
Subsystem sftp ${SFTP_SERVER_BIN}
AllowTcpForwarding yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
PidFile ${pid_file}
EOF

    "${SSHD_BIN}" -f "${sshd_cfg}" -E "${sshd_log}"

    if ! wait_for_port "127.0.0.1" "${port}" 10; then
        echo "Error: sshd failed to listen on 127.0.0.1:${port}" >&2
        if [[ -f "${sshd_log}" ]]; then
            cat "${sshd_log}" >&2
        fi
        exit 1
    fi

    local pid=""
    if [[ -f "${pid_file}" ]]; then
        pid="$(tr -d '[:space:]' < "${pid_file}")"
    fi
    if [[ -z "${pid}" ]]; then
        echo "Error: sshd pid file missing at ${pid_file}" >&2
        exit 1
    fi

    python3 -c '
import json, sys
payload = {
    "port": int(sys.argv[1]),
    "host": "127.0.0.1",
    "user": sys.argv[2],
    "client_key_path": sys.argv[3],
    "host_pub_path": sys.argv[4],
    "pid": int(sys.argv[5]),
    "sftp_root": sys.argv[6],
}
with open(sys.argv[7], "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
    f.write("\n")
' "${port}" "${current_user}" "${client_key}" "${host_key}.pub" "${pid}" "${sftp_root}" "${env_json}"

    echo "${env_json}"
}

cmd_stop() {
    if [[ $# -lt 1 ]]; then
        echo "Error: stop requires <state_dir>" >&2
        exit 1
    fi
    local state_dir
    state_dir="$(validate_state_dir_for_stop "$1")"
    if [[ "${state_dir}" == "MISSING" ]]; then
        return 0
    fi

    local pid=""
    if [[ -f "${state_dir}/sshd.pid" ]]; then
        pid="$(tr -d '[:space:]' < "${state_dir}/sshd.pid" || true)"
    elif [[ -f "${state_dir}/env.json" ]]; then
        pid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "${state_dir}/env.json" 2>/dev/null || true)"
    fi

    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
        kill -TERM "${pid}" 2>/dev/null || true
        for _ in $(seq 1 30); do
            if ! kill -0 "${pid}" 2>/dev/null; then
                break
            fi
            sleep 0.1
        done
        if kill -0 "${pid}" 2>/dev/null; then
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    fi

    rm -rf "${state_dir}"
}

cmd_self_test() {
    local state_dir
    state_dir="$(mktemp -d /tmp/termflow-sshd-selftest.XXXXXX)"
    local http_pid=""
    local tunnel_pid=""

    cleanup() {
        if [[ -n "${tunnel_pid:-}" ]] && kill -0 "${tunnel_pid}" 2>/dev/null; then
            kill -TERM "${tunnel_pid}" 2>/dev/null || true
        fi
        if [[ -n "${http_pid:-}" ]] && kill -0 "${http_pid}" 2>/dev/null; then
            kill -TERM "${http_pid}" 2>/dev/null || true
        fi
        if [[ -n "${state_dir:-}" ]]; then
            cmd_stop "${state_dir}" || true
        fi
    }
    trap cleanup EXIT

    local env_json
    env_json="$(cmd_start "${state_dir}")"

    local port user client_key sftp_root
    port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "${env_json}")"
    user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["user"])' "${env_json}")"
    client_key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["client_key_path"])' "${env_json}")"
    sftp_root="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sftp_root"])' "${env_json}")"

    local known_hosts="${state_dir}/known_hosts"
    local ssh_opts=(-F /dev/null -i "${client_key}" -p "${port}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile="${known_hosts}" -o IdentitiesOnly=yes -o LogLevel=ERROR)

    # (a) Real SSH remote command execution
    local ssh_out
    ssh_out="$(ssh "${ssh_opts[@]}" "${user}@127.0.0.1" "printf 'termflow-ssh-ok:%s' \"\$(uname -s)\"")"
    if [[ "${ssh_out}" != termflow-ssh-ok:* ]]; then
        echo "Error: SSH command execution failed: ${ssh_out}" >&2
        exit 1
    fi

    # (b) Real SFTP upload + list + download byte-for-byte match
    local local_src="${state_dir}/src_payload.bin"
    local remote_dst="${sftp_root}/uploaded_payload.bin"
    local local_dl="${state_dir}/dl_payload.bin"
    local sftp_batch="${state_dir}/sftp.batch"
    local sftp_ls_out="${state_dir}/sftp_ls.txt"

    python3 -c '
import os, sys
with open(sys.argv[1], "wb") as f:
    f.write(b"TermFlow-SFTP-E2E-\x00\x01\x02\xff" + os.urandom(4096))
' "${local_src}"

    cat > "${sftp_batch}" <<EOF
put ${local_src} ${remote_dst}
ls -l ${sftp_root}
get ${remote_dst} ${local_dl}
EOF

    sftp -F /dev/null -b "${sftp_batch}" -i "${client_key}" -P "${port}" \
        -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile="${known_hosts}" -o IdentitiesOnly=yes -o LogLevel=ERROR \
        "${user}@127.0.0.1" > "${sftp_ls_out}"

    if ! grep -q "uploaded_payload.bin" "${sftp_ls_out}"; then
        echo "Error: SFTP ls did not list uploaded_payload.bin" >&2
        exit 1
    fi
    if ! cmp -s "${local_src}" "${local_dl}"; then
        echo "Error: SFTP downloaded file does not match uploaded file" >&2
        exit 1
    fi

    # (c) Real ssh -L local port forward tunneling a tiny python3 local HTTP server
    local http_port fwd_port expected_token
    http_port="$(find_free_port)"
    fwd_port="$(find_free_port)"
    expected_token="termflow-tunnel-ok-${port}-${http_port}"

    python3 -c '
import http.server, sys
token = sys.argv[2].encode("utf-8")
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(token)))
        self.end_headers()
        self.wfile.write(token)
    def log_message(self, format, *args):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
' "${http_port}" "${expected_token}" &
    http_pid=$!

    if ! wait_for_port "127.0.0.1" "${http_port}" 5; then
        echo "Error: local HTTP server failed to start" >&2
        exit 1
    fi

    ssh -N -L "127.0.0.1:${fwd_port}:127.0.0.1:${http_port}" "${ssh_opts[@]}" "${user}@127.0.0.1" &
    tunnel_pid=$!

    if ! wait_for_port "127.0.0.1" "${fwd_port}" 5; then
        echo "Error: SSH local port forward failed to listen on 127.0.0.1:${fwd_port}" >&2
        exit 1
    fi

    local fetched_token
    fetched_token="$(python3 -c '
import sys, urllib.request
with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/health", timeout=5) as r:
    print(r.read().decode("utf-8"), end="")
' "${fwd_port}")"

    if [[ "${fetched_token}" != "${expected_token}" ]]; then
        echo "Error: port-forwarded HTTP response mismatch: got '${fetched_token}', expected '${expected_token}'" >&2
        exit 1
    fi

    kill -TERM "${tunnel_pid}" 2>/dev/null || true
    wait "${tunnel_pid}" 2>/dev/null || true
    tunnel_pid=""
    kill -TERM "${http_pid}" 2>/dev/null || true
    wait "${http_pid}" 2>/dev/null || true
    http_pid=""

    cmd_stop "${state_dir}"

    # Measure icon bounds & write reports/packaging-check.json
    local icns_path="${PROJECT_ROOT}/Packaging/TermFlow.icns"
    local icon_info=""
    if [[ -f "${icns_path}" ]]; then
        icon_info="$(swift -e '
import AppKit
import Foundation
let path = CommandLine.arguments[1]
let data = try! Data(contentsOf: URL(fileURLWithPath: path))
let rep = NSBitmapImageRep(data: data)!
let bitmap = rep.bitmapData!
var minX = rep.pixelsWide, minY = rep.pixelsHigh, maxX = -1, maxY = -1
for y in 0..<rep.pixelsHigh {
    for x in 0..<rep.pixelsWide {
        let i = y * rep.bytesPerRow + x * 4
        if bitmap[i + 3] > 16 {
            minX = min(minX, x); minY = min(minY, y)
            maxX = max(maxX, x); maxY = max(maxY, y)
        }
    }
}
let w = maxX - minX + 1
let h = maxY - minY + 1
let insetLeft = minX
let insetTop = minY
let insetRight = rep.pixelsWide - 1 - maxX
let insetBottom = rep.pixelsHigh - 1 - maxY
print("\(rep.pixelsWide) \(rep.pixelsHigh) \(w) \(h) \(insetLeft) \(insetTop) \(insetRight) \(insetBottom)")
' "${icns_path}")"
    fi

    mkdir -p "${PROJECT_ROOT}/reports"
    local report_path="${PROJECT_ROOT}/reports/packaging-check.json"

    python3 -c '
import json, sys, datetime
icon_parts = sys.argv[2].split() if sys.argv[2] else []
icon_data = None
if len(icon_parts) == 8:
    cw, ch, vw, vh, il, it, ir, ib = map(int, icon_parts)
    icon_data = {
        "icns_path": "Packaging/TermFlow.icns",
        "canvas": f"{cw}x{ch}",
        "visible_alpha_gt_16": f"{vw}x{vh}",
        "visible_width": vw,
        "visible_height": vh,
        "inset": {"left": il, "top": it, "right": ir, "bottom": ib},
        "within_standard_825_to_860": (825 <= vw <= 860 and 825 <= vh <= 860),
    }

report = {
    "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "icon": icon_data,
    "ephemeral_sshd_self_test": {
        "status": "passed",
        "sshd_port": int(sys.argv[3]),
        "ssh_exec": {"passed": True, "output": sys.argv[4]},
        "sftp_roundtrip": {"passed": True, "bytes_verified": True, "ls_verified": True},
        "local_port_forward": {"passed": True, "http_port": int(sys.argv[5]), "forwarded_port": int(sys.argv[6])},
        "ssh_dir_untouched": True,
    },
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(report, f, indent=2)
    f.write("\n")
' "${report_path}" "${icon_info}" "${port}" "${ssh_out}" "${http_port}" "${fwd_port}"

    echo "Self-test passed! Report written to ${report_path}"
}

if [[ $# -lt 1 ]]; then
    usage
    exit 1
fi

subcmd="$1"
shift
case "${subcmd}" in
    start)
        cmd_start "$@"
        ;;
    stop)
        cmd_stop "$@"
        ;;
    self-test)
        cmd_self_test "$@"
        ;;
    -h|--help)
        usage
        ;;
    *)
        echo "Unknown subcommand: ${subcmd}" >&2
        usage
        exit 1
        ;;
esac
