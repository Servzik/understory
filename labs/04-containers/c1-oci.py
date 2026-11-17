"""C1 lab helper: walk an OCI image layout produced by `docker save` and check every digest.

Usage: python3 c1-oci.py <dir-with-index.json> [platform]
Prints the chain index -> (nested index) -> manifest -> config + layers, verifies that each blob's
SHA-256 equals its name, and compares each compressed layer digest with the config's diff_id
(the SHA-256 of the uncompressed tar).
"""
import gzip, hashlib, json, os, sys

root = sys.argv[1]
want = sys.argv[2] if len(sys.argv) > 2 else "linux/amd64"
blob = lambda d: os.path.join(root, "blobs", *d.split(":"))
sha = lambda b: "sha256:" + hashlib.sha256(b).hexdigest()
bad = 0

def read(desc):
    global bad
    data = open(blob(desc["digest"]), "rb").read()
    ok = sha(data) == desc["digest"] and len(data) == desc["size"]
    bad += not ok
    return data, ok

def short(d):
    return d[:19] + "..."

idx = json.load(open(os.path.join(root, "index.json")))
desc = idx["manifests"][0]
depth = 0
while desc["mediaType"].endswith("index.v1+json") or desc["mediaType"].endswith("manifest.list.v2+json"):
    data, ok = read(desc)
    sub = json.loads(data)
    def plat(m):
        p = m.get("platform", {})
        return f'{p.get("os", "?")}/{p.get("architecture", "?")}' + (f'/{p["variant"]}' if p.get("variant") else "")
    att = lambda m: m.get("annotations", {}).get("vnd.docker.reference.type") == "attestation-manifest"
    imgs = [m for m in sub["manifests"] if not att(m)]
    atts = [m for m in sub["manifests"] if att(m)]
    print(f"{'  ' * depth}index {short(desc['digest'])} ({desc['size']} bytes, hash ok: {ok}): {len(sub['manifests'])} entries, "
          f"{len(imgs)} platform images ({', '.join(plat(m) for m in imgs)}) and {len(atts)} attestation manifests")
    present = [m for m in sub["manifests"] if os.path.exists(blob(m["digest"]))]
    pick = [m for m in present if plat(m).startswith(want) and not att(m)] or present
    print(f"{'  ' * depth}  blobs present locally for {len(present)} of them "
          f"({', '.join('attestation for ' + short(m['annotations']['vnd.docker.reference.digest']) if att(m) else plat(m) for m in present)}); following {want}")
    desc = pick[0]; depth += 1

data, ok = read(desc)
man = json.loads(data)
print(f"{'  ' * depth}manifest {short(desc['digest'])} ({desc['size']} bytes, hash ok: {ok})")
cdata, cok = read(man["config"])
cfg = json.loads(cdata)
print(f"{'  ' * depth}  config {short(man['config']['digest'])} ({man['config']['size']} bytes, hash ok: {cok}): "
      f"os {cfg.get('os')}, arch {cfg.get('architecture')}, Cmd {cfg.get('config', {}).get('Cmd')}")
for i, (layer, diff_id) in enumerate(zip(man["layers"], cfg["rootfs"]["diff_ids"])):
    raw, lok = read(layer)
    un = gzip.decompress(raw) if layer["mediaType"].endswith("gzip") else raw
    print(f"{'  ' * depth}  layer {i}: {short(layer['digest'])} {layer['size']:>9} bytes compressed (hash ok: {lok}); "
          f"uncompressed {len(un)} bytes, sha256 matches diff_id {short(diff_id)}: {sha(un) == diff_id}")
    bad += sha(un) != diff_id
print(f"{'  ' * depth}history: {len(cfg.get('history', []))} entries, "
      f"{sum(1 for h in cfg.get('history', []) if h.get('empty_layer'))} without a layer")
print(f"digest mismatches: {bad}")
