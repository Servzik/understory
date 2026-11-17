# A7 Filesystems and I/O

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A3](03-memory.md) (page cache), [A18](18-numbers.md) (Little's law).

**Progress**

- [ ] I can explain inodes, links and why a deleted file can still use space
- [ ] I can say what `fsync` guarantees and what buffered, direct and synced writes each cost
- [ ] I can read `iostat -x` and know which columns lie
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

"Disk full" pages, databases that lose data after a crash, and "the disk is at 100% utilisation" alarms
are I/O problems that look simple and are not. `df` and `du` disagree; a disk with gigabytes free
refuses new files; a write that "succeeded" was only in memory; `%util` says 100% while the device has
plenty of headroom. Each has a mechanism in the virtual file system, the page cache or the block layer,
and interviews use them because they reveal whether someone has debugged a real host.

## Mental model

A file system stores **inodes** (one per file: owner, permissions, size, timestamps and where its data
blocks are) and **directories**, which are just tables mapping names to inode numbers. A file's name is
therefore separate from the file: several names (hard links) can point to one inode, and an inode is
freed only when it has no names *and* no process has it open.

Writes go through layers: `write()` copies data into the **page cache** and returns; the kernel writes
dirty pages back to the device later; `fsync()` forces a file's data and metadata to stable storage and
waits. Reads come from the page cache when they can. Below the file system, the **block layer** queues
requests to the device, which may have its own cache.

The lab creates small ext4 file systems in loop devices (in direct-I/O mode) inside a privileged
container, on Docker Desktop's virtual disk, and measures them with `df`, `dd`, Python, `fio` 3.39 and
`iostat` (sysstat 12.7.5); every output below is from the tested run. The disk is virtual and the host may
cache it, so absolute speeds are not representative of real hardware; the comparisons are what matter.

## How it actually works

### df and du disagree: deleted files that are still open

```text
  after rm: du says 1 MiB used, df says 201 MiB used
  the culprit: /mnt/a/big.log (deleted) held open by PID 18 (fd 3)
  after truncating it through /proc/18/fd/3: df says 1 MiB used
```

`du` adds up the files it can find by walking directories. `df` asks the file system how many blocks are
allocated. After `rm`, the 200 MiB log had no name, so `du` could not see it, but a process still had it
open, so its inode and blocks stayed allocated. This is the classic "disk full, but I deleted the logs"
incident: a log rotated by deleting the file while the application keeps writing to its open
descriptor. Find such files with `lsof +L1` or `find /proc/[0-9]*/fd -lname '*(deleted)'`; free the space by
restarting or signalling the process to reopen its logs, or, as the lab did, by truncating it through
`/proc/<pid>/fd/<n>`. (Truncating under a writer that does not use `O_APPEND` has a catch: its next
write lands at its old offset, so the file becomes sparse and its apparent size jumps back.) The lasting fix is log rotation that renames and signals (or `copytruncate`), or
logging to stdout and letting the platform rotate.

### Inode exhaustion

```text
  created 116 files, then: touch: cannot touch '/mnt/b/f116': No space left on device
  df -h: 48K used of 59M, 1%
  df -i: 128 of 128 inodes used, 100%
```

The file system had 99% of its space free and refused to create a file: every inode was used. ext4
creates a fixed number when it is formatted, from a bytes-per-inode ratio that `mke2fs` picks by file
system size (16 KiB in the general case, 4 KiB for small file systems, larger for very large ones); this one
was made with `-N 128`. 116 files fitted because the first inodes are reserved (lost+found, the journal,
the orphan file and others). The error is the same `ENOSPC` as a full disk, so `df -i` is the second command to run.
Typical causes are millions of tiny files: cache directories, session files, mail queues, build
artefacts, container image layers. XFS allocates inodes dynamically (up to a share of the space set by `imaxpct`) and rarely runs out. Kubernetes
watches this too: `nodefs.inodesFree` is an eviction signal.

### Reserved blocks

```text
  reserved for root: 3276 of 65536 blocks
  after user 1000 filled it: size 55M, used 51M, avail 204K, 100%
  user 1000: dd: error writing '/mnt/c/user.dat': No space left on device
  root writing 2 MiB more: 2097152 bytes (2.1 MB, 2.0 MiB) copied, 0.00233067 s, 900 MB/s
```

ext4 reserves 5% of blocks for root by default (3,276 of 65,536 here), so a non-root process gets
`ENOSPC` while "used" is below the size, and root can still write. `df` computes Use% against the space
available to users, so it shows 100% at that point, not 95%. The reserve keeps
the system usable and fragmentation low when users fill the disk. On a large data volume used only by a
service account, 5% can be a lot of wasted space; `tune2fs -m` changes it.

### Hard links and symbolic links

```text
  /mnt/a/orig: inode 13, links 2
  /mnt/a/second: inode 13, links 2
  after rm orig: second says 'data', links now 1; symlink: cat: /mnt/a/sym: No such file or directory
```

A hard link is a second name for the same inode (same inode number, link count 2); removing one name
leaves the data. A symbolic link is a separate small file containing a path, which dangles when the
target name goes. Hard links cannot cross file systems or point to directories. Atomic file replacement
uses the same idea: write a new file, then `rename()` it over the old name, which swaps the name's
inode in one step.

### The write path: page cache, dirty pages and fsync

```text
  200 MiB buffered write returned in 0.06 s; Dirty rose from 2 to 202 MiB; sync then took 0.10 s
  2000 x 4 KiB, no fsync                :  0.003 s  (    1.3 us per write)
  2000 x 4 KiB, fsync after every write :  8.566 s  ( 4282.8 us per write)
```

A buffered write only copies data into the page cache: 200 MiB "written" in 60 ms, with `Dirty` in
`/proc/meminfo` growing by exactly that much. The kernel writes dirty pages back in the background (after
about 30 s, or sooner when dirty memory passes `vm.dirty_background_ratio`, 10% of *available* memory by
default). Writers are slowed progressively as dirty memory approaches `vm.dirty_ratio` (20%) and blocked
there; with cgroup v2 these limits also apply per memory cgroup, scaled to its limit. If the machine loses power first, the data is gone. `fsync(fd)` writes the file's
dirty data and metadata to the device, asks the device to flush its own volatile cache, and waits:
4.3 ms per call here, about 3,000 times the cost of the write itself. On ext4 with the default
`data=ordered` journaling, one file's `fsync` can also wait for a journal commit that carries other
files' data. Databases and message brokers pay
that on every commit, which is why they batch commits (group commit) and why disk latency, not
bandwidth, limits their throughput.

What `fsync` guarantees and what it does not:

- It covers one file's data and metadata. A newly created file's *name* lives in its directory, so
  durable file creation needs `fsync` on the directory too (the write-temp, fsync, rename, fsync-directory
  pattern for atomic updates).
- `fdatasync` skips metadata that is not needed to read the data back (timestamps), which is cheaper
  for in-place overwrites; when appending, the size change still has to be committed.
- If writeback fails, `fsync` reports the error, possibly only once; after that the pages may be marked
  clean and the data is lost. PostgreSQL learned this in 2018 and now treats an `fsync` failure as fatal.
- It is only as honest as the storage below: a device or virtual disk that acknowledges flushes without
  persisting them breaks it.

### Buffered, direct and synced writes

```text
  buffered      0.150193 s, 1.8 GB/s
  O_DIRECT      0.204089 s, 1.3 GB/s
  fsync at end  0.158608 s, 1.7 GB/s
```

`dd` without options measures how fast data reaches the page cache, which is memory speed. `conv=fsync`
adds the flush at the end and is the honest number for "how fast can I write this file durably".
`O_DIRECT` bypasses the page cache and goes to the block layer, so the application manages its own
caching, as databases do; buffer address, length and file offset must be aligned (`statx` reports the
requirement since Linux 6.1). It is not a durability guarantee: it does not flush the device's cache or
file metadata, so `fsync`, `fdatasync` or `O_DSYNC` is still needed. It loses the cache's absorption and
readahead, so small or unaligned I/O gets slower; large aligned streams are comparable to buffered writes
plus `fsync`.

A measurement trap the lab fell into first: a loop device reads and writes its backing file through the
page cache unless it is set up with `--direct-io=on`, so the first run's "O_DIRECT" writes reached memory
one layer down and reported 5.5 GB/s, faster than buffered. Know which layers a benchmark measures, and do
not benchmark storage through extra layers and assume the numbers transfer.

### Reading iostat -x, and queue depth

`fio` reading random 4 KiB blocks with `O_DIRECT`, one request in flight and then 32, with `iostat -x` on
the device meanwhile:

```text
  iodepth  1:     3725 IOPS, mean completion latency    256 us | iostat: r/s 4443.00, r_await 0.22 ms, aqu-sz 0.96 (aqu-sz / r/s = 216.1 us), %util 91.20
  iodepth 32:   157968 IOPS, mean completion latency    199 us | iostat: r/s 141226.00, r_await 0.20 ms, aqu-sz 28.76 (aqu-sz / r/s = 203.6 us), %util 100.00
  Little's law, IOPS x fio latency: 0.95 requests in flight at iodepth 1, 31.4 at iodepth 32
```

| Column | Meaning |
|---|---|
| `r/s`, `w/s` | completed requests per second (IOPS) |
| `rkB/s`, `wkB/s` | throughput |
| `r_await`, `w_await` | average time per request in milliseconds, **including** time queued in the kernel |
| `aqu-sz` | average number of requests queued or in service: Little's law, IOPS × await |
| `%util` | share of time the device had at least one request in flight |

With 32 requests in flight instead of one, the virtual disk completed about 40 times as many per
second at a similar latency per request, and Little's law ([A18](18-numbers.md)) held at both depths:
IOPS times latency gave 0.95 and 31.4 requests in flight. (Latency did not rise here, probably because
the host cache served more of the second run; on a device near its limit it would.) Modern SSDs, NVMe
drives, RAID arrays and cloud volumes serve many requests in parallel, so they need queue depth to reach
their rated IOPS. The trap is `%util`: it was already 91% with one request in flight and reached 100% at
40 times the throughput. It only says the device was rarely idle, not that it was saturated; sysstat's
own documentation warns that it does not reflect the limits of devices that serve requests in
parallel. Judge
saturation from latency (`await` rising with load), queue size and the device's published limits.

What limits I/O in practice:

- **Cloud block volumes** have provisioned or burstable IOPS and throughput caps and network latency of
  around a millisecond; when a volume hits its cap, `await` and queue size rise while IOPS stay flat at
  the limit. Burst credits that run out cause sudden, scheduled-looking slowdowns.
- **Instance limits** sit on top of volume limits: an instance type has its own maximum EBS
  bandwidth and IOPS (with burst), so several fast volumes on a small instance still hit a ceiling.
- **Local NVMe** gives tens of microseconds and hundreds of thousands of IOPS; on cloud instances it
  survives a reboot but is lost when the instance stops or is replaced.
- **cgroup v2 I/O control** (`io.max`, `io.weight`, `io.latency`) limits or prioritises containers'
  I/O, and buffered writeback is charged to the cgroup that dirtied the pages.
- **The block-layer scheduler** (`none`, `mq-deadline`, `bfq`, `kyber`) matters little for NVMe (usually
  `none`) and more for spinning disks.

### File systems in containers

Container images are layers combined with **overlayfs**: reads come from the lower, read-only layers;
opening a file for writing or changing its metadata copies it up into the container's writable layer, which is slow for large files
and disappears with the container. Data that matters goes to volumes. `emptyDir` lives on the node's disk
(or in memory with `medium: Memory`, counted against the container's memory limit, [A3](03-memory.md)), and
heavy writes there compete with every other pod on the node's disk.

## Hands-on

```bash
bash labs/01-linux-internals/run-a7.sh      # about 1 minute; builds handbook-io-lab:1 once
```

Commands to know:

```bash
df -h; df -i                                   # space and inodes
du -xsh /var/* | sort -h                       # where the space is (-x: stay on one file system)
lsof +L1                                       # open files with no name (deleted but held)
find /proc/[0-9]*/fd -lname '*(deleted)'      # which process holds deleted files
stat <file>; ls -li                            # inode number and link count
tune2fs -l /dev/<dev> | grep -iE 'reserved|inode count'
grep -E '^(Dirty|Writeback):' /proc/meminfo
iostat -x 1                                     # r/s w/s, await, aqu-sz, %util
fio --name=t --filename=f --rw=randread --bs=4k --direct=1 --ioengine=libaio --iodepth=32 --runtime=30 --time_based
cat /sys/block/<dev>/queue/scheduler
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Make a file system with `-i 1048576` (one inode per MiB) and copy a source tree into it. Which runs
   out first?
2. Repeat the fsync test with `fdatasync`, first appending (as the lab does) and then overwriting a
   pre-allocated file in place. Why is only the second much cheaper?
3. Run fio with `--rw=randwrite --fsync=1`. What happens to IOPS?
4. Hold a deleted file open, then send the process `SIGHUP` instead of truncating. Does space come back?
   (It depends on whether the program reopens its logs on `SIGHUP`.)

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `df` full, `du` much smaller | Deleted files still open | `lsof +L1`, `(deleted)` in `/proc/*/fd` | Restart or signal the process; truncate via `/proc`; fix rotation |
| `No space left on device` with free space | Inodes exhausted | `df -i` 100% | Delete small files; reformat with more inodes or XFS |
| Non-root service out of space, root can still write | Reserved blocks (df shows 100%) | `tune2fs -l` | Free space; lower the reserve on data volumes |
| `Disk quota exceeded` | Quota (EDQUOT, not ENOSPC; XFS project quotas return ENOSPC) | `quota`, `xfs_quota` | Raise the quota or clean up |
| Data lost after a crash although writes succeeded | No `fsync`, or lying storage | Application never fsyncs; volatile write cache | `fsync`/`fdatasync` at commit points; storage with power-loss protection |
| Database slow on commits | `fsync` latency | Per-commit latency close to disk flush time | Faster storage, group commit, a write-ahead log on low-latency disk |
| "Disk at 100% util" alarm, latency fine | `%util` on a parallel device (measured 91% at one request in flight) | Low `await`, IOPS below the device's limit | Alert on latency and saturation, not `%util` |
| Latency rises, IOPS flat at a round number | Cloud volume IOPS or throughput cap, or exhausted burst | Provider metrics, constant IOPS | Provision more, change volume type, spread I/O |
| Writes stall for seconds periodically | Dirty-page throttling or writeback storms, possibly a neighbour's writeback | `Dirty`/`Writeback` in `/proc/meminfo`, `io.pressure` | Lower dirty thresholds, smooth writes, `io.max` for neighbours, faster storage |
| Container slow writing large files | overlayfs copy-up | Writes to image paths | Write to a volume |

## Trade-offs and alternatives

- **Buffered or direct I/O.** Buffered lets the kernel cache and batch; direct gives the application
  control and avoids double caching. Default: buffered, plus `fsync` where durability matters; direct I/O
  only in systems that manage their own cache (databases).
- **fsync on every write or batched.** Per-write `fsync` is simplest and slowest; batching trades a small
  window of loss for throughput. Default: decide explicitly per data type, and document the loss window.
- **ext4 or XFS.** Both are solid; XFS handles very large files, parallel writes and inode-heavy trees
  well, ext4 is the conservative default and shrinks offline. Default: the distribution's default unless a
  workload says otherwise.
- **Local NVMe or network block storage.** Local is fast and lost with the machine; network volumes
  survive it and add latency and caps. Default: network volumes for state, local disks for caches and
  replicated systems that tolerate node loss.

## Production concerns

- **Alert on space and inodes**, both, with growth rate; and on deleted-but-open space where possible.
- **Log rotation that works with the process** (reopen on signal, or stdout to the platform).
- **Storage latency metrics** (await, provider latency) per volume, with the volume's limits on the same
  dashboard.
- **Durability decisions written down**: which paths fsync, and what is lost on a crash.
- **Kubernetes**: ephemeral-storage requests and limits (exceeding one evicts the pod rather than
  returning ENOSPC), and node eviction thresholds for `nodefs` and `imagefs`, including inodes.
- **Consistent snapshots**: freeze the file system (`fsfreeze`) or have the database flush before a block
  snapshot.
- **Mount options and trim**: `relatime` (the default) rather than full `atime` updates; periodic
  `fstrim` (a systemd timer) rather than the `discard` option on most SSDs.

## Common misconceptions

- **"Deleting a file frees its space."** Not while a process has it open.
- **"No space left means the disk is full."** It can mean no inodes, or only reserved blocks left.
- **"write() returned, so the data is on disk."** It is in the page cache until writeback or `fsync`.
- **"fsync makes the file durable, name included."** The directory entry needs its own `fsync`.
- **"`%util` 100% means the disk is saturated."** On parallel devices it means "rarely idle".
- **"Direct I/O is always faster."** It skips the cache: small or unaligned I/O gets slower, and it does
  not make writes durable by itself.

## Interview section

### Say it out loud (about 60 seconds)

> A file is an inode; names are directory entries pointing to it, so a deleted file that a process still
> holds keeps its space: in a lab du showed 1 MiB and df 201 MiB until I truncated the file through
> /proc. No space left can also mean no inodes, 128 of 128 used with 99% free, or only root's reserved 5%
> left. write() copies into the page cache and returns, 200 MiB in 60 ms; fsync forces data, metadata
> and the device cache to stable storage and cost 4.3 ms per call, which is why databases batch commits,
> and new files need the directory fsynced too. In iostat, await includes queueing, aqu-sz is IOPS times
> await, and %util only means "at least one request in flight": it was 91% at one request and 100% at
> forty times the IOPS.

### Fundamental

**Q1. df says the disk is full but du shows much less. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** inodes, links and open files.

**Strong answer.** The usual reason is files that were deleted while a process still has them open: the
name is gone, so `du` cannot see them, but the inode and its blocks stay allocated until the last file
descriptor closes. In a lab, a deleted 200 MiB log held open by a process made `df` show 201 MiB used
and `du` 1 MiB. `lsof +L1` or `/proc/*/fd` entries marked `(deleted)` find them; restarting or signalling
the process to reopen, or truncating through `/proc/<pid>/fd/<n>`, frees the space. Other reasons: files
hidden under a mount point (written before something was mounted over the directory), and `du` crossing
or not crossing mounts.

**Follow-ups.** *How do you prevent it?* Rotation that renames and signals, or `copytruncate`, or logs to
stdout. *Why does truncating work?* It frees the blocks while leaving the open descriptor valid; a writer
without `O_APPEND` then continues at its old offset, leaving a sparse file.

**Weak answer:** "df is wrong; run fsck."

</details>

**Q2. What does fsync guarantee?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the write path and durability.

**Strong answer.** That the file's data and metadata written so far have reached stable storage before it
returns, including a flush of the device's volatile cache. Without it, a successful `write()` only means
the data is in the page cache, written back later. It costs a device flush: in a lab, 2,000 small writes
took 3 ms without `fsync` and 8.6 s with one after each. It does not cover the file's name in its
directory, so a newly created or renamed file needs the directory fsynced too. If writeback fails, the
error may be reported only once, and the data can be lost after that, which is why PostgreSQL panics on
an `fsync` error. And it relies on storage that honours flushes.

**Follow-ups.** *fdatasync?* Skips metadata not needed to read the data. *Atomic file update?* Write a
temp file, fsync, rename over the original, fsync the directory.

**Weak answer:** "It writes the file to disk immediately."

</details>

### Senior

**Q3. Monitoring shows a volume at 100% %util. Is it saturated?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reading iostat correctly.

**Strong answer.** Not necessarily. `%util` is the share of time the device had at least one request in
flight; a device that serves many requests in parallel (SSD, NVMe, RAID, cloud volumes) can be "100%
busy" with plenty of capacity left. In a lab, `%util` was 91% with one request in flight and 100% while IOPS
rose from about 3,700 to 158,000 just by allowing 32 requests in flight. I look at latency (`r_await`/`w_await`) and whether it
rises with load, the queue size (`aqu-sz`, which is IOPS times await), and the measured IOPS and
throughput against the device's or the cloud volume's published limits. Saturation shows as latency
climbing while IOPS stay flat.

**Follow-ups.** *What does await include?* Time queued in the kernel plus service time. *A cloud volume
at its cap?* IOPS flat at a round number, latency rising.

**Weak answer:** "Yes, 100% means the disk is maxed out."

</details>

**Q4. A service gets "No space left on device" but df shows 40% used. What do you check?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the different causes of ENOSPC.

**Strong answer.** `df -i` first: inodes are fixed at format time on ext4, and millions of small files
exhaust them while space is free; in a lab, a file system with 128 inodes refused a new file with 99% of
its space free. Then whether the error comes from a different file system than the one I looked at (the
path's actual mount with `df <path>`, a tmpfs, a container's overlay layer), and XFS project quotas, which
return ENOSPC. (Reserved blocks would make `df` show 100%, and ordinary quotas give "Disk quota exceeded"
instead.) Fixes: clean up the small files and find
what creates them, or reformat with more inodes or use XFS for such workloads.

**Follow-ups.** *Kubernetes signal for this?* `nodefs.inodesFree` eviction. *Why the same error?* Both
are ENOSPC from the file system.

**Weak answer:** "The disk is full; add space."

</details>

### Staff

**Q5. Design the storage approach for a write-heavy database on Kubernetes.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** durability, latency and operations.

**Strong answer.** Start from the commit path: each commit waits for an `fsync` of the write-ahead log,
so log-device flush latency bounds transactions per connection; put the log on the lowest-latency
storage, provision IOPS and throughput for peak with headroom, and use group commit. Choose between
network volumes (survive node loss, about a millisecond, caps and burst credits to watch) and local NVMe
(much faster, lost with the node, so only with database-level replication and automated rebuilds).
Configure the database's own cache with direct or buffered I/O as it expects, and watch for double
caching. Monitor per-volume latency against limits, space and inodes, and replication lag. Test
durability: kill the node during writes and verify no committed data is lost. Run it as a StatefulSet
with anti-affinity, or use a managed database if the team cannot own all of this.

**Follow-ups.** *Why not emptyDir?* It disappears with the pod. *Why is %util not your alert?* Parallel
devices; alert on latency and saturation.

**Weak answer:** "Use a PersistentVolume and the fastest disk."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Deleted but open (measured) | du 1 MiB vs df 201 MiB; freed by truncating `/proc/<pid>/fd/<n>`; find with `lsof +L1` |
| Inodes (measured) | 128 of 128 used, 1% space used: `No space left on device`; check `df -i` |
| Reserved blocks | 5% for root (3,276 of 65,536); non-root gets ENOSPC first |
| Links | hard link = same inode; symlink = path, dangles |
| Write path (measured) | buffered 200 MiB in 0.06 s → Dirty +200 MiB; fsync 4.3 ms each vs 1.3 µs per buffered write |
| fsync | data + metadata + device flush; directory needs its own fsync; errors may be reported once |
| iostat | await includes queue; aqu-sz = IOPS × await; %util = "rarely idle" (91% at one request in flight) |
| Queue depth (measured) | iodepth 1: 3.7k IOPS, 256 µs; iodepth 32: 158k IOPS, 199 µs; IOPS × latency = 0.95 and 31.4 in flight |
| O_DIRECT | bypasses the page cache, not the device cache; needs fsync for durability; loop devices need `--direct-io=on` |
| Containers | overlayfs copy-up; data in volumes; emptyDir on node disk or memory |

```text
df -h; df -i    lsof +L1    stat FILE    iostat -x 1    fio --rw=randread --bs=4k --direct=1 --iodepth=32
```

## Self-check

<details markdown="1"><summary>1. Why did df still show 201 MiB after rm?</summary>

The inode had no name but was still open, so its blocks stayed allocated.

</details>

<details markdown="1"><summary>2. How could the disk refuse a file with 99% free space?</summary>

All 128 inodes were used; a file needs an inode as well as blocks.

</details>

<details markdown="1"><summary>3. Why could root write after user 1000 got ENOSPC?</summary>

ext4 reserves 5% of blocks for root.

</details>

<details markdown="1"><summary>4. Why was the 200 MiB write so fast?</summary>

It only reached the page cache (dirty pages); writeback happens later.

</details>

<details markdown="1"><summary>5. Why was %util 91% at one request in flight and only 100% at 40 times the IOPS?</summary>

`%util` only measures the time with at least one request in flight; the device served many in parallel.

</details>

<details markdown="1"><summary>6. What must you fsync to make a new file durable?</summary>

The file, and the directory that holds its name.

</details>

## Sources

- `fsync(2)`, `open(2)` (`O_DIRECT`), `rename(2)`, `link(2)`, `proc(5)`. <https://man7.org/linux/man-pages/man2/fsync.2.html>
- Linux kernel documentation: page cache writeback sysctls (`dirty_ratio`, `dirty_background_ratio`); block layer; overlayfs. <https://docs.kernel.org/admin-guide/sysctl/vm.html>
- `iostat(1)` (sysstat), `fio` documentation. <https://fio.readthedocs.io/>
- `losetup(8)` (`--direct-io`). <https://man7.org/linux/man-pages/man8/losetup.8.html>
- `mke2fs(8)` and `tune2fs(8)` (inode ratio, reserved blocks). <https://man7.org/linux/man-pages/man8/mke2fs.8.html>
- PostgreSQL wiki, Fsync Errors (2018). <https://wiki.postgresql.org/wiki/Fsync_Errors>
- Kubernetes documentation: node-pressure eviction (`nodefs.inodesFree`). <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>
