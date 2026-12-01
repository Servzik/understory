"""K5 lab helper: search a folder of Syft JSON SBOMs (Python standard library only).

  k5sbom.py summary DIR                 packages per SBOM
  k5sbom.py find DIR NAME [NAME ...]    images holding a package with exactly one of these names, with versions and
                                        package URLs (purl)
  k5sbom.py findany DIR WORD            images holding a package whose name or purl contains WORD
"""
import glob, json, os, sys, time


def load(d):
    out = {}
    for f in sorted(glob.glob(os.path.join(d, "*.json"))):
        out[os.path.basename(f)[:-5]] = json.load(open(f, encoding="utf-8"))["artifacts"]
    return out


def main():
    cmd, d, args = sys.argv[1], sys.argv[2], sys.argv[3:]
    t0 = time.time(); sb = load(d)
    if cmd == "summary":
        res = {k: len(v) for k, v in sb.items()}
    elif cmd == "find":
        res = {}
        for img, arts in sb.items():
            hit = sorted({(a["name"], a["version"], a.get("purl", "")) for a in arts if a["name"] in args})
            if hit:
                res[img] = [list(h) for h in hit]
    else:
        w = args[0]; res = {}
        for img, arts in sb.items():
            hit = sorted({(a["name"], a["version"], a.get("purl", "")) for a in arts if w in a["name"] or w in a.get("purl", "")})
            if hit:
                res[img] = [list(h) for h in hit]
    print(json.dumps({"result": res, "seconds": round(time.time() - t0, 3)}))


if __name__ == "__main__":
    main()
