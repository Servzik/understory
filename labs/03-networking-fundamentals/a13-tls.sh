#!/usr/bin/env bash
# A13 lab: TLS, PKI and mutual TLS. Runs INSIDE a privileged container (see run-a13.sh).
#
#   client 10.5.0.1 ──veth── server 10.5.0.2   (netem adds 50 ms each way in section 7)
#
# A private PKI is built with openssl: a root CA, an intermediate CA, and leaf certificates
# signed by the intermediate. Servers are tls_server.py (Python ssl) on different ports.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
P=/tmp/pki
mkdir -p "$P" && cd "$P"

section "Setup: network"
ip netns add client; ip netns add server
ip link add c0 type veth peer name s0
ip link set c0 netns client; ip link set s0 netns server
nsx client ip link set c0 name eth0; nsx server ip link set s0 name eth0
for ns in client server; do nsx "$ns" ip link set lo up; nsx "$ns" ip link set eth0 up; done
nsx client ip addr add 10.5.0.1/24 dev eth0; nsx server ip addr add 10.5.0.2/24 dev eth0
echo "$(openssl version)"

section "1. Build a private PKI: root CA -> intermediate CA -> leaf certificates"
cat > ext.cnf <<'EOF'
[req]
distinguished_name = dn
[dn]
[ca_root]
basicConstraints = critical, CA:true
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[ca_int]
basicConstraints = critical, CA:true, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
[leaf]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = @alt
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
[client]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
[alt]
DNS.1 = shop.lab.test
EOF
q() { "$@" >/tmp/openssl.log 2>&1 || { echo "openssl failed: $*"; cat /tmp/openssl.log; exit 1; }; }
q openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 -subj "/CN=Lab Root CA" \
  -keyout root.key -out root.crt -config ext.cnf -extensions ca_root
issue() { # issue <name> <subject CN> <signer> <extension section> [san]
  local n=$1 cn=$2 signer=$3 ext=$4 san=${5:-}
  q openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$cn" -keyout "$n.key" -out "$n.csr"
  if [ -n "$san" ]; then sed "s/^DNS.1 = .*/DNS.1 = $san/" ext.cnf > "ext-$n.cnf"; else cp ext.cnf "ext-$n.cnf"; fi
  q openssl x509 -req -in "$n.csr" -CA "$signer.crt" -CAkey "$signer.key" -CAcreateserial -days 30 \
    -extfile "ext-$n.cnf" -extensions "$ext" -out "$n.crt"
}
issue int   "Lab Intermediate CA" root ca_int
issue shop  "shop.lab.test"       int  leaf  shop.lab.test
issue other "other.lab.test"      int  leaf  other.lab.test
issue alice "alice"               int  client
cat shop.crt int.crt  > shop-chain.pem     # leaf + intermediate: what a server should send
cat other.crt int.crt > other-chain.pem
# An expired certificate, made with `openssl ca`, which can set explicit validity dates.
mkdir -p ca && : > ca/index.txt && echo 1000 > ca/serial
cat > ca.cnf <<EOF
[ca]
default_ca = lab
[lab]
dir = $P/ca
database = \$dir/index.txt
serial = \$dir/serial
new_certs_dir = \$dir
certificate = $P/int.crt
private_key = $P/int.key
default_md = sha256
policy = any
copy_extensions = none
[any]
commonName = supplied
EOF
q openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=shop.lab.test" -keyout old.key -out old.csr
q openssl ca -batch -config ca.cnf -in old.csr -out old.crt -startdate 20240101000000Z -enddate 20240201000000Z \
  -extfile ext.cnf -extensions leaf -notext
cat old.crt int.crt > old-chain.pem
for c in root int shop old alice; do
  printf '  %-6s subject=%-22s issuer=%-22s %s\n' "$c" \
    "$(openssl x509 -in $c.crt -noout -subject | sed 's/.*CN *= *//')" \
    "$(openssl x509 -in $c.crt -noout -issuer  | sed 's/.*CN *= *//')" \
    "$(openssl x509 -in $c.crt -noout -enddate)"
