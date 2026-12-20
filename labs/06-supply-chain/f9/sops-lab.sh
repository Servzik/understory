#!/bin/sh
# Runs inside an Alpine container with sops and age mounted at /b. Working directory /w (scratch).
# updatekeys and rotate must decrypt the data key first, so they need a key that can (here the team key).
# SOPS with age: what is encrypted, who can decrypt, what tampering does, and what removing a recipient does.
set -u
SOPS=/b/sops
KEYGEN=/b/age/age-keygen
rm -f /w/*.key /w/*.yaml /w/err.txt
for k in team ci outsider; do $KEYGEN -o /w/$k.key 2>/dev/null; done      # age 1.4 default: post-quantum hybrid
pub() { grep "public key" /w/$1.key | cut -d" " -f4; }
echo "age-keygen default key type: $(pub team | cut -c1-8)... ($(pub team | wc -c) characters)"
cp /in/secret.yaml /w/secret.yaml
cat > /w/.sops.yaml <<EOF
creation_rules:
  - path_regex: secret.*\.yaml$
    encrypted_regex: ^(data|stringData)$
    age: $(pub team),$(pub ci)
EOF
$SOPS --encrypt --in-place /w/secret.yaml
echo "--- the encrypted file (values shortened)"
sed -E 's/(ENC\[AES256_GCM,data:)[^,]{8}[^,]*/\1.../; s/(recipient: age1pq1)[a-z0-9]*/\1.../; s/(-----BEGIN AGE ENCRYPTED FILE-----).*/\1 .../' /w/secret.yaml \
  | grep -v -E '^\s+[A-Za-z0-9+/=]{20,}$|END AGE' | head -24
cp /w/secret.yaml /w/secret.v1.yaml
dec() { SOPS_AGE_KEY_FILE=/w/$1.key $SOPS --decrypt "$2" 2>&1 | grep -E 'password:|rror|MAC|failed' | head -1 | cut -c1-110; }
echo "--- who can decrypt"
echo "team key:     $(dec team /w/secret.yaml)"
echo "ci key:       $(dec ci /w/secret.yaml)"
echo "outsider key: $(dec outsider /w/secret.yaml)"
echo "--- encrypting the same plain text twice"
cp /in/secret.yaml /w/secret.again.yaml; $SOPS --encrypt --in-place /w/secret.again.yaml
a=$(grep 'password:' /w/secret.yaml); b=$(grep 'password:' /w/secret.again.yaml)
[ "$a" = "$b" ] && echo "password ciphertext identical" || echo "password ciphertext differs between the two encryptions"
echo "--- tampering"
sed 's/name: payments-db/name: payments-db-renamed/' /w/secret.v1.yaml > /w/secret.renamed.yaml
echo "unencrypted field changed (metadata.name): $(dec team /w/secret.renamed.yaml)"
sed -E 's/(password: ENC\[AES256_GCM,data:)(.)/\1A\2/' /w/secret.v1.yaml > /w/secret.flipped.yaml
echo "one character added to the password ciphertext: $(dec team /w/secret.flipped.yaml)"
echo "--- removing the ci recipient"
sed -i "s/,$(pub ci)//" /w/.sops.yaml
SOPS_AGE_KEY_FILE=/w/team.key $SOPS updatekeys --yes /w/secret.yaml >/dev/null 2>&1 || echo "updatekeys failed"
echo "recipients after updatekeys: $(grep -c 'recipient:' /w/secret.yaml)"
echo "ci key, new file:            $(dec ci /w/secret.yaml)"
echo "ci key, old copy (Git history): $(dec ci /w/secret.v1.yaml)"
d1=$(grep 'password:' /w/secret.v1.yaml); d2=$(grep 'password:' /w/secret.yaml)
[ "$d1" = "$d2" ] && echo "updatekeys left the value ciphertext unchanged (same data key, re-wrapped)" || echo "updatekeys changed the value ciphertext"
SOPS_AGE_KEY_FILE=/w/team.key $SOPS rotate --in-place /w/secret.yaml >/dev/null 2>&1 || echo "rotate failed"
d3=$(grep 'password:' /w/secret.yaml)
[ "$d3" = "$d2" ] && echo "after rotate: value ciphertext unchanged" || echo "after rotate: new data key, value ciphertext changed"
echo "team key after rotate: $(dec team /w/secret.yaml)"
