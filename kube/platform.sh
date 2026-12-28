#!/usr/bin/env bash
# Kubernetes side of the benchmark: single-node RKE2 with Cilium and the repo's own gateway stack.
#   kube/platform.sh up | waf <off|detection|blocking> | env | check | diagnose | down
# KUBE_VARIANT=develop (default): the stack as its repo ships it.
# KUBE_VARIANT=pie-waf: same stack with the Swarm side's gateway image, WAF rules and WAF script.
# Needs the unpacked edge files (common/unpack-edge.sh) in EDGE_DIR. Nothing of them is printed:
# the stack's scripts write to $LOG, and only masked lines are shown when a step fails.
# For throwaway CI runners only: `up` installs RKE2 on this machine, `down` removes it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EDGE_DIR="${EDGE_DIR:-$ROOT/edge}"
WORK=/tmp/apisix-bench-kube
VARIANT="${KUBE_VARIANT:-develop}"
RKE2_VERSION="${RKE2_VERSION:-v1.37.4+rke2r1}"
LOCAL_PATH_VERSION="${LOCAL_PATH_VERSION:-v0.0.39}"
JQ_SHA256=020468de7539ce70ef1bceaf7cde2e8c4f2ca6c3afb84642aabc5c97d9fc2a0d
WORKERS=2 CPUS=2 MEMORY=3Gi
GET_PATH='/catalog/api/products?page=2&limit=24&sort=price_desc&brand=sample'
POST_PATH='/catalog/api/products/bulk'
SQLI='/catalog/api/products?id=1%27%20OR%20%271%27%3D%271%27%20--%20'
XSS='/catalog/api/products?q=%3Cscript%3Ealert(1)%3C/script%3E'

export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH="$WORK/bin:/var/lib/rancher/rke2/bin:$PATH"
KP="$WORK/kube" AX="$WORK/kube/stacks/apisix" LOG="$WORK/log"
if [ "$(id -u)" = 0 ]; then SUDO=""; else SUDO="sudo"; fi
# shellcheck disable=SC1091
[ ! -f "$WORK/bench.env" ] || . "$WORK/bench.env"

say() { printf '[%s] %s\n' "$(date +%T)" "$*" >&2; }
mask() { sed -E 's/([A-Za-z0-9_-]+\.)+(com|ir|net|org|local|io)\b/<host>/g; s/[0-9]{1,3}(\.[0-9]{1,3}){3}(\/[0-9]+)?/<ip>/g' | cut -c1-220; }
# quiet <name> <command...>: output goes to a file; on failure only the error lines are shown, masked
quiet() {
  local name="$1" rc=0; shift
  if [ "$(type -t "$1")" = function ]; then
    # A function called in an "||" list ignores `set -e`; a subshell started this way does not.
    set +e; (set -e; "$@") >"$LOG/$name.txt" 2>&1 </dev/null; rc=$?; set -e
  else
    "$@" >"$LOG/$name.txt" 2>&1 </dev/null || rc=$?
  fi
  [ "$rc" != 0 ] || { say "ok    $name"; return 0; }
  say "FAILED $name (exit $rc)"
  { grep -iE 'error|fail|timed out|denied|refused|not found|missing' "$LOG/$name.txt" || tail -n 5 "$LOG/$name.txt"; } | tail -n 12 | mask >&2
  return "$rc"
}
pod() { kubectl -n "$1" get pod -l "$2" --field-selector=status.phase=Running -o jsonpath="{.items[0]$3}"; }
apisix_pod() { pod apisix app.kubernetes.io/name=apisix "$1"; }
must_sed() {   # must_sed <file> <fixed text expected once> <sed expression>
  [ "$(grep -cF -- "$2" "$1")" = 1 ] || { say "the stack changed: expected text not found exactly once in $(basename "$1")"; exit 1; }
  sed -i "$3" "$1"
}
run_script() { bash "$AX/script/kube-run.sh" "$@"; }

install_jq() {   # the stack's WAF script does not parse with jq 1.7 (Ubuntu 24.04); the servers' Ubuntu 26.04 has 1.8
  mkdir -p "$WORK/bin"
  curl -sfL --retry 5 -o "$WORK/bin/jq" https://github.com/jqlang/jq/releases/download/jq-1.8.1/jq-linux-amd64
  echo "$JQ_SHA256  $WORK/bin/jq" | sha256sum -c -
  chmod +x "$WORK/bin/jq"
}