done
openssl verify -CAfile root.crt -untrusted int.crt shop.crt && ok "chain verifies: shop.lab.test <- Lab Intermediate CA <- Lab Root CA" || bad "chain does not verify"
echo "the leaf's extensions:"; openssl x509 -in shop.crt -noout -ext subjectAltName,extendedKeyUsage,basicConstraints | sed 's/^/  /'

section "2. Servers"
S=/lab/tls_server.py
nsx server python3 $S 8443 shop-chain.pem shop.key --sni other.lab.test=other-chain.pem:other.key >/tmp/s1.log 2>&1 &
nsx server python3 $S 8444 shop.crt       shop.key   >/tmp/s2.log 2>&1 &     # forgets the intermediate
nsx server python3 $S 8445 old-chain.pem  old.key    >/tmp/s3.log 2>&1 &     # expired certificate
nsx server python3 $S 8446 shop-chain.pem shop.key --client-ca root.crt >/tmp/s4.log 2>&1 &   # mTLS required
nsx server python3 $S 8447 shop-chain.pem shop.key --max-tls 1.2 >/tmp/s5.log 2>&1 &   # TLS 1.2 only
sleep 1.5
R="--resolve other.lab.test:8443:10.5.0.2"
for port in 8443 8444 8445 8446 8447; do R="$R --resolve shop.lab.test:$port:10.5.0.2"; done
cp root.crt /tmp/root.crt; cp alice.crt alice.key /tmp/
c() { nsx client curl -sS --max-time 5 --cacert /tmp/root.crt $R "$@" 2>&1; }

