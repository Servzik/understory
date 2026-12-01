# D8 Storage behaviour: S3, EBS, EFS

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [A7](../01-foundations/07-filesystems-io.md) (file systems, fsync, block devices),
[C18](../03-kubernetes/18-storage.md) (CSI, snapshots); [G15](../07-observability-sre/15-disaster-recovery.md)
(backups, RPO and RTO).

**Progress**

- [ ] I can say what S3's eleven nines mean and what they do not protect against
- [ ] I can explain S3's consistency model, versioning, conditional writes and Object Lock, and use them against lost
      updates and deletions
- [ ] I can explain why an EBS volume is slow: burst credits, provisioned limits, the instance's own EBS limit,
      initialization from snapshots
- [ ] I can choose between S3, EBS and EFS for a workload
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Storage problems are rarely "the disk broke". They are a gp2 volume that was fast for half an hour and then not, an
instance that cannot push the IOPS its volume was provisioned for, two writers silently overwriting each other's
updates in S3, a bucket that "had eleven nines" when someone deleted the data, and a volume restored from a snapshot
that crawled for its first hour (practice). Interviewers ask "what does eleven nines mean and not mean?", "why is my
EBS volume slow?" and "when EFS over EBS?". The lab has no AWS account (`DECISIONS.md` D-016): it plans S3, EBS and EFS
with the real AWS provider and checks which documented limits plan enforces; it exercises the S3 API's documented
semantics against LocalStack's S3 emulation, as a labelled analogue; and it computes EBS performance from AWS's
published figures, checking the gp2 formula against AWS's own table.

## Mental model

```text
 S3    objects in buckets, key by key; designed for 99.999999999% durability and 99.99% availability a year (Standard);
       strong read-after-write consistency for PUT, DELETE and LIST; one key's update is atomic; no atomic multi-key
       updates; concurrent PUTs: last writer wins unless conditional (If-None-Match, If-Match); versioning keeps old
       versions, a delete adds a marker; Object Lock forbids deletion until a date; 3,500 writes and 11,000 reads a
       second per partitioned prefix, scaling with traffic
 EBS   a network block device in one AZ attached to one instance (io1, io2, io2a: Multi-Attach in the same AZ);
       gp3 3,000 IOPS / 125 MiB/s included, up to 80,000 IOPS / 2,000 MiB/s; gp2 3 IOPS per GiB with burst credits;
       io2 for sustained IOPS; st1/sc1 HDD throughput with burst buckets; the instance has its own EBS limit;
       volumes from snapshots load lazily
 EFS   NFSv4 file system shared by many clients across AZs; General Purpose or Max I/O; Elastic, Provisioned or
       Bursting throughput; about 1 ms reads, 2.7 ms writes
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d8.sh` in `labs/20-cloud`) plans `tf/storage` with Terraform 1.17.1
and the AWS provider 6.74.0, runs `net/d8-s3.sh` with AWS CLI 2.27.0 against LocalStack 4.4.0's S3 emulation on an
internal Docker network, and computes with `d8.py`. Figures are from runs 3 and 4 (5 checks, all passed in each, plus
arithmetic without a check); the lab page lists what the earlier runs taught.

### What eleven nines mean (documentation, arithmetic)

S3 Standard is designed for 99.999999999% durability and 99.99% availability of objects over a year, and the
multi-AZ storage classes store objects across at least three Availability Zones, designed to survive the loss of one;
S3 One Zone-IA stores them in one. As arithmetic: a loss rate of 10^-11 per object per year means 10 million objects
lose one object every 10,000 years on average, and a billion objects one every 100 years. Availability is different:
99.99% allows about 52.6 minutes a year in which requests may fail without data being lost.