install_rke2() {
  local w _
  $SUDO swapoff -a
  $SUDO mkdir -p /etc/rancher/rke2 /var/lib/rancher/rke2/server/manifests
  # The server's config without its host names and reservations (a runner has 4 CPUs).
  sed -e '/^tls-san:/,/^[^ ]/{/^tls-san:/d;/^  - /d}' -e '/audit/d' -e '/kube-reserved=\|system-reserved=/d' \
    -e 's/^write-kubeconfig-mode:.*/write-kubeconfig-mode: "0644"/' "$KP/cluster/rke2/config.yaml.example" \
    | $SUDO tee /etc/rancher/rke2/config.yaml >/dev/null
  $SUDO cp "$KP"/cluster/rke2/manifests/*.yaml /var/lib/rancher/rke2/server/manifests/
  curl -sfL --retry 5 --retry-delay 5 https://get.rke2.io -o "$WORK/rke2-install.sh"
  $SUDO env INSTALL_RKE2_VERSION="$RKE2_VERSION" INSTALL_RKE2_TYPE=server sh "$WORK/rke2-install.sh"
  $SUDO systemctl enable rke2-server.service
  $SUDO timeout 900 systemctl start rke2-server.service
  for _ in $(seq 1 60); do [ -z "$(kubectl get nodes -o name 2>/dev/null)" ] || break; sleep 5; done
  for w in ds/cilium deploy/rke2-coredns-rke2-coredns; do
    for _ in $(seq 1 90); do kubectl -n kube-system get "$w" >/dev/null 2>&1 && break; sleep 5; done
    kubectl -n kube-system rollout status "$w" --timeout=10m
  done
  kubectl wait --for=condition=Ready node --all --timeout=10m
}

backend() {   # stand-in for the catalog service; the CPU request only gives it a normal scheduling weight
  kubectl -n apps create configmap upstream --from-file=nginx.conf="$ROOT/common/upstream.conf" --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f - <<'Y'
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog-service-main, namespace: apps}
spec:
  selector: {matchLabels: {app: catalog-service-main}}
  template:
    metadata: {labels: {app: catalog-service-main}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 101, runAsGroup: 101, fsGroup: 101, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: nginx
          image: docker.io/library/nginx:1.29-alpine
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
          readinessProbe: {tcpSocket: {port: 8080}}
          resources: {requests: {cpu: 500m, memory: 64Mi}}
          volumeMounts:
            - {name: conf, mountPath: /etc/nginx/nginx.conf, subPath: nginx.conf}
            - {name: run, mountPath: /run}
            - {name: cache, mountPath: /var/cache/nginx}
      volumes:
        - {name: conf, configMap: {name: upstream}}
        - {name: run, emptyDir: {}}
        - {name: cache, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: catalog-service-main, namespace: apps}
spec:
  selector: {app: catalog-service-main}
  ports: [{name: http, port: 8080}]
Y
  kubectl -n apps rollout status deploy/catalog-service-main --timeout=5m
}

make_secrets() {   # everything random, made here
  local le="$WORK/le" grpc="$AX/secrets/grpc"
  export CA_DIR="$WORK/ca"
  bash "$KP/scripts/bootstrap-secrets.sh"
  sh "$KP/scripts/gen-etcd-pki.sh"
  sh "$KP/scripts/gen-apisix-admin-tls.sh"
  printf 'bench-%s' "$(openssl rand -hex 24)" > "$AX/secrets/apisix_jwt_secret"
  mkdir -p "$le" "$grpc"
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=bench-grpc-ca" -keyout "$le/ca.key" -out "$grpc/grpc_ca_pem"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=grpc" -keyout "$grpc/grpc_service_key_pem" -out "$le/grpc.csr"
  printf 'subjectAltName=DNS:apisix,DNS:grpc\nextendedKeyUsage=serverAuth,clientAuth\n' > "$le/grpc.ext"
  openssl x509 -req -in "$le/grpc.csr" -CA "$grpc/grpc_ca_pem" -CAkey "$le/ca.key" -CAcreateserial -days 30 \
    -extfile "$le/grpc.ext" -out "$grpc/grpc_service_cert_pem"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 -days 30 -subj "/CN=bench" -addext "subjectAltName=DNS:$API_HOST" \
    -keyout "$le/privkey.pem" -out "$le/fullchain.pem"
  cp "$le/fullchain.pem" "$le/chain.pem"
  LE_DIR="$le" bash "$KP/scripts/sync-letsencrypt.sh"
  sed -e "s|^SSL_CERT_FILE=.*|SSL_CERT_FILE=$le/fullchain.pem|" -e "s|^SSL_KEY_FILE=.*|SSL_KEY_FILE=$le/privkey.pem|" \
    "$AX/routes/routes.env.example" > "$AX/routes/routes.env"
}

resize() {   # one replica, 2 workers, 2 CPU / 3 Gi; the node itself may use the published port
  local ip="$1" image version
  must_sed "$AX/apisix.yaml" 'replicas: 3' 's/replicas: 3/replicas: 1/'
  must_sed "$AX/apisix.yaml" 'limits: {cpu: "5", memory: 3Gi}' "s/limits: {cpu: \"5\", memory: 3Gi}/limits: {cpu: \"$CPUS\", memory: $MEMORY}/"
  must_sed "$AX/kustomization.yaml" 'APISIX_WORKER_PROCESSES=4' "s/APISIX_WORKER_PROCESSES=4/APISIX_WORKER_PROCESSES=$WORKERS/"
  echo "    - $ip/32" >> "$AX/lb-source-ranges.yaml"
  [ "$VARIANT" = pie-waf ] || return 0
  image="$(cat "$WORK/pie-waf/image")"
  version="$(sed -E 's/.*coraza-([0-9.]+)-.*/\1/' <<<"$image")"
  sed -i -E "s|image: [^ ]*/apisix:[^ ]+|image: $image|" "$AX/apisix.yaml"
  grep -qF "$image" "$AX/apisix.yaml"
  mv "$AX/waf" "$WORK/waf-not-used"
  cp -r "$WORK/pie-waf/waf" "$AX/waf"
  cp "$WORK/pie-waf/script/bootstrap-waf-security.sh" "$AX/script/"
  # The Swarm script reads the Coraza version from the image label with `docker inspect`.
  must_sed "$AX/script/kube/docker" 'image|pull) exit 0 ;;' "/image|pull) exit 0 ;;/i\\  inspect) echo $version ;;"
}

