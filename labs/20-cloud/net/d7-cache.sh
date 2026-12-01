#!/usr/bin/env bash
# D7 lab, sections 4 and 5 (inside the edge image, run by run-d7.sh): an edge cache as an analogue of CloudFront's cache
# key and TTLs. nginx with proxy_cache in front of a Python origin that counts requests and answers with
# Cache-Control: max-age=MAXAGE. Three nginx listeners differ only in the cache key:
#   8081  path only                          (like a cache policy that forwards no query strings or headers)
#   8082  path and the whole query string    (all query strings in the cache key)
#   8083  path, query string, Accept-Language (all query strings and one header)
# Section 5: the origin changes a file; the cache serves the old copy until its TTL runs out, while a new,
# versioned URL is fresh at once.
set -u
mkdir -p /tmp/cache /tmp/origin
cat > /tmp/origin/origin.py <<'EOF'
import sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
hits = {"n": 0}; lock = threading.Lock(); version = {"v": "v1"}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/_count":
            b = str(hits["n"]).encode()
        elif self.path.startswith("/_set/"):
            version["v"] = self.path.split("/")[2]; b = b"ok"
        else:
            with lock:
                hits["n"] += 1
            b = ("%s %s\n" % (self.path.split("?")[0], version["v"])).encode()
        self.send_response(200)
        self.send_header("Cache-Control", "max-age=%s" % sys.argv[1])
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
ThreadingHTTPServer(("127.0.0.1", 9000), H).serve_forever()
EOF
cat > /tmp/cache/nginx.conf <<'EOF'
worker_processes 1;
pid /tmp/cache/nginx.pid;
error_log /tmp/cache/error.log;
events { worker_connections 256; }
http {
  access_log off;
  proxy_cache_path /tmp/cache/a keys_zone=a:1m;
  proxy_cache_path /tmp/cache/b keys_zone=b:1m;
  proxy_cache_path /tmp/cache/c keys_zone=c:1m;
  server { listen 127.0.0.1:8081; location / { proxy_pass http://127.0.0.1:9000; proxy_cache a; proxy_cache_key $uri; add_header X-Cache $upstream_cache_status; } }
  server { listen 127.0.0.1:8082; location / { proxy_pass http://127.0.0.1:9000; proxy_cache b; proxy_cache_key $request_uri; add_header X-Cache $upstream_cache_status; } }
  server { listen 127.0.0.1:8083; location / { proxy_pass http://127.0.0.1:9000; proxy_cache c; proxy_cache_key $request_uri$http_accept_language; add_header X-Cache $upstream_cache_status; } }
}
EOF
count() { curl -s http://127.0.0.1:9000/_count; }
start() { python3 /tmp/origin/origin.py "$1" & ORIGIN=$!
          for i in $(seq 1 50); do [ -n "$(curl -s http://127.0.0.1:9000/_count)" ] && break; sleep 0.1; done
          nginx -c /tmp/cache/nginx.conf
          for i in $(seq 1 50); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8081/_count)" = 200 ] && break; sleep 0.1; done; }
stop() { nginx -c /tmp/cache/nginx.conf -s stop 2>/dev/null; kill $ORIGIN 2>/dev/null; wait $ORIGIN 2>/dev/null; sleep 0.3; }
echo "nginx $(nginx -v 2>&1 | cut -d/ -f2)"

# section 4: 400 requests, 10 pages, 25 tracking values (utm_source, no effect on content), 5 languages; seeded
start 300
python3 - > /tmp/reqs.txt <<'EOF'
import random
r = random.Random(7)
for _ in range(400):
    print("/product/%d?utm_source=s%d %s" % (r.randrange(10), r.randrange(25), r.choice(["en", "de", "fr", "es", "it"])))
EOF
for port in 8081 8082 8083; do
  b=$(count)
  while read -r path lang; do curl -s -o /dev/null -H "Accept-Language: $lang" "http://127.0.0.1:$port$path"; done < /tmp/reqs.txt
  a=$(count)
  echo "KEY port=$port origin_requests=$((a - b)) requests=400"
done
stop

# section 5: a 5 s TTL; the origin's file changes at t=0
start 5
curl -s -o /dev/null http://127.0.0.1:8081/app.js
curl -s http://127.0.0.1:9000/_set/v2 >/dev/null
t0=$(date +%s.%N); first=""
for i in $(seq 1 60); do
  body=$(curl -s http://127.0.0.1:8081/app.js)
  case "$body" in *v2*) first=$(date +%s.%N); break;; esac
  sleep 0.2
done
stop; start 5                                     # again, to look at versioned names while the old copy is cached
curl -s http://127.0.0.1:9000/_set/v1 >/dev/null; curl -s -o /dev/null http://127.0.0.1:8081/lib.js; curl -s -o /dev/null http://127.0.0.1:8082/lib.js
curl -s http://127.0.0.1:9000/_set/v2 >/dev/null
qpath=$(curl -s "http://127.0.0.1:8081/lib.js?v=2" | awk '{print $2}')    # query string not in this listener's key
qall=$(curl -s "http://127.0.0.1:8082/lib.js?v=2" | awk '{print $2}')     # query string in the key
vpath=$(curl -s "http://127.0.0.1:8081/lib.v2.js" | awk '{print $2}')      # a new name
python3 -c "import sys; print('STALE ttl=5 stale_for=%.1f query_version_path_key=%s query_version_query_key=%s new_name=%s' % (float(sys.argv[2]) - float(sys.argv[1]), sys.argv[3], sys.argv[4], sys.argv[5]))" "$t0" "${first:-0}" "$qpath" "$qall" "$vpath"
stop
