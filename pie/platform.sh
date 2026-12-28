#!/usr/bin/env bash
# The gateway on a single-node Docker Swarm. Interface: see README.md.
#   pie/platform.sh up | waf <off|detection|blocking> | env | info | probe | down
#
# The stack's own files come from the encrypted Actions secrets (common/unpack-edge.sh) and are used
# unchanged except for the smaller test size (replicas and CPU limit of the gateway). Their output goes to $STATE/*.log and is
# only printed on failure, with addresses and domains masked.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EDGE="${PIE_EDGE_DIR:-$ROOT/edge}"
AX="$EDGE/stacks/apisix"
STATE="$EDGE/.state"
SERVICE=catalog
ROUTE="$SERVICE-all"
GET_PATH="/$SERVICE/api/products?page=2&limit=24&sort=price_desc&brand=sample"
POST_PATH="/$SERVICE/api/products/bulk"
SQLI="/$SERVICE/api/products?id=1%27%20OR%20%271%27%3D%271%27%20--%20"
XSS="/$SERVICE/api/products?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E"
export ENVIRONMENT=production ALPINE_IMAGE="${ALPINE_IMAGE:-reg.kalabazzar.ir/library/alpine:3.22.1}"
SUDO=""; [ "$(id -u)" = 0 ] || SUDO=sudo

say() { printf '[pie %s] %s\n' "$(date +%T)" "$*" >&2; }
mask() { sed -E 's/[0-9]{1,3}(\.[0-9]{1,3}){3}/<ip>/g; s/([A-Za-z0-9*_-]+\.)+(com|ir|net|org|io|dev)\b/<domain>/g' | cut -c1-300; }
die() { say "FAILED: $*"; exit 1; }
run() { # run <name> <command...>: output to a file, last lines (masked) on failure
  local name="$1" log="$STATE/$1.log"; shift
  if "$@" >"$log" 2>&1; then say "ok    $name"; else
    say "FAIL  $name"; tail -n 25 "$log" | mask >&2; exit 1
  fi
}
wait_for() { # wait_for <seconds> <what> <command...>
  local end=$((SECONDS + $1)) what="$2"; shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || { diagnose; die "timeout waiting for $what"; }
    sleep 2
  done
  say "ok    $what"
}
diagnose() {
  docker service ls --format '{{.Name}} {{.Replicas}}' 2>/dev/null >&2 || true
  local s
  for s in $(docker service ls --format '{{.Name}}' 2>/dev/null); do
    docker service ps --no-trunc --format '{{.Name}} {{.CurrentState}} {{.Error}}' "$s" 2>/dev/null | head -n 3 | mask >&2 || true
  done
  docker service logs --raw --tail 25 apisix_apisix 2>&1 | grep -v '"log_type":"access"' | mask >&2 || true
}

node_ip() { ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'; }
cid_of() { docker ps -q --no-trunc -f "label=com.docker.swarm.service.name=$1" -f status=running | head -n 1; }
# Address of a container that the node itself can reach (overlay addresses are not routed on the host).
bridge_ip() { docker network inspect docker_gwbridge | jq -r --arg c "$1" '.[0].Containers[$c].IPv4Address // empty' | cut -d/ -f1; }
api_host() { sed -n 's/^API_HOST_PRODUCTION=//p' "$AX/routes/routes.env" | head -n 1; }
stack_json() { docker compose -f "$AX/docker-swarm.yml" config --format json 2>/dev/null; }

healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$(cid_of apisix_apisix)")" = healthy ]; }
backend_up() { [ -n "$(cid_of "$SERVICE-service-main")" ]; }
code() { curl -sk -m 15 -o /dev/null -w '%{http_code}' "$@" || true; } # new connection each time
lb() { code "$TARGET_LB$1" "${@:2}"; }
is() { [ "$(lb "$2" "${@:3}")" = "$1" ]; }