up() {
  local ip s
  [ -f "$EDGE_DIR/bench.env" ] || { say "no edge files in $EDGE_DIR: run common/unpack-edge.sh"; exit 1; }
  case "$VARIANT" in develop|pie-waf) ;; *) say "unknown KUBE_VARIANT"; exit 1 ;; esac
  $SUDO rm -rf /tmp/apisix-bench-kube
  mkdir -p "$LOG"
  cp -r "$EDGE_DIR/kube" "$EDGE_DIR/pie-waf" "$EDGE_DIR/bench.env" "$WORK/"
  # shellcheck disable=SC1091
  . "$WORK/bench.env"
  say "variant $VARIANT, stack commit $KUBE_COMMIT, WAF from $([ "$VARIANT" = pie-waf ] && echo "the Swarm repo $PIE_COMMIT" || echo "the stack itself")"
  quiet jq install_jq
  quiet rke2 install_rke2
  quiet local-path kubectl apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/$LOCAL_PATH_VERSION/deploy/local-path-storage.yaml"
  # shellcheck disable=SC2086
  quiet labels kubectl label node --all --overwrite $NODE_LABELS
  quiet cluster kubectl apply -k "$KP/cluster"
  ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
  quiet secrets make_secrets
  resize "$ip"
  for s in cert-manager apisix; do quiet "deploy-$s" bash "$KP/scripts/deploy.sh" "$s"; done
  quiet etcd-auth kubectl -n apisix wait --for=condition=complete job/etcd-auth --timeout=300s
  quiet backend backend
  $SUDO sed -i '/# apisix-bench-kube$/d' /etc/hosts
  echo "$ip $API_HOST # apisix-bench-kube" | $SUDO tee -a /etc/hosts >/dev/null
  quiet routes run_script bootstrap-routes.sh --env production --no-grpc --only catalog-all   # as on the Swarm side
  quiet rate-limit-off run_script disable-limit-req.sh --only catalog-all
  waf off
}

