"""Write two variants of the F8 OpenVEX statement for alpine:3.14.0 with the product as an OCI package URL.

Usage: make_vex.py <f8-openvex.json> <out-dir>
  vex-syft-purls.json   package purls as Syft writes them  (distro=alpine-3.14.0)
  vex-trivy-purls.json  package purls as Trivy writes them (distro=3.14.0)
"""
import json, sys

src, out = sys.argv[1:]
base = json.load(open(src, encoding="utf-8-sig"))
digest = "sha256%3Aadab3844f497ab9171f070d4cae4114b5aec565ac772e2f2579405b78be67c96"
product = f"pkg:oci/alpine@{digest}?repository_url=index.docker.io%2Flibrary%2Falpine"
for name, distro in (("syft", "alpine-3.14.0"), ("trivy", "3.14.0")):
    d = json.loads(json.dumps(base))
    d["@id"] = f"https://example.invalid/vex/alpine-3.14.0-{name}-purls"
    d["statements"][0]["products"] = [{"@id": product, "subcomponents": [
        {"@id": f"pkg:apk/alpine/{p}@1.1.1k-r0?arch=x86_64&distro={distro}"} for p in ("libssl1.1", "libcrypto1.1")]}]
    json.dump(d, open(f"{out}/vex-{name}-purls.json", "w", encoding="utf-8", newline="\n"), indent=2)
