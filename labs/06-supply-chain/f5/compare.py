"""Compare a Grype JSON report and a Trivy JSON report of the same image.

Usage: compare.py <grype.json> <trivy.json> [package ...]
Prints match counts, unique (vulnerability, package) pairs per tool, the overlap, severity disagreements,
and, for the named packages, which vulnerabilities each tool reported.
"""
import collections, json, sys

g_path, t_path, *pkgs = sys.argv[1:]
g = json.load(open(g_path, encoding="utf-8"))
t = json.load(open(t_path, encoding="utf-8"))

gm = {}  # (vuln id, package) -> (severity, fixed?)
for m in g["matches"]:
    a, v = m["artifact"], m["vulnerability"]
    ids = {v["id"]} | {r["id"] for r in m.get("relatedVulnerabilities", [])}
    cve = next((i for i in sorted(ids) if i.startswith("CVE-")), v["id"])
    fixed = v.get("fix", {}).get("state") == "fixed"
    gm[(cve, a["name"])] = (v.get("severity", "?").upper(), fixed)

tm = {}
for r in t.get("Results") or []:
    for v in r.get("Vulnerabilities") or []:
        tm[(v["VulnerabilityID"], v["PkgName"])] = (v.get("Severity", "?").upper(), bool(v.get("FixedVersion")))

def sev_counts(d):
    c = collections.Counter(s for s, _ in d.values())
    return ", ".join(f"{k} {c[k]}" for k in ("CRITICAL", "HIGH", "MEDIUM", "LOW", "NEGLIGIBLE", "UNKNOWN") if c[k])

both = set(gm) & set(tm)
print(f"grype: {len(gm)} (vulnerability, package) pairs; with a fix {sum(f for _, f in gm.values())}; {sev_counts(gm)}")
print(f"trivy: {len(tm)} pairs; with a fix {sum(f for _, f in tm.values())}; {sev_counts(tm)}")
print(f"both: {len(both)}; only grype: {len(set(gm) - set(tm))}; only trivy: {len(set(tm) - set(gm))}")
dis = [k for k in both if gm[k][0] != tm[k][0]]
print(f"same pair, different severity: {len(dis)}"
      + (f" (e.g. {dis[0][0]} in {dis[0][1]}: grype {gm[dis[0]][0]}, trivy {tm[dis[0]][0]})" if dis else ""))
only_g = collections.Counter(p for _, p in set(gm) - set(tm)).most_common(4)
only_t = collections.Counter(p for _, p in set(tm) - set(gm)).most_common(4)
print(f"packages with most grype-only pairs: {only_g}")
print(f"packages with most trivy-only pairs: {only_t}")
for p in pkgs:
    gs = sorted(v for v, q in gm if q == p)
    ts = sorted(v for v, q in tm if q == p)
    print(f"{p}: grype {gs or '-'} | trivy {ts or '-'}")
