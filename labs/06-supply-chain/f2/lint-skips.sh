#!/usr/bin/env bash
# Fail if any Checkov suppression has no reason. Checkov itself accepts
# `#checkov:skip=CKV_AWS_24` and reports "No comment provided" (measured, Checkov 3.4.5),
# so a reason is only mandatory if CI makes it so. Usage: lint-skips.sh <dir>...
set -uo pipefail
bad=$(grep -rnE --include='*.tf' --include='*.yaml' --include='*.yml' \
  -e 'checkov:skip=[A-Z0-9_]+[[:space:]]*$' \
  -e 'checkov\.io/skip[0-9]+:[[:space:]]*"?[A-Z0-9_]+"?[[:space:]]*$' "$@")
if [ -n "$bad" ]; then
  echo "suppressions without a reason:"; echo "$bad"; exit 1
fi
echo "every suppression has a reason"