What durability does not cover is everything that is not a storage fault: your own delete or overwrite, a bug writing
bad data, an account compromise, losing access to a Region. Those are what versioning, Object Lock, replication and
backups are for (AWS's data protection page names versioning, Object Lock and replication).

### Consistency, versions and conditional writes (documentation, measured analogue)

AWS documents **strong read-after-write consistency** for PUT and DELETE in all Regions, including listing; updates to
one key are atomic (a concurrent reader gets the old or the new object, never a mix); there are no atomic updates
across keys; and concurrent PUTs to one key are resolved by **last writer wins**. Bucket configuration is eventually
consistent: AWS recommends waiting 15 minutes after first enabling versioning before writing. **Conditional writes**
add preconditions: `If-None-Match: *` creates an object only if the key does not exist; `If-Match: ETAG` updates only
if the object is unchanged; a failed precondition returns 412 and conditional requests cost nothing extra.
**Versioning** keeps every version; a DELETE without a version ID adds a **delete marker**; once enabled, versioning
can be suspended but never removed. **Object Lock** prevents deletion of a version until its retention date
(in compliance mode nobody, the root user included, can delete or overwrite the version or shorten the
retention; in governance mode users with special permissions can).

The analogue ran these against LocalStack's S3 API emulation:

```text
VERSIONS current=two by_version_id=one after_delete=NoSuchKey versions_and_markers=2 1 after_removing_marker=two
RAW read=fresh listed=1
COND create_first=ok create_again=PreconditionFailed update_with_current_etag=ok update_with_stale_etag=PreconditionFailed
LOCK delete_version=AccessDenied delete_without_version_marker=True locked_version_still=keep
```

Then two writers each incremented one counter object 20 times by reading it, adding one and writing it back:

```text
RACE conditional=no  increments=40 final=20 retries=0
RACE conditional=yes increments=40 final=40 retries=31-36   (runs 3 and 4)
```

Without a condition, half the increments were silently lost; with `If-Match` and a retry on 412, every one landed.
LocalStack is an emulator, so the numbers say nothing about S3's speed; what carries over is the API contract AWS
documents.

**Request rates**: S3 supports at least 3,500 PUT/COPY/POST/DELETE and 11,000 GET/HEAD requests a second per
partitioned prefix and scales partitions gradually as traffic grows, so spreading keys across prefixes helps and
sudden jumps can see 503 "Slow Down" responses while it scales (practice for the error name).

**Lifecycle and storage classes**: Standard-IA charges a minimum of 30 days' storage and for at least 128 KB per
object, and a single lifecycle rule cannot move objects on before a class's minimum duration (AWS's example: to
Glacier Instant Retrieval after 4 days and Deep Archive after 20 is refused, as Glacier Instant Retrieval's minimum is
90 days). **Replication** copies new objects asynchronously (existing ones need Batch Replication); with
replication time control most objects replicate within seconds and 99.9% within 15 minutes.

### Why an EBS volume is slow (documentation, computed)

Four limits stack up, and the lowest wins:

- **The volume type.** gp3 includes 3,000 IOPS and 125 MiB/s at any size, and can be provisioned up to 80,000 IOPS (500
  per GiB) and 2,000 MiB/s (0.25 MiB/s per IOPS), with no bursting. gp2 gets 3 IOPS per GiB (at least 100, at most
  16,000) and bursts to 3,000 IOPS on credits: 5.4 million to start and at most, spent at (burst - baseline) IOPS and
  earned back at the baseline rate. io2 provides sustained provisioned IOPS. st1 and sc1 are HDD types with throughput
  burst buckets (st1: 40 MiB/s per TiB baseline, 250 MiB/s per TiB burst, at most 500 MiB/s).
- **The instance.** Each instance type has its own EBS bandwidth, throughput and IOPS limits. An m5.large: 650 / 4,750
  Mbps, 81.25 / 593.75 MB/s at 128 KiB, 3,600 / 18,750 IOPS at 16 KiB, baseline / maximum, with the maximum available
  for 30 minutes at least once every 24 hours.
- **Initialization.** A volume created from a snapshot loads its blocks from S3 as they are first read, with higher
  latency until done, unless fast snapshot restore or a provisioned initialization rate is used.
