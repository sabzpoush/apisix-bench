#!/usr/bin/env bash
# common/bench.sh <pie|kube> <variant>: runs the shared load test and prints the summary table.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v wrk >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq wrk; }
ulimit -n 65536 2>/dev/null || true
sudo -E env "PATH=$PATH" python3 common/bench.py "$1" "$2"
python3 common/summary.py "results/$1-$2.json" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
