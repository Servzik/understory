#!/usr/bin/env bash
# F9 lab: three ways to get a secret to a workload, measured on kind.
#
#   Part 1  Vault Kubernetes auth: audience, ServiceAccount and policy checks
#   Part 2  Vault dynamic PostgreSQL credentials: lease expiry, early revocation, revoke by prefix, root rotation
#   Part 3  External Secrets Operator: sync, rotation into a Secret, a mounted file and an env var
#   Part 4  ESO when Vault refuses, when the key disappears, and when the ExternalSecret is deleted
#   Part 5  SOPS with age: what is encrypted, who can decrypt, tampering, removing a recipient, rotation
#
# Vault runs in DEV MODE (in memory, root token "root"): a lab, never production.
# Needs: Docker, kind, kubectl, helm, internet. About 8 minutes. KEEP=1 keeps the cluster `f9`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
ESO_CHART=2.15.0
SOPS_VER=v3.13.3 AGE_VER=v1.4.0
M=f9/manifests
O=out/f9
K="kubectl --context kind-f9"
V="$K -n vault exec deploy/vault -- vault"
SRC="$(pwd -W 2>/dev/null || pwd)"
mkdir -p $O/bin $O/sops
export HELM_REPOSITORY_CONFIG="$PWD/$O/helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/$O/helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 5; done; return 1; }
field() { grep -o "\"$1\": \"[^\"]*\"" | sed -n 1p | cut -d'"' -f4; }        # crude JSON field from vault -format=json
pg() { $K -n db exec deploy/postgres -- psql -U postgres -tA -c "$1" | tr -d '\r'; }
pgtry() { # pgtry <user> <password>: log in through the Service from another pod (password authentication)
  $K -n db exec psql -- env PGPASSWORD="$2" PGCONNECT_TIMEOUT=5 psql -h postgres.db.svc -U "$1" -d postgres -tA \
    -c 'select current_user' 2>&1 | grep -v 'command terminated' | tail -1 | sed 's/.*FATAL: */FATAL: /' | cut -c1-80
}
login() { $K -n app exec "$1" -- sh /tmp/login.sh "$2" "$3"; }

banner "Setup: kind cluster f9, Vault 2.2.2 (dev), PostgreSQL 18.7, ESO $ESO_CHART"
kind get clusters | grep -qx f9 || kind create cluster --config f9/kind-config.yaml --wait 180s
$K apply -f $M/vault.yaml -f $M/postgres.yaml -f $M/app.yaml -f $M/clients.yaml -f $M/psql-client.yaml >/dev/null
$K -n vault rollout status deploy/vault --timeout=400s >/dev/null
$K -n db rollout status deploy/postgres --timeout=400s >/dev/null
$K -n app wait --for=condition=Ready pod/web pod/other --timeout=400s >/dev/null
$K -n db wait --for=condition=Ready pod/psql --timeout=400s >/dev/null
$V version
if ! helm --kube-context kind-f9 -n external-secrets status external-secrets >/dev/null 2>&1; then
  retry helm --kube-context kind-f9 install external-secrets external-secrets --repo https://charts.external-secrets.io \
    --version $ESO_CHART -n external-secrets --create-namespace >$O/helm.log 2>&1
fi
$K -n external-secrets rollout status deploy/external-secrets-webhook --timeout=400s >/dev/null
$K -n external-secrets rollout status deploy/external-secrets --timeout=400s >/dev/null

banner "Part 1: Vault Kubernetes auth"
$V auth enable kubernetes >/dev/null
$V write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null
$V kv put secret/app/db username=app password=v1-initial >/dev/null
$V kv put secret/billing/db password=billing-secret >/dev/null
printf 'path "secret/data/app/*" {\n  capabilities = ["read"]\n}\n' | $K -n vault exec -i deploy/vault -- vault policy write app-read - >/dev/null
$V write auth/kubernetes/role/web bound_service_account_names=web bound_service_account_namespaces=app \
  policies=app-read ttl=10m audience=vault >/dev/null