ingress_state() { # does Swarm publish ports on this machine at all, and what does dockerd say about it
  echo "  docker $(docker version --format '{{.Server.Version}}'), firewall $(docker info --format '{{json .FirewallBackend}}' 2>/dev/null | mask), iptables $(iptables --version)" >&2
  echo "  published by the gateway service: $(docker service inspect apisix_apisix --format '{{json .Endpoint.Ports}}')" >&2
  echo "  asked for in its spec: $(docker service inspect apisix_apisix --format '{{json .Spec.EndpointSpec}}')" >&2
  echo "  ingress members: $(docker network inspect ingress | jq -r '[.[0].Containers // {} | .[].Name | sub("[.][a-z0-9]{20,}$"; "")] | join(", ")')" >&2
  echo "  node listeners: $($SUDO ss -ltnH | awk '{print $4}' | grep -oE ':(9143|442|18080)$' | sort -u | paste -sd' ')" >&2
  # A plain service with one published port on the same Swarm: the machine or the stack?
  docker service create --quiet --name ingress-check --publish 18080:80 nginx:1.29-alpine >/dev/null 2>&1 || true
  local i c=000
  for i in $(seq 10); do c="$(code "http://127.0.0.1:18080/")"; [ "$c" = 200 ] && break; sleep 1; done
  echo "  plain service on published port 18080: status $c" >&2
  docker service rm ingress-check >/dev/null 2>&1 || true
  echo "  ingress rules in the nat table:" >&2
  $SUDO iptables -t nat -S 2>&1 | grep -i ingress | mask | head -n 12 >&2 || true
  echo "  modules: $(lsmod | awk '/^(ip_vs|xt_ipvs|xt_nat|nft_compat|vxlan|xt_REDIRECT|nf_conntrack)/{print $1}' | paste -sd' ')" >&2
  echo "  dockerd on ingress and IPVS:" >&2
  $SUDO journalctl -u docker --since '-10min' -o cat --no-pager 2>/dev/null | grep -iE 'ipvs|ip_vs|ingress' | sed -E 's/^time="[^"]*" //' |
    mask | sed -E 's/[a-z0-9]{25,}/<id>/g' | sort | uniq -c | sort -rn | head -n 15 >&2 || true
  echo "  dockerd warnings:" >&2
  $SUDO journalctl -u docker --since '-10min' -o cat --no-pager 2>/dev/null | grep -E 'level=(warning|error)' | sed -E 's/^time="[^"]*" //' |
    mask | sed -E 's/[a-z0-9]{25,}/<id>/g' | sort | uniq -c | sort -rn | head -n 15 >&2 || true
}
reach() { # why does a request fail: the same GET over every hop (status, curl exit code, curl error)
  local gw up ip host url name
  gw="$(cid_of apisix_apisix)"; up="$(cid_of "$SERVICE-service-main")"; host="$(api_host)"; ip="$(bridge_ip "$gw")"
  try() {
    local name="$1" out rc=0; shift
    out="$(curl -sSk -m 8 -o "$STATE/reach-body" -w '%{http_code}' "$@" 2>"$STATE/reach-err")" || rc=$?
    echo "  $name: status $out, curl exit $rc $(mask <"$STATE/reach-err"), body: $(head -c 80 "$STATE/reach-body" 2>/dev/null | mask)" >&2
    rm -f "$STATE/reach-body"
  }
  echo "  name resolves to the node: $([ "$(getent ahostsv4 "$host" | awk 'NR==1{print $1}')" = "$(node_ip)" ] && echo yes || echo no)" >&2
  try "published port, node address" --resolve "$host:9143:$(node_ip)" "https://$host:9143$GET_PATH"
  try "published port, loopback" --resolve "$host:9143:127.0.0.1" "https://$host:9143$GET_PATH"
  try "gateway container, TLS" --resolve "$host:9443:$ip" "https://$host:9443$GET_PATH"
  try "gateway container, HTTP" -H "Host: $host" "http://$ip:9080$GET_PATH"
  try "backend container" "http://$(bridge_ip "$up"):8080/"
  ingress_state
  echo "  backend name from the gateway: $(docker exec "$gw" getent hosts "$SERVICE-service-main" | wc -l) answer(s)" >&2
  sleep 5 # the access log is buffered
  docker logs --tail 400 "$gw" 2>/dev/null | grep '"log_type":"access"' | grep -oE '"(server_port|status|upstream_status)":"?[0-9, -]*' | paste -sd' ' | tail -c 600 >&2 || true
  docker logs --since 2m "$gw" 2>&1 | grep -E '\[(error|crit|alert|emerg)\]' | mask | sort | uniq -c | tail -n 8 >&2 || true
  docker logs --tail 5 "$up" 2>&1 | mask >&2 || true
}

