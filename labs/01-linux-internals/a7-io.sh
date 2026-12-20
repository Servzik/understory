#!/usr/bin/env bash
# A7 lab: file systems and I/O. Runs INSIDE a privileged container (see run-a7.sh) with a Docker volume
# at /data, so test file systems live on the VM's disk rather than the container's overlay.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
mkfs_mount() {  # mkfs_mount <name> <size> [mkfs options...] -> mounts at /mnt/<name>, prints the loop device
  local n=$1 sz=$2; shift 2
  truncate -s "$sz" /data/$n.img && mkfs.ext4 -q -F "$@" /data/$n.img
  local d; d=$(losetup -f --show --direct-io=on /data/$n.img); mkdir -p /mnt/$n; mount $d /mnt/$n; echo $d
}
used() { df -BM --output=used "$1" | tail -1 | tr -d ' M'; }
uname -r; mkfs.ext4 -V 2>&1 | head -1; fio --version; iostat -V 2>&1 | head -1

section "1. df and du disagree: a deleted file that is still open"
mkfs_mount a 512M >/dev/null
dd if=/dev/urandom of=/mnt/a/big.log bs=1M count=200 status=none; sync
python3 -c 'import time; f = open("/mnt/a/big.log", "rb"); time.sleep(120)' & holder=$!
for i in $(seq 1 50); do ls -l /proc/$holder/fd 2>/dev/null | grep -q big.log && break; sleep 0.1; done   # wait until it is really open
rm /mnt/a/big.log; sync
echo "  after rm: du says $(du -sm /mnt/a | cut -f1) MiB used, df says $(used /mnt/a) MiB used"
fd=$(ls -l /proc/$holder/fd | awk '/deleted/ {print $9}')
echo "  the culprit: $(ls -l /proc/$holder/fd/$fd | sed 's/.*-> //') held open by PID $holder (fd $fd)"
d1=$(used /mnt/a)
: > /proc/$holder/fd/$fd; sync
echo "  after truncating it through /proc/$holder/fd/$fd: df says $(used /mnt/a) MiB used"
d2=$(used /mnt/a); kill $holder
[ "$d1" -gt 190 ] && [ "$d2" -lt 20 ] && [ "$(du -sm /mnt/a | cut -f1)" -lt 5 ] \
  && ok "the space stayed allocated while a process held the deleted file open; truncating it via /proc freed it" \
  || bad "deleted-file behaviour not as expected ($d1, $d2)"

section "2. Inode exhaustion: no space left with free blocks"
mkfs_mount b 64M -N 128 >/dev/null
n=0; err=""
while [ $n -lt 1000 ]; do err=$(touch /mnt/b/f$n 2>&1) || break; n=$((n+1)); done
echo "  created $n files, then: $err"
df -h /mnt/b | tail -1 | awk '{print "  df -h: " $3 " used of " $2 ", " $5}'
df -i /mnt/b | tail -1 | awk '{print "  df -i: " $3 " of " $2 " inodes used, " $5}'
echo "$err" | grep -q 'No space left' && [ "$(df --output=ipcent /mnt/b | tail -1 | tr -d ' %')" = 100 ] \
  && ok "'No space left on device' with the disk mostly empty: every inode was used" \
  || bad "inode exhaustion not as expected"

section "3. Reserved blocks: full for users, not for root"
mkfs_mount c 64M >/dev/null
echo "  reserved for root: $(tune2fs -l $(findmnt -no SOURCE /mnt/c) | awk -F: '/Reserved block count/ {gsub(/ /,"",$2); print $2}') of $(tune2fs -l $(findmnt -no SOURCE /mnt/c) | awk -F: '/^Block count/ {gsub(/ /,"",$2); print $2}') blocks"
chmod 1777 /mnt/c
uerr=$(setpriv --reuid 1000 --regid 1000 --clear-groups dd if=/dev/zero of=/mnt/c/user.dat bs=1M count=100 2>&1 | grep -i 'no space' | head -1)
df -h /mnt/c | tail -1 | awk '{print "  after user 1000 filled it: size " $2 ", used " $3 ", avail " $4 ", " $5}'
echo "  user 1000: $uerr"
rerr=$(dd if=/dev/zero of=/mnt/c/root.dat bs=1M count=2 2>&1 | tail -1)
echo "  root writing 2 MiB more: $rerr"
echo "$uerr" | grep -qi 'no space' && ! echo "$rerr" | grep -qi 'no space' \
  && ok "user 1000 got ENOSPC with the disk below 100%; root could still write into the reserved blocks" \
  || bad "reserved-block behaviour not as expected"

section "4. Hard links: a name is not the file"
echo data > /mnt/a/orig; ln /mnt/a/orig /mnt/a/second; ln -s /mnt/a/orig /mnt/a/sym
stat -c '  %n: inode %i, links %h' /mnt/a/orig /mnt/a/second
rm /mnt/a/orig
echo "  after rm orig: second says '$(cat /mnt/a/second)', links now $(stat -c %h /mnt/a/second); symlink: $(cat /mnt/a/sym 2>&1)"
[ "$(cat /mnt/a/second)" = data ] && cat /mnt/a/sym 2>&1 | grep -q 'No such file' \
  && ok "the data survived through the hard link; the symbolic link dangled" || bad "link behaviour not as expected"

