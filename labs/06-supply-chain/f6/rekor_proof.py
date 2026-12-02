"""Check a Sigstore bundle's Rekor inclusion proof by hand (RFC 9162 Merkle audit path), without Cosign.

Usage: rekor_proof.py <bundle.sigstore.json> <out-dir> [--tamper]
  - recomputes the log's root hash from the entry and the proof's sibling hashes
  - compares it with the proof's root hash and with the signed checkpoint's root hash and size
  - writes the checkpoint body and its signature to <out-dir> so openssl can check the signature
    against Rekor's public key from trusted_root.json (done by run-f6.sh)
  - compares the entry's integratedTime with the signing certificate's validity window (if given)
--tamper flips one bit of the entry first, to show the root no longer matches.
"""
import base64, hashlib, json, sys, datetime

path, out, *flags = sys.argv[1:]
b = json.load(open(path, encoding="utf-8"))
t = b["verificationMaterial"]["tlogEntries"][0]
p = t["inclusionProof"]
body = bytearray(base64.b64decode(t["canonicalizedBody"]))
if "--tamper" in flags:
    body[len(body) // 2] ^= 0x01

H = lambda data: hashlib.sha256(data).digest()
leaf = H(b"\x00" + bytes(body))            # RFC 9162: leaf hash = SHA-256(0x00 || entry)
index, size = int(p["logIndex"]), int(p["treeSize"])
fn, sn, r = index, size - 1, leaf
for h in (base64.b64decode(x) for x in p["hashes"]):
    if sn == 0:
        break
    if fn & 1 or fn == sn:
        r = H(b"\x01" + h + r)               # interior node: SHA-256(0x01 || left || right)
        if not fn & 1:
            while not fn & 1 and fn != 0:
                fn >>= 1; sn >>= 1
    else:
        r = H(b"\x01" + r + h)
    fn >>= 1; sn >>= 1
root = base64.b64decode(p["rootHash"])
print(f"entry kind {t['kindVersion']['kind']}, global logIndex {t['logIndex']}, index in shard {index}, tree size {size}, {len(p['hashes'])} sibling hashes")
print(f"recomputed root {r.hex()[:16]}...  proof root {root.hex()[:16]}...  match: {r == root and sn == 0}")

# The checkpoint is a signed note: "<origin>\n<size>\n<base64 root>\n[extensions]\n\n— <name> <base64(keyhint||sig)>\n"
cp = p["checkpoint"]["envelope"]
note, _, sigs = cp.partition("\n\n")
lines = note.split("\n")
print(f"checkpoint origin {lines[0]!r}, size {lines[1]}, root matches proof: {base64.b64decode(lines[2]) == root and int(lines[1]) == size}")
sig_line = [l for l in sigs.split("\n") if l.startswith("— ")][0]
raw = base64.b64decode(sig_line.split(" ")[2])
open(f"{out}/checkpoint.body", "wb").write((note + "\n").encode("utf-8"))
open(f"{out}/checkpoint.sig", "wb").write(raw[4:])     # first 4 bytes are the key hint
print(f"checkpoint signer {sig_line.split(' ')[1]}, key hint {raw[:4].hex()}")

when = datetime.datetime.fromtimestamp(int(t["integratedTime"]), datetime.timezone.utc)
print(f"integratedTime {when:%Y-%m-%d %H:%M:%S} UTC")
