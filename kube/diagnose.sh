# Sourced by platform.sh ("diagnose"): explains the WAF numbers. Prints counts and times only.
#  1. how client connections spread over the nginx workers
#  2. whether the WAF reads request bodies, what the gateway logs meanwhile, and CPU time per request

UA='Mozilla/5.0 (X11; Linux x86_64) Chrome/143.0 Safari/537.36'
workers() { ps -o pid=,args= -p "$(paste -sd, "$CG/cgroup.procs")" | awk '/nginx: worker process$/{print $1}'; }
usage() { awk '/^usage_usec/{print $2}' "$CG/cpu.stat"; }
ticks() { awk '{print $14+$15}' "/proc/$1/stat"; }
in_net() { $SUDO nsenter -t "$(workers | head -n 1)" -n "$@"; }

cat_lua() {   # like common/load.lua, with a chosen number of items in the POST body
  cat <<'L'
local n = tonumber(os.getenv("ITEMS"))
wrk.headers["Host"] = os.getenv("BENCH_HOST")
wrk.headers["User-Agent"] = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0 Safari/537.36"
wrk.headers["Accept"] = "application/json, text/plain, */*"
wrk.headers["Accept-Language"] = "en-US,en;q=0.9"
if n > 0 then
  wrk.method = "POST"
  wrk.headers["Content-Type"] = "application/json"
  local t = {}
  for i = 1, n do t[i] = string.format('{"product_id":%d,"title":"sample item %d","quantity":2,"note":"deliver in the morning"}', i, i) end
  wrk.body = '{"currency":"IRR","items":[' .. table.concat(t, ",") .. "]}"
end
done = function(s, l, _)
  local e = s.errors
  io.write(string.format("\nR %d %d %.1f %d\n", s.requests, e.status + e.connect + e.read + e.write + e.timeout, l:percentile(50) / 1000, wrk.body and #wrk.body or 0))
end
L
}
load() {   # load <items> <connections> <seconds>: prints "requests bad p50 bytes"
  local p="$POST_PATH"; [ "$1" != 0 ] || p="$GET_PATH"
  ITEMS="$1" BENCH_HOST="$API_HOST" taskset -c 2,3 wrk -t"$(( $2 > 1 ? 2 : 1 ))" -c"$2" -d"$3s" --timeout 10s -s "$WORK/diag.lua" \
    "${LOAD_URL:-https://$API_HOST:9143}$p" | sed -n 's/^R //p'
}

listeners() {
  local p
  for p in 9443 9080; do
    echo "TCP listen sockets on $p, address and owning workers:"
    in_net ss -Hltnp "sport = :$p" | sed -E 's/[^ ]+ +[0-9]+ +[0-9]+ +([^ ]+).*users:\((.*)\).*/\1 \2/; s/^(0\.0\.0\.0|\*):/any4:/; s/"[a-z.]+",//g; s/^/  /'
  done
  kubectl -n apisix exec "$(apisix_pod .metadata.name)" -c apisix -- sh -c 'cat /usr/local/apisix/conf/nginx.conf' > "$LOG/nginx.conf"
  echo "nginx.conf listen lines for these ports:"
  grep -oE 'listen .*(9443|9080).*;' "$LOG/nginx.conf" | sed -E 's/0\.0\.0\.0/any4/; s/^/  /' | sort | uniq -c
  echo "nginx.conf: $(grep -oE 'accept_mutex +[a-z]+' "$LOG/nginx.conf" || echo 'accept_mutex not set (default off)')"
}

spread() {   # spread <connections> <tries> <port>: connections and CPU of each worker, new connections every try
  local i a b w line t0 t1 out
  mapfile -t w < <(workers)
  for i in $(seq 1 "$2"); do
    LOAD_URL="$([ "$3" = 9443 ] || echo "http://$(apisix_pod .status.podIP):$3")" load 0 "$1" 7 > "$LOG/spread.txt" & line=$!
    sleep 3
    in_net ss -Htnp state established "sport = :$3" > "$LOG/ss.txt"
    a=("$(ticks "${w[0]}")" "$(ticks "${w[1]}")"); t0=$(date +%s%N); sleep 3
    b=("$(ticks "${w[0]}")" "$(ticks "${w[1]}")"); t1=$(date +%s%N)
    wait "$line"
    out="$(awk -v c="$(getconf CLK_TCK)" -v d="$((t1 - t0))" -v a0="${a[0]}" -v b0="${b[0]}" -v a1="${a[1]}" -v b1="${b[1]}" \
      'BEGIN{printf "%.2f + %.2f", (b0-a0)/c/(d/1e9), (b1-a1)/c/(d/1e9)}')"
    echo "  port $3 c=$1 try $i: connections per worker $(grep -c "pid=${w[0]}," "$LOG/ss.txt" || true) + $(grep -c "pid=${w[1]}," "$LOG/ss.txt" || true), not accepted yet $(grep -vc 'pid=' "$LOG/ss.txt" || true), CPUs per worker $out, requests $(cut -d' ' -f1 "$LOG/spread.txt")"
  done
}

cost() {   # cost <items> <connections>: CPU time per request
  local u0 u1 r
  u0="$(usage)"; r="$(load "$1" "$2" 10)"; u1="$(usage)"
  awk -v u="$((u1 - u0))" -v c="$2" -v n="$1" '{printf "  %-4s items=%-2d body=%4d bytes c=%d: %6d requests, %d bad, p50 %.1f ms, gateway CPU %.2f ms per request\n", (n?"POST":"GET"), n, $4, c, $1, $2, $3, u/1000/$1}' <<<"$r"
}

body_seen() {   # an attack only in the JSON body: does the WAF log it?
  local t status n p
  t="$(date -u +%FT%TZ)"; sleep 1
  status="$(for _ in $(seq 10); do curl -sk -m 30 -o /dev/null -w '%{http_code}\n' -A "$UA" -H 'Accept: application/json' -H 'Content-Type: application/json' \
    --data "{\"note\":\"1' OR '1'='1' -- \"}" "https://$API_HOST:9143$POST_PATH"; done | sort | uniq -c | xargs)"
  sleep 2; n="$(waf_lines "$t")"
  t="$(date -u +%FT%TZ)"; sleep 1
  p="$(for _ in $(seq 10); do code POST "$POST_PATH"; echo; done | sort | uniq -c | xargs)"
  sleep 2
  echo "  10 POSTs with an attack only in the body: $status, WAF log lines $n; 10 normal POSTs: $p, WAF log lines $(waf_lines "$t")"
}

gateway_log() {   # gateway_log <since>: what the gateway logged besides access lines
  kubectl -n apisix logs "$(apisix_pod .metadata.name)" -c apisix --since-time="$1" > "$LOG/gw.txt"
  grep -v '"log_type":"access"' "$LOG/gw.txt" > "$LOG/gw-other.txt" || true
  echo "  gateway log during the POST load: $(grep -c '"log_type":"access"' "$LOG/gw.txt" || true) access lines, $(wc -l < "$LOG/gw-other.txt") others ($(grep -oE '\[(warn|error|crit|alert|emerg)\]' "$LOG/gw-other.txt" | sort | uniq -c | xargs)); lines with panic, trap or a wasm failure: $(grep -ciE 'panic|trap|wasm.*(fail|error)|proxy_wasm.*(fail|error)|out of memory' "$LOG/gw-other.txt" || true)"
  { grep -viE 'coraza|owasp|ModSecurity' "$LOG/gw-other.txt" || true; } | sed -E 's/tx_id="[^"]*"/tx_id=X/; s/ while .*//; s/^[0-9/]+ [0-9:]+ //; s/, client:.*//; s/[0-9]+#[0-9]+: \*?[0-9]*//; s/[0-9]{2,}/N/g' | mask | cut -c1-160 | sort | uniq -c | sort -rn | sed -n '1,5s/^/    /p'
}

diagnose() {
  local m t before
  CG="$(print_env | sed -n 's/^APISIX_CGROUP=//p')"; cat_lua > "$WORK/diag.lua"
  before="$(workers | xargs)"
  listeners
  for m in off detection; do
    waf "$m"
    echo "spread of connections, waf $m:"
    for c in 8 64; do spread "$c" 4 9443; spread "$c" 4 9080; done
  done
  echo "bodies, waf detection:"
  body_seen
  load 12 8 5 >/dev/null
  t="$(date -u +%FT%TZ)"
  for c in 0 1 3 6 12 24; do cost "$c" 8; done
  cost 0 1; cost 12 1; cost 12 8
  gateway_log "$t"
  if [ "$VARIANT" = pie-waf ]; then
    echo "same WAF with --body off:"
    quiet waf-body-off run_script bootstrap-waf-security.sh --env production --only catalog --body off
    sleep 8; body_seen
    for c in 0 1 12; do cost "$c" 8; done
  fi
  waf blocking; echo "bodies, waf blocking:"; body_seen; cost 0 8; cost 12 8
  waf off; echo "waf off:"; cost 0 8; cost 12 8
  echo "worker PIDs unchanged: $([ "$before" = "$(workers | xargs)" ] && echo yes || echo no); gateway container restarts: $(apisix_pod '.status.containerStatuses[0].restartCount')"
}
