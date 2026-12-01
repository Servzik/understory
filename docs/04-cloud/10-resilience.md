# D10 Resilience: multi-AZ, multi-region, quotas

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [D6](06-load-balancers.md) (load balancer nodes per AZ, cross-zone);
[D7](07-dns-edge.md) (how long DNS failover takes, measured); [D9](09-rds-aurora.md) (database failover);
[G14](../07-observability-sre/14-reliability-patterns.md) (load shedding, retries, measured);
[G15](../07-observability-sre/15-disaster-recovery.md) (RPO and RTO, measured).

**Progress**

- [ ] I can say what fails when an Availability Zone fails, and size a fleet so that losing one changes nothing
- [ ] I can explain static stability, and why recovery should not depend on control-plane calls
- [ ] I can estimate availability for serial and redundant dependencies, and say why the result is rough
- [ ] I can compare backup and restore, pilot light, warm standby and active/active by RPO, RTO, cost and complexity
- [ ] I can explain cell-based architecture and how quotas limit a failover
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

"Multi-AZ" on an architecture diagram says nothing about whether the service survives losing an AZ. That depends on
whether the remaining AZs have enough capacity already running, whether recovery needs API calls to a control plane
that may be impaired at the same moment, and whether the standby Region's quotas allow it to take the whole load
(practice). Interviewers ask "what happens when an AZ fails?", "why avoid the control plane during recovery?",
"active-active or active-passive?" and "how many nines do three dependencies give you?". The lab has no AWS account
(`DECISIONS.md` D-016). It plans a two-Region warm standby with the real AWS provider. It measures static stability with
an analogue: three capacity-limited backends behind HAProxy, losing one at three load levels. It computes the sizing,
availability and quota arithmetic.

## Mental model

```text
 AZ             one or more data centers with their own power and networking, up to about 100 km from the others;
                AWS deploys to a Region's AZs at different times; a fault in one should not reach the others
 zonal things   instances, EBS volumes, subnets, a zonal NAT gateway, a Single-AZ database: lost with the AZ
 static         survive a failure WITHOUT changing anything: capacity already running in the remaining AZs,
 stability      last known configuration kept; N AZs -> provision load x N/(N-1), run at most (N-1)/N
 control plane  create, describe, update, delete, list (launch an instance, edit a DNS record, scale a group);
 data plane     the traffic itself (answer DNS, evaluate health checks, route requests); use it during recovery
 availability   serial: multiply availabilities; redundant: multiply FAILURE probabilities; both rough
 multi-Region   backup/restore (RPO hours, RTO 24 h or less), pilot light (minutes / tens of minutes),
                warm standby (seconds / minutes), active/active (near zero / potentially zero, most complex)
 cells          isolated copies of the whole workload, each serving a slice of customers by partition key
 quotas         per account and per Region; the standby Region has its own, sized for what runs there now
```

## How it actually works

### The lab

`run-d10.sh` has three sections. It plans a primary Region (eu-west-1) and a warm standby (eu-central-1) with the AWS
provider 6.74.0 and dummy credentials. Each Region gets an Auto Scaling group across three AZs and an ALB. A DynamoDB
global table has replicas in both, and Route 53 failover records point at the two ALBs. `d10.py` reads the plans and
does the arithmetic. The analogue runs three Python backends behind HAProxy 3.2.9, each standing for an AZ, with a
load generator that removes one of them at an exact moment (`net/d10-*`). Figures are from runs 2 and 3 (4 checks,
all passed in each); run 1 is in the same range.

### What fails when an AZ fails (documentation, measured analogue)

An AZ is one or more discrete data centers with independent, redundant power, networking and connectivity. AZs in a
Region are up to about 100 km apart: far enough to avoid shared fate from power, floods or fires, close enough for
synchronous replication. AWS spreads deployments to a Region's AZs over time so one bad deployment does not hit them
all. Resources that live in one AZ go with it: instances, EBS volumes ([D8](08-storage.md)), subnets, a zonal NAT
gateway and the routes that send other AZs' traffic through it ([D1](01-vpc-design.md)), a Single-AZ database
([D9](09-rds-aurora.md)), and the load balancer node in that AZ ([D6](06-load-balancers.md)).

