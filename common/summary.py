#!/usr/bin/env python3
"""Markdown table (median of the repeats) for one or more result files."""
import json, sys
from collections import defaultdict
from statistics import median

for path in sys.argv[1:]:
    d = json.load(open(path))
    print(f"\n### {d['platform']} / {d['variant']}\n\n{d['host']['cpu']}, {d['host']['cpus']} CPUs, "
          f"backend alone {d['host']['backend_alone_rps']} req/s, {d['repeats']} x {d['duration_s']} s\n")
    print("| WAF | Path | Method | Connections | Max req/s (median) | min-max | p50 ms | p99 ms | Gateway CPUs | Req per CPU-second | Failed |")
    print("|---|---|---|--:|--:|--:|--:|--:|--:|--:|--:|")
    g = defaultdict(list)
    for s in d["samples"]:
        g[s["waf"], s["target"], s["method"], s["conns"]].append(s)
    for (w, t, m, c), v in g.items():
        q = lambda k: median(x[k] or 0 for x in v)
        bad = sum(x["non_2xx"] + x["socket_errors"] + x["timeouts"] for x in v)
        r = [x["rps"] for x in v]
        print(f"| {w} | {'published TLS' if t == 'TARGET_LB' else 'direct HTTP'} | {m} | {c} | {q('rps'):.0f} | {min(r):.0f}-{max(r):.0f} | "
              f"{q('p50_ms'):.1f} | {q('p99_ms'):.1f} | {q('gateway_cpus'):.2f} | {q('requests_per_cpu_second'):.0f} | {bad} |")
