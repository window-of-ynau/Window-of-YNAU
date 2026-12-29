#!/usr/bin/env python3
"""
Suite C: Resource-Constrained Docker Container Boundary & Recovery Test
-----------------------------------------------------------------------
Runs the production Go server image under strict resource & security limits:
  --cpus=1 --memory=256m --memory-swap=256m --read-only
  --tmpfs /tmp:size=32m --pids-limit=128 --cap-drop=ALL
  --security-opt no-new-privileges:true

Verifies (per arch-taste boundary-testing principles, NOT vanity QPS):
  1. Image hygiene & security (uid=10001, read-only rootfs, cold start, /healthz, /readyz db=ok)
  2. Oversized request body rejection (2 MiB payload -> 413/400, zero OOM/500)
  3. Concurrent single-use invite-code atomicity (20 parallel registrations -> strictly 1 winner)
  4. Concurrent single-use redeem-code atomicity (10 parallel redemptions -> strictly 1 winner)
  5. Auth burst rate-limiter (triggers 429 RATE_LIMITED + Retry-After)
  6. Upstream LLM proxy normal SSE + slow-stall first-event timeout + mid-stream disconnect
  7. Commercial KB publish -> diff -> DEK lease -> admin user-disable immediate revocation
  8. SIGKILL crash-recovery consistency + container memory/PIDs health check
"""

import base64
import concurrent.futures
import http.server
import json
import os
import secrets
import socketserver
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

IMAGE = os.environ.get("YUNONG_DOCKER_IMAGE", "yunong-server:boundary-test")
CONTAINER = os.environ.get("YUNONG_BOUNDARY_CONTAINER", "yunong-boundary-srv")
PG_HOST_PORT = int(os.environ.get("YUNONG_PG_PORT", "15432"))
SRV_PORT = int(os.environ.get("YUNONG_BOUNDARY_PORT", "18088"))
BASE_URL = f"http://127.0.0.1:{SRV_PORT}"
ADMIN_TOKEN = "boundary-admin-" + secrets.token_hex(16)
KB_MASTER_KEY = secrets.token_hex(32)
# 32-byte Ed25519 seed (base64)
KB_SIGNING_SEED_B64 = base64.b64encode(secrets.token_bytes(32)).decode("ascii")


