#!/usr/bin/env bash
# F5 lab: what an SBOM sees, why two scanners disagree, and what VEX needs to be honoured.
#
#   Part 1  Build two images with the same old `requests`: pip-installed, and vendored without metadata
#   Part 2  Syft SBOMs (Syft JSON, CycloneDX, SPDX): what each lists; the vendored code is invisible
#   Part 3  Grype and Trivy on the same three images: counts, overlap, why they differ
#   Part 4  The same scanner on two SBOMs of one image (Syft's and Trivy's)
#   Part 5  Gate filters: how many findings each common policy leaves
#   Part 6  VEX: one OpenVEX statement under Trivy and Grype, in three identifier forms
#
# Counts change as the vulnerability databases update; the script asserts relations, not numbers.
# Needs: Docker, syft and grype on PATH, internet (base images, PyPI, both scanners' databases).
# About 6 minutes. Output: out/f5/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1 PYTHONIOENCODING=utf-8
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
TRIVY=aquasec/trivy@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb   # 0.76.2
O=out/f5
SRC="$(pwd -W 2>/dev/null || pwd)"
mkdir -p $O
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 4; done; return 1; }
trivy() { docker run --rm -v "$SRC:/src" -v f5-trivy-cache:/root/.cache/trivy "$TRIVY" "$@"; }
json() { "$PY" -c "$1" "${@:2}"; }

banner "Part 1: two images, same old requests"
retry docker pull -q python:3.9.0-slim >/dev/null
retry docker pull -q alpine:3.14.0 >/dev/null
for v in pip vendored; do retry docker build -q -t f5-$v:lab f5/$v >/dev/null; done
echo "requests version inside f5-pip:      $(docker run --rm f5-pip:lab)"
echo "requests version inside f5-vendored: $(docker run --rm f5-vendored:lab)"
for i in f5-pip f5-vendored; do docker save -o $O/$i.tar $i:lab; done
docker save -o $O/alpine-3.14.0.tar alpine:3.14.0
syft version | grep -E '^Version'
retry grype db update >/dev/null
grype version | grep -E '^Version'; grype db status | grep -E '^Built'

banner "Part 2: Syft SBOMs"
for v in pip vendored; do
  syft docker-archive:$O/f5-$v.tar -q -o json=$O/$v.syft.json -o cyclonedx-json=$O/$v.cdx.json -o spdx-json=$O/$v.spdx.json
done
json '
import collections, json, sys
O = sys.argv[1]
n = {}
for v in ("pip", "vendored"):
    s = json.load(open(f"{O}/{v}.syft.json", encoding="utf-8"))["artifacts"]
    c = json.load(open(f"{O}/{v}.cdx.json", encoding="utf-8"))
    x = json.load(open(f"{O}/{v}.spdx.json", encoding="utf-8"))
    types = collections.Counter(a["type"] for a in s)
    ctypes = collections.Counter(k.get("type") for k in c["components"])
    py = sorted(a["name"] for a in s if a["type"] == "python")
    n[v] = len(py)
    print(f"{v:<9} syft packages {len(s)} {dict(types)}")
    print(f"{"":<9} CycloneDX {c.get("specVersion")}: {dict(ctypes)}; SPDX {x.get("spdxVersion")}: {len(x["packages"])} packages, {len(x.get("files", []))} files")
    print(f"{"":<9} python packages: {py}")
req = [k for k in json.load(open(f"{O}/pip.cdx.json", encoding="utf-8"))["components"] if k.get("name") == "requests"][0]
print(f"requests in CycloneDX: purl {req.get("purl")}, cpe {req.get("cpe")}")
if not n["vendored"] < n["pip"]: sys.exit("UNEXPECTED: vendored packages were listed")
' $O

