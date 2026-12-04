#!/usr/bin/env python3
"""
Loopback-only mock responders and protocol probes for TermFlow opaque-box E2E tests.
Binds strictly to 127.0.0.1 with OS-assigned ephemeral ports (port 0).
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import signal
import socket
import socketserver
import subprocess
import sys
import threading
import time
from pathlib import Path


def _write_ready(ready_file: str | None, payload: dict) -> None:
    line = json.dumps(payload)
    if ready_file:
        tmp = f"{ready_file}.tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(line + "\n")
        os.replace(tmp, ready_file)
    print(line, flush=True)


def cmd_http_echo(args: argparse.Namespace) -> int:
    token = args.token.encode("utf-8")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(token)))
            self.end_headers()
            self.wfile.write(token)

        def log_message(self, format: str, *fmt_args) -> None:
            pass

    class ReusableHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True

    server = ReusableHTTPServer(("127.0.0.1", 0), Handler)
    server.timeout = 0.1
    port = server.server_address[1]
    _write_ready(args.ready_file, {"service": "http-echo", "host": "127.0.0.1", "port": port, "token": args.token, "pid": os.getpid()})

    stop_event = threading.Event()

    def _stop(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    try:
        while not stop_event.is_set():
            server.handle_request()
    finally:
        server.server_close()
    return 0


def cmd_tcp_echo(args: argparse.Namespace) -> int:
    class EchoHandler(socketserver.BaseRequestHandler):
        def handle(self) -> None:
            while True:
                data = self.request.recv(4096)
                if not data:
                    break
                self.request.sendall(data)

    class ReusableTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
        allow_reuse_address = True
        daemon_threads = True

    server = ReusableTCPServer(("127.0.0.1", 0), EchoHandler)
    server.timeout = 0.1
    port = server.server_address[1]
    _write_ready(args.ready_file, {"service": "tcp-echo", "host": "127.0.0.1", "port": port, "pid": os.getpid()})

    stop_event = threading.Event()

    def _stop(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    try:
        while not stop_event.is_set():
            server.handle_request()
    finally:
        server.server_close()
    return 0


def cmd_tcp_stall(args: argparse.Namespace) -> int:
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    srv.settimeout(0.1)
    port = srv.getsockname()[1]
    _write_ready(args.ready_file, {"service": "tcp-stall", "host": "127.0.0.1", "port": port, "pid": os.getpid()})

    stop_event = threading.Event()
    conns: list[socket.socket] = []

    def _stop(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    try:
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
                conns.append(conn)
            except TimeoutError:
                continue
            except OSError:
                break
    finally:
        for conn in conns:
            try:
                conn.close()
            except OSError:
                pass
        try:
            srv.close()
        except OSError:
            pass
    return 0


def cmd_socks5_probe(args: argparse.Namespace) -> int:
    deadline = time.monotonic() + args.timeout
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", args.socks_port), timeout=2.0) as sock:
                sock.settimeout(3.0)
                # SOCKS5 greeting: version 5, 1 method, NO AUTH (0x00)
                sock.sendall(b"\x05\x01\x00")
                greeting = sock.recv(2)
                if greeting != b"\x05\x00":
                    raise RuntimeError(f"Unexpected SOCKS5 greeting response: {greeting!r}")
                # CONNECT to IPv4 127.0.0.1:<target_port>
                target_ip = socket.inet_aton(args.target_host)
                req = b"\x05\x01\x00\x01" + target_ip + args.target_port.to_bytes(2, "big")
                sock.sendall(req)
                resp = sock.recv(10)
                if len(resp) < 2 or resp[0] != 5 or resp[1] != 0:
                    raise RuntimeError(f"SOCKS5 CONNECT failed: {resp!r}")

                http_req = (
                    f"GET {args.path} HTTP/1.1\r\n"
                    f"Host: {args.target_host}:{args.target_port}\r\n"
                    f"Connection: close\r\n\r\n"
                ).encode("ascii")
                sock.sendall(http_req)
                chunks: list[bytes] = []
                while True:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    chunks.append(chunk)
                raw = b"".join(chunks).decode("utf-8", errors="replace")
                if "200 OK" not in raw:
                    raise RuntimeError(f"Expected 200 OK over SOCKS5, got: {raw!r}")
                body = raw.split("\r\n\r\n", 1)[-1]
                if args.expected and args.expected not in body:
                    raise RuntimeError(f"Expected {args.expected!r} in SOCKS5 body, got {body!r}")
                print(body, end="")
                return 0
        except Exception as exc:
            last_err = exc
            time.sleep(0.1)
    print(f"SOCKS5 probe failed: {last_err}", file=sys.stderr)
    return 1


def cmd_mock_github_releases(args: argparse.Namespace) -> int:
    zip_path = Path(args.zip_path) if args.zip_path else None
    state = {
        "tag": args.tag,
        "zip_path": zip_path,
    }

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path.startswith("/repos/") and self.path.endswith("/releases/latest"):
                zpath = state["zip_path"]
                assets = []
                if zpath and zpath.exists():
                    host_header = self.headers.get("Host") or f"127.0.0.1:{self.server.server_address[1]}"
                    assets.append({
                        "name": zpath.name,
                        "browser_download_url": f"http://{host_header}/assets/{zpath.name}",
                        "size": zpath.stat().st_size,
                    })
                payload = json.dumps({
                    "tag_name": state["tag"],
                    "name": f"TermFlow {state['tag']}",
                    "body": "Mock release notes",
                    "html_url": "http://127.0.0.1/release",
                    "published_at": "2026-12-03T00:00:00Z",
                    "assets": assets,
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return

            if self.path.startswith("/assets/") and state["zip_path"] and state["zip_path"].exists():
                data = state["zip_path"].read_bytes()
                self.send_response(200)
                self.send_header("Content-Type", "application/zip")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return

            self.send_response(404)
            self.end_headers()

        def log_message(self, format: str, *fmt_args) -> None:
            pass

    class ReusableHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True

    server = ReusableHTTPServer(("127.0.0.1", 0), Handler)
    server.timeout = 0.1
    port = server.server_address[1]
    _write_ready(args.ready_file, {
        "service": "mock-github-releases",
        "host": "127.0.0.1",
        "port": port,
        "latest_url": f"http://127.0.0.1:{port}/repos/shenxianmq/TermFlow/releases/latest",
        "tag": args.tag,
        "pid": os.getpid(),
    })

    stop_event = threading.Event()

    def _stop(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    try:
        while not stop_event.is_set():
            server.handle_request()
    finally:
        server.server_close()
    return 0


def cmd_mock_pam_ssh(args: argparse.Namespace) -> int:
    """
    Simulates an OpenSSH server requesting a bare 'Password:' PAM keyboard-interactive
    challenge via SSH_ASKPASS.
    If SSH_ASKPASS is set, invokes it with prompt 'Password:' (matching SSHLaunchBuilder's
    askpass.sh contract) and checks against --expected-password.
    """
    askpass = os.environ.get("SSH_ASKPASS", "")
    if not askpass or not os.path.exists(askpass):
        sys.stdout.write("Permission denied (publickey,keyboard-interactive).\r\n")
        sys.stdout.flush()
        return 255

    mode = os.stat(askpass).st_mode & 0o777
    if mode != 0o700:
        sys.stdout.write(f"Insecure askpass permissions: {oct(mode)}\r\n")
        sys.stdout.flush()
        return 255

    prompt_text = args.prompt_text
    res = subprocess.run([askpass, prompt_text], capture_output=True, text=True, check=False)
    supplied = res.stdout.rstrip("\r\n")
    if supplied != args.expected_password:
        sys.stdout.write("Password:\r\nPermission denied, please try again.\r\n")
        sys.stdout.flush()
        return 255

    # Auth succeeded; touch sentinel if requested via LocalCommand arg or env
    sentinel = os.environ.get("MOCK_PAM_SENTINEL", "")
    if sentinel:
        Path(sentinel).touch()

    sys.stdout.write("mock-pam@127.0.0.1:~$ ")
    sys.stdout.flush()
    while True:
        line = sys.stdin.readline()
        if not line:
            break
        cmd = line.strip()
        if cmd in ("exit", "logout"):
            break
        if cmd:
            sys.stdout.write(f"pam-exec:{cmd}\r\n")
        sys.stdout.write("mock-pam@127.0.0.1:~$ ")
        sys.stdout.flush()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="TermFlow E2E Mock Responders")
    sub = parser.add_subparsers(dest="command", required=True)

    p_http = sub.add_parser("http-echo")
    p_http.add_argument("--token", default="termflow-http-ok")
    p_http.add_argument("--ready-file", default=None)
    p_http.set_defaults(func=cmd_http_echo)

    p_tcp = sub.add_parser("tcp-echo")
    p_tcp.add_argument("--ready-file", default=None)
    p_tcp.set_defaults(func=cmd_tcp_echo)

    p_stall = sub.add_parser("tcp-stall")
    p_stall.add_argument("--ready-file", default=None)
    p_stall.set_defaults(func=cmd_tcp_stall)

    p_socks = sub.add_parser("socks5-probe")
    p_socks.add_argument("--socks-port", type=int, required=True)
    p_socks.add_argument("--target-host", default="127.0.0.1")
    p_socks.add_argument("--target-port", type=int, required=True)
    p_socks.add_argument("--path", default="/")
    p_socks.add_argument("--expected", default="")
    p_socks.add_argument("--timeout", type=float, default=6.0)
    p_socks.set_defaults(func=cmd_socks5_probe)

    p_gh = sub.add_parser("mock-github-releases")
    p_gh.add_argument("--tag", default="v9.9.9")
    p_gh.add_argument("--zip-path", default=None)
    p_gh.add_argument("--ready-file", default=None)
    p_gh.set_defaults(func=cmd_mock_github_releases)

    p_pam = sub.add_parser("mock-pam-ssh")
    p_pam.add_argument("--expected-password", required=True)
    p_pam.add_argument("--prompt-text", default="Password:")
    p_pam.set_defaults(func=cmd_mock_pam_ssh)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
