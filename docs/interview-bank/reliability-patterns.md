# Reliability patterns

Questions on timeouts, retries, backoff, retry budgets, circuit breakers, bulkheads, load shedding, idempotency,
metastable failures and disaster recovery (RPO, RTO, replication, backups, fail-back). Each entry has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are
added with chapters G13 to G15 and A19.

---

### RP-01 A dependency had a 30-second blip, and we were down for an hour. What probably happened?

`SRE, Platform · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Recognising a metastable failure and its sustaining loop.

**Strong spoken answer.** The blip was the trigger; something kept the failure going after it ended. Usually that
is work amplification: during the blip requests timed out and every caller retried, so the dependency got several
times its normal load; it could not catch up, so its queue stayed full of requests that would time out, which were
retried again. In a lab, a 3-second stall at 70% load left a service with three immediate retries at zero goodput for
the rest of the test, busy on requests whose callers had already given up, while the same service without retries
recovered within seconds. Such a loop needs retries worth more than the spare capacity (with three retries, any
load above about a quarter of capacity), an unbounded queue and no cancellation. Other loops have the same shape: a cache emptied by the blip sends every read to the
database, or a failover makes clients reconnect at once. To get out, reduce load below capacity: turn off retries,
shed at the edge, scale up, then restore gradually. To prevent it, bound the loops: retry budgets, circuit breakers,
bounded queues, deadlines and cancellation.

**Follow-up chain.**

1. *How would you have seen it?* Attempts per user request well above one, the dependency at full utilisation with
   goodput near zero, and errors that did not fall when the trigger ended.
2. *Why did nobody see it coming?* The system ran fine in a vulnerable state for a long time; the risk appears only
   with a trigger.

**Weak answer and red flags.** "The dependency must have been down for an hour." "Add more retries."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>

### RP-02 What is a retry budget, and why is it better than a fixed retry count?

`SRE, Platform, DevOps · senior · retries`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Bounding amplification by design.

**Strong spoken answer.** A retry count limits retries per request, so in a widespread failure every request uses all
of them and load multiplies by count plus one. A budget limits retries as a share of traffic: each request earns a
fraction of a retry, say 0.1, and each retry spends one, so retries stay near 10% of requests whatever happens.
Occasional failures still get retried, but a widespread failure cannot multiply load. In a lab, the same policy of
three retries made four attempts per request without a budget and stayed down after a stall; with a 10% budget it
stayed near one attempt per request and recovered. Finagle's default budget allows about 20% of requests plus 10
retries a second; gRPC throttles retries when its ratio of failures to successes passes a threshold; Envoy
recommends retry budgets over static limits; the Google SRE book combines three attempts per request with a 10%
per-client retry ratio; and the AWS SDK has limited retries with a local token bucket since 2016.

**Follow-up chain.**

1. *Budget per what?* Per client and per destination, so one bad dependency does not use up retries for others.
2. *What about hedged requests?* They are retries made in advance and need a budget too.

**Weak answer and red flags.** "We retry three times with exponential backoff, so we're safe."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>

### RP-03 How do you make retries safe for operations that change data?

`Backend, SRE, Platform · fundamental · idempotency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Idempotency, and why a timeout does not mean "it did not happen".

**Strong spoken answer.** A timeout tells the caller nothing about whether the operation ran: the server may have
completed it after the caller gave up (in a lab, a service kept completing work for callers who had already left,
thousands of requests during an overload). So a retried write can happen twice. The fix is idempotency: the client
sends an idempotency key with the request, the server records the key with the result and returns the stored result
for repeats; or the operation is naturally idempotent (set a value rather than add to it, a conditional write with a
version). Retries are then safe; without that, retry only reads and operations known to be idempotent, and surface
the uncertainty to the user rather than guessing.

**Follow-up chain.**

1. *How long do you keep keys?* At least as long as clients may retry, plus margin; 24 hours is common (practice).
2. *Two requests with the same key at once?* Serialise them on the key; the second waits for or returns the first's
   result.

**Weak answer and red flags.** "We retry only if there was no response." "Timeouts mean the write failed."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#the-patterns-and-where-they-belong-documentation-and-practice).

