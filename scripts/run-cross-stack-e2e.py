#!/usr/bin/env python3
"""
Suite A Runner: Real Cross-Stack Dart <-> Live Go Server + PG16 E2E.
Builds real `yunong-server` and `admin-cli`, starts a mock OpenAI SSE upstream,
boots `yunong-server` against PostgreSQL 16, and drives
`flutter test test/v2_cross_stack_e2e_test.dart` end-to-end.
"""

import http.server
import json
import os
import re
import secrets
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER_DIR = ROOT / "server"
APP_DIR = ROOT / "app"
DB_URL = os.environ.get(
    "DATABASE_URL",
    "postgres://yunong:yunong_test_pw@127.0.0.1:15432/yunong?sslmode=disable",
)


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class MockOpenAIHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length > 0:
            self.rfile.read(length)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for frame in (
            'data: {"choices":[{"delta":{"content":"Cross-stack "}}]}\n\n',
            'data: {"choices":[{"delta":{"content":"SSE verified!"}}]}\n\n',
            'data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":4}}\n\n',
            "data: [DONE]\n\n",
        ):
            self.wfile.write(frame.encode("utf-8"))
            self.wfile.flush()


class ThreadedServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main():
    exe_ext = ".exe" if os.name == "nt" else ""
    with tempfile.TemporaryDirectory(prefix="yunong_e2e_bin_") as tmpdir:
        srv_bin = Path(tmpdir) / f"yunong-server{exe_ext}"
        cli_bin = Path(tmpdir) / f"admin-cli{exe_ext}"

        print("[suite-a] Building Go server & admin-cli...")
        subprocess.run(["go", "build", "-o", str(srv_bin), "./cmd/server"], cwd=SERVER_DIR, check=True)
        subprocess.run(["go", "build", "-o", str(cli_bin), "./cmd/admin-cli"], cwd=SERVER_DIR, check=True)

        keygen_out = subprocess.check_output([str(cli_bin), "keygen"], text=True, encoding="utf-8")
        m_master = re.search(r"KB_MASTER_KEY=([0-9a-fA-F]+)", keygen_out)
        m_priv = re.search(r"KB_SIGNING_PRIVATE_KEY=([A-Za-z0-9+/=_-]+)", keygen_out)
        m_pub = re.search(r"KB_SIGNING_PUBLIC_KEY=([A-Za-z0-9+/=_-]+)", keygen_out)
        if not (m_master and m_priv and m_pub):
            raise RuntimeError(f"Failed to parse admin-cli keygen output:\n{keygen_out}")

        upstream = ThreadedServer(("127.0.0.1", 0), MockOpenAIHandler)
        upstream_port = upstream.server_address[1]
        threading.Thread(target=upstream.serve_forever, daemon=True).start()

        srv_port = pick_free_port()
        admin_token = "e2e-admin-" + secrets.token_hex(16)
        srv_env = os.environ.copy()
        srv_env.update({
            "DATABASE_URL": DB_URL,
            "YUNONG_BIND": f"127.0.0.1:{srv_port}",
            "YUNONG_INVITE_REQUIRED": "true",
            "ENTITLEMENT_REQUIRED": "true",
            "ADMIN_TOKEN": admin_token,
            "ALLOWED_MODELS": "e2e-mock-model",
            "YUNONG_ALLOW_PRIVATE_UPSTREAM": "true",
            "UPSTREAM_COMPLETIONS_URL": f"http://127.0.0.1:{upstream_port}/v1/chat/completions",
            "UPSTREAM_COMPLETIONS_KEY": "e2e-mock-key",
            "KB_MASTER_KEY": m_master.group(1),
            "KB_SIGNING_PRIVATE_KEY": m_priv.group(1),
            "KB_LEASE_TTL_HOURS": "24",
            "YUNONG_SAMPLE_SALT": secrets.token_hex(32),
        })

        srv_log_path = Path(tmpdir) / "yunong-server.log"
        srv_log_file = open(srv_log_path, "w+", encoding="utf-8", errors="replace")
        print(f"[suite-a] Starting yunong-server on 127.0.0.1:{srv_port}...")
        proc = subprocess.Popen(
            [str(srv_bin)],
            env=srv_env,
            stdout=srv_log_file,
            stderr=subprocess.STDOUT,
        )
        try:
            ready = False
            for _ in range(40):
                if proc.poll() is not None:
                    srv_log_file.flush()
                    out = srv_log_path.read_text(encoding="utf-8", errors="replace")
                    raise RuntimeError(f"yunong-server exited early ({proc.returncode}):\n{out}")
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{srv_port}/readyz", timeout=2) as r:
                        d = json.loads(r.read().decode("utf-8"))
                        if r.status == 200 and d.get("data", {}).get("db") == "ok":
                            ready = True
                            break
                except Exception:
                    time.sleep(0.25)
            if not ready:
                srv_log_file.flush()
                out = srv_log_path.read_text(encoding="utf-8", errors="replace")
                raise RuntimeError(f"yunong-server failed to reach /readyz db=ok:\n{out}")

            print("[suite-a] Server ready! Running Flutter cross-stack E2E test...")
            test_env = os.environ.copy()
            test_env.update({
                "YUNONG_E2E_SERVER_URL": f"http://127.0.0.1:{srv_port}",
                "YUNONG_E2E_ADMIN_TOKEN": admin_token,
                "YUNONG_E2E_KB_PUBKEY": m_pub.group(1),
                "YUNONG_E2E_MODEL": "e2e-mock-model",
            })
            flutter_exe = "flutter.bat" if os.name == "nt" else "flutter"
            res = subprocess.run(
                [flutter_exe, "test", "test/v2_cross_stack_e2e_test.dart"],
                cwd=APP_DIR,
                env=test_env,
            )
            if res.returncode != 0:
                srv_log_file.flush()
                print("=== SERVER LOGS ===")
                print(srv_log_path.read_text(encoding="utf-8", errors="replace"))
                sys.exit(res.returncode)
            print("[suite-a] CROSS-STACK E2E PASSED 100%!")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
            srv_log_file.close()
            upstream.shutdown()


if __name__ == "__main__":
    main()