- **HDD snapshots.** Creating a snapshot of an st1 or sc1 volume can drop it to baseline while in progress.

The lab checked the gp2 formula against AWS's table and applied the documented limits:

```text
gp2  33.33 GiB: baseline   100 IOPS, burst 1862 s, refill 54000 s   (AWS's table: 100, 1862, 54000)
gp2    100 GiB: baseline   300 IOPS, burst 2000 s, refill 18000 s   (AWS's table: 300, 2000, 18000)
gp2    334 GiB: baseline  1002 IOPS, burst 2703 s, refill 5389 s    (AWS's table: 1002, 2703, 5389)
gp2    750 GiB: baseline  2250 IOPS, burst 7200 s, refill 2400 s    (AWS's table: 2250, 7200, 2400)
gp3      8 GiB: at most  4000 IOPS and 1000 MiB/s; 50 GiB: 25000 and 2000; 160 GiB and larger: 80000 and 2000
m5.large with a gp3 volume provisioned at 16000 IOPS: 18750 IOPS for up to 30 minutes, then 3600: 22% sustained
```

So "my volume got slow after half an hour" is a gp2 burst balance or the instance's EBS burst running out, both
visible as metrics (`BurstBalance` for gp2); "it is slow at boot" is often initialization from a snapshot (practice for
the order of suspicion).

Plan helped little here: it refused gp3 throughput above 2,000 MiB/s, but planned 10,000 IOPS on a 10 GiB gp3 volume,
100,000 IOPS, a 100 GiB st1 volume (st1 sizes start at 0.125 TiB) and AWS's own example of a lifecycle rule it
refuses (Glacier Instant Retrieval after 4 days, Deep Archive after 20).

### EFS, and choosing (documentation)

**EFS** is an NFSv4 file system that many clients mount at once, from instances in several AZs through mount
targets. In General Purpose mode with Elastic throughput, AWS's performance table gives about 1 ms read and 2.7 ms
write latency, up to 900,000 to 2,500,000 read and 500,000 write IOPS, and 20 to 60 GiBps read throughput per file
system, with 1,500 MiBps per client; Max I/O mode has higher latency and AWS recommends General Purpose. Throughput modes: Elastic, Provisioned and Bursting, with the limits in AWS's table differing by mode.

Choosing (practice, from the properties above): **S3** for objects read and written whole, at any scale, by many
clients, with versioning and lifecycle; **EBS** for one instance's block device (databases, boot volumes), lowest
latency, single AZ; **EFS** for shared POSIX files across instances or pods and AZs, at higher per-operation latency and
price than EBS.

## Hands-on

```bash
bash labs/20-cloud/run-d8.sh          # about 3 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_s3_bucket (object_lock_enabled), _versioning, _object_lock_configuration, _lifecycle_configuration,
            _replication_configuration (replication_time, metrics), _public_access_block; aws_ebs_volume (gp3, io2,
            st1); aws_efs_file_system; six plans
s3 api      aws s3api put-object (--if-none-match, --if-match, --object-lock-mode), get-object --version-id,
            delete-object, list-object-versions, against LocalStack 4.4.0 (net/d8-s3.sh)
python      durability arithmetic, the gp2 formula against AWS's table, gp3 limits, instance limits (d8.py)
```

Break-it exercises (predict first):

