# G13 Chaos engineering

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-05
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) (SLIs, error budgets), [G12](12-capacity-load-testing.md)
(open and closed loop load, measured), [G14](14-reliability-patterns.md) (timeouts, retries, measured),
[C8](../03-kubernetes/08-kubelet.md) and [C10](../03-kubernetes/10-workloads.md) (pod lifecycle).

**Progress**

- [ ] I can write a chaos experiment as a hypothesis about steady state, with a blast radius and an abort condition
- [ ] I can say how chaos engineering differs from breaking things, and what to test first
- [ ] I can run one, read the result honestly, and turn a disproved hypothesis into work
- [ ] I can get approval to run experiments, and know when not to

## Why this exists

"How is chaos engineering different from breaking things? What do you test first? How do you get approval?" The
answer is method: a measured steady state, a hypothesis that it survives a realistic fault, a limited blast radius,
and a way to stop. This chapter runs three such experiments with Chaos Mesh 2.8.8 on kind, including one that is
expected to breach the steady state and is stopped by an automated abort. Lab: `labs/15-load-and-chaos/run-g13.sh`,
2026-12-05, runs 2 and 3 on fresh clusters (run 1, on the same script, gave the same results).

## Mental model

```text
 steady state   a measured output users care about (error ratio, p99), not an internal metric
 hypothesis     "the steady state holds while <realistic fault> happens"
 blast radius   which targets (namespace, labels, one pod or all), how long, how much traffic
 abort          a condition on the steady state that removes the fault automatically, plus a human stop
 result         held: more confidence; disproved: a weakness found before users found it -> a fix and a rerun
```

## How it actually works

### Principles (documentation)

The Principles of Chaos Engineering define it as experimenting on a system to build confidence in its capability to
withstand turbulent conditions in production, in four steps: define steady state as a measurable output, hypothesise
that it continues in a control and an experimental group, introduce real-world variables (servers crashing, disks
failing, connections severed), and try to disprove the hypothesis. Its advanced principles: build the hypothesis
around steady-state behaviour, vary real-world events, run in production, automate experiments to run continuously,
and minimise blast radius. "Breaking things" lacks the steady state, the hypothesis and the stop.

### The system and its steady state (measured)

A Python frontend (3 replicas) calls a backend (3 replicas of Fortio) with a 500 ms timeout and returns 200, 504 on a
timeout or 502 on another error. Load: Fortio, 50 requests a second over 8 connections, in 5-second windows. Baseline:
0% errors in every window, p99 11 to 16 ms, 248 requests per window (runs 2 and 3). The steady state used as the hypothesis: every window under 1% errors.

### E1: kill one backend pod (measured)

Hypothesis: killing one of three backend pods keeps every window under 1% errors. Chaos Mesh `PodChaos`,
`action: pod-kill`, `mode: one`, selector namespace `shop` and `app: backend`.

| | Run 2 | Run 3 |
|---|---|---|
| Pod killed (replaced by the ReplicaSet) | `backend-...-n9fxx` -> `backend-...-2v8v2` | `backend-...-slw2s` -> `backend-...-drgf4` |
| Worst of six windows | 0% errors, p99 16 ms | 0% errors, p99 14 ms |
| Result | **held** | **held** |

The hypothesis held. Two properties of this system made it hold: the frontend opens a new connection for every
request (so there were no long-lived connections to the dead pod), and readiness plus the Service removed the pod
quickly. A client with pooled keep-alive connections, or one that retried nothing, could have shown errors: that is
the next experiment, not an assumption.

### E2: add 100 ms to the backend (measured)

Hypothesis: 100 ms more latency on every backend pod keeps errors under 1% and p99 under 500 ms. `NetworkChaos`,
`action: delay`, `latency: 100ms`, `jitter: 10ms`, `mode: all`, 40 s.

| | Run 2 | Run 3 |
|---|---|---|
| Windows during the fault | 0% errors, p99 221 to 223 ms, 200 requests each | 0% errors, p99 220 to 224 ms, 200 requests each |
| Baseline p99 | up to 13 ms | up to 16 ms |
| Result | **held** | **held** |

It held, but the numbers taught two things. p99 rose by about **200 ms**, not 100: the delay applies to the backend
pods' packets, and every request paid it more than once because the frontend opens a new TCP connection (handshake,
then response). And each window carried 200 requests instead of 248: the load generator is closed-loop (8 connections
waiting for responses), so slower responses meant less load, which hides problems (G12 measured coordinated omission).
Chaos results have to be read with the load model in mind.

### E3: add 600 ms, with an abort condition (measured)

Hypothesis tested for safety: with 600 ms more latency, a 500 ms frontend timeout fails every request. Abort rule: a
window above 5% errors deletes the fault at once.

| | Run 2 | Run 3 |
|---|---|---|
| First window with the fault | 100% errors (504: 80, 502: 16), p99 510 ms | 100% errors (504: 80, 502: 18), p99 510 ms |
| Abort | +10 s | +10 s |
| Next window | 0% errors | 7.7% errors (the fault was removed partway through it) |
| Two clean windows after the abort | 12 s | 16 s |

The abort rule is what makes the experiment acceptable: the breach lasted one window, the fault was removed
automatically, and the steady state returned within seconds. Chaos Mesh's `duration` (120 s here) is a second guard,
and deleting the chaos object a third; in production also keep a human stop (a runbook line and the permission to use
it).

### Designing experiments (practice)