banner "Part 3: Grype and Trivy on the same images"
trivy --version | sed -n 1p
for img in f5-pip f5-vendored alpine-3.14.0; do
  grype docker-archive:$O/$img.tar -q -o json --file $O/$img.grype.json 2>/dev/null || true
  retry trivy image --quiet --format json --output /src/$O/$img.trivy.json --input /src/$O/$img.tar
  echo "--- $img"
  "$PY" f5/compare.py $O/$img.grype.json $O/$img.trivy.json requests urllib3 | tee $O/$img.compare.txt
done
grep -q "^requests: grype - | trivy -" $O/f5-vendored.compare.txt || fail "vendored requests was found"
grep -q "^requests: grype \['CVE" $O/f5-pip.compare.txt || fail "pip requests not found"
echo "--- how Grype matched what Trivy did not report (f5-pip, alpine)"
json '
import collections, json, sys
O = sys.argv[1]
for img in ("f5-pip", "alpine-3.14.0"):
    g = json.load(open(f"{O}/{img}.grype.json", encoding="utf-8"))
    t = json.load(open(f"{O}/{img}.trivy.json", encoding="utf-8"))
    tset = {(v["VulnerabilityID"], v["PkgName"]) for r in t.get("Results") or [] for v in r.get("Vulnerabilities") or []}
    c = collections.Counter()
    for m in g["matches"]:
        a, v = m["artifact"], m["vulnerability"]
        ids = {v["id"]} | {r["id"] for r in m.get("relatedVulnerabilities", [])}
        cve = next((i for i in sorted(ids) if i.startswith("CVE-")), v["id"])
        if (cve, a["name"]) not in tset:
            d = m["matchDetails"][0]
            c[(a["type"], d["type"], v.get("namespace"))] += 1
    for k, n in c.most_common(3):
        print(f"  {img}: {n} grype-only matches: package type {k[0]}, match {k[1]}, data {k[2]}")
' $O
echo "--- one severity disagreement in detail (f5-pip, CVE-2019-19923 in libsqlite3-0)"
json '
import json, sys
O = sys.argv[1]
g = json.load(open(f"{O}/f5-pip.grype.json", encoding="utf-8"))
t = json.load(open(f"{O}/f5-pip.trivy.json", encoding="utf-8"))
for m in g["matches"]:
    if m["vulnerability"]["id"] == "CVE-2019-19923" and m["artifact"]["name"] == "libsqlite3-0":
        print(f"  grype: {m["vulnerability"]["severity"]} from {m["vulnerability"]["namespace"]}")
for r in t["Results"]:
    for v in r.get("Vulnerabilities") or []:
        if v["VulnerabilityID"] == "CVE-2019-19923" and v["PkgName"] == "libsqlite3-0":
            print(f"  trivy: {v["Severity"]} (source {v.get("SeveritySource")}; vendors with a rating: {sorted(v.get("VendorSeverity", {}))})")
' $O

banner "Part 4: one scanner, two SBOMs of the same image"
retry trivy image --quiet --format cyclonedx --output /src/$O/f5-pip.trivy.cdx.json --input /src/$O/f5-pip.tar
for f in pip.cdx.json f5-pip.trivy.cdx.json; do grype sbom:$O/$f -q -o json --file $O/g-$f 2>/dev/null || true; done
json '
import json, sys
O = sys.argv[1]
r = {}
for f, who in (("pip.cdx.json", "Syft"), ("f5-pip.trivy.cdx.json", "Trivy")):
    m = json.load(open(f"{O}/g-{f}", encoding="utf-8"))["matches"]
    deb = {x["artifact"]["name"] for x in m if x["artifact"]["type"] == "deb"}
    r[who] = len(m)
    c = json.load(open(f"{O}/{f}", encoding="utf-8"))
    lib = [k for k in c["components"] if k.get("name") == "libssl1.1"][0]
    print(f"  grype on the {who} SBOM: {len(m)} matches, {len(deb)} deb packages matched; libssl1.1 purl {lib.get("purl")}")
