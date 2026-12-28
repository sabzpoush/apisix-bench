#!/usr/bin/env python3
"""Shared load test. Usage: bench.py <pie|kube> <variant>   (called by bench.sh)

Scenarios: WAF off / detection / blocking x GET / POST on the published TLS port, at rising
connection counts, REPEATS times in rotated order. CPU use of the gateway comes from its cgroup.
"""
import json, os, re, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
platform, variant = sys.argv[1], sys.argv[2]
script = ROOT / platform / "platform.sh"
# With the WAF on the gateway answers hundreds, not thousands, of requests per second: 64 connections
# already saturate it, and at 256 wrk spins on unfinished TLS handshakes and steals the gateway's CPU.
CONNS = [int(c) for c in os.getenv("CONNS", "16,64,256").split(",")]
WAF_CONNS = [int(c) for c in os.getenv("WAF_CONNS", "8,32,64").split(",")]
DURATION, WARMUP = int(os.getenv("DURATION", "20")), int(os.getenv("WARMUP", "8"))
REPEATS = int(os.getenv("REPEATS", "3"))
MODES = os.getenv("MODES", "off,detection,blocking").split(",")


def sh(*a, **kw):
    return subprocess.run(a, check=True, text=True, **kw)


def platform_env():
    out = sh("bash", str(script), "env", stdout=subprocess.PIPE).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if re.match(r"^[A-Z_]+=", l))


def cpu(cg):
    stat = dict(l.split() for l in Path(cg, "cpu.stat").read_text().splitlines())
    return {k: int(stat.get(k, 0)) for k in ("usage_usec", "nr_periods", "nr_throttled")}


def host_cpu():
    v = [int(x) for x in Path("/proc/stat").read_text().splitlines()[0].split()[1:9]]
    return sum(v), v[3] + v[4], v[7]


def wrk(url, host, method, conns, seconds):
    env = dict(os.environ, BENCH_HOST=host, BENCH_METHOD=method)
    r = subprocess.run(["taskset", "-c", "2,3", "wrk", "-t2", f"-c{conns}", f"-d{seconds}s", "--timeout", "10s",
                        "-s", str(ROOT / "common/load.lua"), url], env=env, text=True, capture_output=True)
    m = re.search(r"^BENCHJSON (.*)$", r.stdout, re.M)
    if not m:
        raise SystemExit(f"wrk failed: {r.stdout[-800:]}\n{r.stderr[-800:]}")
    return json.loads(m.group(1))


def measure(e, target, method, conns):
    url = e[target] + e["GET_PATH" if method == "GET" else "POST_PATH"]
    cg = e["APISIX_CGROUP"]
    kids0 = os.times()
    c0, h0, t0 = cpu(cg), host_cpu(), time.time()
    r = wrk(url, e["TARGET_HOST"], method, conns, DURATION)
    c1, h1, dt = cpu(cg), host_cpu(), time.time() - t0
    used = (c1["usage_usec"] - c0["usage_usec"]) / 1e6
    r["gateway_cpus"] = round(used / dt, 2)
    r["requests_per_cpu_second"] = round(r["requests"] / used, 1) if used else None
    r["throttled_pct"] = round(100 * (c1["nr_throttled"] - c0["nr_throttled"]) / max(1, c1["nr_periods"] - c0["nr_periods"]), 1)
    kids1 = os.times()
    r["load_generator_cpus"] = round((kids1.children_user + kids1.children_system - kids0.children_user - kids0.children_system) / dt, 2)
    total = max(1, h1[0] - h0[0])
    r["host_busy_pct"] = round(100 * (1 - (h1[1] - h0[1]) / total), 1)
    r["host_steal_pct"] = round(100 * (h1[2] - h0[2]) / total, 2)
    r["gateway_mem_mb"] = int(Path(cg, "memory.current").read_text()) // 2**20
    return r


def host_ref(e):
    """Speed of this machine without the gateway: AES/RSA and the backend alone."""
    ssl = sh("openssl", "speed", "-seconds", "3", "-multi", "4", "rsa2048", capture_output=True).stdout
    up = wrk(e["UPSTREAM_DIRECT"] + "/", "ref", "GET", 64, 10)
    m = re.search(r"rsa\s+2048 bits.*", ssl)
    return {"cpu": re.search(r"model name\s*: (.*)", Path("/proc/cpuinfo").read_text()).group(1),
            "cpus": os.cpu_count(), "openssl_rsa2048": m.group(0) if m else None, "backend_alone_rps": up["rps"]}


e = platform_env()
result = {"platform": platform, "variant": variant, "duration_s": DURATION, "repeats": REPEATS,
          "run_id": os.getenv("GITHUB_RUN_ID"), "started": time.strftime("%FT%TZ", time.gmtime()),
          "host": host_ref(e), "samples": []}
print("host:", json.dumps(result["host"]), flush=True)
for rep in range(REPEATS):
    for mode in MODES[rep % len(MODES):] + MODES[:rep % len(MODES)]:
        sh("bash", str(script), "waf", mode)
        e = platform_env()
        conns_list = CONNS if mode == "off" else WAF_CONNS
        for target, method, conns in ([("TARGET_LB", m, c) for m in ("GET", "POST") for c in conns_list]
                                      + [("TARGET_DIRECT", "GET", 64)]):
            if conns == conns_list[0] or target == "TARGET_DIRECT":
                wrk(e[target] + e["GET_PATH" if method == "GET" else "POST_PATH"], e["TARGET_HOST"], method, 64, WARMUP)
            r = dict(rep=rep, waf=mode, target=target, method=method, conns=conns, **measure(e, target, method, conns))
            result["samples"].append(r)
            print(f"{rep} waf={mode:9} {target:13} {method:4} c={conns:<4} rps={r['rps']:>8} p50={r['p50_ms']} p99={r['p99_ms']} "
                  f"cpu={r['gateway_cpus']} req/cpu-s={r['requests_per_cpu_second']} bad={r['non_2xx']}+{r['socket_errors']}+{r['timeouts']} "
                  f"host={r['host_busy_pct']}% wrk={r['load_generator_cpus']}", flush=True)
(ROOT / "results").mkdir(exist_ok=True)
(ROOT / "results" / f"{platform}-{variant}.json").write_text(json.dumps(result, indent=1))
