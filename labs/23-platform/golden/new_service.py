"""Golden path generator: render the template into a new service directory.

Usage: new_service.py <out-dir> --name NAME --team TEAM [--port 8080] [--system SYSTEM] [--description TEXT]
Every generated file comes from labs/23-platform/golden/template; the names and the port are the only inputs,
so every service starts with the same Dockerfile, manifests, CI and catalog entry.
"""
import argparse, pathlib, re, string, sys

ap = argparse.ArgumentParser()
ap.add_argument("out")
ap.add_argument("--name", required=True)
ap.add_argument("--team", required=True)
ap.add_argument("--port", type=int, default=8080)
ap.add_argument("--system", default="shop")
ap.add_argument("--description", default="A service created from the golden path.")
a = ap.parse_args()
# Kubernetes object names and Backstage entity names: lowercase DNS labels.
for field in ("name", "team", "system"):
    if not re.fullmatch(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?", getattr(a, field)):
        sys.exit(f"--{field} must be a lowercase DNS label")
values = {"name": a.name, "team": a.team, "port": a.port, "system": a.system,
          "description": a.description, "namespace": a.team}
src = pathlib.Path(__file__).parent / "template"
out = pathlib.Path(a.out)
n = 0
for t in sorted(src.rglob("*.tmpl")):
    dest = out / t.relative_to(src).with_suffix("")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(string.Template(t.read_text(encoding="utf-8")).substitute(values), encoding="utf-8", newline="\n")
    n += 1
print(f"generated {n} files for {a.name} (team {a.team}) in {out}")