What matters is the capacity left. AWS's static stability paper describes it directly: a service in three AZs that
loses one loses a third of its fleet, which can overload the rest. Auto Scaling could replace the instances, but
launching them depends on the EC2 control plane. The alternative is to pre-provision enough in the remaining AZs to
absorb the load.

The analogue measures that. Three backends each handle about 100 requests a second (10 at a time, 0.1 s of work each),
behind HAProxy with `balance leastconn`. Requests beyond capacity wait in HAProxy's queue for at most 1 s, then get
503. An open-loop generator sends a fixed rate for 16 s and, at 6 s, takes one backend away through HAProxy's runtime
API (`set server ... state maint`, then `shutdown sessions server ...`):

```text
offered      of 3 zones   of the 2 left   before          lost in flight   after the loss (from 7 s)
150 /s       50%          75%             all ok          6                all ok, p50 0.101-0.102 s, p99 0.103-0.108 s
200 /s       67%          100%            all ok          7                all ok, p50 0.157-0.162 s, p99 0.198-0.225 s
240 /s       80%          120%            all ok          8                89.4-89.6% ok: 10.4-10.6% shed (503), p50 1.08-1.09 s
(measured analogue, runs 2 and 3; "lost in flight": requests cut on the removed backend, all connection errors)
```

At 50% nothing visible happened after the loss. At 67% nothing failed, but the survivors ran at capacity and latency
rose. At 80% the survivors were 20% over capacity: about a tenth of requests waited the full queue timeout and were
shed, and the median request waited a second. The requests in flight on the lost backend failed in every case; no
amount of spare capacity saves those, so clients need retries ([G14](../07-observability-sre/14-reliability-patterns.md)).
The analogue removes the backend instantly. A real load balancer first has to notice, through health checks
([D6](06-load-balancers.md)), so a real loss has a detection window this does not show.

### Static stability, control plane and data plane (documentation)

AWS splits services into a **control plane** and a **data plane**. The control plane holds the administrative APIs:
create, read and describe, update, delete and list. Launching an instance, creating a volume and describing a queue
are all control-plane actions. The data plane carries the day-to-day traffic. Control planes are more complex and do
more work per call, and some failures impair them while data planes keep running.

**Static stability** means the data plane keeps working on its last known state when the control plane is impaired,
and recovery is pre-configured rather than reactive. AWS names three patterns. **Independent startup**: a service starts in degraded
form if its dependencies are down, avoiding circular dependencies. **Pre-provisioning**: capacity, accounts, buckets,
roles or queues exist before they are needed. **Maintain existing state**: keep working with the last known
configuration. EC2 instances, for example, keep a read-only copy of the control plane's configuration in the data
plane.

Well-Architected REL11-BP04 applies this to recovery. Its anti-patterns: depending on changing DNS records to re-route
traffic; depending on control-plane scaling to replace impaired capacity; long multi-service control-plane runbooks.
Its examples:

- **Route 53**: the management APIs (create, update, delete records) run on a control plane in a single Region,
  US East (N. Virginia). Answering queries and evaluating health checks is data plane, designed for a 100% SLA. So
  failover records with health checks, set up in advance, recover on the data plane; editing a record during the
  incident uses the control plane.
- **ARC**: Amazon Application Recovery Controller's routing controls give a data-plane API for manually started
  failover. ARC **zonal shift** moves a supported resource's traffic away from one AZ, for one minute up to three days.
  AWS says to prescale first, so the remaining AZs have the capacity.
- **Compute**: pre-scaled EC2 instead of Auto Scaling during the event. In Kubernetes, adding pods is data plane and
  adding nodes is not, so over-provisioned nodes are preferred.