</details>

### RP-04 Design overload protection for an API that sometimes receives three times its capacity.

`SRE, Platform · staff · overload`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Layered protection that keeps goodput at capacity.

**Strong spoken answer.** Goal: under any offered load, serve about capacity's worth of requests successfully and
refuse the rest quickly. At the edge: per-client rate limits and quotas, so one client cannot take everything, and
priority classes. In each service: bounded queues sized from the deadline (no request waits longer than it can
afford), shedding with a cheap 503 or 429 with Retry-After when the queue is full, dropping requests whose deadline
has passed, honouring cancellation, and keeping health checks off the user queue. In callers: deadlines propagated,
one retry layer with a budget, circuit breakers or the SRE book's client-side adaptive throttling, and
respect for Retry-After. Capacity side: autoscaling on a
saturation signal, with headroom for its reaction time. In a lab at 150% of capacity, an unbounded queue gave zero
goodput while a bounded queue with cancellation kept goodput at about capacity. I would load test far past capacity
and check that goodput plateaus.

**Follow-up chain.**

1. *What if shedding itself becomes expensive?* Shed earlier and cheaper (at the load balancer or the edge), before
   parsing or authentication work.
2. *How do you choose what to shed?* By priority: background and retries first, then low-value traffic, never health
   checks.

**Weak answer and red flags.** "Autoscale." "Add a bigger queue."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#overload-goodput-with-and-without-shedding-measured).

</details>

### RP-05 Besides retries, what can a client do to protect itself and its dependencies?

`SRE, Platform, Backend · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Client-side controls beyond retry counts.

**Strong spoken answer.** Several things, each bounded. Deadlines on every call, propagated downstream. A retry budget
rather than a fixed count, and honouring Retry-After or "overloaded; don't retry" signals. Client-side adaptive
throttling, as in the Google SRE book: each client tracks the requests it attempted and those the backend accepted,
and starts rejecting locally once attempts exceed about twice the accepts, so the backend never sees the excess. A
circuit breaker per dependency, accepting that it adds modal behaviour Amazon warns is hard to test. Adaptive
concurrency limits that shrink when latency rises. Hedged requests to cut tail latency, sent after the usual latency
and throttled like retries (gRPC applies the same tokens). And bulkheads: separate pools per dependency, so one slow
dependency cannot take all of the client's threads or connections. In a lab, a breaker in front of aggressive retries
recovered within seconds of a stall that left the same retries without a breaker at zero goodput.

**Follow-up chain.**

1. *Throttling versus breaker?* Throttling rejects a growing share smoothly; a breaker switches between all and
   nothing.
2. *Where should this live?* In a shared client library or the service mesh, so every service gets it.

**Weak answer and red flags.** "Retry with exponential backoff." Nothing about the server's view.

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#the-patterns-and-where-they-belong-documentation-and-practice).

</details>

### RP-06 A cache cluster restarted and the database fell over. What happened, and how do you design against it?

`SRE, Platform, Backend · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cache stampedes, thundering herds and dependence on a capacity cache.