code() {   # code <method> <path>: HTTP status through the published TLS port
  local d=()
  [ "$1" = GET ] || d=(-H 'Content-Type: application/json' --data '{"currency":"IRR","items":[{"product_id":1,"quantity":2}]}')
  curl -sk -m 15 -o /dev/null -w '%{http_code}' -X "$1" -A 'Mozilla/5.0 (X11; Linux x86_64) Chrome/143.0 Safari/537.36' \
    -H 'Accept: application/json' "${d[@]}" "https://$API_HOST:9143$2" || true
}
burst() {   # burst <n> <path>: n new connections, 20 at a time (reaches both workers); prints "count status"
  seq "$1" | xargs -P 20 -I{} curl -sk -m 30 -o /dev/null -w '%{http_code}\n' -A 'Mozilla/5.0 Chrome/143.0' \
    -H 'Accept: application/json' "https://$API_HOST:9143$2&n={}" | sort | uniq -c | xargs
}
admin_get() {   # through the repo's own port-forward shim
  bash "$AX/script/kube/docker" run --network "container:$(apisix_pod .metadata.name)" img curl -sS -m 30 \
    --cert "$AX/secrets/admin-tls/client.crt" --key "$AX/secrets/admin-tls/client.key" --cacert "$AX/secrets/admin-tls/server.crt" \
    -H "X-API-KEY: $(tr -d '\r\n' < "$AX/secrets/apisix_admin_key")" "https://127.0.0.1:9180/apisix/admin/$1"
}
route_waf() {   # what the Admin API holds for the tested route: off, or the active directive set
  admin_get routes/catalog-all | jq -r '(.value // .).plugins["coraza-filter"].conf.default_directives // "off"'
}
waf_lines() {   # log lines the WAF wrote since <time>, access log excluded
  kubectl -n apisix logs "$(apisix_pod .metadata.name)" -c apisix --since-time="$1" | grep -v '"log_type":"access"' | grep -ciE 'coraza|owasp_crs' || true
}

waf() {
  local mode="${1:-}" want got have="" t n=0 i
  case "$mode" in
    off)       want=off;      quiet waf-off run_script bootstrap-waf-security.sh --env production --only catalog --remove ;;
    detection) want=default;  quiet waf-detection run_script bootstrap-waf-security.sh --env production --only catalog ;;
    blocking)  want=blocking; quiet waf-blocking run_script bootstrap-waf-security.sh --env production --only catalog --mode blocking ;;
    *) say "waf off|detection|blocking"; exit 1 ;;
  esac
  got="$(route_waf)"; [ "$got" = "$want" ] || { say "the route has '$got', want '$want'"; exit 1; }
  # Live when 40 attacks on new connections all behave, and the WAF logged them (or logged nothing).
  if [ "$mode" = blocking ]; then want="40 403"; else want="40 200"; fi
  for i in $(seq 1 30); do
    sleep 2; t="$(date -u +%FT%TZ)"; sleep 1
    have="$(burst 40 "$SQLI")"; sleep 2; n="$(waf_lines "$t")"
    if [ "$have" = "$want" ]; then
      if [ "$mode" = off ]; then [ "$n" != 0 ] || break; else [ "$n" -lt 40 ] || break; fi
    fi
    [ "$i" -lt 30 ] || { say "waf $mode is not live: statuses '$have', want '$want'; WAF log lines $n"; exit 1; }
  done
  [ "$(code GET "$GET_PATH") $(code POST "$POST_PATH")" = "200 200" ] || { say "waf $mode: a normal request does not give 200"; exit 1; }
  say "waf $mode live: 40 attacks -> $have, WAF log lines $n, normal GET and POST 200"
}

print_env() {
  local cid cg
  cid="$(apisix_pod '.status.containerStatuses[0].containerID')"; cid="${cid#*://}"
  cg="$(find /sys/fs/cgroup -type d -name "*$cid*" 2>/dev/null | head -n 1)"
  [ -n "$cg" ] || { say "cgroup of the gateway container not found"; exit 1; }
  cat <<V
TARGET_LB=https://$API_HOST:9143
TARGET_DIRECT=http://$(apisix_pod .status.podIP):9080
TARGET_HOST=$API_HOST
GET_PATH=$GET_PATH
POST_PATH=$POST_PATH
APISIX_CGROUP=$cg
UPSTREAM_DIRECT=http://$(pod apps app=catalog-service-main .status.podIP):8080
V
}