if not r["Trivy"] < r["Syft"]: sys.exit("UNEXPECTED: Trivy SBOM matched as much")
' $O

banner "Part 5: what each gate leaves (f5-pip)"
json '
import json, sys
O = sys.argv[1]
m = json.load(open(f"{O}/f5-pip.grype.json", encoding="utf-8"))["matches"]
fx = lambda x: x["vulnerability"].get("fix", {}).get("state") == "fixed"
sv = lambda x: x["vulnerability"].get("severity")
print(f"  grype: all {len(m)}; with a fix {sum(map(fx, m))}; critical {sum(sv(x) == "Critical" for x in m)}; critical with a fix {sum(sv(x) == "Critical" and fx(x) for x in m)}")
v = [x for r in json.load(open(f"{O}/f5-pip.trivy.json", encoding="utf-8"))["Results"] for x in r.get("Vulnerabilities") or []]
print(f"  trivy: all {len(v)}; with a fix {sum(bool(x.get("FixedVersion")) for x in v)}; critical {sum(x["Severity"] == "CRITICAL" for x in v)}; critical with a fix {sum(x["Severity"] == "CRITICAL" and bool(x.get("FixedVersion")) for x in v)}")
' $O
set +e
grype docker-archive:$O/f5-pip.tar -q --fail-on critical --only-fixed >/dev/null 2>&1; echo "  grype --fail-on critical --only-fixed: exit $?"
trivy image --quiet --input /src/$O/f5-pip.tar --exit-code 1 --severity CRITICAL --ignore-unfixed >/dev/null 2>&1; echo "  trivy --severity CRITICAL --ignore-unfixed --exit-code 1: exit $?"
set -e

banner "Part 6: VEX under two scanners (alpine:3.14.0, CVE-2021-3711 not_affected)"
"$PY" f5/make_vex.py vex/alpine-3.14.0.openvex.json $O
tvex() { # tvex <present|absent> <label> <vex file> <trivy target args...>
  local e=$1 l=$2 f=$3; shift 3
  retry trivy image --quiet --format json --output /src/$O/tvex.json --vex "/src/$f" "$@"
  json 'import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8")); v = [x for r in d.get("Results") or [] for x in r.get("Vulnerabilities") or []]
n = sum(x["VulnerabilityID"] == "CVE-2021-3711" for x in v)
print(f"  trivy {sys.argv[2]:<46} CVE-2021-3711 rows {n} of {len(v)}")
if (n > 0) != (sys.argv[3] == "present"): sys.exit("UNEXPECTED: VEX result")' $O/tvex.json "$l" "$e"
}
tvex present "F8 file (Grype product form), registry" vex/alpine-3.14.0.openvex.json alpine:3.14.0
tvex present "pkg:oci product, Syft package purls, registry" $O/vex-syft-purls.json alpine:3.14.0
tvex present "pkg:oci product, Trivy package purls, tar" $O/vex-trivy-purls.json --input /src/$O/alpine-3.14.0.tar
tvex absent "pkg:oci product, Trivy package purls, registry" $O/vex-trivy-purls.json alpine:3.14.0
tvex absent "both forms in one file, registry" f5/alpine-both-scanners.openvex.json alpine:3.14.0
retry grype registry:docker.io/library/alpine:3.14.0 --platform linux/amd64 -q -o json --vex f5/alpine-both-scanners.openvex.json --file $O/g-vex-both.json 2>/dev/null
json 'import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
h = sum(m["vulnerability"]["id"] == "CVE-2021-3711" for m in d["matches"]); i = sum(m["vulnerability"]["id"] == "CVE-2021-3711" for m in d.get("ignoredMatches", []))
print(f"  grype both forms in one file, registry          CVE-2021-3711 reported {h}, ignored {i}")
if h or not i: sys.exit("UNEXPECTED: grype did not apply the combined VEX")' $O/g-vex-both.json
banner "F5 lab: all results as expected"
