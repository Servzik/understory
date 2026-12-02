"""Run Checkov on one Terraform directory (source or plan JSON) and report SSH-to-the-world (CKV_AWS_24).

Usage: probe.py <expect: caught|missed> <label> <dir-or-plan.json> [extra checkov args...]
Prints one line and exits 1 if the result is not the expected one, so run-f2.sh stops on surprises.
"""
import json, os, subprocess, sys

expect, label, target, *extra = sys.argv[1:]
plan = target.endswith(".json")
cmd = [sys.executable, "-m", "checkov.main", "-o", "json", "-c", "CKV_AWS_24"]
cmd += (["-f", target, "--framework", "terraform_plan"] if plan else ["-d", target, "--framework", "terraform"]) + extra
p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", env=dict(os.environ, NO_COLOR="1"))
data = json.loads(p.stdout)
if isinstance(data, list):
    data = data[0]
res = data.get("results", {"failed_checks": [], "passed_checks": [], "skipped_checks": []})
# With nothing to report, Checkov prints only the summary object at the top level.
n = data.get("summary", data).get("resource_count", 0)
failed = sorted({x["resource"] for x in res["failed_checks"]})
passed = len(res["passed_checks"])
skipped = [(x["resource"], x["check_result"].get("suppress_comment")) for x in res["skipped_checks"]]
got = "caught" if failed else "missed"
detail = f"FAILED {failed}" if failed else f"passed {passed}, skipped {skipped}" if skipped else f"passed {passed}"
print(f"{label:<36} {got:<7} resources {n:<3} {detail}")
if got != expect:
    print(f"UNEXPECTED: wanted {expect}", file=sys.stderr)
    sys.exit(1)
