# K2 Design: a multi-region active-active service

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [D10](../04-cloud/10-resilience.md) (static
stability, DR strategies, global tables, quotas); [G15](../07-observability-sre/15-disaster-recovery.md)
(replication lag as RPO, synchronous replication, measured); [D7](../04-cloud/07-dns-edge.md) (DNS failover timing,
measured).

**Progress**

- [ ] I can run prompt SD-04 ("a checkout service that survives losing a whole Region") in 45 minutes
- [ ] I can say when active/active is worth it, and when a warm standby meets the goal for less
- [ ] I can explain what concurrent writes in two Regions do to data, and the three ways to avoid them
- [ ] I can explain why an idempotency key is not enough across Regions, and what makes it work
- [ ] I ran the lab and can explain every PASS line

## Why this exists

"Make it survive a Region" is where infrastructure design meets data design. Compute is the easy half: stateless
services in every Region, traffic steered by DNS or a global edge, capacity sized for the failover. The hard half is
writes. If two Regions accept writes, either they coordinate on every write and pay a cross-Region round trip, or they
do not and must resolve conflicts and accept lost or duplicated work (practice). AWS calls multi-site active/active
the most operationally complex DR strategy and advises choosing it only when the business needs it
([D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation)). This chapter works
prompt SD-04 of the [design bank](../interview-bank/system-design.md) through K0's structure. The lab measures, with
two PostgreSQL 18 servers replicating to each other, what happens to a row written in both Regions and to a retried
payment during a failover.

## Mental model

```text
 compute        stateless, in every Region; each Region sized to absorb the others' share on failover
 traffic        latency-based DNS or anycast edge, health-checked; failover = detection + caches (D7)
 data choices   1. one writer per key (home Region): no conflicts; the key's Region down = its writes wait
                2. asynchronous multi-writer: low latency; conflicts resolved by a rule (last writer wins), and
                   unreplicated writes lost or duplicated on failover (RPO = lag, G15)
                3. synchronous / consensus across Regions: no loss; every write pays a round trip (tens of ms)
 idempotency    a client-generated key per operation; only deduplicates where that key has been seen
 capacity       Regions R and zones Z: provision R/(R-1) x Z/(Z-1) of the load (2 Regions of 3 zones = 3x)
```

## How it actually works

### The lab

