-- wrk script: browser-like GET or JSON POST, and a JSON summary on the last line.
local method = os.getenv("BENCH_METHOD") or "GET"
wrk.method = method
wrk.headers["Host"] = os.getenv("BENCH_HOST")
wrk.headers["User-Agent"] = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0 Safari/537.36"
wrk.headers["Accept"] = "application/json, text/plain, */*"
wrk.headers["Accept-Language"] = "en-US,en;q=0.9"
if method == "POST" then
  wrk.headers["Content-Type"] = "application/json"
  local items = {}
  for i = 1, 12 do
    items[i] = string.format('{"product_id":%d,"title":"sample item %d","quantity":2,"note":"deliver in the morning"}', i, i)
  end
  wrk.body = '{"currency":"IRR","items":[' .. table.concat(items, ",") .. "]}"
end
done = function(s, l, _)
  local e = s.errors
  io.write(string.format(
    '\nBENCHJSON {"requests":%d,"seconds":%.3f,"rps":%.1f,"p50_ms":%.2f,"p90_ms":%.2f,"p99_ms":%.2f,"max_ms":%.2f,"non_2xx":%d,"socket_errors":%d,"timeouts":%d}\n',
    s.requests, s.duration / 1e6, s.requests / (s.duration / 1e6), l:percentile(50) / 1000, l:percentile(90) / 1000,
    l:percentile(99) / 1000, l.max / 1000, e.status, e.connect + e.read + e.write, e.timeout))
end