BAD=0
expect() { if [ "$2" = "$3" ]; then echo "PASS  $1 = $2"; else echo "FAIL  $1 = $2, want $3"; BAD=1; fi; }
check() {   # proves the three modes and prints what is active (names and sizes only)
  local m want cg direct
  direct="$(apisix_pod .status.podIP)"
  for m in detection blocking off; do
    waf "$m"
    if [ "$m" = blocking ]; then want=403; else want=200; fi
    expect "$m: GET" "$(code GET "$GET_PATH")" 200
    expect "$m: POST" "$(code POST "$POST_PATH")" 200
    expect "$m: SQL injection" "$(code GET "$SQLI")" "$want"
    expect "$m: XSS" "$(code GET "$XSS")" "$want"
    expect "$m: GET on the pod IP" "$(curl -s -m 15 -o /dev/null -w '%{http_code}' -H "Host: $API_HOST" "http://$direct:9080$GET_PATH" || true)" 200
    echo "route plugins ($m): $(admin_get routes/catalog-all | jq -r '(.value // .).plugins | to_entries | map(.key + (if .value._meta.disable then " (disabled)" else "" end)) | join(", ")')"
  done
  expect "300 quick requests (no rate limit)" "$(burst 300 "$GET_PATH")" "300 200"
  echo "global rules: $(admin_get global_rules | jq -r '[.list[].value.plugins | keys[]] | join(", ")')"
  cg="$(print_env | sed -n 's/^APISIX_CGROUP=//p')"
  expect "CPU limit" "$(cat "$cg/cpu.max")" "$((CPUS * 100000)) 100000"
  expect "memory limit" "$(cat "$cg/memory.max")" "$((3 * 1024 * 1024 * 1024))"
  expect "gateway replicas" "$(kubectl -n apisix get deploy apisix -o jsonpath='{.status.readyReplicas}/{.spec.replicas}')" 1/1
  expect "nginx workers" "$(ps -o args= -p "$(paste -sd, "$cg/cgroup.procs")" | grep -c 'nginx: worker process$' || true)" "$WORKERS"
  echo "gateway CPU weight: $(cat "$cg/cpu.weight"); image: $(sed -nE 's|.*/apisix:([^@ ]+).*|\1|p' "$AX/apisix.yaml" | head -n 1)"
  [ "$BAD" = 0 ]
}

down() {
  local l t
  [ ! -x /usr/local/bin/rke2-uninstall.sh ] || $SUDO /usr/local/bin/rke2-uninstall.sh >/dev/null 2>&1 || say "rke2-uninstall.sh reported an error"
  # Cilium's eBPF programs outlive the cluster: a socket program left on the root cgroup would keep
  # sending the published port to a pod that is gone. Unpinning the links detaches them.
  $SUDO rm -rf /sys/fs/bpf/cilium /sys/fs/bpf/tc
  for l in $(ip -o link | grep -oE '(cilium_[a-z0-9]+|lxc[a-z0-9_]+)' | sort -u); do $SUDO ip link del "$l" 2>/dev/null || true; done
  for l in /sys/class/net/*; do $SUDO tc qdisc del dev "${l##*/}" clsact 2>/dev/null || true; done
  for t in 2004 2005; do
    while $SUDO ip rule del lookup "$t" 2>/dev/null; do :; done
    $SUDO ip route flush table "$t" 2>/dev/null || true
  done
  for t in iptables ip6tables; do
    if $SUDO "$t-save" 2>/dev/null | grep -qE 'CILIUM|KUBE-'; then $SUDO "$t-save" | grep -vE 'CILIUM|KUBE-' | $SUDO "$t-restore"; fi
  done
  $SUDO rm -f /etc/sysctl.d/99-zzz-override_cilium.conf
  $SUDO sed -i '/# apisix-bench-kube$/d' /etc/hosts
  $SUDO rm -rf /tmp/apisix-bench-kube /opt/local-path-provisioner
  $SUDO swapon -a 2>/dev/null || true
  if systemctl is-active -q docker; then $SUDO systemctl restart docker; fi
  say "down"
}

case "${1:-}" in
  up) up ;;
  waf) waf "${2:-}" ;;
  env) print_env ;;
  check) check ;;
  # shellcheck disable=SC1091
  diagnose) . "$ROOT/kube/diagnose.sh"; diagnose ;;
  down) down ;;
  *) sed -n '2,9p' "$0"; exit 1 ;;
esac
