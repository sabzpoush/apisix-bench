#!/usr/bin/env bash
# Rebuilds the gateway files from the chunked Actions secrets EDGE_1..EDGE_9 into ./edge.
#   EDGE_1=... EDGE_2=... bash common/unpack-edge.sh
set -euo pipefail
cd "$(dirname "$0")/.."
[ -n "${EDGE_1:-}" ] || { echo "EDGE_1 is empty: the Actions secrets are missing" >&2; exit 1; }
rm -rf edge && mkdir edge
printf '%s' "${EDGE_1:-}${EDGE_2:-}${EDGE_3:-}${EDGE_4:-}${EDGE_5:-}${EDGE_6:-}${EDGE_7:-}${EDGE_8:-}${EDGE_9:-}" |
  base64 -d | xz -d | tar x -C edge
echo "edge files unpacked: $(find edge -type f | wc -l)"