**Strong spoken answer.** The cache was carrying load the database could not: with the cache empty, every read went
to the database at once, it slowed, requests timed out and were retried, and the cache could not refill because the
reads that would fill it were failing. That is a thundering herd, and a metastable failure if it sustains itself;
Bronson and colleagues use exactly this example, where the hidden capacity is what the database can serve on its own.
Defences: know whether the cache is a latency cache or a capacity cache (the SRE book's distinction) and plan
capacity for an empty one; request coalescing so only one request per key goes to the database; jittered expiry so
keys do not expire together; warming before taking traffic; staggered restarts; load shedding at the database and
retry budgets in the callers; and graceful degradation (serve stale data or a reduced page) while it recovers.

**Follow-up chain.**

1. *How do you test it?* Restart a cache node in staging under production-like load and watch database load and
   recovery.
2. *What if the database must serve the full load?* Then the cache is a latency cache and can be lost; otherwise it is
   critical infrastructure and needs redundancy.

**Weak answer and red flags.** "Make the database bigger." "Restart it again."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>

### RP-07 Someone dropped a production table an hour ago. Walk me through the recovery.

`SRE, DBA, Platform · senior · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Point-in-time recovery, and not losing the good writes made since.

**Strong spoken answer.** First stop the bleeding and pin the time: find the statement and its time in the logs or
audit trail, and make sure nothing will drop it again. Replicas do not help, since they dropped it too within
milliseconds. I restore the last base backup taken before the drop to a separate instance, with `recovery.signal`, a
`restore_command` reading the WAL archive, `recovery_target_time` just before the drop, `recovery_target_inclusive =
false` and `recovery_target_action = 'promote'`. In a lab that brought back the dropped table's 2,000,000 rows and
every write acknowledged before the drop, and nothing after it, in about 2.8 to 4.6 s for a small database. I would not
restore the whole production cluster to that point, because that throws away an hour of good writes. I copy the
table back from the side instance (dump and load, or a foreign data wrapper), check row counts and references
against the rest of the data, and only then reopen what uses it. Afterwards: why could one statement do this
(privileges, review, protection), and was the RTO what the plan said?

**Follow-up chain.**

1. *What if writes after the drop referenced the table?* They failed or went elsewhere; reconcile from application
   logs or the side instance.
2. *What bounds the time?* Copying the base backup and replaying WAL since it; frequent base backups keep replay short.

**Weak answer and red flags.** "Fail over to the replica." "Restore last night's backup over production."

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#point-in-time-recovery-and-the-rpo-of-a-restore-measured).

</details>

### RP-08 Our backups have reported success every night for a year. The first real restore failed. How?

`SRE, DBA, Platform · senior · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that only a restore proves a backup.

**Strong spoken answer.** A backup job's success means a process exited zero, not that a restore works. Common
causes: the WAL archive has gaps (an `archive_command` that failed quietly, or retention that deleted WAL still
needed by the oldest base backup); two clusters archived into the same place and overwrote or mixed WAL files (it
happened while building a lab: restores failed until each primary had its own archive); the backup misses things
the database needs to run, such as configuration files, which WAL archiving does not restore according to the
PostgreSQL documentation, or keys and certificates; the encryption key for the backups is lost or in the region
that failed; the tooling version cannot read old backups; or the restore works but takes ten times longer than the
RTO. The fix is restore drills on a schedule into a scratch environment with data checks and timing, an alert when
a drill has not run or the last archived WAL is old (`pg_stat_archiver`), and an archive command that refuses to
overwrite an existing file, which the documentation recommends testing.

**Follow-up chain.**

1. *How often do you drill?* Automatically, often (weekly or on every new base backup), and a human-run drill at
   least quarterly.
2. *What do you check after the restore?* Row counts, checksums, an application smoke test, and the elapsed time.

**Weak answer and red flags.** "The backup job is green in monitoring."

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#proving-dr-works-practice).

</details>

### RP-09 Should we replicate synchronously to our second region?

`SRE, DBA, Architect · staff · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The latency and availability costs of RPO zero, and the usual compromises.

**Strong spoken answer.** Synchronous replication makes each commit wait for the standby, so a write survives the
loss of the primary: in a lab, cutting the standby off and then killing the primary under load lost none of
983 to 1081 acknowledged writes, where the same failure with asynchronous replication (a ten-second cut) lost 2252 to 2288
writes. But every commit pays a round
trip to the standby: about 5.30 to 5.36 ms against 2.57 to 2.61 ms even on one machine, and at least 70 ms if the round trip between
the regions is 70 ms, so a session committing one transaction at a time manages at most about 14 a second (computed). And
with a single synchronous standby, losing it or the link stops writes: in the lab a cut of 6.4 to 6.6 s stopped commits
for 6.2 to 6.8 s. So usually not across regions for everything. Common designs: synchronous to a standby in another zone of
the same region, with a quorum (`ANY 1 (a, b)`) so one standby cannot stop writes, and asynchronous to the other
region, accepting the cross-region lag as the RPO for a regional disaster; per-transaction `synchronous_commit` for
the writes that truly need it; or, if the business really needs RPO zero across regions, a database built for it,
with consensus across three or more regions and the latency that implies.

**Follow-up chain.**

1. *What is `remote_apply` for?* Read-your-writes on the standby: commits wait until the change is visible there.
2. *What happens to commits waiting when the primary dies?* The client sees an error, but the documentation says
   such transactions count as committed if that primary recovers; use idempotency keys.

**Weak answer and red flags.** "Yes, then RPO is zero, no downside." "No, synchronous replication is too slow" with
no numbers.

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#synchronous-replication-the-cost-and-the-guarantee-measured).

</details>

### RP-10 After a database failover, how do clients find the new primary, and what can go wrong?

`SRE, Platform, Backend · senior · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The client side of failover, which decides the real RTO.

**Strong spoken answer.** Through something the failover moves: a DNS name or a virtual IP updated by the failover
manager, a proxy or pooler that follows the leader (HAProxy checking each node's role, or the provider's endpoint
for a managed database), or a client given every host with `target_session_attrs=read-write` so libpq picks the
writable one. What goes wrong: DNS TTLs and clients or runtimes that cache resolved addresses for longer; connection
pools that keep connections to the old primary, which may be read-only now or may be an old primary that came back
unfenced and still accepts writes; and reconnect storms when every client reconnects at once (G14). In one lab
run a client pointed at the old primary's name reconnected within about a second and its writes were accepted by
the promoted replica, probably because Docker had given the replica the dead primary's address: the client follows whatever
answers at the address it has. So: short TTLs and a client that re-resolves, pools that validate the server's role
and drop connections on errors, jittered reconnects, and a failover drill with real clients attached that measures
time to the first successful write.

**Follow-up chain.**

1. *How do you check a connection is to the primary?* `SELECT pg_is_in_recovery()` returns false, or the pooler's
   health check.
2. *Why is DNS-based failover slower than expected?* Caches beyond the TTL, in resolvers, runtimes and pools.

**Weak answer and red flags.** "We update DNS." with nothing about caching, pools or the old primary.

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#replication-lag-and-the-rpo-it-really-gives-measured).

</details>

### RP-11 Design DR for a service on a budget: one region today, a second for disasters.

`SRE, Platform, Architect · staff · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching strategy to RPO, RTO and cost, and covering data disasters as well as regional
ones.

**Strong spoken answer.** I start from RPO and RTO per data set, agreed with the business. Then I pick the cheapest
strategy that meets them. For hours, backup and restore: base backups and the WAL archive copied to the second
region and another account, infrastructure as code for everything else, and container images there too. For tens
of minutes, a pilot light: an asynchronous database replica running in the second region, the rest defined but
switched off. For minutes, a warm standby, a scaled-down copy of everything that already serves health checks. RPO
is the replica's lag at the moment of disaster, or the last archived WAL for a restore (in a lab, 1.5 to 9.0 s of writes
with `archive_timeout` 10 s). Whatever the strategy, backups stay, because replication copies a bad delete. Failover
uses mechanisms that already exist (pre-created DNS records with health checks) rather than creating resources
during the event, which is AWS's point about relying on data planes. The runbook has concrete commands, and the
first drill happens before anyone claims the RTO.

**Follow-up chain.**

1. *Why not active/active?* Cost, and the write path: conflict handling or routing writes to one region; justified
   when RTO near zero is worth it.
2. *What quietly breaks a pilot light?* Drift: images, quotas, secrets and capacity in the second region; only drills
   catch it.

**Weak answer and red flags.** "Multi-region active/active for everything." "We have backups" without RPO, RTO or a
restore test.

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#strategies-and-multi-region-documentation-and-practice).

</details>

### RP-12 A network partition isolated the primary; the failover manager promoted a replica. What protects you from two primaries?

`SRE, DBA, Platform · staff · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Fencing and leases, and what split brain costs.

**Strong spoken answer.** Fencing: the old primary must be unable to accept writes before the new one does. The
PostgreSQL documentation calls the mechanism STONITH and says PostgreSQL does not provide the failure detection
itself. Options: power the old node off through a management interface; revoke its storage or network access; or
leases, as Patroni does, where a node may run as primary only while it can update its leader lock in a
consensus-backed store (etcd, Consul, ZooKeeper), demotes itself when it cannot, and can use a watchdog to reset the
machine if Patroni itself hangs. The promotion waits until the old lease has expired. Clients must also follow the
leader rather than a fixed address. Without it, both sides take writes: in a lab an unfenced old primary came back
on its old timeline and acknowledged 250 writes while the new primary took 250, and the fail-back with
`pg_rewind` discarded every write the old primary had taken. Those writes must be extracted and reconciled by hand,
or they are lost.

**Follow-up chain.**

1. *What if the consensus store is partitioned too?* The minority side cannot renew its lease and stops being
   primary; the majority side can promote. Patroni's optional failsafe mode lets a primary keep running through an
   outage of the store itself if every known member acknowledges it (documentation).
2. *Why is a timeout not enough?* A paused process (garbage collection, a VM stall) can resume after its lease
   expired, believing it is still leader; fencing tokens or a watchdog close that gap.

**Weak answer and red flags.** "The old primary will notice and step down." "We'll fix it if it happens."

**Chapter:** [G15](../07-observability-sre/15-disaster-recovery.md#split-brain-fencing-and-fail-back-measured).

</details>

### RP-13 A customer was charged twice during a Region failover, although every payment carries an idempotency key. How?

`SRE, Platform · senior · idempotency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** That an idempotency key only deduplicates where the key is stored.

**Strong spoken answer.** The first attempt succeeded in one Region and the response was lost. The client failed
over and retried in the other Region before the first write had replicated there, so that Region had never seen the
key and charged again. I reproduced it with two PostgreSQL servers replicating both ways: with replication caught up
the retry was deduplicated, and with replication paused it was accepted, giving one charge per Region. Fixes: send
every attempt for a key or customer to one home Region, check keys synchronously across Regions, and pass the same
key to the payment provider so the external charge is idempotent too. Stripe's API and AWS's Builders' Library both
describe keys whose first result is saved and replayed, and rejected if the parameters differ.

**Follow-up chain.**

1. *What did the duplicate do to replication?* It raised `insert_exists`, which stops the apply worker until fixed by
   hand, so later writes stopped crossing too.
2. *Cost of home routing?* Keys homed in a failed Region wait for re-homing.

**Weak answer and red flags.** "Idempotency keys make retries safe everywhere."

**Chapter:** [K2](../11-system-design/02-multi-region-active-active.md#deep-dive-2-idempotency-across-a-failover-measured).

</details>

### RP-14 Each of our three gateway replicas enforces the customer's limit of 100 a second. Customers still exceed it. Why, and what is the fix?

`SRE, Platform · senior · rate limiting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Distributed rate limiting and its failure modes.

**Strong spoken answer.** Each replica sees a share of the traffic, so the total allowed is the limit times the
replica count. In a lab, three replicas each enforcing 100 a second admitted 200 a second, everything offered.
Splitting the limit (33 each) admitted 100 when traffic was spread evenly, but only 33 when the customer was pinned to
one replica by source hashing. A shared counter admitted exactly 100 for about 0.3 ms more per request. The usual design is two
stages: a generous local token bucket, then a shared counter sharded by customer with a short timeout. When the
counter was down, fail-open admitted everything and added its 50 ms timeout to every request, and fail-closed refused
everything. Choose per endpoint, add a circuit breaker, and alert on fail-open.

**Follow-up chain.**

1. *What hung in the first version of the lab?* Name resolution of the dead counter, outside the 50 ms timeout.
2. *What do clients get?* 429 with Retry-After, and they should back off with jitter.

**Weak answer and red flags.** "Divide by the replica count and done." "Fail open is harmless."

**Chapter:** [K9](../11-system-design/09-rate-limiter-api-gateway.md#deep-dive-1-where-the-counter-lives-measured).

</details>

### RP-15 Write a chaos experiment for "a dependency gets slow".

`SRE · senior · chaos engineering`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The method, not the tool.

**Strong spoken answer.** Steady state: the caller's error ratio and p99 per short window, measured first with its
normal noise. Hypothesis: with N ms added to the dependency, errors stay under the SLO threshold. Blast radius: one
dependency's pods in one namespace, a fixed duration. Abort: an automated rule on the steady state, plus the fault's
own duration, plus a human stop. In a handbook lab with Chaos Mesh, 100 ms held (0% errors) but p99 rose about 200 ms
because each request opened a new connection, and 600 ms against a 500 ms timeout breached in the first window; the
abort removed the fault at 10 seconds. I would also use open-loop load, because the closed-loop generator sent less
traffic while things were slow.

**Follow-up chain.**

1. *What if 100 ms had failed?* Then the timeout budget or retry policy is wrong: a finding, fixed and rerun.

**Weak answer and red flags.** Starting with "inject latency in production" and no steady state or stop.

**Chapter:** [G13](../07-observability-sre/13-chaos-engineering.md), [G14](../07-observability-sre/14-reliability-patterns.md).

</details>

### RP-16 Leadership is nervous about chaos experiments in production. How do you get approval?

`SRE, Staff · staff · chaos programme`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Risk management and trust.

**Strong spoken answer.** Start where the risk is lowest and the value visible: game days in staging with the owning
team, then production experiments on failures we already claim to survive (one instance, one zone), with a written plan:
hypothesis, blast radius, duration, automated abort on the SLO, owner, time window, error budget available, incident
process ready. Show the abort working first. Report results as findings with owners. The Principles of Chaos
Engineering ask for minimised blast radius and automation; that is the argument for doing it deliberately rather than
learning the same lessons in an incident.

**Follow-up chain.**

1. *When do you not run one?* During an incident, with the error budget spent, or without an abort you have tested.

**Weak answer and red flags.** "Netflix does it, so we should."

**Chapter:** [G13](../07-observability-sre/13-chaos-engineering.md).

</details>

### RP-17 Two workers wrote to the same record although you use a distributed lock. How?

`SRE, Platform · senior · leases`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know that a lease can be lost without noticing.

**Strong spoken answer.** The lock is a lease. The first holder was paused, by a long garbage collection, a moved virtual machine or memory pressure, for longer than the
lease. The lock passed to the second worker. Then the first woke up and finished its write. I reproduced this with etcd: three-second
lease, eight-second freeze, and the old result overwrote the new one. The fix is a fencing token, a number that grows with every lock, checked by the
storage at the moment of the write. Checking the lock before writing is not enough, because the pause can come in between.

**Follow-up chain.**

1. *The storage can't check tokens?* Then make the write conditional on a version, or make the work safe to do twice.

**Weak answer and red flags.** "Increase the lease time."

**Chapter:** [A19](../01-foundations/19-distributed-systems.md).

</details>

### RP-18 How long should a queue be?

`SRE · senior · backpressure`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Thinking of queues as time.

**Strong spoken answer.** Shorter than the caller's patience. If clients give up after two seconds and the server does 100 requests a second, anything beyond
200 waiting is work for people who have left. In the A19 simulation at 1.5 times overload, a limit of 100 kept all 100 answers a second useful. A limit of
300, or none, left 10 useful answers a second with the server just as busy. Beyond the limit, refuse at once so the caller can back off.

**Follow-up chain.**

1. *What do you alert on?* The age of the oldest item, not the length.

**Weak answer and red flags.** "As long as memory allows, to handle spikes."

**Chapter:** [A19](../01-foundations/19-distributed-systems.md).

</details>

### RP-19 How do you choose a failure-detection timeout?

`SRE · senior · failure detection`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Seeing a timeout as a bet with two costs.

**Strong spoken answer.** A timeout cannot tell slow from dead, so I compare two costs: how long a real failure goes unnoticed, and what a false alarm does. I measure
normal pauses and go past the longest. For one of fifty web backends, a false alarm is cheap, so I'm quick. For restarting a training job on a thousand GPUs it's
expensive, so I wait longer or want a second signal. In the A19 simulation, going from 3 to 10 seconds cut false alarms from 486 to 17 an hour across
200 healthy workers.

**Follow-up chain.**

1. *Can you get both?* Partly: act in stages. Stop sending new work early, and replace it late.

**Weak answer and red flags.** "Five seconds is the standard."

**Chapter:** [A19](../01-foundations/19-distributed-systems.md).

</details>
