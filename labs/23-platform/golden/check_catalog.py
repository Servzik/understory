"""Check a Backstage catalog-info.yaml Component against the descriptor format's documented defaults.

Usage: check_catalog.py <catalog-info.yaml>
Required: apiVersion backstage.io/v1alpha1 (or v1beta1), kind, metadata.name (1-63 characters of [a-z0-9A-Z]
separated by [-_.]), and for kind Component: spec.type, spec.lifecycle, spec.owner. Exit 1 on any problem.
A tiny YAML reader is enough for the flat files the golden path writes (no PyYAML needed).
"""
import re, sys

def flat(path):
    out, stack = {}, []
    for raw in open(path, encoding="utf-8"):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip())
        key, _, val = raw.strip().partition(":")
        while stack and stack[-1][0] >= indent:
            stack.pop()
        full = ".".join([k for _, k in stack] + [key])
        val = val.strip()
        if val:
            out[full] = val.strip("'\"")
        else:
            stack.append((indent, key))
    return out

d = flat(sys.argv[1])
problems = []
if d.get("apiVersion") not in ("backstage.io/v1alpha1", "backstage.io/v1beta1"):
    problems.append(f"apiVersion {d.get('apiVersion')!r}")
if not d.get("kind"):
    problems.append("kind missing")
name = d.get("metadata.name", "")
if not (1 <= len(name) <= 63 and re.fullmatch(r"[a-zA-Z0-9]+([-_.][a-zA-Z0-9]+)*", name)):
    problems.append(f"metadata.name {name!r} breaks the naming rule")
if d.get("kind") == "Component":
    for f in ("spec.type", "spec.lifecycle", "spec.owner"):
        if not d.get(f):
            problems.append(f"{f} missing")
print("catalog entity:", "ok" if not problems else "; ".join(problems))
sys.exit(1 if problems else 0)
