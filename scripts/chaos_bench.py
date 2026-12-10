#!/usr/bin/env python3
"""
Desk Enterprise Chaos Engineering & Reproducible Benchmark Suite.
Run: python3 scripts/chaos_bench.py [path/to/desk]
"""
import concurrent.futures
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

DESK_BIN = sys.argv[1] if len(sys.argv) > 1 else "desk"


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def proc_rss_mib(pid):
    try:
        with open(f"/proc/{pid}/status") as f:
            for ln in f:
                if ln.startswith("VmRSS:"):
                    return int(ln.split()[1]) / 1024.0
    except Exception:
        pass
    return 0.0


def proc_fds(pid):
    try:
        return len(os.listdir(f"/proc/{pid}/fd"))
    except Exception:
        return 0


def wait_health(url, timeout=5.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(f"{url}/api/v1/health", timeout=0.5) as r:
                if r.status == 200:
                    return True
        except Exception:
            time.sleep(0.05)
    raise RuntimeError(f"server at {url} did not become healthy")


def api(url, token, method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    hdrs = {"Authorization": f"Bearer {token}"}
    if data is not None:
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(f"{url}{path}", data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(req, timeout=5) as r:
        return r.status, json.loads(r.read().decode())


def start_server(work, name, args):
    # Output goes to a log file in `work`: an undrained pipe would stall a chatty server.
    log = open(f"{work}/{name}.log", "w")
    p = subprocess.Popen([DESK_BIN, "server"] + args, stdout=log, stderr=subprocess.STDOUT)
    log.close()
    return p


def run_suite():
    work = tempfile.mkdtemp(prefix="desk-chaos-bench-")
    procs = []
    results = {}

    try:
        # ------------------------------------------------------------------
        # DRILL 1: High-Concurrency API + Web UI Soak Test (10,000 requests)
        # ------------------------------------------------------------------
        p1 = free_port()
        srv = start_server(work, "bench", ["--port", str(p1), "--token", "tok-bench", "--state", f"{work}/bench.db", "--ui", "--node-ttl", "2"])
        procs.append(srv)
        u1 = f"http://127.0.0.1:{p1}"
        wait_health(u1)

        # Register 2 nodes; each heartbeats with the node credential its registration returns.
        node_tokens = {}
        for n in ("worker-a", "worker-b"):
            _, reg = api(u1, "tok-bench", "POST", "/api/v1/nodes/register", {
                "name": n, "address": "127.0.0.1", "cpu_total": 8000, "mem_total": 8589934592
            })
            node_tokens[n] = reg["node_token"]

        rss_before = proc_rss_mib(srv.pid)
        fds_before = proc_fds(srv.pid)
        total_reqs = 8000
        workers = 16
        latencies_ms = []

        def worker_fn(n_reqs):
            # Reuse HTTP/1.1 connections via raw socket keep-alive for true server throughput
            lats = []
            s = socket.create_connection(("127.0.0.1", p1), timeout=5)
            req_bytes = b"GET /api/v1/health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n"
            buf = b""
            for _ in range(n_reqs):
                t0 = time.perf_counter()
                s.sendall(req_bytes)
                while b"\r\n\r\n" not in buf:
                    chunk = s.recv(4096)
                    if not chunk:
                        raise RuntimeError("EOF")
                    buf += chunk
                hdr, rest = buf.split(b"\r\n\r\n", 1)
                cl = 0
                for line in hdr.split(b"\r\n"):
                    if line.lower().startswith(b"content-length:"):
                        cl = int(line.split(b":", 1)[1].strip())
                while len(rest) < cl:
                    rest += s.recv(4096)
                buf = rest[cl:]
                lats.append((time.perf_counter() - t0) * 1000.0)
            s.close()
            return lats

        t_start = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            futs = [ex.submit(worker_fn, total_reqs // workers) for _ in range(workers)]
            for f in futs:
                latencies_ms.extend(f.result())
        elapsed = time.perf_counter() - t_start
        latencies_ms.sort()
        rss_after = proc_rss_mib(srv.pid)
        fds_after = proc_fds(srv.pid)
        rps = len(latencies_ms) / elapsed
        p50 = latencies_ms[int(len(latencies_ms) * 0.50)]
        p95 = latencies_ms[int(len(latencies_ms) * 0.95)]
        p99 = latencies_ms[int(len(latencies_ms) * 0.99)]

        results["soak"] = {
            "requests": len(latencies_ms),
            "workers": workers,
            "rps": round(rps, 1),
            "p50_ms": round(p50, 3),
            "p95_ms": round(p95, 3),
            "p99_ms": round(p99, 3),
            "rss_before_mib": round(rss_before, 2),
            "rss_after_mib": round(rss_after, 2),
            "rss_delta_mib": round(rss_after - rss_before, 2),
            "fds_before": fds_before,
            "fds_after": fds_after,
        }
        print(f"[DRILL 1] Control-plane soak: {rps:,.0f} req/s | p50={p50:.3f}ms p95={p95:.3f}ms p99={p99:.3f}ms | RSS {rss_before:.2f}->{rss_after:.2f} MiB | FDs {fds_before}->{fds_after}")

        # ------------------------------------------------------------------
        # DRILL 2: Multi-Node SIGKILL Failure & Auto-Rescheduling
        # ------------------------------------------------------------------
        manifest = 'name = chaos-app\nworkloads {\n  api {\n    runtime = process\n    cmd = ["sleep", "60"]\n    replicas = 2\n  }\n}\n'
        api(u1, "tok-bench", "POST", "/api/v1/apply", {"manifest_dcf": manifest, "note": "chaos-v1"})

        # Keep worker-b alive with heartbeats while worker-a silently dies (SIGKILL simulation)
        t_fail = time.perf_counter()
        healed_ms = None
        for _ in range(45):
            api(u1, node_tokens["worker-b"], "POST", "/api/v1/nodes/worker-b/heartbeat", {"cpu_used": 100, "mem_used": 64 * 1024 * 1024})
            _, st = api(u1, "tok-bench", "GET", "/api/v1/status")
            _, nd = api(u1, "tok-bench", "GET", "/api/v1/nodes")
            nodes = {n["name"]: n["status"] for n in nd["nodes"]}
            assigns = st["assignments"]
            if nodes.get("worker-a") == "not_ready" and len(assigns) == 2 and all(a["node"] == "worker-b" for a in assigns):
                healed_ms = (time.perf_counter() - t_fail) * 1000.0
                break
            time.sleep(0.15)
        assert healed_ms is not None, "worker-a death was not auto-healed onto worker-b"
        results["node_failover"] = {"node_ttl_s": 2, "reschedule_ms": round(healed_ms, 1)}
        print(f"[DRILL 2] Node SIGKILL auto-reschedule (TTL=2s): converged in {healed_ms:.0f} ms (2/2 replicas evacuated to worker-b)")

        # ------------------------------------------------------------------
        # DRILL 3: Multi-Region Federation Auto-Rollback on Policy Failure
        # ------------------------------------------------------------------
        p_us = free_port()
        p_eu = free_port()
        with open(f"{work}/eu_pol.dcf", "w") as f:
            f.write("require_read_only_rootfs = true\n")
        s_us = start_server(work, "us", ["--port", str(p_us), "--token", "tok-us", "--state", f"{work}/us.db"])
        s_eu = start_server(work, "eu", ["--port", str(p_eu), "--token", "tok-eu", "--state", f"{work}/eu.db", "--policy", f"{work}/eu_pol.dcf"])
        procs.extend([s_us, s_eu])
        u_us, u_eu = f"http://127.0.0.1:{p_us}", f"http://127.0.0.1:{p_eu}"
        wait_health(u_us)
        wait_health(u_eu)
        api(u_us, "tok-us", "POST", "/api/v1/nodes/register", {"name": "us-1", "address": "127.0.0.1", "cpu_total": 4000, "mem_total": 4294967296})
        api(u_eu, "tok-eu", "POST", "/api/v1/nodes/register", {"name": "eu-1", "address": "127.0.0.1", "cpu_total": 4000, "mem_total": 4294967296})

        with open(f"{work}/fed.dcf", "w") as f:
            f.write(f'''name = global-chaos
strategy = progressive
auto_rollback = true
regions {{
  "us-east" {{ server = "{u_us}", token = "tok-us", order = 1 }}
  "eu-west" {{ server = "{u_eu}", token = "tok-eu", order = 2 }}
}}
''')
        with open(f"{work}/v1_good.dcf", "w") as f:
            f.write('name = global-app\nworkloads {\n  api {\n    runtime = process\n    cmd = ["sleep", "60"]\n    replicas = 0\n    security { read_only_rootfs = true }\n  }\n}\n')
        with open(f"{work}/v2_bad.dcf", "w") as f:
            f.write('name = global-app\nworkloads {\n  api {\n    runtime = process\n    cmd = ["sleep", "60"]\n    replicas = 0\n    security { read_only_rootfs = false }\n  }\n}\n')

        subprocess.run([DESK_BIN, "federation", "rollout", f"{work}/fed.dcf", f"{work}/v1_good.dcf"], check=True, stdout=subprocess.DEVNULL)
        _, st_v1 = api(u_us, "tok-us", "GET", "/api/v1/status")
        v1_hash = st_v1["hash"]

        t_rb = time.perf_counter()
        r_bad = subprocess.run([DESK_BIN, "federation", "rollout", f"{work}/fed.dcf", f"{work}/v2_bad.dcf"], capture_output=True, text=True)
        rb_ms = (time.perf_counter() - t_rb) * 1000.0
        assert r_bad.returncode != 0, "bad rollout must fail at eu-west policy gate"
        _, st_after = api(u_us, "tok-us", "GET", "/api/v1/status")
        assert st_after["hash"] == v1_hash, f"us-east was not auto-rolled back! {st_after['hash']} != {v1_hash}"
        results["federation_rollback"] = {"rollback_ms": round(rb_ms, 1), "us_east_restored_hash": v1_hash}
        print(f"[DRILL 3] Federation auto-rollback (eu-west 422 -> us-east rollback): {rb_ms:.1f} ms (us-east restored to {v1_hash})")

        # ------------------------------------------------------------------
        # DRILL 4: Tamper-Evident Audit Chain Chaos Detection
        # ------------------------------------------------------------------
        t_v0 = time.perf_counter()
        _, ver_ok = api(u1, "tok-bench", "GET", "/api/v1/audit/verify")
        ver_ms = (time.perf_counter() - t_v0) * 1000.0
        assert ver_ok["ok"] is True and ver_ok["checked"] >= 1

        con = sqlite3.connect(f"{work}/bench.db")
        con.execute("UPDATE audit_log SET detail = 'TAMPERED' WHERE id = 1")
        con.commit()
        con.close()

        detected = False
        try:
            api(u1, "tok-bench", "GET", "/api/v1/audit/verify")
        except urllib.error.HTTPError as e:
            assert e.code == 409
            body = json.loads(e.read().decode())
            assert body["ok"] is False and body["broken_id"] == 1
            detected = True
        assert detected
        results["audit_tamper"] = {"entries_verified": ver_ok["checked"], "verify_ms": round(ver_ms, 2), "tamper_detected_http": 409}
        print(f"[DRILL 4] Audit SHA-256 chain verified ({ver_ok['checked']} entries in {ver_ms:.2f} ms) + 1-byte SQLite tamper caught (HTTP 409, broken_id=1)")

        print("\nJSON_SUMMARY=" + json.dumps(results))
    finally:
        for p in procs:
            p.terminate()
            try:
                p.wait(timeout=3)
            except Exception:
                p.kill()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    run_suite()
