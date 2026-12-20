#!/bin/sh
# Runs inside a client pod: log in to Vault with a ServiceAccount token and try to read a secret.
# Usage: login.sh <token file> <secret path>
A=http://vault.vault.svc:8200
JWT=$(cat "$1")
R=$(curl -s -X POST "$A/v1/auth/kubernetes/login" -d "{\"role\":\"web\",\"jwt\":\"$JWT\"}")
TOKEN=$(echo "$R" | jq -r '.auth.client_token // empty')
if [ -z "$TOKEN" ]; then echo "login: denied: $(echo "$R" | jq -c '.errors')"; exit 0; fi
echo "login: ok, policies $(echo "$R" | jq -c '.auth.policies'), ttl $(echo "$R" | jq '.auth.lease_duration')s"
echo "read $2: $(curl -s -H "X-Vault-Token: $TOKEN" "$A/v1/$2" | jq -c '.data.data // .errors')"