- **Creating** load balancers, functions or tables is control plane. Do it before the event. Using them is data plane.

In the lab the primary group has `min = desired = max = 6` across three AZs for a load needing four instances: two per
AZ, so losing an AZ leaves four, with nothing to launch. Auto Scaling's AZ distribution strategy matters too.
"Balanced best effort" launches in another healthy AZ if launches fail in one. "Balanced only" keeps trying the same
AZ, which suits groups that already have enough capacity in the remaining AZs.

### Sizing for an AZ loss (computed)

To lose one of N AZs and still carry load L, the remaining N-1 must carry L. So each AZ needs L/(N-1), and the total is
L x N/(N-1). The fleet should run at no more than (N-1)/N of its capacity. Whole instances round this up:

```text
load needing 4 instances    per AZ    total    extra over 4    run at most
2 AZs                       4         8        100%            50%
3 AZs                       2         6        50%             67%
4 AZs                       2         8        100%            75%  (rounding: 4/3 rounds up to 2)
6 AZs                       1         6        50%             83%
(computed, d10.py)
```

More AZs need a smaller margin, as long as the load divides well. The analogue's 67% row is the limit for three AZs:
it survived, but with no headroom left.

### Availability arithmetic (documentation, computed)

AWS's availability whitepaper gives two rules. For **hard dependencies in series**, the workload's theoretical maximum
is the product of their availabilities. For **redundant, independent copies**, the probability that all fail is the
product of their failure probabilities. The whitepaper's own example: two 99% subsystems give 1% x 1% = 0.01% failure,
so 99.99%. It calls these estimates rough. Real dependencies often do better than their published goals. The
redundancy rule also assumes the copies fail independently. Its rules of thumb: reduce dependencies, choose
dependencies whose availability goals are at least the workload's, and use spares. Spares cost at least linearly, and
returns diminish quickly.

```text
one dependency at 99.9%                 99.9%        about 526 minutes a year down
three in series at 99.9%                99.7003%     about 1,576 minutes
three in series at 99.99%               99.97%       about 158 minutes
two redundant copies at 99.9%           99.9999%     about 0.5 minutes
two redundant copies at 99%             99.99%       about 53 minutes
(computed, d10.py; a year = 525,960 minutes)
```

The independence assumption is where real systems break (practice). Two AZs behind one regional control plane, one
shared configuration push or one shared database are not independent. That is why static stability, staggered
deployments and cells matter as much as the redundancy count.

### Multi-Region: from backup to active/active (documentation)

Well-Architected REL13-BP02 lists four disaster recovery strategies:

| Strategy | RPO | RTO | What runs in the recovery Region |
|---|---|---|---|
| Backup and restore | hours | 24 hours or less | backups only; infrastructure and code redeployed |
| Pilot light | minutes | tens of minutes | data replicated, core infrastructure ready, servers off |
| Warm standby | seconds | minutes | a scaled-down but fully working copy that can take traffic now |
| Multi-site active/active | near zero | potentially zero | full copies serving traffic in every Region |

The difference between pilot light and warm standby is whether the recovery Region can serve any request before
someone acts. Pilot light must start servers and scale. Warm standby only scales. A warm standby scaled to full size
is a hot standby. Active/active means evacuating a Region rather than starting one. AWS calls it the most operationally
complex strategy and says to choose it only when the business needs it. All the standby strategies depend on scaling
up in the recovery Region, so AWS suggests capacity reservations for EC2. Replication does not protect against data
corruption: a bad write replicates too, so point-in-time recovery is still needed.

On rerouting, AWS advises care with **automatic** failover on health checks: a false alarm costs availability and can
lose data. A common choice is **manual initiation of an automated runbook**, through a data-plane control such as ARC.
Failback to the primary needs a plan of its own. REL13-BP03 adds that recovery paths that are rarely exercised fail
when needed, and recommends failing over to the standby regularly.