section "3. The good case, and what the client was shown"
out=$(c https://shop.lab.test:8443/); echo "curl: $out"
[ "${out#tls=}" != "$out" ] && ok "verified against the private root" || bad "good case failed"
nsx client sh -c "openssl s_client -connect 10.5.0.2:8443 -servername shop.lab.test -CAfile /tmp/root.crt -showcerts </dev/null 2>/dev/null" > /tmp/sc.txt
echo "certificates the server sent:"; grep -E '^ *[0-9] s:' /tmp/sc.txt | sed 's/^/  /'
grep -E 'Verify return code|Protocol *:' /tmp/sc.txt | sed 's/^ *//; s/^/  /'

section "4. The server forgets the intermediate"
out=$(c https://shop.lab.test:8444/); echo "curl: $out"
echo "$out" | grep -qi 'unable to get local issuer' && ok "a missing intermediate fails verification" || bad "missing intermediate not detected"
cat root.crt int.crt > /tmp/root-and-int.crt
out=$(nsx client curl -sS --max-time 5 --cacert /tmp/root-and-int.crt $R https://shop.lab.test:8444/ 2>&1)
echo "same server, client already holding the intermediate: $out"
[ "${out#tls=}" != "$out" ] && ok "a client that already has the intermediate succeeds: why 'it works in my browser'" || bad "unexpected"

section "5. Name and date checks"
out=$(nsx client curl -sS --max-time 5 --cacert /tmp/root.crt --resolve wrong.lab.test:8443:10.5.0.2 https://wrong.lab.test:8443/ 2>&1); echo "wrong name: $out"
echo "$out" | grep -qiE 'subject name|does not match|no alternative' && ok "hostname not in the certificate's SAN is rejected" || bad "wrong name accepted"
out=$(c https://shop.lab.test:8445/); echo "expired: $out"
echo "$out" | grep -qi 'expired' && ok "an expired certificate is rejected, however valid the chain" || bad "expired cert accepted"

section "6. SNI picks the certificate"
for name in shop.lab.test other.lab.test; do
  cn=$(nsx client sh -c "openssl s_client -connect 10.5.0.2:8443 -servername $name </dev/null 2>/dev/null | openssl x509 -noout -subject" | sed 's/.*CN *= *//')
  echo "SNI $name -> certificate for $cn"
done
cn=$(nsx client sh -c "openssl s_client -connect 10.5.0.2:8443 -noservername </dev/null 2>/dev/null | openssl x509 -noout -subject" | sed 's/.*CN *= *//')
echo "no SNI -> certificate for $cn (the default)"
[ "$cn" = "shop.lab.test" ] && ok "one IP and port served two certificates, chosen by SNI; without SNI the default" || bad "SNI selection unexpected"

section "7. Handshake round trips: TLS 1.3 vs TLS 1.2 (RTT 100 ms)"
for ns in client server; do nsx "$ns" tc qdisc add dev eth0 root netem delay 50ms; done
# Time the handshake inside the client library: from TCP connected to TLS handshake complete.
# (curl 7.87's time_appconnect minus time_connect showed one round trip more than the packet capture,
# so the lab does not rely on it; see VERIFY.md V-023.)
cat > /tmp/hs_time.py <<'EOF'
import socket, ssl, sys, time
port, ver = int(sys.argv[1]), sys.argv[2]
ctx = ssl.create_default_context(cafile="/tmp/root.crt")
ctx.maximum_version = ssl.TLSVersion.TLSv1_2 if ver == "1.2" else ssl.TLSVersion.TLSv1_3
def once():
    s = socket.create_connection(("10.5.0.2", port))
    t = time.perf_counter()
    ss = ctx.wrap_socket(s, server_hostname="shop.lab.test")      # performs the handshake
    dt = time.perf_counter() - t
    v = ss.version(); ss.close(); return dt, v
once()                                                                # warm-up: ARP, server threads
dt, v = once()
print(f"{dt:.3f} {v}")
EOF
read -r t13 v13 <<<"$(nsx client python3 /tmp/hs_time.py 8443 1.3)"
read -r t12 v12 <<<"$(nsx client python3 /tmp/hs_time.py 8447 1.2)"
echo "$v13 handshake: $t13 s    $v12 handshake: $t12 s    (from TCP connected to handshake complete)"
python3 -c "import sys; sys.exit(0 if 0.08 < $t13 < 0.15 and 0.18 < $t12 < 0.26 else 1)" \
  && ok "TLS 1.3 needs one round trip, TLS 1.2 two" || bad "unexpected handshake times"

section "8. Session resumption"
# In TLS 1.3 the session ticket arrives AFTER the handshake, so keep the first connection open briefly.
nsx client sh -c "sleep 1 | openssl s_client -connect 10.5.0.2:8443 -servername shop.lab.test -CAfile /tmp/root.crt -sess_out /tmp/sess.pem >/dev/null 2>&1
                  sleep 1 | openssl s_client -connect 10.5.0.2:8443 -servername shop.lab.test -CAfile /tmp/root.crt -sess_in /tmp/sess.pem 2>/dev/null" > /tmp/resume.txt
grep -E '^(New|Reused)' /tmp/resume.txt | head -1 | sed 's/^/  second connection: /'
grep -q '^Reused' /tmp/resume.txt && ok "the second connection resumed the session from its ticket (no certificate exchange)" || bad "no resumption"
for ns in client server; do nsx "$ns" tc qdisc del dev eth0 root; done

section "9. Mutual TLS"
out=$(c https://shop.lab.test:8446/); echo "no client certificate: $out"
echo "$out" | grep -qiE 'alert|certificate required|handshake|reset' && ok "the server refused a client without a certificate" || bad "mTLS not enforced"
out=$(c --cert /tmp/alice.crt --key /tmp/alice.key https://shop.lab.test:8446/); echo "alice's leaf certificate only: $out"
echo "$out" | grep -qi 'unknown ca' && ok "the server trusts only the root, so a client that omits its intermediate is rejected" || bad "unexpected result without the client chain"
cat /tmp/alice.crt int.crt > /tmp/alice-chain.pem
out=$(c --cert /tmp/alice-chain.pem --key /tmp/alice.key https://shop.lab.test:8446/); echo "alice's certificate plus intermediate: $out"
echo "$out" | grep -q 'client_cert_cn=alice' && ok "with its chain, the client is verified and the server knows who it is" || bad "mTLS with chain failed"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
