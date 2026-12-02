#!/usr/bin/env bash
# L2-1 A safe script skeleton: strict mode, a temporary directory removed on any exit, quoted expansions.
# usage: safe.sh SOURCE_DIR DEST_FILE   (archives SOURCE_DIR's file list into DEST_FILE)
set -euo pipefail                  # exit on error, on unset variables, and on a failure anywhere in a pipeline
tmp="$(mktemp -d)"
cleanup() { rm -rf -- "$tmp"; }    # runs on normal exit, on error (set -e), and on Ctrl-C
trap cleanup EXIT
src="${1:?usage: safe.sh SOURCE_DIR DEST_FILE}"; dest="${2:?usage: safe.sh SOURCE_DIR DEST_FILE}"
echo "$tmp" > "${SAFE_TMP_REPORT:-/dev/null}"   # lets the test check the cleanup
find "$src" -type f -print0 | sort -z | tr '\0' '\n' > "$tmp/list"
mv -- "$tmp/list" "$dest"
