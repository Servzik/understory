#!/usr/bin/env bash
# Tests for the L2 scripts. Prints one line per test and exits non-zero if any fail.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
t() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1: got [$2] want [$3]"; fi; }
w="$(mktemp -d)"; trap 'rm -rf -- "$w"' EXIT

# safe.sh: names with spaces, temp dir removed, unset argument rejected
mkdir -p "$w/src dir"; : > "$w/src dir/a file"; : > "$w/src dir/b"
SAFE_TMP_REPORT="$w/tmpname" bash "$HERE/safe.sh" "$w/src dir" "$w/out"
t "safe: lists files with spaces" "$(wc -l < "$w/out" | tr -d ' ')" "2"
t "safe: temp dir removed" "$([ -e "$(cat "$w/tmpname")" ] && echo present || echo gone)" "gone"
bash "$HERE/safe.sh" >/dev/null 2>&1; t "safe: missing argument fails" "$?" "1"
SAFE_TMP_REPORT="$w/tmp2" bash "$HERE/safe.sh" "$w/nonexistent" "$w/out2" >/dev/null 2>&1
t "safe: temp dir removed after a failure too" "$([ -e "$(cat "$w/tmp2")" ] && echo present || echo gone)" "gone"

# topips.sh
printf '10.0.0.2 x\n10.0.0.1 x\n10.0.0.2 x\n10.0.0.3 x\n10.0.0.1 x\n10.0.0.2 x\n' > "$w/log"
t "topips: top 2" "$(bash "$HERE/topips.sh" 2 "$w/log" | tr '\n' ';')" "3 10.0.0.2;2 10.0.0.1;"
t "topips: stdin" "$(bash "$HERE/topips.sh" 1 < "$w/log")" "3 10.0.0.2"

# retry.sh: succeeds on the third try; gives up with the command's status
echo 0 > "$w/count"
cat > "$w/flaky.sh" <<'EOS'
n=$(($(cat "$1") + 1)); echo $n > "$1"; [ $n -ge 3 ]
EOS
bash "$HERE/retry.sh" 5 0.01 bash "$w/flaky.sh" "$w/count" 2>/dev/null
t "retry: success after retries" "$?/$(cat "$w/count")" "0/3"
bash "$HERE/retry.sh" 2 0.01 bash -c 'exit 7' 2>/dev/null
t "retry: gives up with the last status" "$?" "7"

# oldfiles.sh: age and size, with a space in a name
mkdir -p "$w/old"; head -c 4096 /dev/zero > "$w/old/big old"; head -c 4096 /dev/zero > "$w/old/big new"; : > "$w/old/small old"
touch -d '30 days ago' "$w/old/big old" "$w/old/small old"
t "oldfiles: old and large only" "$(bash "$HERE/oldfiles.sh" "$w/old" 7 2 | sed "s#$w/old/##")" "big old"

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