1. Run the race with 50 increments each. Does the blind version always lose exactly half?
2. Delete the delete marker's version ID twice. What happens the second time?
3. Compute how long a 200 GiB gp2 volume bursts from full credits, and how long it needs to refill.
4. Which m5 size has an EBS baseline above 16,000 IOPS? (Read the EC2 specifications.)
5. Lock an object in governance mode instead of compliance. Who can still delete it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Volume fast, then slow after 30-60 minutes | gp2 burst credits or the instance's EBS burst spent | `BurstBalance`; instance EBS metrics (practice) | gp3 with provisioned IOPS; a bigger instance |
| Provisioned IOPS never reached | Instance EBS limit below the volume's | Compare the instance's documented limits | Larger or EBS-optimised instance type |
| New volume from a snapshot is slow | Lazy initialization from S3 | Latency falls over time | Fast snapshot restore, provisioned initialization rate, or read all blocks first |
| Data "lost" in S3 | Deleted or overwritten by a client | Versions and delete markers; CloudTrail data events | Versioning, Object Lock, replication; restore a version |
| Lost updates on an S3 object | Concurrent read-modify-write, last writer wins | Counts lower than expected | Conditional writes with retries, or a database |
| 503 Slow Down from S3 | Request rate above what the prefix is partitioned for | Error rate by prefix | Spread keys across prefixes; retry with backoff |
| Writes after enabling versioning behave oddly | Bucket configuration is eventually consistent | Timing | Wait 15 minutes after enabling versioning |
| Replica missing objects | Replication only copies new objects | Replication metrics | Batch Replication for existing objects |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| gp3 | Predictable IOPS and throughput, set independently of size | Provisioning beyond the included 3,000 IOPS / 125 MiB/s costs extra |
| gp2 | Simple, scales with size | Burst credits; small volumes slow after a burst |
| io2 | Sustained high IOPS, Multi-Attach | Price |
| st1 / sc1 | Cheap sequential throughput | Poor for small random I/O; burst buckets |
| S3 versioning | Undo deletes and overwrites | Storage for every version; lifecycle needed |
| Object Lock (compliance) | Nobody can delete before the date | Nobody, including you, can delete before the date |
| Conditional writes | Safe concurrent updates without a lock service | Retries; one key at a time |
| EFS | Shared files across AZs | Latency and price per GB above EBS |

## Production concerns

- **gp3 by default** for new volumes, with IOPS and throughput sized from measurements; instance types chosen with
  their EBS limits in mind.
- **Alarms** on gp2 `BurstBalance`, EBS queue length and throughput against the instance's limits (practice).
- **Snapshots are not instant restores**: use fast snapshot restore for volumes that must perform at once.
- **S3 data protection**: versioning with lifecycle rules for old versions, Object Lock where deletion must be
  impossible, replication across Regions for Region loss, Block Public Access.
- **Concurrency**: conditional writes for shared objects; never assume one writer.
- **Key design** for request rates: spread hot workloads across prefixes.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Eleven nines means our data is safe." | It is about storage faults; deletes, overwrites and compromise need versioning, Object Lock and backups. |
| "S3 is eventually consistent." | Read-after-write is strong for PUT, DELETE and LIST; bucket configuration is eventually consistent. |
| "S3 handles concurrent writers." | Last writer wins: in the analogue, 20 of 40 blind increments were lost. |
| "Deleting a versioned object deletes it." | It adds a delete marker; removing the marker restored the object. |
| "A volume provisioned for 16,000 IOPS delivers 16,000 IOPS." | Not on an instance limited to 3,600 sustained, like an m5.large. |
| "`terraform plan` validates EBS sizes and IOPS." | It planned 100,000 IOPS and a 100 GiB st1 volume. |

## Interview section

### Say it out loud (about 60 seconds)

> Eleven nines is a design figure for storage faults: ten million objects lose one every ten thousand years on
> average. It says nothing about deletes, overwrites or compromise, which need versioning, Object Lock and
> replication. S3 is strongly consistent for reads after writes, one key is atomic, concurrent writers are last writer
> wins unless you use conditional writes: If-None-Match to create once, If-Match to update safely. An EBS volume is
> slow when the lowest of its limits bites: gp2 burst credits, the provisioned IOPS, the instance's own EBS limit, or
> lazy loading from a snapshot. gp3 gives 3,000 IOPS at any size. EFS is shared NFS across AZs, for files many machines
> need; EBS is one instance's disk; S3 is objects at any scale.

### Fundamental

**Q1. What does "eleven nines" mean, and what does it not mean?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Durability against data protection.