for p in web other; do $K -n app exec -i $p -- sh -c 'cat > /tmp/login.sh' < f9/login.sh; done
TOK=/var/run/secrets/vault/token DEF=/var/run/secrets/kubernetes.io/serviceaccount/token
echo "-- SA web, token for audience vault, secret/app/db:";  r1=$(login web $TOK secret/data/app/db); echo "$r1"
echo "-- SA web, default token (audience: the API server):"; r2=$(login web $DEF secret/data/app/db); echo "$r2"
echo "-- SA other, token for audience vault:";               r3=$(login other $TOK secret/data/app/db); echo "$r3"
echo "-- SA web, secret/billing/db (outside its policy):";   r4=$(login web $TOK secret/data/billing/db); echo "$r4"
case "$r1" in *v1-initial*) ;; *) fail "web could not read its secret" ;; esac
case "$r2$r3" in *"login: ok"*) fail "a login that should be denied succeeded" ;; esac
case "$r4" in *"permission denied"*) ;; *) fail "billing was readable" ;; esac

banner "Part 2: dynamic PostgreSQL credentials"
$V secrets enable database >/dev/null
$V write database/config/pg plugin_name=postgresql-database-plugin \
  'connection_url=postgresql://{{username}}:{{password}}@postgres.db.svc:5432/postgres?sslmode=disable' \
  allowed_roles=app username=postgres password=lab-root-password >/dev/null
$V write database/roles/app db_name=pg \
  "creation_statements=CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';" \
  default_ttl=45s max_ttl=90s >/dev/null
c=$($V read -format=json database/creds/app); U=$(echo "$c" | field username); P=$(echo "$c" | field password)
echo "issued $U, lease $(echo "$c" | grep -o '"lease_duration": [0-9]*' | grep -o '[0-9]*$')s"
echo "login with it through the Service: $(pgtry "$U" "$P")"
echo "same user, wrong password:         $(pgtry "$U" wrong)"
t0=$(date +%s)
until [ "$(pg "select count(*) from pg_roles where rolname='$U'")" = 0 ] || [ $(( $(date +%s) - t0 )) -gt 120 ]; do sleep 2; done
echo "role dropped by Vault $(( $(date +%s) - t0 )) s after issue + login checks (lease 45 s)"
echo "login with it now:                 $(pgtry "$U" "$P")"
c=$($V read -format=json database/creds/app); U=$(echo "$c" | field username); P=$(echo "$c" | field password); L=$(echo "$c" | field lease_id)
$V lease revoke "$L" >/dev/null
echo "issued another, revoked at once; login: $(pgtry "$U" "$P")"
for i in 1 2 3; do $V read -format=json database/creds/app >/dev/null; done
echo "three more issued: $(pg "select count(*) from pg_roles where rolname like 'v-token-app-%'") dynamic roles exist"
$V lease revoke -prefix database/creds/app >/dev/null
echo "after lease revoke -prefix database/creds/app: $(pg "select count(*) from pg_roles where rolname like 'v-token-app-%'") dynamic roles"
$V write -f database/rotate-root/pg >/dev/null
echo "after rotate-root, the original postgres password: $(pgtry postgres lab-root-password)"
c=$($V read -format=json database/creds/app); echo "Vault still issues credentials: $(echo "$c" | field username | cut -c1-24)..."
$V lease revoke -prefix database/creds/app >/dev/null

banner "Part 3: External Secrets Operator"
$V write auth/kubernetes/role/eso bound_service_account_names=eso-reader bound_service_account_namespaces=app \
  policies=app-read ttl=10m audience=vault >/dev/null
$K apply -f $M/eso.yaml >/dev/null
es() { $K -n app get externalsecret db-creds -o jsonpath='{.status.conditions[0].reason}' 2>/dev/null; }
sec() { $K -n app get secret db-creds -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null; }
for i in $(seq 1 90); do [ "$(es)" = SecretSynced ] && break; sleep 2; done
$K -n app wait --for=condition=Ready pod/consumer --timeout=300s >/dev/null
echo "ExternalSecret $(es); Secret db-creds=$(sec); owner $($K -n app get secret db-creds -o jsonpath='{.metadata.ownerReferences[0].kind}')"
echo "pod: env DB_PASSWORD=$($K -n app exec consumer -- printenv DB_PASSWORD), file /etc/creds/password=$($K -n app exec consumer -- cat /etc/creds/password)"
$V kv put secret/app/db username=app password=v2-rotated >/dev/null
t0=$(date +%s)
until [ "$(sec)" = v2-rotated ] || [ $(( $(date +%s) - t0 )) -gt 120 ]; do sleep 1; done
echo "rotated in Vault: Kubernetes Secret updated after $(( $(date +%s) - t0 )) s (refreshInterval 10s)"
until [ "$($K -n app exec consumer -- cat /etc/creds/password)" = v2-rotated ] || [ $(( $(date +%s) - t0 )) -gt 240 ]; do sleep 2; done
echo "mounted file updated after $(( $(date +%s) - t0 )) s"
envv=$($K -n app exec consumer -- printenv DB_PASSWORD); echo "env var in the running pod: $envv"
[ "$envv" = v1-initial ] || fail "env var changed in a running pod"

