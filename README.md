# apisix-bench

Load tests for the same API gateway (Apache APISIX with the Coraza WAF) on two platforms:

- `pie/`: Docker Swarm (`.github/workflows/pie.yml`)
- `kube/`: Kubernetes, RKE2 with Cilium (`.github/workflows/kube.yml`)

`common/` is the shared load test. Both sides run it unchanged, or the numbers cannot be compared.

The gateway configuration itself is not in this repository. The workflows unpack it from encrypted
Actions secrets with `common/unpack-edge.sh`; logs and artifacts must never contain it.

## Interface of `pie/platform.sh` and `kube/platform.sh`

| Command | Does |
|---|---|
| `up` | platform + gateway + stand-in backend, one gateway replica, routes loaded, no WAF, rate limit off |
| `waf off` / `waf detection` / `waf blocking` | switches the WAF on the tested route and waits until it is live |
| `env` | prints `TARGET_LB`, `TARGET_DIRECT`, `TARGET_HOST`, `GET_PATH`, `POST_PATH`, `APISIX_CGROUP`, `UPSTREAM_DIRECT` as `KEY=value` |
| `down` | removes everything, so the other platform can run on the same machine |

Then `common/bench.sh <pie|kube> <variant>` runs every scenario and writes `results/<platform>-<variant>.json`.