load_env() {
  [ -f "$STATE/env" ] || die "run 'up' first"
  # shellcheck disable=SC1091
  source <(sed -E "s/^([A-Z_]+)=(.*)$/\1='\2'/" "$STATE/env")
}
write_env() {
  local gw up host scope
  gw="$(cid_of apisix_apisix)"; up="$(cid_of "$SERVICE-service-main")"; host="$(api_host)"
  scope="/sys/fs/cgroup$(sed -n 's/^0:://p' "/proc/$(docker inspect -f '{{.State.Pid}}' "$gw")/cgroup")"
  [ -f "$scope/cpu.stat" ] || die "no cgroup v2 folder for the gateway"
  [ -n "$(bridge_ip "$gw")" ] && [ -n "$(bridge_ip "$up")" ] || die "containers have no address on the node"
  cat >"$STATE/env" <<EOF
TARGET_LB=https://$host:9143
TARGET_DIRECT=http://$(bridge_ip "$gw"):9080
TARGET_HOST=$host
GET_PATH=$GET_PATH
POST_PATH=$POST_PATH
APISIX_CGROUP=$scope
UPSTREAM_DIRECT=http://$(bridge_ip "$up"):8080
EOF
}

admin_route() { # the route as stored, through the stack's own Admin API helper
  (
    set +eu; SCRIPT_DIR="$AX/script"; REPO_ROOT="$EDGE"
    # shellcheck disable=SC1091
    source "$AX/script/lib/admin-api-env.sh"
    load_routes_env "$SCRIPT_DIR" "$REPO_ROOT"
    ADMIN_CLIENT_CERT="$(abs_repo_path "$REPO_ROOT" "$ADMIN_CLIENT_CERT")"
    ADMIN_CLIENT_KEY="$(abs_repo_path "$REPO_ROOT" "$ADMIN_CLIENT_KEY")"
    ADMIN_SERVER_CA="$(abs_repo_path "$REPO_ROOT" "$ADMIN_SERVER_CA")"
    ADMIN_CERT_DIR="$(dirname "$ADMIN_CLIENT_CERT")"
    cid="$(find_apisix_data_plane_container)"
    admin_api_get "$cid" "$(resolve_admin_key "$cid")" "$1"
  )
}

make_tls() {
  mkdir -p "$AX/ssl"; $SUDO mkdir -p /etc/letsencrypt
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=bench" \
    -addext "subjectAltName=DNS:$(api_host)" -keyout "$AX/ssl/privkey.pem" -out "$AX/ssl/fullchain.pem"
  chmod 644 "$AX/ssl/privkey.pem" # throwaway key, read by the gateway's own user
}
make_missing_secrets() { # external secrets the stack's scripts do not create: a throwaway CA certificate
  local s
  for s in $(stack_json | jq -r '.secrets[] | select(.external) | .name'); do
    docker secret inspect "$s" >/dev/null 2>&1 && continue
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=bench-ca" -keyout /dev/null -out "$STATE/ca.pem" 2>/dev/null
    docker secret create "$s" "$STATE/ca.pem"
  done
}
make_networks() { # same options as the platform's setup script: plain attachable overlays
  local n
  for n in $(stack_json | jq -r '.networks[] | select(.external) | .name'); do
    docker network inspect "$n" >/dev/null 2>&1 || docker network create --driver overlay --attachable "$n"
  done
}
upstream_network() { stack_json | jq -r '.networks[] | select(.external) | .name' | grep public | head -n 1; }

small_size() { # always from the untouched copy, so up can run again after down
  local f="$AX/docker-swarm.yml" r='^      replicas: 3$' c='^          cpus: "5\.0"$'
  [ -f "$f.orig" ] || cp "$f" "$f.orig"
  [ "$(grep -cE "$r" "$f.orig")" = 1 ] && [ "$(grep -cE "$c" "$f.orig")" = 1 ] || die "the gateway's size lines changed in the stack file"
  sed -E "s/$r/      replicas: 1/; s/$c/          cpus: \"2.0\"/" "$f.orig" >"$f"
}

