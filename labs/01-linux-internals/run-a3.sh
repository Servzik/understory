#!/usr/bin/env bash
# A3 lab: virtual memory, page cache and the OOM killer. Starts containers with memory limits and
# measures them. Needs only Docker; uses the image from linux.Dockerfile.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-linux-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/linux.Dockerfile" "$SRC"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
run() { docker run --rm -v "$SRC:/lab:ro" "$@"; }
MK='dd if=/dev/urandom of=/data/f bs=1M count=$0 status=none'   # make a test file of $0 MiB

section "1. Overcommit: reserving memory is not using it"
run "$IMG" python3 /lab/mem_tools.py overcommit | tee oc.txt
rss_reserved=$(awk '/reserved/ {print $8}' oc.txt); rss_full=$(awk '/touched 1024/ {print $8}' oc.txt)
[ "$rss_reserved" -lt 50000 ] && [ "$rss_full" -gt 1000000 ] \
  && ok "1 GiB of address space cost ${rss_reserved} kB of RSS until touched; touching it raised RSS to ${rss_full} kB" \
  || bad "overcommit pattern not as expected ($rss_reserved, $rss_full)"

section "2. Major and minor page faults: reading a file through mmap, cold and warm"
echo "  file on tmpfs (memory-backed; eviction does not apply to tmpfs):"
run --tmpfs /data:rw,size=1g "$IMG" sh -c "sh -c '$MK' 64 && python3 /lab/mem_tools.py faults /data/f" | tee pf.txt
echo "  file on a disk-backed volume:"
run -v a3data:/data "$IMG" sh -c "sh -c '$MK' 64 && python3 /lab/mem_tools.py faults /data/f" | tee pf2.txt
docker volume rm a3data >/dev/null
mj() { awk -v k="$1" '$0 ~ k {for (i=2;i<NF;i++) if ($(i-1)=="major" && $i=="faults") print $(i+1)}' pf2.txt; }; majc=$(mj first); majw=$(mj second)
tc=$(awk '/first read/ {print $(NF-1)}' pf2.txt); tw=$(awk '/second read/ {print $(NF-1)}' pf2.txt)
[ "${majc:-0}" -ge 1 ] && [ "${majw:-1}" = 0 ] && awk -v c="$tc" -v w="$tw" 'BEGIN{exit !(c > 3*w)}'   && ok "first read after eviction: $majc major fault(s) but $tc ms (readahead read the rest); second read: 0 major, $tw ms"   || bad "fault pattern not as expected (cold $majc / $tc ms, warm $majw / $tw ms)"

section "3. RSS counts shared pages in full; PSS divides them"
run -v a3data2:/data "$IMG" sh -c "sh -c '$MK' 100 && python3 /lab/mem_tools.py pss /data/f" | tee pss.txt
docker volume rm a3data2 >/dev/null
rss1=$(awk 'NR==1 {print $4}' pss.txt); pss1=$(awk 'NR==1 {print $7}' pss.txt)
awk -v r="$rss1" -v p="$pss1" 'BEGIN{exit !(p < 0.6*r)}' \
  && ok "each process showed about ${rss1} kB RSS but only ${pss1} kB PSS: summing RSS double-counts shared memory" \
  || bad "PSS not about half of RSS ($rss1 vs $pss1)"

section "4. Page cache under a memory limit: reading 512 MiB with memory.max = 128 MiB"
run -v a3data3:/data --memory 128m --memory-swap 128m "$IMG" sh -c "sh -c '$MK' 512 && python3 /lab/mem_tools.py cache /data/f" | tee cache.txt
docker volume rm a3data3 >/dev/null
oomk=$(grep -o 'oom_kill [0-9]*' cache.txt | awk '{print $2}')
grep -q 'read 512 MiB' cache.txt && [ "${oomk:-1}" = 0 ] \
  && ok "the container read 4x its limit through the page cache without an OOM kill: cache is reclaimable" \
  || bad "page-cache behaviour not as expected"

section "5. Anonymous memory over the limit: the OOM killer"
id=$(docker run -d -v "$SRC:/lab:ro" --memory 128m --memory-swap 128m "$IMG" python3 -u /lab/mem_tools.py anon 512)
docker wait "$id" >/dev/null
docker logs "$id" 2>&1 | tail -2 | sed 's/^/  log: /'
st=$(docker inspect -f 'exit={{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' "$id")
echo "  container state: $st"
docker rm "$id" >/dev/null
echo "$st" | grep -q 'exit=137 OOMKilled=true' \
  && ok "allocating anonymous memory past memory.max got the process SIGKILLed by the OOM killer (137, OOMKilled)" \
  || bad "expected an OOM kill ($st)"

section "6. Which process does the OOM killer choose? (limit 300 MiB: 140 MiB + 100 MiB held, then 110 MiB more)"
for adj in 0 1000; do
  id=$(docker run -d -v "$SRC:/lab:ro" --memory 300m --memory-swap 300m "$IMG" sh -c "
    python3 /lab/mem_tools.py hold 140 60 & big=\$!
    python3 -c 'import os,time; open(\"/proc/self/oom_score_adj\",\"w\").write(\"$adj\"); b=bytearray(100*1048576); time.sleep(60)' & small=\$!
    sleep 2
    echo \"big \$big score \$(cat /proc/\$big/oom_score) small \$small score \$(cat /proc/\$small/oom_score) adj $adj\"
    python3 /lab/mem_tools.py hold 110 60 & sleep 4
    for p in \$big \$small; do [ -d /proc/\$p ] && echo \"\$p alive\" || echo \"\$p killed\"; done
    grep oom_kill /sys/fs/cgroup/memory.events")
  docker wait "$id" >/dev/null 2>&1 & sleep 9
  out=$(docker logs "$id" 2>&1); docker rm -f "$id" >/dev/null
  echo "$out" | sed 's/^/  /'
  big=$(echo "$out" | awk '/^big/ {print $2}'); small=$(echo "$out" | awk '/^big/ {print $6}')
  eval "big_$adj=\$(echo \"\$out\" | grep -q \"^\$big killed\" && echo killed || echo alive)"
  eval "small_$adj=\$(echo \"\$out\" | grep -q \"^\$small killed\" && echo killed || echo alive)"
done
[ "$big_0" = killed ] && [ "$small_1000" = killed ] && [ "$big_1000" = alive ] \
  && ok "the killer took the largest process by default; oom_score_adj=1000 made the small one the victim" \
  || bad "OOM victim selection not as expected (adj0: big $big_0; adj1000: small $small_1000, big $big_1000)"

section "7. free inside a container shows the host"
run --memory 128m "$IMG" sh -c 'echo "  free -m total: $(free -m | awk "/Mem:/ {print \$2}") MiB   memory.max: $(( $(cat /sys/fs/cgroup/memory.max) / 1048576 )) MiB"' | tee free.txt
tot=$(grep -o 'total: [0-9]*' free.txt | awk '{print $2}')
[ "$tot" -gt 1000 ] && ok "free reported ${tot} MiB, the VM's memory, inside a container limited to 128 MiB" \
  || bad "free did not show host memory"

section "Result"
echo "passed: $pass  failed: $fail"
rm -f oc.txt pf.txt pf2.txt pss.txt cache.txt free.txt
[ "$fail" = 0 ]