| Step | In practice |
|---|---|
| Steady state | An SLI from your SLOs (G1), measured per short window, with the noise you see without faults |
| Hypothesis | One fault, one expectation; write it before running |
| Blast radius | Start in staging, then a fraction of production: one pod, one zone, a small traffic share, a short duration |
| Abort | Automated on the SLI, plus the experiment's own duration, plus a human stop; test the abort itself |
| What first | The failures you already expect to survive: one instance lost, a zone lost (D10), a dependency slow or down, DNS slow, disk full, a bad deploy |
| Approval | A written plan (hypothesis, blast radius, abort, owner, time window), the service owner's agreement, error budget available, incident process ready; start with game days |
| After | Held: widen the blast radius or run it continuously. Disproved: an action item, a fix, and the same experiment again |

## Hands-on

```bash
bash labs/15-load-and-chaos/run-g13.sh   # about 10 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps cluster g13
```

Exercises:

1. Change E1 to `mode: all` with the PodDisruptionBudget in place. Does `pod-kill` respect it? What does that tell you about chaos tools and PDBs?
2. Make the frontend reuse connections (`http.client` with keep-alive) and rerun E1.
3. Replace the abort threshold with an error-budget burn rate (G2) and rerun E3.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Experiment "passes" but users suffered | Steady state measured on an internal metric | Use user-facing SLIs |
| Latency fault looks harmless | Closed-loop load sends less when slow | Open-loop load or production traffic |
| Fault stays on after the test | No abort, no duration, controller failure | Automated abort, duration, a tested manual stop |
| Experiment hits other teams | Selectors too broad | Namespace and label selectors, `mode: one`, dry runs |
| Nobody acts on a disproved hypothesis | No owner | Action items with owners, rerun after the fix |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Staging experiments | Safe | Different traffic and scale |
| Production, small blast radius | Real behaviour | Some user impact; needs abort and approval |
| Continuous automated experiments | Catches regressions | Tooling, alert fatigue if noisy |
| Game days | Tests people and runbooks too | Infrequent, labour-intensive |
| Chaos Mesh / Litmus / cloud fault injection services | Kubernetes- or cloud-native faults | Privileged components; learn their limits |

## Production and senior notes

- **The abort is part of the experiment**: test it like the fault.
- **Read results with the load model**: closed-loop load understated latency faults here.
- **Chaos tools are privileged** (the Chaos Mesh daemon runs privileged on every node, per its docs): restrict who
  can create chaos objects with RBAC.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Chaos engineering is breaking things in production." | It is a hypothesis about steady state, with a blast radius and an abort (Principles). |
| "100 ms of injected latency adds 100 ms." | p99 rose by about 200 ms with a new connection per request (measured). |
| "Killing a pod always causes errors." | Zero errors here, because of per-request connections and readiness; another client may differ (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> Chaos engineering is an experiment: a measured steady state from my SLIs, a hypothesis that it survives a realistic
> fault, a blast radius, and an abort condition. In a lab with Chaos Mesh, killing one of three backend pods kept
> errors at zero, and 100 ms of network delay kept the SLO but raised p99 by about 200 ms, because each request opened
> a new connection, and the closed-loop load generator sent less traffic when things were slow. A 600 ms delay against
> a 500 ms timeout breached the steady state in the first window; the automated abort removed the fault and errors
> were gone within seconds. I start with failures I expect to survive, in staging, then small blast radii in
> production with the owner's agreement and error budget available.

### Fundamental

**Q1. What is a steady state?** A measured, user-facing output (error ratio, latency percentile) over a short window,
with its normal noise, that the hypothesis says will hold.

### Senior

**Q2. How do you get approval?** A written plan with hypothesis, blast radius, abort and owner; the service owner's
agreement; error budget available; incident process ready; begin in staging or with a game day.

**Q3. Your latency experiment looked harmless. What would you check?** The load model: closed-loop generators send less
when responses slow down; use open-loop load or real traffic.

### Staff

**Q4. Start a chaos programme for 50 services.** Shared tooling with RBAC, a template for experiments, SLO-based
abort conditions, a catalogue of faults by impact and likelihood, game days first, continuous experiments for
critical paths, and every disproved hypothesis tracked to a fix.

## One-screen cheat sheet

| | |
|---|---|
| Method | steady state -> hypothesis -> real-world fault -> try to disprove (Principles of Chaos) |
| Safety | blast radius (namespace, labels, mode one), duration, automated abort on the SLI, human stop |
| Lab E1 | pod-kill 1 of 3: 0% errors (held) |
| Lab E2 | +100 ms delay: 0% errors, p99 +~200 ms, load fell (closed loop) |
| Lab E3 | +600 ms vs 500 ms timeout: 100% errors, abort at 10 s, two clean windows 12 to 16 s later |
| Start with | instance loss, zone loss, slow or failed dependency, DNS, disk, bad deploy |

## Self-check

1. Why did 100 ms of delay add about 200 ms to p99?
2. What made E3 acceptable to run?

<details markdown="1"><summary>Answers</summary>

1. The delay applied to the backend's packets and each request used a new TCP connection, so the handshake and the
   response both waited.
2. The automated abort on the steady state (plus the fault's duration): the breach lasted one window.

</details>

## Sources

- Principles of Chaos Engineering. <https://principlesofchaos.org/>
- Chaos Mesh docs: Install using Helm (containerd settings). <https://chaos-mesh.org/docs/production-installation-using-helm/>;
  Simulate Pod faults <https://chaos-mesh.org/docs/simulate-pod-chaos-on-kubernetes/>; Simulate network faults
  <https://chaos-mesh.org/docs/simulate-network-chaos-on-kubernetes/>
- Handbook lab: `labs/15-load-and-chaos/run-g13.sh` (Chaos Mesh 2.8.8, kind with Kubernetes 1.37.0; 2026-12-05).