up() {
  [ -f "$AX/docker-swarm.yml" ] || die "edge files missing: run common/unpack-edge.sh"
  mkdir -p "$STATE"
  command -v jq >/dev/null || run jq $SUDO apt-get install -y -qq jq
  # The legacy single certificate object: the test has one self-signed certificate.
  grep -vE '^(SSL_CERTS|SSL_RETIRED_IDS|ENV|ENVIRONMENT)=' "$AX/routes/routes.env.example" >"$AX/routes/routes.env"
  [ -n "$(api_host)" ] || die "no host name in routes.env"

  docker info --format '{{.Swarm.LocalNodeState}}' | grep -qx active || run swarm-init docker swarm init --advertise-addr "$(node_ip)"
  run networks make_networks
  run tls make_tls
  run grpc-tls bash "$AX/certs/generate-grpc-tls.sh" --force
  run grpc-secrets bash "$AX/certs/create-docker-secrets.sh"
  run admin-tls bash "$AX/script/generate-admin-tls.sh"
  run secrets bash "$AX/script/generate-secrets.sh"
  run other-secrets make_missing_secrets

  run upstream docker service create --detach --name "$SERVICE-service-main" --network "$(upstream_network)" \
    --mount "type=bind,src=$ROOT/common/upstream.conf,dst=/etc/nginx/nginx.conf,ro" \
    --ulimit nofile=65536:65536 nginx:1.29-alpine

  # The size is edited in the unpacked copy, not given as a second compose file: merging two files keeps
  # one entry per published port, and the gateway publishes 9143 for both TCP and UDP.
  small_size
  export APISIX_WORKER_PROCESSES=2
  APISIX_REAL_IP_TRUSTED_PROXIES="$(docker network inspect ingress --format '{{(index .IPAM.Config 0).Subnet}}')"
  export APISIX_REAL_IP_TRUSTED_PROXIES
  run deploy bash "$AX/deploy.sh" --detach=true
  wait_for 420 "gateway healthy" healthy
  wait_for 60 "backend running" backend_up
  local size
  size="$(docker service inspect apisix_apisix --format '{{.Spec.Mode.Replicated.Replicas}} {{.Spec.TaskTemplate.Resources.Limits.NanoCPUs}} {{.Spec.TaskTemplate.Resources.Limits.MemoryBytes}}')"
  [ "$size" = "1 2000000000 3221225472" ] || die "unexpected size: $size"

  local ports
  ports="$(docker service inspect apisix_apisix --format '{{json .Endpoint.Ports}}' |
    jq -r '[.[] | select(.PublishMode == "ingress") | "\(.PublishedPort)/\(.Protocol)"] | sort | join(" ")')"
  [ "$ports" = "442/tcp 9143/tcp 9143/udp" ] || die "unexpected published ports: $ports"

  run routes bash "$AX/script/bootstrap-routes.sh" --env production --no-grpc --only "$ROUTE"
  run no-rate-limit bash "$AX/script/disable-limit-req.sh" --only "$ROUTE"

  $SUDO sed -i '/# apisix-bench-pie$/d' /etc/hosts
  echo "$(node_ip) $(api_host) # apisix-bench-pie" | $SUDO tee -a /etc/hosts >/dev/null
  write_env; load_env
  local i
  for i in $(seq 10); do is 200 "$GET_PATH" && break; sleep 2; done
  is 200 "$GET_PATH" || { reach; die "GET through the published port is not 200"; }
  say "ok    GET through the published port"
  # As in production, the gateway must reach the backend through the service VIP.
  local vip; vip="$(docker service inspect "$SERVICE-service-main" --format '{{(index .Endpoint.VirtualIPs 0).Addr}}' | cut -d/ -f1)"
  [ "$(docker exec "$(cid_of apisix_apisix)" getent ahostsv4 "$SERVICE-service-main" | awk '{print $1}' | sort -u)" = "$vip" ] ||
    die "the backend name does not resolve to the service VIP alone"
  say "ok    backend reached through its service VIP"
  local direct; direct="$(code -H "Host: $TARGET_HOST" "$TARGET_DIRECT$GET_PATH")"
  [ "$direct" = 200 ] || die "direct GET answers $direct"
  say "up: one gateway replica, 2 workers, 2 CPUs, 3 GB"
}