Data decides more than compute. The lab's DynamoDB global table uses the default mode, **multi-Region eventual
consistency** (MREC). Writes replicate asynchronously, usually within a second or less, and simultaneous writes to the
same item resolve by **last writer wins**. Losing a Region can lose what had not replicated. **Multi-Region strong
consistency** (MRSC) replicates each write synchronously to at least one other Region before it returns, so reads
always see the latest version. It must use exactly three Regions (three replicas, or two plus a witness) from a
listed set, and writes take longer because they cross Regions. The mode cannot be changed after creation. Relational
data has the same choice with different tools ([D9](09-rds-aurora.md)).

The lab planned a warm standby (exit code 2, 13 resources). Primary: 6 instances across 3 AZs. Standby: an Auto Scaling
group of 3, maximum 6. The table has a replica in the standby Region. Route 53 failover records use an HTTPS health
check every 10 seconds with a threshold of 3. How long the DNS part of a failover takes was measured in
[D7](07-dns-edge.md): detection plus resolver and client caching.

### Cells (documentation)

Multi-AZ and multi-Region protect against infrastructure failures, but a bad deployment or a poison request still
reaches every copy at once. A **cell-based** (bulkhead) architecture runs several isolated copies of the whole
workload. Each cell has its own state and serves a subset of requests. A thin routing layer sends each request to a
cell by a **partition key**, such as a customer or resource ID, that every request carries. AWS's anti-patterns: cells
that grow without bound, deploying to all cells at once, sharing state between cells, and putting business logic in
the router. Smaller cells limit the impact of a failure and stay further below account and Region quotas. They also
mean more cells to operate. AWS recommends capping cell size and keeping it the same everywhere, so one cell can be
tested at full scale.

### Quotas (documentation, computed)

Quotas are the maximum values for resources, actions and items in an account. Each service sets defaults, and many
apply per Region. Service Quotas shows them, says which are adjustable and accepts increase requests. Support may
approve, deny or partly approve a request, and reviews take time. For quotas that publish usage, CloudWatch alarms can
warn before a quota is reached. Well-Architected REL01-BP01 lists anti-patterns. Some apply directly to failover:
assuming quotas rise automatically, assuming they are the same in every Region, and deploying a replacement workload
without checking its quotas first.

EC2 On-Demand quotas count vCPUs per instance family group. AWS's table gives a default of 5 vCPUs for the standard
group (A, C, D, H, I, M, R, T, Z) and says EC2 raises quotas automatically based on usage. Increases can also be
requested. In the lab the standby runs 3 m7g.large (2 vCPUs each, 6 vCPUs). Taking the whole load needs 6 instances
and 12 vCPUs in that Region (computed). The standby's quota reflects what runs there, not what runs in the primary. So
the failover would need double the vCPUs, at the moment every other customer of the failed Region may be scaling too
(practice). Check and raise standby quotas in advance, and test them by scaling the standby up regularly.

### What `terraform plan` does and does not check (measured)

EC2 Auto Scaling requires the desired capacity to be at least the minimum and at most the maximum. The lab set a
desired capacity of 9 on a group with a maximum of 6, and plan accepted it (exit code 2). Only the API call would
refuse it. Plan also cannot know whether the standby Region's quotas or capacity will be there on the day.

## Hands-on

```bash
bash labs/20-cloud/run-d10.sh         # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   two aws providers (eu-west-1, alias standby eu-central-1); aws_launch_template, aws_autoscaling_group
            (min_size, desired_capacity, max_size, vpc_zone_identifier, health_check_type ELB), aws_lb, aws_lb_target_group,
            aws_dynamodb_table (replica, point_in_time_recovery), aws_route53_health_check,
            aws_route53_record (failover_routing_policy, alias); two plans
haproxy     3.2.9: maxconn per server, timeout queue, balance leastconn, option httpchk; runtime API on a TCP stats
            socket (set server ... state maint, shutdown sessions server, show servers state)
python      d10-backend.py (fixed 0.1 s of work), d10-load.py (open loop, 3 s timeout, phases before/during/after)
```

