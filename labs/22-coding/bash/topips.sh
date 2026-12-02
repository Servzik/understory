#!/usr/bin/env bash
# L2-2 The N most frequent client IPs in an access log (first field), as "count ip", most frequent first; ties by IP.
# usage: topips.sh N [FILE...]   (reads stdin without files)
set -euo pipefail
n="${1:?usage: topips.sh N [FILE...]}"; shift
awk '{print $1}' "$@" | sort | uniq -c | sort -k1,1nr -k2,2 | head -n "$n" | awk '{print $1, $2}'
