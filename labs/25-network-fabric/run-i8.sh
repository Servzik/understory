#!/usr/bin/env bash
# I8 lab: trust by network location against trust by workload identity.
# One flat Docker network (f-zt): a server, two legitimate workloads (frontend, batch) and an intruder, all netshoot.
# A private CA issues SPIFFE-style certificates (URI SAN spiffe://lab.test/<name>); zt_server.py serves the same data
# on :8080 (plain HTTP, the network is trusted) and :8443 (mutual TLS, per-request decision on identity).
#
#   1  The intruder against the network-trusted door
#   2  The identity door: no certificate, a certificate from another CA, the batch identity, the frontend identity
#   3  A frontend certificate valid for about 90 s: before and after it expires
#   4  The decision log: every request with identity and outcome
#
# Needs: Docker. About 3 minutes. Writes out/i8-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
IMG=nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a
OUT="out/i8-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
NAMES="server frontend batch intruder"
down() { for n in $NAMES; do docker rm -f f-zt-$n >/dev/null 2>&1 || true; done; docker network rm f-zt >/dev/null 2>&1 || true; }
down; trap down EXIT
x() { local c=$1; shift; docker exec "f-zt-$c" "$@"; }
docker network create --subnet 10.77.0.0/24 f-zt >/dev/null
i=10; for n in $NAMES; do docker run -d --name f-zt-$n --hostname $n --network f-zt --ip 10.77.0.$i "$IMG" sleep infinity >/dev/null; i=$((i + 10)); done

echo "== certificates (the CA lives on the server container for this lab)"
x server sh -c 'set -e; mkdir -p /pki && cd /pki
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out ca.crt -subj "/CN=lab CA" -days 1 2>/dev/null
  issue() { # issue <name> <san> [not_before not_after]
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout $1.key -out $1.csr -subj "/CN=$1" 2>/dev/null
    printf "subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n" "$2" > $1.ext
    if [ -n "${3:-}" ]; then openssl x509 -req -in $1.csr -CA ca.crt -CAkey ca.key -out $1.crt -extfile $1.ext -not_before $3 -not_after $4 2>/dev/null
    else openssl x509 -req -in $1.csr -CA ca.crt -CAkey ca.key -out $1.crt -extfile $1.ext -days 1 2>/dev/null; fi
  }
  issue server "DNS:server,IP:10.77.0.10"
  issue frontend "URI:spiffe://lab.test/frontend"
  issue batch "URI:spiffe://lab.test/batch"
  issue short "URI:spiffe://lab.test/frontend" $(date -u -d @$(( $(date +%s) - 60 )) +%y%m%d%H%M%SZ) $(date -u -d @$(( $(date +%s) + 90 )) +%y%m%d%H%M%SZ)
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout rogue.key -out rogue.crt -subj "/CN=rogue" -addext "subjectAltName=URI:spiffe://lab.test/frontend" -days 1 2>/dev/null
  for c in frontend batch short rogue; do openssl x509 -in $c.crt -noout -subject -enddate -ext subjectAltName | tr "\n" " "; echo; done'  | tee "$OUT/certs.txt"
for f in ca.crt frontend.crt frontend.key batch.crt batch.key short.crt short.key rogue.crt rogue.key; do docker cp f-zt-server:/pki/$f "$OUT/$f"; done
for n in frontend batch intruder; do for f in ca.crt frontend.crt frontend.key batch.crt batch.key short.crt short.key rogue.crt rogue.key; do docker cp "$OUT/$f" f-zt-$n:/$f; done; done
docker cp zt_server.py f-zt-server:/zt_server.py
docker exec -d f-zt-server sh -c 'python3 /zt_server.py /pki/server.crt /pki/server.key /pki/ca.crt > /decisions.jsonl 2>/server.err'
sleep 2
get() { # get <client> <url> [cert-name]: prints "<http code> <curl exit>"
  local c=$1 url=$2 who=${3:-} args=(--cacert /ca.crt -s -o /dev/null -w '%{http_code}' --max-time 5)
  [ -n "$who" ] && args+=(--cert /$who.crt --key /$who.key)
  local code rc=0; code=$(x "$c" curl "${args[@]}" "$url") || rc=$?
  echo "$code $rc"
}

echo "== 1: the network-trusted door (http://server:8080)"
echo "intruder /orders $(get intruder http://10.77.0.10:8080/orders)" | tee "$OUT/results.txt"
echo "== 2: the identity door (https://server:8443)"
{
  echo "intruder-nocert /orders $(get intruder https://10.77.0.10:8443/orders)"
  echo "intruder-rogue-ca /orders $(get intruder https://10.77.0.10:8443/orders rogue)"
  echo "intruder-stolen-frontend-key /orders $(get intruder https://10.77.0.10:8443/orders frontend)"
  echo "batch /health $(get batch https://10.77.0.10:8443/health batch)"
  echo "batch /orders $(get batch https://10.77.0.10:8443/orders batch)"
  echo "frontend /orders $(get frontend https://10.77.0.10:8443/orders frontend)"
} | tee -a "$OUT/results.txt"
echo "== 3: a 90-second frontend certificate"
echo "short-fresh /orders $(get frontend https://10.77.0.10:8443/orders short)" | tee -a "$OUT/results.txt"
END=$(x server openssl x509 -in /pki/short.crt -noout -enddate | cut -d= -f2)
echo "short certificate expires: $END" | tee -a "$OUT/results.txt"
while [ "$(x server sh -c 'openssl x509 -in /pki/short.crt -noout -checkend 0 >/dev/null && echo valid || echo expired')" = valid ]; do sleep 5; done
sleep 2
echo "short-expired /orders $(get frontend https://10.77.0.10:8443/orders short)" | tee -a "$OUT/results.txt"
echo "== 4: decision log"
x server cat /decisions.jsonl | tee "$OUT/decisions.jsonl"

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
res = {l.split()[0] + ' ' + l.split()[1]: l.split()[2:] for l in open(d + '/results.txt') if l.split() and l.split()[0] != 'short' }
dec = [json.loads(l) for l in open(d + '/decisions.jsonl') if l.strip()]
ok = lambda k, code: res[k][0] == code and res[k][1] == '0'
tls_fail = lambda k: res[k][1] != '0' and res[k][0] == '000'
checks = [
  ('network-trusted door: the intruder read /orders (200)', ok('intruder /orders', '200')),
  ('identity door: no client certificate was refused at TLS', tls_fail('intruder-nocert /orders')),
  ('identity door: a certificate from another CA claiming the frontend identity was refused at TLS', tls_fail('intruder-rogue-ca /orders')),
  ('identity door: batch was authenticated and allowed /health (200) but denied /orders (403)', ok('batch /health', '200') and ok('batch /orders', '403')),
  ('identity door: frontend read /orders (200)', ok('frontend /orders', '200')),
  ('a stolen frontend key and certificate worked from the intruder (identity is only as safe as its key)', ok('intruder-stolen-frontend-key /orders', '200')),
  ('a 90-second certificate worked while valid and was refused at TLS after it expired', ok('short-fresh /orders', '200') and tls_fail('short-expired /orders')),
  ('every request that reached the application was logged with its identity and decision', any(x['identity'] == 'spiffe://lab.test/batch' and x['decision'] == 'deny' for x in dec) and any(x['port'] == 8080 and x['identity'] is None for x in dec)),
]
for name, okv in checks:
    print(('PASS' if okv else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(v) for _, v in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q "^FAIL" "$OUT/checks.txt" && exit 1 || exit 0