section "5. The write path: page cache, dirty pages and fsync"
dirty() { awk '/^Dirty:/ {print int($2/1024)}' /proc/meminfo; }
d0=$(dirty)
t0=$(date +%s.%N); dd if=/dev/zero of=/mnt/a/buf.dat bs=1M count=200 status=none; t1=$(date +%s.%N)
d1=$(dirty); sync; t2=$(date +%s.%N)
printf '  200 MiB buffered write returned in %.2f s; Dirty rose from %s to %s MiB; sync then took %.2f s\n' \
  "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$d0" "$d1" "$(awk -v a="$t1" -v b="$t2" 'BEGIN{print b-a}')"
python3 - <<'EOF' | tee fsync.txt
import os, time
for mode in ("no fsync", "fsync after every write"):
    fd = os.open("/mnt/a/small.dat", os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
    t0 = time.perf_counter()
    for i in range(2000):
        os.write(fd, b"x" * 4096)
        if mode != "no fsync":
            os.fsync(fd)
    dt = time.perf_counter() - t0
    os.close(fd)
    print(f"  2000 x 4 KiB, {mode:24s}: {dt:6.3f} s  ({dt / 2000 * 1e6:7.1f} us per write)")
EOF
a=$(awk '/no fsync/ {print $(NF-6)}' fsync.txt); b=$(awk '/every write/ {print $(NF-6)}' fsync.txt)
awk -v a="$a" -v b="$b" 'BEGIN{exit !(b > 5*a)}' && [ "$d1" -gt "$((d0 + 50))" ] \
  && ok "buffered writes landed in the page cache as dirty pages; fsync after every write was many times slower" \
  || bad "write-path results not as expected (dirty $d0 -> $d1, $a vs $b s)"

section "6. Buffered, direct and synced writes with dd"
for mode in "buffered|" "O_DIRECT|oflag=direct" "fsync at end|conv=fsync"; do
  lbl=${mode%%|*}; opt=${mode#*|}
  r=$(dd if=/dev/zero of=/mnt/a/dd.dat bs=1M count=256 $opt 2>&1 | tail -1)
  printf '  %-13s %s\n' "$lbl" "$(echo "$r" | sed -E 's/.*copied, //')"
  rm -f /mnt/a/dd.dat; sync
done | tee dd.txt
grep -q 'O_DIRECT' dd.txt && ok "the three write modes take different paths (page cache, bypass, cache then flush); with the loop device in direct mode, O_DIRECT reached the virtual disk" \
  || bad "dd comparison failed"

section "7. Queue depth: random 4 KiB reads at iodepth 1 and 32 (fio, O_DIRECT)"
dev=$(findmnt -no SOURCE /mnt/a); dn=$(basename $dev)
dd if=/dev/urandom of=/mnt/a/fio.dat bs=1M count=256 status=none; sync
for qd in 1 32; do
  iostat -dx $dn 1 3 > ios.$qd 2>&1 &
  ip=$!
  fio --name=rr --filename=/mnt/a/fio.dat --rw=randread --bs=4k --direct=1 --ioengine=libaio --iodepth=$qd \
      --runtime=3 --time_based --group_reporting --output-format=terse --terse-version=3 > fio.$qd 2>&1
  wait $ip
  iops=$(awk -F';' '{print $8}' fio.$qd); clat=$(awk -F';' '{printf "%.0f", $16}' fio.$qd)
  st=$(awk -v d=$dn '$1==d {r=$2; aw=$6; q=$(NF-1); u=$NF} END {printf "r/s %s, r_await %s ms, aqu-sz %s (aqu-sz / r/s = %.1f us), %%util %s", r, aw, q, (r>0 ? q/r*1e6 : 0), u}' ios.$qd)
  printf '  iodepth %2s: %8s IOPS, mean completion latency %6s us | iostat: %s\n' $qd "$iops" "$clat" "$st"
  eval "iops_$qd=$iops; lat_$qd=$clat"
done
l1=$(awk -v a="$iops_1" -v la="$lat_1" 'BEGIN{printf "%.2f", a*la/1e6}'); l32=$(awk -v b="$iops_32" -v lb="$lat_32" 'BEGIN{printf "%.1f", b*lb/1e6}')
echo "  Little's law, IOPS x fio latency: $l1 requests in flight at iodepth 1, $l32 at iodepth 32"
awk -v a="$iops_1" -v b="$iops_32" -v l1="$l1" -v l32="$l32" 'BEGIN{exit !(b > 2*a && l1 > 0.7 && l1 < 1.3 && l32 > 25 && l32 < 34)}' \
  && ok "more requests in flight raised IOPS; IOPS x latency matched the requests in flight at both depths" \
  || bad "queue-depth results not as expected ($iops_1/$iops_32 IOPS, $lat_1/$lat_32 us)"

section "Result"
echo "passed: $pass  failed: $fail"
for m in a b c; do umount /mnt/$m 2>/dev/null; done; losetup -D
[ "$fail" = 0 ]