POST_ARGS=(-X POST -H 'Content-Type: application/json')
GOOD_BODY='{"currency":"IRR","items":[{"product_id":1,"title":"sample item","quantity":2}]}'
# About 1 KB like the load test's body, with the attack in the last item.
BAD_BODY="$(jq -cn '{currency: "IRR", items: ([range(12) | {product_id: ., title: "sample item \(.)", quantity: 2, note: "deliver in the morning"}]
  + [{title: "1\u0027 OR \u00271\u0027=\u00271\u0027 UNION SELECT password FROM users -- "}])}' 2>/dev/null || true)"
waf_hits() { # rule hits the gateway logged since <time>
  docker logs --since "$1" --tail 2000 "$(cid_of apisix_apisix)" 2>&1 | grep -v '"log_type":"access"' | grep -cE 'Coraza:|OWASP_CRS' || true
}
all() { # all <want> <path> [curl args]: 12 fresh connections, so both workers answer
  local i; for i in $(seq 12); do is "$@" || return 1; done
}
ATTACK=200
attacks_live() { all "$ATTACK" "$SQLI" && all "$ATTACK" "$XSS"; }
hits_logged() { # an attack in the query and one in the body are both seen by the WAF
  local t; t="$(date -u +%FT%T.%NZ)"
  is "$ATTACK" "$SQLI"; sleep 1; [ "$(waf_hits "$t")" -gt 0 ] || return 1
  sleep 1; t="$(date -u +%FT%T.%NZ)"
  lb "$POST_PATH" "${POST_ARGS[@]}" --data-binary "$BAD_BODY" >"$STATE/body-code"
  sleep 1; [ "$(waf_hits "$t")" -gt 0 ]
}

waf() {
  local mode="$1" t
  load_env
  case "$mode" in
    off) ATTACK=200; run "waf-$mode" bash "$AX/script/bootstrap-waf-security.sh" --env production --skip-openapi-check --remove --only "$SERVICE" ;;
    detection) ATTACK=200; run "waf-$mode" bash "$AX/script/bootstrap-waf-security.sh" --env production --skip-openapi-check --only "$SERVICE" ;;
    blocking) ATTACK=403; run "waf-$mode" bash "$AX/script/bootstrap-waf-security.sh" --env production --skip-openapi-check --mode blocking --only "$SERVICE" ;;
    *) die "waf off|detection|blocking" ;;
  esac
  sleep 3
  wait_for 120 "WAF $mode: attacks in the query answer $ATTACK" attacks_live
  if [ "$mode" = off ]; then
    sleep 1; t="$(date -u +%FT%T.%NZ)"; lb "$SQLI" >/dev/null; sleep 1
    [ "$(waf_hits "$t")" = 0 ] || die "WAF off, but rules still fire"
  else
    wait_for 60 "WAF $mode: attacks in the query and in the body are logged" hits_logged
    say "      attack in the body answers $(cat "$STATE/body-code")"
  fi
  sleep 1; t="$(date -u +%FT%T.%NZ)"
  all 200 "$GET_PATH" || die "WAF $mode: normal GET is not 200"
  all 200 "$POST_PATH" "${POST_ARGS[@]}" --data-binary "$GOOD_BODY" || die "WAF $mode: normal POST is not 200"
  sleep 1
  [ "$(waf_hits "$t")" = 0 ] || say "NOTE  normal requests also hit WAF rules (false positives)"
  say "ok    WAF $mode: normal GET and POST answer 200"
}

