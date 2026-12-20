#!/usr/bin/env bash
# L2-3 Run a command up to ATTEMPTS times with exponential backoff (BASE, 2*BASE, ... seconds); exits with the
# command's last status. usage: retry.sh ATTEMPTS BASE COMMAND [ARGS...]
set -uo pipefail                   # no -e: failures of the command are expected and handled
attempts="$1"; delay="$2"; shift 2
for ((i = 1; i <= attempts; i++)); do
  "$@" && exit 0
  rc=$?
  ((i == attempts)) && break
  echo "attempt $i failed (exit $rc); retrying in ${delay}s" >&2
  sleep "$delay"; delay=$(awk -v d="$delay" 'BEGIN {print d * 2}')
done
exit "$rc"