Break-it exercises (predict first):

1. Run the analogue at 290 requests a second. What share is shed after the loss, and what happens before it?
2. Change `timeout queue` to 5s and rerun at 240. Do fewer requests fail? What happens to latency?
3. Remove `shutdown sessions` from `d10-load.py`. What happens to the requests in flight on the lost zone?
4. Size the primary for a load of 10 instances across 3 AZs, then 4 AZs. Which wastes less?
5. Compute the availability of a service with an ALB, three instances in different AZs (any one enough) and a database,
   using made-up figures, and say which number dominates.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Errors and latency across all AZs after one AZ fails | Remaining AZs over capacity (no static stability) | Utilisation above (N-1)/N before the event | Pre-provision; cap utilisation; shed load (G14) |
| Recovery stalls waiting for new instances | Recovery depends on the EC2 control plane, or the AZ's capacity is contended | Pending launches, failed activities | Pre-scaled capacity; capacity reservations |
| Failover runbook fails at "update the DNS record" | Route 53 control plane (us-east-1) impaired or rate-limited | API errors during the incident | Pre-created failover records, ARC routing controls |
| Instances in healthy AZs lose internet access | Their routes go through a NAT gateway in the failed AZ | Route tables | One NAT gateway per AZ (D1) |
| Standby Region cannot scale up | vCPU or other quotas sized for its idle state | `LimitExceeded`-type errors, Service Quotas | Raise quotas ahead; test the scale-up |
| Data missing after a Region failover | Asynchronous replication lag (MREC, read replicas) | Writes near the failure time | Accept the RPO, or MRSC / synchronous options |
| Automatic Region failover on a false alarm | Health check sees a partial problem | Failover events without a real outage | Manual start of an automated runbook |
| A bad deploy takes down every AZ and Region | All copies changed at once | Deploy timeline | Staggered deploys, cells |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Multi-AZ, statically stable | Survives an AZ with nothing to launch | 50% extra for three AZs (computed) |
| Multi-AZ, scale on failure | Cheaper | Depends on the control plane and capacity at the worst moment |
| Backup and restore | Cheapest | RPO hours, RTO up to a day |
| Pilot light | Cheap, data current | Tens of minutes to start and scale |
| Warm standby | Takes traffic at once, test it any time | Pays for a running copy; quotas and scale-up still needed |
| Active/active | Near-zero RPO and RTO, users closer | Data conflicts or synchronous latency; most complex |
| Cells | Limits blast radius of deploys and poison requests | Router, cell placement and migration, more units to run |

## Production concerns

- **Run at most (N-1)/N of capacity per tier**, with alarms on it, and know which tiers are zonal (NAT gateways, Single-AZ
  databases, caches).
- **Recovery uses the data plane**: pre-created failover records, routing controls, zonal shift, pre-provisioned
  capacity. Review runbooks for control-plane calls.
- **Quotas per Region and account**: inventory them for the standby, alarm on usage, raise them in advance.
- **Test failover regularly**, including a full scale-up of the standby. A path that is never exercised is not a
  recovery plan (G15).
