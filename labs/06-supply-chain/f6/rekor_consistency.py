"""Check that Rekor's log only grew between two tree heads (RFC 9162 consistency proof).

Usage: rekor_consistency.py <bundle.sigstore.json> <rekor-log.json> <proof.json>
  bundle      gives the old tree head (size and root from its inclusion proof's checkpoint)
  rekor-log   GET https://rekor.sigstore.dev/api/v1/log  (the current tree head)
  proof       GET https://rekor.sigstore.dev/api/v1/log/proof?firstSize=<old>&lastSize=<new>&treeID=<id>
Recomputes both roots from the proof hashes and compares them with the two tree heads.
"""
import base64, hashlib, json, sys

bundle, log, proof = (json.load(open(f, encoding="utf-8")) for f in sys.argv[1:4])
p = bundle["verificationMaterial"]["tlogEntries"][0]["inclusionProof"]
m, old_root = int(p["treeSize"]), base64.b64decode(p["rootHash"])
# Compare with the tree head fetched before the proof. The proof's own "rootHash" field is the root when the
# proof was generated; the log had already grown past lastSize by then (seen in the lab), so it differs.
n, new_root = int(log["treeSize"]), bytes.fromhex(log["rootHash"])
hashes = [bytes.fromhex(h) for h in proof["hashes"]]
H = lambda a, b: hashlib.sha256(b"\x01" + a + b).digest()

def verify(m, n, old_root, new_root, path):
    # RFC 9162 section 2.1.4.2
    if m == n:
        return not path and old_root == new_root
    path = list(path)
    if (m & (m - 1)) == 0:          # m is a power of two: the old root is the first node
        path.insert(0, old_root)
    fn, sn = m - 1, n - 1
    while fn & 1:
        fn >>= 1; sn >>= 1
    fr = sr = path[0]
    for c in path[1:]:
        if sn == 0:
            return False
        if fn & 1 or fn == sn:
            fr, sr = H(c, fr), H(c, sr)
            while not fn & 1 and fn != 0:
                fn >>= 1; sn >>= 1
        else:
            sr = H(sr, c)
        fn >>= 1; sn >>= 1
    return sn == 0 and fr == old_root and sr == new_root

print(f"old tree head: size {m} (from the bundle's checkpoint); current tree head: size {n}, root {new_root.hex()[:16]}...")
print(f"log grew by {n - m} entries; consistency proof has {len(hashes)} hashes")
print(f"consistent (old tree is a prefix of the current tree): {verify(m, n, old_root, new_root, hashes)}")
bad = bytearray(old_root); bad[0] ^= 1
print(f"same check with one bit of the old root changed: {verify(m, n, bytes(bad), new_root, hashes)}")