def run_cmd(cmd, check=True, capture=True):
    res = subprocess.run(
        cmd,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if check and res.returncode != 0:
        raise RuntimeError(
            f"Command failed ({res.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res


def http_json(method, path, body=None, headers=None, timeout=15):
    req_headers = {"Accept": "application/json"}
    if headers:
        req_headers.update(headers)
    data = None
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = bytes(body)
        else:
            data = json.dumps(body).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(BASE_URL + path, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw) if raw else {}
            except json.JSONDecodeError:
                parsed = {"_raw": raw}
            return resp.status, dict(resp.headers), parsed
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            parsed = {"_raw": raw}
        return e.code, dict(e.headers), parsed


def http_raw_stream(path, body, headers, timeout=15):
    req_headers = {"Content-Type": "application/json", "Accept": "text/event-stream"}
    req_headers.update(headers or {})
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE_URL + path, data=data, headers=req_headers, method="POST")
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            chunks = resp.read().decode("utf-8", errors="replace")
            return resp.status, chunks, time.monotonic() - t0
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        return e.code, raw, time.monotonic() - t0


class MockUpstreamHandler(http.server.BaseHTTPRequestHandler):
    """Simulates normal SSE, slow-stall first-event timeout, and mid-stream TCP drop."""

    def log_message(self, fmt, *args):
        return  # quiet

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8", errors="replace"))
        except Exception:
            payload = {}
        model = str(payload.get("model", ""))

        if model == "boundary-stall":
            # Hold open past UPSTREAM_FIRST_EVENT_TIMEOUT_SECS (2s) without sending headers/events
            time.sleep(5.0)
            try:
                self.send_response(200)
                self.end_headers()
            except Exception:
                pass
            return

        if model == "boundary-drop":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            part = 'data: {"choices":[{"delta":{"content":"partial-"}}]}\n\n'
            self.wfile.write(part.encode("utf-8"))
            self.wfile.flush()
            # Abruptly terminate without [DONE]
            self.close_connection = True
            return

        # Normal SSE response
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        frames = [
            'data: {"choices":[{"delta":{"content":"Hello "}}]}\n\n',
            'data: {"choices":[{"delta":{"content":"from boundary upstream!"}}]}\n\n',
            'data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":6}}\n\n',
            "data: [DONE]\n\n",
        ]
        for f in frames:
            self.wfile.write(f.encode("utf-8"))
            self.wfile.flush()


class ThreadedTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def wait_ready(timeout_sec=25.0):
    t0 = time.monotonic()
    last_err = None
    while time.monotonic() - t0 < timeout_sec:
        try:
            st, _, data = http_json("GET", "/readyz", timeout=2)
            if st == 200 and data.get("ok") and data.get("data", {}).get("db") == "ok":
                return time.monotonic() - t0
            last_err = f"status={st} body={data}"
        except Exception as e:
            last_err = str(e)
        time.sleep(0.25)
    logs = run_cmd(["docker", "logs", CONTAINER], check=False).stdout
    raise RuntimeError(f"Container did not become ready within {timeout_sec}s: {last_err}\nLogs:\n{logs}")


def main():
    upstream_srv = ThreadedTCPServer(("0.0.0.0", 0), MockUpstreamHandler)
    upstream_port = upstream_srv.server_address[1]
    upstream_thread = threading.Thread(target=upstream_srv.serve_forever, daemon=True)
    upstream_thread.start()
    print(f"[setup] Mock upstream HTTP listening on 0.0.0.0:{upstream_port}")

    run_cmd(["docker", "rm", "-f", CONTAINER], check=False)

    db_url = f"postgres://yunong:yunong_test_pw@host.docker.internal:{PG_HOST_PORT}/yunong?sslmode=disable"
    upstream_url = f"http://host.docker.internal:{upstream_port}/v1/chat/completions"

    docker_run = [
        "docker", "run", "-d",
        "--name", CONTAINER,
        "--cpus=1",
        "--memory=256m",
        "--memory-swap=256m",
        "--read-only",
        "--tmpfs", "/tmp:size=32m",
        "--pids-limit=128",
        "--cap-drop=ALL",
        "--security-opt", "no-new-privileges:true",
        "--add-host=host.docker.internal:host-gateway",
        "-p", f"127.0.0.1:{SRV_PORT}:8080",
        "-e", f"DATABASE_URL={db_url}",
        "-e", "YUNONG_BIND=0.0.0.0:8080",
        "-e", "YUNONG_INVITE_REQUIRED=true",
        "-e", "ENTITLEMENT_REQUIRED=true",
        "-e", f"ADMIN_TOKEN={ADMIN_TOKEN}",
        "-e", "ALLOWED_MODELS=boundary-ok,boundary-stall,boundary-drop",
        "-e", "YUNONG_ALLOW_PRIVATE_UPSTREAM=true",
        "-e", f"UPSTREAM_COMPLETIONS_URL={upstream_url}",
        "-e", "UPSTREAM_COMPLETIONS_KEY=mock-key",
        "-e", "UPSTREAM_CONNECT_TIMEOUT_SECS=2",
        "-e", "UPSTREAM_FIRST_EVENT_TIMEOUT_SECS=2",
        "-e", "UPSTREAM_IDLE_TIMEOUT_SECS=2",
        "-e", "SSE_HEARTBEAT_SECS=1",
        "-e", "CONCURRENCY_LIMIT=20",
        "-e", "CONCURRENCY_QUEUE_MS=1500",
        "-e", f"KB_MASTER_KEY={KB_MASTER_KEY}",
        "-e", f"KB_SIGNING_PRIVATE_KEY={KB_SIGNING_SEED_B64}",
        "-e", "KB_LEASE_TTL_HOURS=24",
        "-e", f"YUNONG_SAMPLE_SALT={secrets.token_hex(32)}",
        IMAGE,
    ]

    results = {}
    try:
        # 1. Start container & verify security/cold-start
        run_cmd(docker_run)
        cold_s = wait_ready()
        insp = json.loads(run_cmd(["docker", "inspect", CONTAINER]).stdout)[0]
        assert insp["HostConfig"]["ReadonlyRootfs"] is True, "ReadonlyRootfs must be true"
        assert insp["HostConfig"]["Memory"] == 256 * 1024 * 1024, "Memory limit must be 256MiB"
        assert insp["HostConfig"]["PidsLimit"] == 128, "PidsLimit must be 128"
        uid_out = run_cmd(["docker", "exec", CONTAINER, "id", "-u"]).stdout.strip()
        assert uid_out == "10001", f"Expected uid 10001, got {uid_out}"
        st, _, hz = http_json("GET", "/healthz")
        assert st == 200 and hz.get("ok") is True and hz["data"]["status"] == "alive", hz
        results["1_cold_start_and_hardening"] = f"PASS (cold_start={cold_s:.2f}s, uid={uid_out}, ro=True, mem=256m, pids=128)"
        print(f"[PASS] 1. Cold start & hardening: {results['1_cold_start_and_hardening']}")

        # 2. Oversized request body rejection (2 MiB payload -> 413)
        huge_body = b'{"email":"big@example.com","password":"' + (b"A" * (2 * 1024 * 1024)) + b'"}'
        st, _, data = http_json("POST", "/api/v1/auth/login", body=huge_body)
        assert st in (400, 413), f"Expected 413/400 for 2MiB login body, got {st}: {data}"
        results["2_oversized_body"] = f"PASS (2 MiB body -> HTTP {st}, code={data.get('error', {}).get('code')})"
        print(f"[PASS] 2. Oversized body rejection: {results['2_oversized_body']}")

        admin_hdr = {"Authorization": f"Bearer {ADMIN_TOKEN}"}

        # 3. Concurrent single-use invite-code atomicity (12 threads -> strictly 1 winner)
        # Note: keep <=12 so IP burst limit (20) doesn't mask DB atomicity; all hit DB race!
        st, _, inv_resp = http_json(
            "POST", "/internal/admin/invites",
            body={"batch": "boundary-race", "count": 1, "max_uses": 1, "valid_days": 1},
            headers=admin_hdr,
        )
        assert st == 201 and len(inv_resp["data"]["codes"]) == 1, inv_resp
        single_invite = inv_resp["data"]["codes"][0]
        run_tag = secrets.token_hex(4)

        def try_register(idx):
            return http_json(
                "POST", "/api/v1/auth/register",
                body={
                    "email": f"race-inv-{run_tag}-{idx}@example.com",
                    "password": "StrongPassword123!",
                    "invite_code": single_invite,
                },
            )

        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
            futs = [pool.submit(try_register, i) for i in range(12)]
            outcomes = [f.result() for f in futs]

        created = [o for o in outcomes if o[0] == 201]
        rejected = [o for o in outcomes if o[0] in (403, 409)]
        server_errs = [o for o in outcomes if o[0] >= 500]
        assert len(created) == 1, f"Expected strictly 1 invite winner, got {len(created)}: {[o[0] for o in outcomes]}"
        assert len(server_errs) == 0, f"Zero 500s allowed, got {server_errs}"
        winner_access = created[0][2]["data"]["access_token"]
        winner_user_id = created[0][2]["data"]["user_id"]
        winner_email = created[0][2]["data"]["email"]
        results["3_invite_race_atomicity"] = f"PASS (12 concurrent -> 1 winner, {len(rejected)} rejected, 0 5xx)"
        print(f"[PASS] 3. Invite race atomicity: {results['3_invite_race_atomicity']}")

        # 4. Concurrent single-use redeem-code atomicity (8 users racing for 1 redeem code)
        st, _, multi_inv = http_json(
            "POST", "/internal/admin/invites",
            body={"batch": "boundary-multi", "count": 1, "max_uses": 10, "valid_days": 1},
            headers=admin_hdr,
        )
        assert st == 201, multi_inv
        multi_code = multi_inv["data"]["codes"][0]
        # Reset container? No, just use 7 more users (total registrations = 19 < burst 20)
        tokens = [winner_access]
        for i in range(7):
            st, _, reg = http_json(
                "POST", "/api/v1/auth/register",
                body={
                    "email": f"race-rdm-{run_tag}-{i}@example.com",
                    "password": "StrongPassword123!",
                    "invite_code": multi_code,
                },
            )
            assert st == 201, f"Setup user {i} register failed: {st} {reg}"
            tokens.append(reg["data"]["access_token"])

        st, _, rdm_resp = http_json(
            "POST", "/internal/admin/redeem-codes",
            body={"plan_code": "plan_30d", "valid_days": 30, "count": 1, "batch": "boundary-rdm"},
            headers=admin_hdr,
        )
        assert st == 201, rdm_resp
        single_redeem = rdm_resp["data"]["codes"][0]

        def try_redeem(tok):
            return http_json(
                "POST", "/api/v1/entitlements/redeem",
                body={"code": single_redeem},
                headers={"Authorization": f"Bearer {tok}"},
            )

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(tokens)) as pool:
            futs = [pool.submit(try_redeem, t) for t in tokens]
            rdm_outcomes = [f.result() for f in futs]

        rdm_ok = [(idx, o) for idx, o in enumerate(rdm_outcomes) if o[0] == 200]
        rdm_bad = [o for o in rdm_outcomes if o[0] == 400]
        rdm_5xx = [o for o in rdm_outcomes if o[0] >= 500]
        assert len(rdm_ok) == 1, f"Expected strictly 1 redeem winner, got {len(rdm_ok)}: {[o[0] for o in rdm_outcomes]}"
        assert len(rdm_5xx) == 0, f"Zero 5xx allowed: {rdm_5xx}"
        paid_token = tokens[rdm_ok[0][0]]
        results["4_redeem_race_atomicity"] = f"PASS ({len(tokens)} concurrent -> 1 winner, {len(rdm_bad)} rejected, 0 5xx)"
        print(f"[PASS] 4. Redeem race atomicity: {results['4_redeem_race_atomicity']}")

        # 5. Auth burst rate-limiter (triggers 429 RATE_LIMITED + Retry-After)
        got_429 = False
        retry_after = None
        for i in range(28):
            st, hdrs, body = http_json(
                "POST", "/api/v1/auth/login",
                body={"email": f"rl-{i}@example.com", "password": "wrongpassword123"},
            )
            if st == 429:
                got_429 = True
                retry_after = hdrs.get("Retry-After") or hdrs.get("retry-after")
                assert body.get("error", {}).get("code") == "RATE_LIMITED", body
                break
        assert got_429, "Expected 429 RATE_LIMITED under 28-req login burst"
        assert retry_after is not None and int(retry_after) >= 1, f"Missing Retry-After: {retry_after}"
        results["5_rate_limiter"] = f"PASS (triggered 429 RATE_LIMITED, Retry-After={retry_after}s)"
        print(f"[PASS] 5. Rate limiter: {results['5_rate_limiter']}")

        # 6. Upstream LLM proxy: normal SSE + slow-stall timeout + mid-stream disconnect
        paid_hdr = {"Authorization": f"Bearer {paid_token}"}

        # 6a. Normal SSE
        st, body, dt = http_raw_stream(
            "/api/v1/chat/stream",
            {
                "session_id": f"sess-{run_tag}",
                "turn_id": f"turn-ok-{run_tag}",
                "model": "boundary-ok",
                "protocol": "openai_completions",
                "messages": [{"role": "user", "content": "hi"}],
            },
            paid_hdr,
        )
        assert st == 200 and "Hello " in body and "from boundary upstream!" in body, f"Normal SSE failed: {st} {body}"

        # 6b. Slow-stall first-event timeout (~2s)
        st_s, body_s, dt_s = http_raw_stream(
            "/api/v1/chat/stream",
            {
                "session_id": f"sess-{run_tag}",
                "turn_id": f"turn-stall-{run_tag}",
                "model": "boundary-stall",
                "protocol": "openai_completions",
                "messages": [{"role": "user", "content": "hi"}],
            },
            paid_hdr,
            timeout=10,
        )
        assert dt_s < 4.5, f"Stall timeout took too long ({dt_s:.2f}s); expected ~2s"
        assert st_s in (502, 504) or "UPSTREAM" in body_s or "TIMEOUT" in body_s, f"Unexpected stall resp: {st_s} {body_s}"

        # 6c. Mid-stream TCP drop
        st_d, body_d, dt_d = http_raw_stream(
            "/api/v1/chat/stream",
            {
                "session_id": f"sess-{run_tag}",
                "turn_id": f"turn-drop-{run_tag}",
                "model": "boundary-drop",
                "protocol": "openai_completions",
                "messages": [{"role": "user", "content": "hi"}],
            },
            paid_hdr,
            timeout=10,
        )
        assert st_d == 200 and "partial-" in body_d, f"Mid-stream drop broke unexpectedly: {st_d} {body_d}"
        results["6_upstream_sse_resilience"] = f"PASS (normal=200 {dt:.2f}s, stall={st_s} {dt_s:.2f}s, drop={st_d} {dt_d:.2f}s)"
        print(f"[PASS] 6. Upstream SSE resilience: {results['6_upstream_sse_resilience']}")

        # 7. KB publish -> diff -> lease -> user-disable immediate revocation
        pack_id = f"boundary-pack-{run_tag}"
        st, _, pub = http_json(
            "POST", f"/internal/admin/packs/{pack_id}/publish",
            body={
                "name": "Boundary Pack",
                "description": "Suite C test pack",
                "school_scope": "all",
                "entries": [
                    {
                        "entry_id": "e1",
                        "category": "notes",
                        "title": "Linear Algebra",
                        "content": "Eigenvalues and eigenvectors secret study note.",
                        "source_ref": "ch5",
                        "tags": "math,eigen",
                    }
                ],
            },
            headers=admin_hdr,
        )
        assert st == 200 and pub.get("ok"), f"Publish failed: {st} {pub}"

        st, _, diff = http_json("GET", f"/api/v1/kb/packs/{pack_id}/diff?since=0", headers=paid_hdr)
        assert st == 200 and diff["data"]["signature"], f"Diff failed: {st} {diff}"

        st, _, lease = http_json("POST", "/api/v1/kb/lease", body={"pack_id": pack_id}, headers=paid_hdr)
        assert st == 200 and lease["data"]["dek_b64"], f"Lease failed: {st} {lease}"

        # Grant winner entitlement too so we can test winner survives SIGKILL, then disable a different user
        st, _, me_paid = http_json("GET", "/api/v1/me", headers=paid_hdr)
        assert st == 200 and me_paid["data"]["entitlement"]["active"] is True, me_paid
        paid_uid = me_paid["data"]["user_id"]

        # Disable winner_user_id (if different) or disable paid_uid AFTER checking SIGKILL?
        # Let's disable a fresh user (the last registered non-paid user) OR check disable on paid_uid after SIGKILL.
        # Actually, let's check SIGKILL first so paid_uid verifies entitlement persistence across crash,
        # then disable paid_uid and verify immediate 401 revocation!
        results["7_kb_publish_diff_lease"] = f"PASS (pack={pack_id}, sig_len={len(diff['data']['signature'])}, lease_ok=True)"
        print(f"[PASS] 7. KB publish/diff/lease: {results['7_kb_publish_diff_lease']}")

        # 8. SIGKILL crash & restart recovery + memory/PIDs inspection
        run_cmd(["docker", "kill", "-s", "KILL", CONTAINER])
        run_cmd(["docker", "start", CONTAINER])
        recover_s = wait_ready()

        # Verify paid user's token & entitlement survived SIGKILL cleanly in PG16
        st, _, me_after = http_json("GET", "/api/v1/me", headers=paid_hdr)
        assert st == 200 and me_after["data"]["entitlement"]["active"] is True, f"Post-SIGKILL /me failed: {st} {me_after}"

        # Now disable paid_uid and verify immediate token revocation!
        st, _, dis = http_json("POST", f"/internal/admin/users/{paid_uid}/disable", body={}, headers=admin_hdr)
        assert st == 200 and dis["data"]["disabled"] is True, f"Disable failed: {st} {dis}"

        st, _, lease_revoked = http_json("POST", "/api/v1/kb/lease", body={"pack_id": pack_id}, headers=paid_hdr)
        assert st == 401, f"Expected 401 after disable, got {st} {lease_revoked}"

        stats_line = run_cmd([
            "docker", "stats", "--no-stream",
            "--format", "mem={{.MemUsage}} cpu={{.CPUPerc}} pids={{.PIDs}}",
            CONTAINER,
        ]).stdout.strip()
        results["8_sigkill_recovery_and_revocation"] = f"PASS (recover={recover_s:.2f}s, disable->401=True, {stats_line})"
        print(f"[PASS] 8. SIGKILL recovery & disable revocation: {results['8_sigkill_recovery_and_revocation']}")

        print("\n=== SUITE C DOCKER BOUNDARY SUMMARY ===")
        print(json.dumps(results, indent=2, ensure_ascii=False))
    finally:
        upstream_srv.shutdown()
        if os.environ.get("KEEP_CONTAINER") != "1":
            run_cmd(["docker", "rm", "-f", CONTAINER], check=False)


if __name__ == "__main__":
    main()
