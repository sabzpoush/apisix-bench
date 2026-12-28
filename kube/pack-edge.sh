#!/usr/bin/env bash
# Workstation helper: builds the folder that dev/put-edge-secret.py packs into KUBE_EDGE_1..n.
#   bash kube/pack-edge.sh <checkout-of-the-kubernetes-repo> <checkout-of-the-swarm-repo> <empty-output-folder>
# Both sides come from origin/develop with `git archive`, never from the working tree.
set -euo pipefail
K="${1:?}"; P="${2:?}"; OUT="${3:?}"
mkdir -p "$OUT"
[ -z "$(ls -A "$OUT")" ] || { echo "$OUT is not empty" >&2; exit 1; }
SWARM="$(mktemp -d)"
take() { git -C "$1" -c core.autocrlf=false archive origin/develop -- "${@:3}" | tar x -C "$2" "${SKIP[@]}"; }

# Left out: what the test does not need (docs, secret-operator files, firewall, CDN sync, other route scripts).
SKIP=(--exclude='*.md' --exclude='external-secrets' --exclude='systemd' --exclude='values.yaml'
  --exclude='apply-origin-firewall.sh' --exclude='bootstrap-db-bridge-grpc.sh' --exclude='db-bridge*'
  --exclude='sync-arvan*' --exclude='sync-limit*' --exclude='test-*.sh')
mkdir -p "$OUT/kube" "$OUT/pie-waf/script"
take "$K" "$OUT/kube" cluster/kustomization.yaml cluster/namespaces.yaml cluster/priorityclasses.yaml \
  cluster/storageclasses.yaml cluster/rke2 stacks.yml stacks/apisix stacks/gateway-valkey stacks/cert-manager \
  scripts/bootstrap-secrets.sh scripts/deploy.sh scripts/gen-apisix-admin-tls.sh scripts/gen-etcd-pki.sh \
  scripts/gen-password.sh scripts/gen-stack-ca.sh scripts/sync-letsencrypt.sh
take "$P" "$SWARM" stacks/apisix
cp -r "$SWARM/stacks/apisix/waf" "$OUT/pie-waf/waf"
cp "$SWARM/stacks/apisix/script/bootstrap-waf-security.sh" "$OUT/pie-waf/script/"
awk '$1 == "image:" && $2 ~ /\/apisix:/ {print $2; exit}' "$SWARM/stacks/apisix/docker-swarm.yml" > "$OUT/pie-waf/image"
{
  echo "KUBE_COMMIT=$(git -C "$K" rev-parse --short origin/develop)"
  echo "PIE_COMMIT=$(git -C "$P" rev-parse --short origin/develop)"
  echo "API_HOST=$(sed -n 's/^API_HOST_PRODUCTION=//p' "$OUT/kube/stacks/apisix/routes/routes.env.example")"
  echo "NODE_LABELS=\"$(grep -rhoE '[a-z]+\.io/(tier|edge): *"?[a-z]+"?' "$OUT/kube/stacks" --include='*.yaml' | tr -d '" ' | tr ':' '=' | sort -u | tr '\n' ' ')\""
} > "$OUT/bench.env"
[ -s "$OUT/pie-waf/image" ] && ! grep -qE '=$|=""$' "$OUT/bench.env" || { echo "incomplete: check bench.env and image" >&2; exit 1; }
echo "$(find "$OUT" -type f | wc -l) files"