**Strong answer.** S3 Standard is designed for 99.999999999% durability a year: storage faults lose objects at a rate
around 10^-11 per object per year, so ten million objects lose one every ten thousand years on average (arithmetic).
Objects are stored across at least three AZs, designed to survive the loss of one. It does not mean the data is safe
from you: a delete, an overwrite, a buggy job or a compromised account loses data at once. Availability, 99.99%, is
separate: up to about 53 minutes a year of failed requests without loss. So: versioning, Object Lock, replication and
backups on top.

**Follow-ups.** *One Zone-IA?* One AZ, so an AZ loss can lose data. *How do you recover a deleted object?* Remove the
delete marker or read the earlier version.

</details>

**Q2. When EFS rather than EBS or S3?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Matching access patterns to storage.

**Strong answer.** EFS when several instances or pods, possibly in different AZs, need the same POSIX files at once:
shared content, home directories, some legacy applications. EBS when one instance needs a block device with the lowest
latency: databases, boot volumes; it lives in one AZ (io2 Multi-Attach shares only within an AZ, for applications that
manage concurrent writes). S3 for objects written and read whole, at any scale, by any number of clients, with versioning and
lifecycle. EFS's General Purpose mode has about 1 ms read and 2.7 ms write latency.

**Follow-ups.** *Kubernetes?* EBS for ReadWriteOnce volumes, EFS for ReadWriteMany (C18). *Cost?* EFS costs more per GB
than EBS (practice; check current pricing).

</details>

### Senior

**Q3. Our EBS-backed database is fast for half an hour after a deploy, then slow. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Burst mechanisms at two levels.

**Strong answer.** Two bursts last about that long. A gp2 volume bursts to 3,000 IOPS on credits: a 100 GiB volume's
baseline is 300 IOPS and full credits last 2,000 seconds at 3,000 IOPS, then it falls to 300 (from AWS's formula and
table, which the lab reproduced). And many instance types have an EBS burst: an m5.large gets 18,750 IOPS for 30
minutes, then 3,600 baseline, whatever the volume is provisioned for. I would check `BurstBalance` and the instance's
EBS metrics, then move to gp3 with provisioned IOPS and an instance whose baseline EBS limits cover the load. If it is
right after creating volumes from snapshots, lazy initialization too.

**Follow-ups.** *gp3 bursting?* gp3 does not burst; it sustains what is provisioned. *Measure?* Queue length and
latency against the instance's documented limits.

</details>

**Q4. Several services update the same S3 object. How do you avoid lost updates?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** S3's concurrency model and conditional writes.

**Strong answer.** S3 resolves concurrent PUTs by last writer wins, and has no atomic multi-key updates. A
read-modify-write cycle therefore loses updates: in an analogue against LocalStack, two writers incrementing one
object 20 times each ended at 20, not 40. Conditional writes fix single-object updates: read with the ETag, write
with `If-Match`, retry on 412 Precondition Failed; that reached 40 after a few dozen retries. `If-None-Match: *`
prevents two creators. For multi-object invariants or high contention, use a database (DynamoDB conditional writes)
instead.

**Follow-ups.** *Cost of a failed condition?* Normal request charges, no extra fee. *Versioning helps?* It keeps
every write, but does not prevent the race.

</details>

### Staff

**Q5. Design storage and data protection for a document service: 2 billion objects, legal hold requirements, and a
need to survive an operator mistake or a Region loss.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining S3 features for durability, retention and recovery.

**Strong answer.** S3 Standard for durability (2 billion objects lose about two objects a century at the design rate,
arithmetic), versioning for undo, Object Lock with legal holds or compliance retention where the law requires it, and
lifecycle rules moving old versions to cheaper classes, mindful of minimum storage durations. Cross-Region replication
with replication time control for Region loss (99.9% of objects within 15 minutes; Batch Replication for existing
objects), into an account the operators of the primary cannot delete from (D4). Keys spread across prefixes for request
rates; conditional writes for metadata objects; CloudTrail data events for who deleted what. Restore drills from
versions and from the replica.