`labs/21-system-design/run-k2.sh` runs two PostgreSQL 18.7 containers, `k2-east` and `k2-west`, on an internal
Docker network. Each publishes the tables `accounts` and `payments` and subscribes to the other with
`origin = none`, so changes do not loop back. `track_commit_timestamp` is on so conflicts can be detected. Lag is
created by disabling a subscription, which stands for a slow or cut link. This is an analogue: managed multi-Region
databases have their own rules ([D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation)
for DynamoDB's), but the questions are the same. Figures are from runs 2 and 3 (5 checks, all passed in each); run 1
gave the same results.

### Clarify (minutes 0-5)

- **RPO and RTO**: may a confirmed order ever be lost? How long may checkout be down?
- **Why multi-Region**: Region failure, latency for users on other continents, or data residency? Each leads to a
  different design.
- **Duplicates**: can a customer ever be charged twice? (The answer is no; say so.)
- **What is global**: inventory, prices, user accounts? What is naturally per user or per order?
- **Scale**: orders a second at peak, Regions, users per Region.

Restated scope for SD-04: checkout for customers in Europe and North America; no confirmed order lost; no double
charge; RTO for a Region loss of 15 minutes or less; peak in each continent's evening.

### Numbers (minutes 5-10, computed)

```text
Regions x zones        capacity to provision (survive one Region, then one zone in each of the rest)
1 x 3                  1.5 x load
2 x 3                  3.0 x load
3 x 3                  2.25 x load
4 x 3                  2.0 x load
synchronous commit, round trip   1 ms: 500 writes/s to one key   30 ms: 32/s   80 ms: 12/s
(computed, run-k2.sh section 4; round trips across a continent or an ocean are tens of ms, A18)
```

Two conclusions follow. Active/active across two Regions costs at least twice a single Region's capacity, because
each Region must carry everything. A third Region lowers the margin. And synchronous cross-Region commits cap how
often one key can change, so hot keys such as an inventory counter cannot be updated synchronously across continents
at high rates.

### Interface (minutes 10-15)

`POST /orders` with an `Idempotency-Key` header generated by the client per checkout attempt. Responses for a seen key
return the original result. Stripe's API documents the same contract: keys up to 255 characters, the first result
saved and replayed, and an error if the parameters differ. AWS's Builders' Library describes the same design with a
caller-provided client request identifier, returning a semantically equivalent response for retries and a validation
error when parameters differ. Entities: order, payment, customer, inventory reservation. Every request carries the
customer ID, which is the natural partition key.

### High-level design (minutes 15-27)

```text
 users -> latency-based DNS / global edge (health-checked) -> Region A | Region B
 each Region: ALB -> stateless checkout (3 zones, at most 67% busy) -> data layer
 data layer, by kind:
   orders, payments      homed per customer (home Region in the customer record); writes go to the home Region,
                         replicated asynchronously to the other for reads and DR
   catalogue, prices     written centrally, replicated everywhere, read locally (stale for seconds is fine)
   inventory             reservations per Region from an allocated pool; rebalanced asynchronously
 failover of a home Region: an operator-started, automated runbook re-homes its customers to the other Region
```

This is not active/active for every write. Every Region serves traffic, and each customer's writes have a single home.
That avoids conflicts on the data that must not diverge, keeps local write latency, and makes failover a controlled
re-homing. Fully active/active writes to the same rows (choice 2 or 3 in the mental model) are the alternatives the
deep dives test.

### Deep dive 1: the same row written in two Regions (measured)

With both subscriptions paused, `east` set account 1 to `100 east` and, 0.2 s later, `west` set it to `200 west`.
Then replication resumed:

```text
before resuming     east: 100 east              west: 200 west
after resuming      east: 200 west              west: 100 east
conflict counters   update_origin_differs = 1 on each side; logged as conflict=update_origin_differs
(measured, runs 2 and 3)
```

Each side applied the other's update over its own, so the two copies **swapped** and now disagree permanently. The
PostgreSQL 18 documentation describes this: `update_origin_differs` can only be detected with
`track_commit_timestamp`, and the remote update is currently always applied. A last-writer-wins rule, such as
DynamoDB's MREC mode, would have left both at `200 west` (inferred from its documented rule). That is consistent, but
it silently discards `east`'s update. Neither is acceptable for a balance. Options:

- **One writer per key**: the home Region pattern above. No concurrent writers, so no conflicts.
- **Commutative updates**: record events (credit 100, debit 30) rather than overwriting a value, and derive the
  balance. Events from both Regions merge without loss (practice).
- **Synchronous coordination**: a quorum across Regions (DynamoDB MRSC needs exactly three Regions), paying a round
  trip per write. That gives tens of writes a second per key, computed above.

### Deep dive 2: idempotency across a failover (measured)

The client charges a payment in `east`, loses the response, fails over and retries in `west` with the same key:

```text
replication caught up   retry of k-1 in west: INSERT 0 0             (the key had arrived: deduplicated)
east -> west lagging    k-2 charged in east; retry in west: INSERT 0 1   (accepted: a second charge)
after resuming          k-2 rows: one in east (east), one in west (west)
                        insert_exists conflicts and apply errors on both sides, rising as workers retry
                        a new payment written in east 3 s later: 0 rows in west (replication stopped)
home routing            k-4 sent to its home (east) twice: INSERT 0 1, then INSERT 0 0
(measured, runs 2 and 3)
```

The idempotency key worked only where the first attempt had already replicated. Under lag, which is exactly when a
failover happens, both Regions accepted the same key. That is two charges. Then the duplicate key stopped replication
in both directions. The documentation says an `insert_exists` conflict raises an error until resolved by hand, for
example with `ALTER SUBSCRIPTION ... SKIP`. So one duplicate also froze every later write's replication, and a
payment written in `east` afterwards never reached `west`. An idempotency key is a **single-place** guarantee. To make
it hold across Regions (practice):

- **Route by key or customer to a home Region**, as in the lab's last step. This works regardless of lag. The price:
  while the home Region is down, those keys cannot be processed safely until it is re-homed, so the RTO for those
  customers is the re-homing time.
- **Check the key synchronously** across Regions before charging, paying a round trip on each payment.
- **Make the downstream charge idempotent too**: pass the same key to the payment provider, as Stripe's API allows, so
  a duplicate attempt is absorbed at the provider even if two Regions both try.

The third is cheap and should always be done. The first or second decides whether your own records can disagree.

### Deep dive 3: failing over a Region (documentation, earlier measurements)

- **Detection and steering**: health-checked DNS failover takes detection plus resolver and client caching. D7
  measured it in an analogue and computed Route 53's windows
  ([D7](../04-cloud/07-dns-edge.md#how-fast-dns-failover-really-is-documentation-measured-analogue-computed)). A
  global anycast edge moves traffic without waiting for DNS caches (practice).
- **Who decides**: AWS advises manual initiation of automated failover, because false alarms cost availability and
  data. Use data-plane controls prepared in advance, not control-plane edits during the event
  ([D10](../04-cloud/10-resilience.md#static-stability-control-plane-and-data-plane-documentation)).
- **Data**: promoting a replica loses its lag. G15 measured that as RPO
  ([G15](../07-observability-sre/15-disaster-recovery.md#replication-lag-and-the-rpo-it-really-gives-measured)). If
  the old Region comes back still accepting writes, that is split brain, which fencing prevents
  ([G15](../07-observability-sre/15-disaster-recovery.md#split-brain-fencing-and-fail-back-measured)).
- **Capacity and quotas**: the surviving Region must take everything. That means 3x provisioning for two Regions, or
  quotas and scale-up tested in advance
  ([D10](../04-cloud/10-resilience.md#quotas-documentation-computed)).

### Failure analysis (minutes 37-42)

```text
 zone              statically stable within the Region (D10); no Region failover needed
 Region            customers re-homed by runbook; RPO = replication lag for their recent writes; RTO = detection
                   + decision + re-homing + DNS caches
 network partition both Regions up but cut off: home routing keeps each key single-writer; a multi-writer design
                   diverges (deep dive 1) or stalls (synchronous)
 replication stall one conflict stops apply until resolved (deep dive 2): alert on apply errors and lag
 retry storm       on failover every client retries at once: backoff, jitter, admission control (G14)
 bad deploy        one Region at a time; the other is the rollback
 fail-back         plan it: re-home back only after data reconciles; never two writers per key
```

### Operations (minutes 42-45)

SLOs per Region and for the whole service. Alerts on replication lag, conflict and apply-error counters
(`pg_stat_subscription_stats` in the analogue), and home-Region skew. A Region evacuation drill on a schedule, with
measured RTO and RPO ([G15](../07-observability-sre/15-disaster-recovery.md#proving-dr-works-practice)). Cost: at least
twice a single Region's capacity, plus cross-Region data transfer.

## Hands-on

```bash
bash labs/21-system-design/run-k2.sh        # about 1 minute; Docker, bash, Python 3; postgres:18.7
python3 labs/21-system-design/estimate.py headroom 2 3
python3 labs/21-system-design/estimate.py serial_writes 80
```

What the lab used:

```text
postgres   18.7: wal_level=logical, track_commit_timestamp=on; CREATE PUBLICATION; CREATE SUBSCRIPTION ... WITH
           (origin = none, copy_data = false); ALTER SUBSCRIPTION DISABLE/ENABLE; INSERT ... ON CONFLICT DO NOTHING;
           pg_stat_subscription (pid), pg_stat_subscription_stats (confl_update_origin_differs,
           confl_insert_exists, apply_error_count); server log lines "conflict detected ... conflict=..."
```

Break-it exercises (predict first):

1. Leave `track_commit_timestamp` off and rerun section 1. Are the conflicts still counted?
2. Use `copy_data = true` on both subscriptions with rows already present. What happens?
3. Resolve the stuck replication in section 2 with `ALTER SUBSCRIPTION ... SKIP`, using the LSN from the log. Which
   charge survives on each side?
4. Change section 1 to record events (`insert into ledger`) instead of updating a balance. Do the sides agree?
5. Compute the capacity factor for three Regions of two zones each.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Two Regions show different values for the same row | Concurrent writes; each side applied the other's | `update_origin_differs` counts and log lines | One writer per key, or commutative events |
| A write silently lost | Last-writer-wins resolution | Audit trail shows two writes, one value | Avoid multi-writer on that data |
| Customer charged twice after a failover | Idempotency key seen in one Region only, under lag | Two payment rows, one per Region | Home-Region routing; pass the key to the provider |
| Replication stopped after a failover | A unique-key conflict (`insert_exists`) errors until fixed | `apply_error_count` rising; log `conflict=insert_exists` | Alert on apply errors; resolve, `SKIP`, reconcile |
| Writes slow after "making it consistent" | Synchronous cross-Region commit adds a round trip | Commit latency equals RTT | Keep synchronous writes to data that needs them |
| Surviving Region overloaded | Sized for half the load | Saturation after failover | Provision for R/(R-1); test the scale-up |
| Failover took far longer than planned | DNS caches, manual steps, quotas | Timeline of the drill | Pre-created controls, drills, quotas raised |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Warm standby (active/passive) | Simpler; one writer | RTO of minutes; standby scale-up and quotas to test |
| Active/active, home Region per key | Local latency, no conflicts, all Regions serve | Re-homing on failure; uneven load |
| Active/active, async multi-writer | Lowest latency, writes anywhere | Conflicts, lost or duplicated writes; reconciliation |
| Active/active, synchronous quorum | No loss, consistent | Round trip per write; at least three Regions for a quorum |
| Commutative event model | Merges without loss | Harder queries and invariants (practice) |

Default for SD-04: serve from both Regions, home each customer's writes in one Region, replicate asynchronously for
DR, pass idempotency keys to the payment provider, and re-home by runbook on Region loss. It flips to a synchronous
quorum if no confirmed write may ever be lost and the latency is acceptable. It flips to a warm standby if global
latency is not a goal.

## Production concerns

- **Replication health is a paging signal**: lag, apply errors and conflict counters, not only database CPU.
- **Reconciliation jobs** compare Regions for the data that must agree, and report divergence.
- **Idempotency everywhere money moves**, with keys passed to providers.
- **Drills**: evacuate a Region regularly; measure RTO, RPO, duplicates and reconciliation time.
- **Cost**: 2x or more capacity, cross-Region transfer, and the people to run it.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Active/active means no downtime and no data loss." | Without coordination, the lab's two Regions swapped a row's values and charged a payment twice. |
| "Last writer wins resolves conflicts." | It picks one write and discards the other silently. |
| "An idempotency key prevents duplicates." | Only where the first attempt has been seen; under lag the other Region accepted it again. |
| "Replication conflicts fix themselves." | PostgreSQL's `insert_exists` stopped replication until resolved by hand; later writes stopped crossing. |
| "Synchronous replication across Regions is free." | Every write waits a round trip: tens of writes a second per hot key at 30-80 ms. |
| "Two Regions double the cost." | To survive a Region and a zone, two Regions of three zones need 3x the load provisioned. |

## Interview section

### Say it out loud (about 60 seconds)

> Compute is easy to run in every Region; writes are the design. I would serve from both Regions but give each
> customer a home Region for writes, replicate asynchronously for reads and DR, and re-home customers by an operator-
> started runbook when a Region fails. In a lab with two PostgreSQL servers replicating both ways, concurrent updates
> to one row left the Regions swapped and disagreeing. And a payment retried in the other Region during lag was
> charged twice and stopped replication on a duplicate key. Idempotency keys only work where the key has been seen,
> so I route by key and also pass the key to the payment provider. Synchronous cross-Region writes avoid loss but
> cost a round trip each. Capacity: two Regions of three zones need three times the load.

### Fundamental

**Q1. Active/active or active/passive?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Matching the design to the requirement.

**Strong answer.** Start from RTO, RPO and why multi-Region is wanted. Active/passive (a warm standby) has one
writer, which is simpler, with an RTO of minutes. Active/active serves users from several Regions, which is good for
latency and an RTO near zero, but needs a data design for writes. AWS calls it the most operationally complex
strategy. If the only goal is surviving a Region, a warm standby is usually enough. If users on several continents
need low latency, active/active with a home Region per user keeps writes single-writer.

**Follow-ups.** *Cost?* Each Region must take everything: two Regions of three zones need 3x the load. *What about
the database?* Choose per data type: home, replicated reference data, or synchronous.

</details>

**Q2. What happens when the same row is written in two Regions?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Conflict behaviour, concretely.

**Strong answer.** It depends on the resolution rule, and every rule loses something. With PostgreSQL bidirectional
logical replication in a lab, each side applied the other's update over its own. The values swapped and stayed
different, with `update_origin_differs` counted and logged. Last writer wins, as in DynamoDB's default global tables,
converges but discards the earlier write. To avoid it: one writer per key, commutative events instead of
overwrites, or synchronous coordination.

**Follow-ups.** *How would you detect it?* Conflict counters and reconciliation jobs.

</details>

### Senior

**Q3. A customer was charged twice during a Region failover even though you use idempotency keys. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Idempotency is local to where the key is stored.

**Strong answer.** The first attempt succeeded in Region A, the response was lost, and the client retried in Region
B before A's write had replicated. B had never seen the key, so it charged again. I measured exactly that with two
PostgreSQL servers and a paused subscription: the retry was accepted in the second Region. Then, when replication
resumed, the duplicate key stopped replication in both directions until fixed by hand. Fixes: route each key or
customer to a home Region so all attempts meet the same store, check keys synchronously, and pass the key to the
payment provider so the external side deduplicates too.

**Follow-ups.** *What does home routing cost?* While the home Region is down, its keys wait for re-homing. *What
should the retry return?* The original response for that key (Stripe and AWS both describe this).

</details>

**Q4. How do you fail over a Region for this service?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Mechanics and judgement.

**Strong answer.** Detect with health checks and SLO burn. A person decides, because false alarms cost availability
and data, and an automated runbook executes. It re-homes the failed Region's customers using data-plane controls
prepared in advance, and steers traffic by DNS or the edge. Promoting replicas loses their lag, the RPO. Fence the old
Region so it cannot accept writes if it returns. The surviving Region must already have capacity or tested quotas.
Then drills, to know the real RTO: DNS caches alone can add minutes (measured in D7).

**Follow-ups.** *Fail-back?* Only after reconciliation; never two writers for one key.

</details>

### Staff

**Q5. Product wants "zero downtime and zero data loss" across two continents. What do you tell them?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Negotiating requirements with physics and cost.

**Strong answer.** Zero loss for a write means it is stored in at least two Regions before we confirm it. Across
continents that adds tens of milliseconds to every write and caps hot keys at tens of updates a second (computed). A
consensus setup needs at least three Regions. Zero downtime means every Region can take everything: 3x the load for
two Regions of three zones. I would separate the data. Payments and orders need no loss and no duplicates: home
Region, synchronous only where the business insists, idempotency keys passed to the provider. Catalogue and sessions
can be eventually consistent. Then I would offer concrete numbers for each option and its cost, and agree an RPO
and RTO per data class.

**Follow-ups.** *What would you measure?* Drill results per data class, conflict and duplicate counts,
reconciliation time.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Data choices | home Region per key · async multi-writer (conflicts, LWW loses writes) · synchronous quorum (RTT per write) |
| Measured (PostgreSQL 18, both ways) | same row in both: values swapped, `update_origin_differs`; retried payment under lag: charged twice, `insert_exists` stopped replication |
| Idempotency | client key, saved result replayed, parameter mismatch rejected; works only where the key is stored |
| Fix | route by key to a home Region; pass the key to the provider; synchronous check if needed |
| Capacity | R/(R-1) x Z/(Z-1): 2x3 = 3.0, 3x3 = 2.25 |
| Sync writes | 30 ms RTT: 32/s per key; 80 ms: 12/s |
| Failover | detection + decision + re-home + DNS caches; fence the old Region |

## Self-check

1. Why did the two PostgreSQL servers end with each other's values instead of agreeing?
2. Under what condition did an idempotency key fail to stop a duplicate charge?
3. After that duplicate, why did a later, unrelated payment not reach the other Region?
4. How many times the load must two Regions of three zones provision, and why?
5. Name three ways to avoid write conflicts across Regions and the cost of each.

<details markdown="1"><summary>Answers</summary>

1. Each applied the other's update over its own local change (PostgreSQL applies the remote update for
   `update_origin_differs`), so the copies swapped.
2. When the retry reached a Region the first attempt had not yet replicated to.
3. The duplicate key raised `insert_exists`, which stops the apply worker until resolved by hand; everything behind it
   waits.
4. 3x: each Region must carry the whole load if the other fails (2/(2-1) = 2), and within it lose a zone (3/2 = 1.5).
5. Home Region per key (re-homing delay on failure), synchronous coordination (a round trip per write, three Regions
   for a quorum), commutative events (harder queries and invariants).

</details>

## Sources

- PostgreSQL 18 documentation: logical replication conflicts (types, logging, `track_commit_timestamp`,
  `ALTER SUBSCRIPTION ... SKIP`); CREATE SUBSCRIPTION (`origin`, `copy_data`); the cumulative statistics system
  (`pg_stat_subscription_stats`). <https://www.postgresql.org/docs/18/logical-replication-conflicts.html>,
  <https://www.postgresql.org/docs/18/sql-createsubscription.html>,
  <https://www.postgresql.org/docs/18/monitoring-stats.html>
- Stripe API reference: idempotent requests (client keys, saved results, parameter comparison).
  <https://docs.stripe.com/api/idempotent_requests>
- Amazon Builders' Library: Making retries safe with idempotent APIs (client request identifiers, semantically
  equivalent responses, parameter mismatch).
  <https://aws.amazon.com/builders-library/making-retries-safe-with-idempotent-APIs/>
- Handbook: [D10](../04-cloud/10-resilience.md) (DR strategies, global tables MREC and MRSC, failover initiation,
  quotas), [D7](../04-cloud/07-dns-edge.md), [G15](../07-observability-sre/15-disaster-recovery.md),
  [G14](../07-observability-sre/14-reliability-patterns.md), [A18](../01-foundations/18-numbers.md).
- Lab: `labs/21-system-design/run-k2.sh` and `estimate.py`; runs 2 and 3.