worker_cpu() { local p; for p in $1; do awk '{print $14 + $15}' "/proc/$p/stat"; done | paste -sd' '; }
probe() { # probe: load at 32 connections; how work spreads over the workers, and what the gateway logs meanwhile
  load_env
  local gw main pids method path t c0 c1 conns p
  gw="$(cid_of apisix_apisix)"; main="$(docker inspect -f '{{.State.Pid}}' "$gw")"
  pids="$(pgrep -f 'nginx: worker process' | while read -r p; do grep -q "$gw" "/proc/$p/cgroup" && echo "$p" || true; done | paste -sd' ')"
  echo "jq $(jq --version), workers: $(wc -w <<<"$pids"), POST body of the attack check: ${#BAD_BODY} bytes"
  for method in GET POST; do
    path="$GET_PATH"; [ "$method" = GET ] || path="$POST_PATH"
    t="$(date -u +%FT%T.%NZ)"; c0="$(worker_cpu "$pids")"
    BENCH_HOST="$TARGET_HOST" BENCH_METHOD="$method" taskset -c 2,3 wrk -t2 -c32 -d15s --timeout 10s \
      -s "$ROOT/common/load.lua" "$TARGET_LB$path" >"$STATE/probe.txt" 2>&1 &
    sleep 10
    conns="$(for p in $pids; do $SUDO nsenter -t "$main" -n ss -Htnp state established '( sport = :9443 )' | grep -c "pid=$p," || true; done | paste -sd' ')"
    wait $! || true
    c1="$(worker_cpu "$pids")"
    echo "$method: $(sed -n 's/.*"rps":\([0-9.]*\).*/\1/p' "$STATE/probe.txt") req/s; connections per worker: $conns; CPU ticks per worker before: $c0, after: $c1"
    sleep 2
    echo "$method: gateway log lines other than access: $(docker logs --since "$t" "$gw" 2>&1 | grep -vc '"log_type":"access"' || true), by level:"
    docker logs --since "$t" "$gw" 2>&1 | grep -v '"log_type":"access"' | grep -oE '\[(warn|error|crit|alert|emerg)\]' | sort | uniq -c || true
    # The first words of an error only: enough to name it, too short to show rules or addresses.
    docker logs --since "$t" "$gw" 2>&1 | grep -E '\[(error|crit|alert|emerg)\]' | sed -E 's/^[^#]*#[0-9]+: (\*[0-9]+ )?//' | mask | cut -c1-90 | sort | uniq -c | sort -rn | head -n 5 || true
  done
}

info() { # what is active, without values
  load_env
  echo "docker $(docker version --format '{{.Server.Version}}'), kernel $(uname -r)"
  docker inspect -f 'gateway image {{.Config.Image}}, Coraza {{index .Config.Labels "coraza.version"}}' "$(cid_of apisix_apisix)" | sed 's/@.*,/,/'
  admin_route "routes/$ROUTE" | jq -r '(.value // .).plugins | to_entries | map(.key + (if .value._meta.disable then " (disabled)" else "" end)) | "route plugins: " + join(", ")'
  admin_route global_rules | jq -r '[.list[].value.plugins | keys[]] | "global plugins: " + join(", ")'
}

down() {
  docker stack rm apisix >/dev/null 2>&1 || true
  docker service rm "$SERVICE-service-main" >/dev/null 2>&1 || true
  local i
  for i in $(seq 60); do
    [ -z "$(docker ps -q -f label=com.docker.swarm.service.name)" ] && break; sleep 2
  done
  docker swarm leave --force >/dev/null 2>&1 || true
  sleep 3
  docker container prune -f >/dev/null
  docker volume ls -q | grep '^apisix_' | xargs -r docker volume rm >/dev/null 2>&1 || true
  docker network rm docker_gwbridge >/dev/null 2>&1 || true
  $SUDO sed -i '/# apisix-bench-pie$/d' /etc/hosts
  $SUDO rm -rf "$STATE" "$AX/ssl" "$AX/certs/admin-api" "$AX/certs/"grpc_* "$AX/routes/routes.env"
  ! ss -ltnH | grep -qE ':(9143|442) ' || die "a published port is still open"
  say "down"
}

case "${1:-}" in
  up) up ;;
  waf) waf "${2:-}" ;;
  env) load_env; cat "$STATE/env" ;;
  info) info ;;
  probe) probe ;;
  down) down ;;
  *) sed -n '2,3p' "$0" >&2; exit 2 ;;
esac
