#!/usr/bin/env bash
# L2-4 Files under DIR not modified for more than DAYS days and larger than KB kilobytes, one per line, sorted;
# safe for names with spaces or newlines in the pipeline (NUL-separated until printing).
# usage: oldfiles.sh DIR DAYS KB
set -euo pipefail
find "$1" -type f -mtime +"$2" -size +"$3"k -print0 | sort -z | xargs -0 -r -n1 printf '%s\n'