- **Choose the data mode deliberately**: asynchronous replication sets the RPO; synchronous options cost latency.
- **Stagger changes**: AZ by AZ, Region by Region, cell by cell.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Multi-AZ means we survive an AZ failure." | Only with enough capacity already running in the remaining AZs; at 80% load the analogue shed about a tenth. |
| "Auto Scaling will replace the lost capacity." | That needs the EC2 control plane and available capacity at the worst moment; AWS recommends pre-provisioning. |
| "Failover is changing a DNS record." | Editing records is control plane (Route 53's is in us-east-1); pre-create failover records or use ARC. |
| "Two 99.9% components give 99.9%." | In series about 99.8%; redundant and independent about 99.9999%; both are rough estimates. |
| "Global tables replicate synchronously." | The default (MREC) is asynchronous with last writer wins; MRSC is synchronous across exactly three Regions. |
| "The standby Region has the same quotas." | Quotas are per Region and grow with usage there; plan the failover's vCPUs. |
| "`terraform plan` validates the group." | It accepted desired 9 with a maximum of 6. |

## Interview section

### Say it out loud (about 60 seconds)

> When an AZ fails, everything zonal in it goes: instances, volumes, a NAT gateway, a Single-AZ database, the load
> balancer's node. What decides the outcome is the capacity left. Static stability means running enough in the
> remaining AZs that nothing has to launch: for three AZs, 1.5 times the load, or at most 67% utilisation. In a lab
> analogue, losing one of three backends at 50% load changed nothing, at 67% latency rose, and at 80% about a tenth of
> requests were shed. Recovery should use the data plane, such as health-checked failover records, ARC routing
> controls and pre-scaled capacity. It should not depend on launching instances or editing DNS, which are control-plane
> calls. Across Regions, the choice runs from backup and restore to warm standby to active/active: lower RPO and RTO
> for more cost and complexity. Quotas in the standby Region must be raised before the failover, not during it.

### Fundamental

**Q1. What fails when an Availability Zone fails?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing which resources are zonal, and that capacity is the real question.

**Strong answer.** Everything zonal in it: EC2 instances, EBS volumes, subnets, a zonal NAT gateway (and the internet
access of other AZs whose routes point at it), Single-AZ databases and caches, and the load balancer's node in that
AZ. Regional services built across AZs, like S3's multi-AZ classes or DynamoDB, are designed to keep working. In a
three-AZ fleet, losing one AZ loses a third of capacity, so the rest must already absorb the load: at most 67%
utilisation beforehand. In my analogue, 80% load meant about a tenth of requests shed after the loss, and the
requests in flight on the lost zone failed at every load level.

**Follow-ups.** *Why not rely on Auto Scaling?* It needs the control plane and capacity at the worst moment. *How do
you move traffic off a sick but not dead AZ?* ARC zonal shift, after prescaling.

</details>

**Q2. Why should recovery avoid the control plane?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Control plane and data plane, and static stability.

**Strong answer.** Control planes create, describe, update and delete resources. They are more complex than the data
planes that carry traffic, and an event that causes a failover can impair them at the same time. Launching instances,
scaling groups and editing DNS records are control-plane actions. Route 53's management API runs in one Region, while
its query answering and health checks are data plane, designed for a 100% SLA. So recovery should be pre-configured:
capacity already running, failover records with health checks created in advance, ARC routing controls or zonal shift
to move traffic. AWS calls this static stability.

**Follow-ups.** *Kubernetes?* Adding pods is data plane, adding nodes is not, so keep spare nodes. *What must be done
in advance?* Creating load balancers, tables, functions and quotas.

</details>

### Senior

**Q3. Active/active or active/passive across Regions?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** RPO and RTO against cost and complexity, and the data problem.

**Strong answer.** Start from the RPO and RTO the business needs. Backup and restore gives hours and up to a day.
Pilot light gives minutes and tens of minutes. A warm standby, a scaled-down working copy, gives seconds and minutes.
Active/active gives near zero, at the highest complexity. Compute is the easy part. The hard part is data: asynchronous
replication (DynamoDB MREC, read replicas) means losing the replication lag and resolving conflicts, for MREC by last
writer wins. Synchronous options such as MRSC, with exactly three Regions, add cross-Region latency to every write.
Active/passive is simpler but needs quotas, scale-up and regular testing in the standby. I would choose active/active
only when the RTO or latency for users needs it.

**Follow-ups.** *Automatic or manual failover?* AWS suggests manual start of an automated runbook because false alarms
cost availability and data. *Failback?* Plan it as its own procedure.

</details>

**Q4. Three dependencies at 99.9% in series: what is the availability, and how would you raise it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The arithmetic and its limits.

**Strong answer.** In series, multiply: 0.999 cubed is about 99.7%, roughly 26 hours a year down. Two independent
redundant copies of a 99.9% component fail together with probability 0.001 squared, about 99.9999%. To raise it:
remove hard dependencies, make the remaining ones soft (cache, degrade), choose dependencies with goals at least as
high as the target, and add spares where failures are independent. AWS calls these estimates rough: real
dependencies often beat their goals, and correlated failures such as a shared deploy, shared config or a shared
control plane break the independence assumption.

**Follow-ups.** *Why not add more spares?* Cost rises at least linearly and returns diminish fast. *What breaks
independence?* Shared fate: same deploy, same database, same Region's control plane.

</details>

### Staff

**Q5. Design a checkout service to survive an AZ failure with no customer impact and a Region failure within 15
minutes.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining static stability, data, DR strategy, quotas and testing.

**Strong answer.** Within the Region: three AZs, each tier at most 67% utilised, NAT per AZ, Multi-AZ data stores,
retries with backoff and idempotency keys for the in-flight requests an AZ loss cuts. Zonal shift is available to
move away from a sick AZ, with no launches needed. Across Regions, 15 minutes fits a warm standby: a scaled-down copy
taking traffic at once, data replicated (an RPO of seconds with asynchronous replication, or synchronous if checkout
cannot lose orders, at a latency cost). Failover through pre-created records or ARC routing controls, started by a
person and executed by automation. Standby quotas and capacity reservations raised to full size ahead of time, and
scale-up tested. Cells by customer ID to limit bad deploys, deployed cell by cell. Regular failover drills that measure
RTO and RPO.

**Follow-ups.** *Cost?* 50% extra per Region for AZ static stability plus the standby. *Biggest risk?* An untested
failover path or a quota found during the event.

</details>

## One-screen cheat sheet

| | |
|---|---|
| AZ | separate data centers, up to about 100 km apart; staggered deploys; zonal: instances, EBS, subnets, NAT, Single-AZ DB |
| Static stability | provision load x N/(N-1); run at most (N-1)/N (3 AZs: 1.5x, 67%); keep last known state |
| Control plane | create/describe/update/delete/list: launch, scale, edit DNS (Route 53's in us-east-1) |
| Data plane | traffic, DNS answers, health checks, ARC routing controls, zonal shift (prescale first, 1 min-3 days) |
| Availability | serial: product; redundant: 1 - product of failures; rough, assumes independence |
| DR | backup/restore (h, 24 h) · pilot light (min, tens of min) · warm standby (s, min) · active/active (~0) |
| Global tables | MREC async, under a second, last writer wins · MRSC sync, exactly 3 Regions |
| Quotas | per account and Region; EC2 in vCPUs (standard default 5, auto-raised with usage); raise standby ahead |
| Lab (analogue) | lose 1 of 3: 50% fine, 67% slower, 80% shed 10.4-10.6% |
| Plan (measured) | accepted desired 9 with max 6 |

## Self-check

1. A service runs in three AZs at 75% average utilisation. One AZ fails. What happens?
2. Your runbook for a Region failover starts with "update the Route 53 record". What is wrong with it?
3. Why does AWS suggest manual initiation of an automated failover rather than fully automatic Region failover?
4. Two redundant components at 99% each: what availability, and what assumption is hidden?
5. The standby Region runs 3 instances of 2 vCPUs. Failover needs 6. What do you check beforehand?

<details markdown="1"><summary>Answers</summary>

1. The remaining two must carry 112.5% of their capacity. Requests queue and are shed until capacity is added, which
   depends on the control plane. Static stability needs 67% or less.
2. It depends on the Route 53 control plane (in us-east-1) during an incident; pre-create failover records with health
   checks or use ARC routing controls, which are data plane.
3. A false alarm costs availability and can lose data, so a person decides and automation executes.
4. 99.99%; it assumes the two fail independently. Shared dependencies (deploys, config, control planes) break that.
5. The EC2 vCPU quota in the standby Region (12 vCPUs needed), other quotas on the path, capacity availability or
   reservations, and a regular test that actually scales up.

</details>

## Sources

- AWS Fault Isolation Boundaries whitepaper: Availability Zones (data centers, distance, staggered deployments,
  independence); static stability (independent startup, pre-provisioning, maintaining existing state).
  <https://docs.aws.amazon.com/whitepapers/latest/aws-fault-isolation-boundaries/availability-zones.html>,
  <https://docs.aws.amazon.com/whitepapers/latest/aws-fault-isolation-boundaries/static-stability.html>
- Availability and Beyond whitepaper: availability with dependencies (product rule, rough estimates, rules for
  dependencies) and with redundancy (failure product, 99% example, sparing cost and diminishing returns).
  <https://docs.aws.amazon.com/whitepapers/latest/availability-and-beyond-improving-resilience/availability-with-dependencies.html>,
  <https://docs.aws.amazon.com/whitepapers/latest/availability-and-beyond-improving-resilience/availability-with-redundancy.html>
- AWS Well-Architected Reliability Pillar: REL01-BP01 (quotas), REL10-BP01 (multiple locations), REL10-BP03 (bulkhead
  and cell architectures), REL11-BP04 (data plane during recovery; Route 53 control plane in us-east-1), REL13-BP02
  (DR strategies, RPO and RTO, failover initiation, failback), REL13-BP03 (test DR); availability.
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_manage_service_limits_aware_quotas_and_constraints.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_fault_isolation_multiaz_region_system.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_fault_isolation_use_bulkhead.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_withstand_component_failures_avoid_control_plane.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_planning_for_recovery_disaster_recovery.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/rel_planning_for_recovery_dr_tested.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/availability.html>
- Disaster Recovery of Workloads on AWS whitepaper: DR options, business continuity (RPO, RTO).
  <https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html>,
  <https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/business-continuity-plan-bcp.html>
- Reducing the Scope of Impact with Cell-Based Architecture: what a cell is, cell sizing.
  <https://docs.aws.amazon.com/wellarchitected/latest/reducing-scope-of-impact-with-cell-based-architecture/what-is-a-cell-based-architecture.html>,
  <https://docs.aws.amazon.com/wellarchitected/latest/reducing-scope-of-impact-with-cell-based-architecture/cell-sizing.html>
- Amazon EC2 Auto Scaling User Guide: capacity limits (minimum, desired, maximum), benefits across AZs, AZ distribution
  strategies. <https://docs.aws.amazon.com/autoscaling/ec2/userguide/asg-capacity-limits.html>,
  <https://docs.aws.amazon.com/autoscaling/ec2/userguide/auto-scaling-benefits.html>,
  <https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-availability-zone-balanced.html>
- Amazon Application Recovery Controller: zonal shift (prescaling, one minute to three days).
  <https://docs.aws.amazon.com/r53recovery/latest/dg/arc-zonal-shift.html>
- Amazon DynamoDB Developer Guide: global tables, how they work (MREC, MRSC, last writer wins, three Regions).
  <https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/V2globaltables_HowItWorks.html>
- Service Quotas User Guide: what Service Quotas is; CloudWatch alarms. Amazon EC2 instance quotas (vCPUs, defaults).
  <https://docs.aws.amazon.com/servicequotas/latest/userguide/intro.html>,
  <https://docs.aws.amazon.com/servicequotas/latest/userguide/configure-cloudwatch.html>,
  <https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html>
- Amazon EC2 instance types: general purpose specifications (m7g.large, 2 vCPUs).
  <https://docs.aws.amazon.com/ec2/latest/instancetypes/gp.html>
- Lab: `labs/20-cloud/run-d10.sh`, `d10.py`, `tf/resilience`, `net/d10-backend.py`, `net/d10-load.py`,
  `net/d10-haproxy.cfg`, runs 2 and 3.