**Follow-ups.** *Why a separate account?* Operator mistakes and compromise stay on one side (D4). *Index?* A database
for metadata, S3 for blobs.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Durability | 11 nines, 3+ AZs (One Zone-IA: one); 10 M objects lose one per 10,000 years (arithmetic) |
| Consistency | strong read-after-write and list; one key atomic; no multi-key atomicity; last writer wins |
| Conditional writes | If-None-Match `*` (create once), If-Match ETag (update if unchanged); 412; no extra charge |
| Versioning | delete = marker; can suspend, never disable; wait 15 min after enabling |
| Request rates | 3,500 writes, 11,000 reads per second per partitioned prefix |
| gp3 | 3,000 IOPS / 125 MiB/s included; up to 80,000 (500/GiB) / 2,000 (0.25 per IOPS) |
| gp2 | 3 IOPS/GiB (100-16,000); burst 3,000 on 5.4 M credits |
| Instance | m5.large EBS 3,600 / 18,750 IOPS, max for 30 min per 24 h |
| EFS | NFSv4, multi-AZ; ~1 ms read, ~2.7 ms write (General Purpose, Elastic) |
| Lab | blind race 20 of 40; If-Match 40 of 40; gp2 table reproduced; plan accepted out-of-range IOPS and sizes |

## Self-check

1. A 200 GiB gp2 volume runs a batch job at 3,000 IOPS from a full credit balance. How long before it slows, and to
   what?
2. A colleague deleted a prefix in a versioned bucket. How do you get the objects back?
3. An m5.large has a gp3 volume with 10,000 IOPS provisioned. What does a sustained benchmark show?
4. Why can't S3 guarantee that two services incrementing a counter object never lose an update, and what do you use?
5. A new volume restored from a snapshot is slow for an hour. What is happening, and what would have avoided it?

<details markdown="1"><summary>Answers</summary>

1. Baseline 600 IOPS; burst lasts 5,400,000 / (3,000 - 600) = 2,250 seconds (about 37 minutes), then 600 IOPS (computed
   with AWS's formula).
2. Delete the delete markers (or copy the previous versions back); the versions are still there.
3. Up to 18,750 IOPS for 30 minutes, then the instance's 3,600 baseline, not 10,000.
4. Concurrent PUTs are last writer wins and there are no locks; use conditional writes (If-Match with retries) or a
   database with conditional updates.
5. Lazy initialization: blocks load from S3 on first read. Fast snapshot restore, a provisioned initialization rate,
   or reading every block before production use.

</details>

## Sources

- Amazon S3 User Guide: what is S3 (data consistency model, concurrent applications), data protection (durability,
  availability, AZs), performance (request rates per partitioned prefix), versioning, delete markers, conditional
  requests, Object Lock, replication, replication time control, storage classes (minimum durations), lifecycle transitions (minimum durations).
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/Welcome.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/DataDurability.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/optimizing-performance.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeleteMarker.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-requests.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-time-control.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html>,
  <https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html>
- Amazon EBS User Guide: volume types, General Purpose SSD (gp3 limits, gp2 burst formula and table), Provisioned IOPS,
  HDD volumes, performance, initialization, Multi-Attach.
  <https://docs.aws.amazon.com/ebs/latest/userguide/ebs-volume-types.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/provisioned-iops.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/hdd-vols.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/ebs-performance.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/initalize-volume.html>,
  <https://docs.aws.amazon.com/ebs/latest/userguide/ebs-volumes-multi.html>
- Amazon EC2 instance types, general purpose: Amazon EBS specifications (m5.large). <https://docs.aws.amazon.com/ec2/latest/instancetypes/gp.html>
- Amazon EFS User Guide: how it works, performance specifications. <https://docs.aws.amazon.com/efs/latest/ug/how-it-works.html>,
  <https://docs.aws.amazon.com/efs/latest/ug/performance.html>
- Lab: `labs/20-cloud/run-d8.sh`, `d8.py`, `tf/storage`, `net/d8-s3.sh`, runs 3 and 4.
