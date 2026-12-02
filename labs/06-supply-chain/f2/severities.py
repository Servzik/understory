"""Print how many checks failed in a Terraform directory and which severities Checkov reported for them.

Usage: severities.py <python-with-checkov> <dir>
"""
import json, subprocess, sys

py, d = sys.argv[1:]
out = subprocess.run([py, "-m", "checkov.main", "-d", d, "--framework", "terraform", "-o", "json"],
                     capture_output=True, text=True, encoding="utf-8").stdout
failed = json.loads(out)["results"]["failed_checks"]
print(f"{len(failed)} failed checks; severities reported: {sorted({str(x.get('severity')) for x in failed})}")