banner "Part 4: ESO when things go wrong"
$V delete auth/kubernetes/role/eso >/dev/null
$V kv put secret/app/db username=app password=v3-while-denied >/dev/null
sleep 25
msg=$($K -n app get externalsecret db-creds -o jsonpath='{.status.conditions[0].message}')
echo "Vault role for ESO deleted, value changed: ExternalSecret $(es) ($msg); Secret still $(sec)"
[ "$(sec)" = v2-rotated ] || fail "Secret changed or vanished while denied"
$V write auth/kubernetes/role/eso bound_service_account_names=eso-reader bound_service_account_namespaces=app \
  policies=app-read ttl=10m audience=vault >/dev/null
sleep 25
echo "role restored: ExternalSecret $(es); Secret $(sec)"
$V kv metadata delete secret/app/db >/dev/null
sleep 25
echo "key deleted in Vault: ExternalSecret $(es); Secret $(sec)"
$K -n app delete externalsecret db-creds >/dev/null
sleep 5
echo "ExternalSecret deleted: $($K -n app get secret db-creds 2>&1 | tail -1)"
$K -n app delete pod consumer --wait=false >/dev/null
$K -n app run newpod --image=nicolaka/netshoot:v0.9 --restart=Never --overrides='{"spec":{"containers":[{"name":"newpod","image":"nicolaka/netshoot:v0.9","command":["sleep","infinity"],"env":[{"name":"P","valueFrom":{"secretKeyRef":{"name":"db-creds","key":"password"}}}]}]}}' >/dev/null
sleep 15
echo "a new pod that needs db-creds: $($K -n app get pod newpod -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}')"

banner "Part 5: SOPS $SOPS_VER with age $AGE_VER"
if [ ! -x $O/bin/sops ]; then
  retry curl -4 -fsSL -o $O/bin/sops https://github.com/getsops/sops/releases/download/$SOPS_VER/sops-$SOPS_VER.linux.amd64
  retry curl -4 -fsSL -o $O/bin/sops.checksums.txt https://github.com/getsops/sops/releases/download/$SOPS_VER/sops-$SOPS_VER.checksums.txt
  want=$(grep 'linux.amd64$' $O/bin/sops.checksums.txt | cut -d' ' -f1); got=$(sha256sum $O/bin/sops | cut -d' ' -f1)
  [ "$want" = "$got" ] || { rm -f $O/bin/sops; fail "sops checksum"; }
  chmod +x $O/bin/sops
fi
if [ ! -x $O/bin/age/age ]; then
  retry curl -4 -fsSL -o $O/bin/age.tar.gz https://github.com/FiloSottile/age/releases/download/$AGE_VER/age-$AGE_VER-linux-amd64.tar.gz
  tar -xzf $O/bin/age.tar.gz -C $O/bin
fi
echo "sops sha256 matches its release checksums file; age archive sha256 $(sha256sum $O/bin/age.tar.gz | cut -c1-16)... (not checked against a published file)"
docker run --rm -v "$SRC/$O/bin:/b:ro" -v "$SRC/$O/sops:/w" -v "$SRC/f9/sops:/in:ro" -v "$SRC/f9/sops-lab.sh:/lab.sh:ro" \
  -w /w alpine:3.14.0 sh /lab.sh | tee $O/sops.txt
grep -q "outsider key: .*failed" $O/sops.txt || fail "outsider decrypted"
grep -q "MAC mismatch" $O/sops.txt || fail "tampered field not detected"
grep -q "ci key, new file: .*failed" $O/sops.txt || fail "removed recipient still decrypts the new file"
grep -q "old copy (Git history): .*s3cret" $O/sops.txt || fail "old copy no longer decrypts"

banner "F9 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name f9 >/dev/null 2>&1 && echo "cluster f9 deleted"; fi
