# E5 Alternatives: Crossplane, Pulumi, Ansible

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-03
**Prerequisites:** [E1](01-terraform-core.md) (plan, apply, refresh-only, measured), [E2](02-state.md) (state),
[C21](../03-kubernetes/21-extensibility.md) (controllers and reconciliation), [E8](08-gitops-argocd-flux.md) (GitOps).

**Progress**

- [ ] I can place Terraform, Pulumi, Ansible and Crossplane on two axes: declarative or procedural, run-once or continuous
- [ ] I can say what each one does when someone changes a resource by hand, with measurements
- [ ] I can say when Terraform stops being the right default and Crossplane or Pulumi takes over
- [ ] I can say where Ansible still fits

## Why this exists

"Terraform or Crossplane? What is drift under each model? Where does Ansible still fit?" The honest answer depends
on one behaviour more than any feature list: what happens between runs. This chapter measures it. One kind cluster,
one ConfigMap managed four ways, someone changes it by hand, and the lab records what each tool reports and repairs.
Lab: `labs/11-terraform/run-e5.sh`, 2026-12-03 to 2026-12-05, runs 11 and 12 (earlier runs exposed lab bugs, and one
real confound: a change made seconds after Crossplane created its objects was reverted at once by all three, so the
script now waits for them to settle; two runs were cut short when Docker Desktop updated itself mid-run).

## Mental model

```text
                    declarative (desired state)                         procedural (steps)
 run when invoked   Terraform / OpenTofu (HCL), Pulumi (Python, TS,     Ansible (idempotent modules: the steps
                    Go...): plan against state + refresh, then apply     converge, but only when the playbook runs)
 runs continuously  Crossplane (and GitOps controllers, E8): a          -
                    controller re-reads the real resource on a poll
                    or a watch and puts it back
 drift              found at the next plan/run; repaired at the next apply/run   |   repaired by the controller
```

## How it actually works

### Four tools, one ConfigMap, one manual change (measured)

Each tool created `colour: blue`; then `colour: red` was patched onto all of them at once:

| Tool | What it reported right after the change | Repaired without being run? |
|---|---|---|
| Terraform 1.17.1, `hashicorp/kubernetes` 3.6.0 | `terraform plan` exit code **2**, `"colour" = "red" -> "blue"` | **No**: still red after 776 to 780 s |
| Ansible (ansible-core 2.22.1, `kubernetes.core` 6.6.0) | `--check --diff`: `changed=1`, `- "colour": "red"` / `+ "colour": "blue"` | **No** |
| Pulumi 3.277.0, `pulumi-kubernetes` 4.35.0 | `pulumi preview`: **unchanged**; `pulumi preview --refresh`: `colour: "blue" => "red"` | **No**, and `pulumi up` without `--refresh` left it red |
| Crossplane 2.5.0, provider-kubernetes v1.4.1, `watch: true` | Reverted by itself | **Yes, after 1 to 2 s** |
| Same, `crossplane.io/poll-interval: 30s` | Reverted by itself | **Yes, after 7 to 31 s** |
| Same, provider's default poll | Reverted by itself | **Yes, after 407 to 441 s** |

Then running each of the first three repaired it: `terraform apply` (1 changed), `ansible-playbook` (changed=1) and
`pulumi up --refresh` (its summary listed only the unchanged resources, but the ConfigMap was blue again).

What the numbers mean:

- **Terraform refreshes on every plan.** HashiCorp's documentation says plan and apply run an implicit in-memory
  refresh, which is why `plan` saw the hand edit without being asked (E1 measured the refresh-only mode).
- **Pulumi compares with its state unless told to refresh.** Pulumi's `refresh` documentation says it compares the
  stack's state with the provider's actual state and adopts the changes; `up` has a `--refresh` flag for doing it
  first. Without it, `preview` and `up` compared the program with the **stored** state, found nothing to do, and
  left the drift in place. That is the most surprising result here and a common production gap: CI that runs
  `pulumi up` without `--refresh` does not correct drift.
- **Ansible converges only when it runs**, but its modules are idempotent and check mode with diff, which
  Ansible's docs describe as showing what a run would change, is a cheap drift report.
- **Crossplane is a controller.** Its time to repair is its detection interval: event-driven with watches (alpha in
  this provider), the per-resource `crossplane.io/poll-interval` annotation, or the provider's `--poll` default,
  which provider-kubernetes's source sets to 10 minutes with 10% jitter. The default-poll Object was repaired
  407 to 441 s after the change, depending on when its last poll had been.

### The four models side by side (documentation and practice)

| | Terraform / OpenTofu | Pulumi | Ansible | Crossplane |
|---|---|---|---|---|
| Style | Declarative HCL | Declarative, written in a general-purpose language | Procedural tasks, idempotent modules | Declarative Kubernetes resources |
| State | State file (remote backend, locking) | State file (Pulumi Cloud or self-managed backend) | None by default | The Kubernetes API (etcd) |
| Drift | Found by plan (implicit refresh); fixed by apply | Found with refresh; fixed by `up --refresh` | Found by `--check --diff`; fixed by the next run | Found and fixed by the controller (poll or watch) |
| Execution | CI or a human runs it | CI or a human runs it | CI, a human, AWX/AAP schedules | Always running in a cluster |
| Abstraction for others | Modules | Components, packages in npm/PyPI/... | Roles, collections | Compositions: an XRD + function pipeline offered as an API |
| Strength | Ecosystem, plan review, maturity | Real language: loops, types, tests, shared libraries | OS and app configuration, ordered steps, agentless | Continuous enforcement, self-service APIs, Kubernetes RBAC |
| Weak spot | Nothing happens between runs | Drift hidden without refresh; easy to write too much code | Not a lifecycle manager; slow at scale | A control plane to run and secure; provider maturity varies; debugging through CRDs |

### When the default flips (practice)

- **Terraform stays the default** for foundations (accounts, networks, IAM, clusters): reviewable plans, a huge
  provider ecosystem and a predictable change window matter more than continuous enforcement, and refresh-only plans
  (measured in E1) detect drift on a schedule.
- **Crossplane wins** when the platform offers cloud resources **as Kubernetes APIs** to many teams (a `Database`
  claim, J3), when continuous enforcement is a requirement (someone will click in the console), or when everything
  else is already GitOps (E8): the controller does what a scheduled `terraform apply` would, all the time. Budget for
  running it: it is a control plane with providers holding powerful credentials.
- **Pulumi wins** when infrastructure logic is really code (generated environments, loops over data, shared typed
  libraries, unit tests) and the team is stronger in a language than in HCL. Run it with `--refresh` in CI.
- **Ansible still fits** for configuring machines and appliances (packages, files, services on VMs and network
  devices), for ordered operational procedures (rolling a fleet, rotating something), and for places without an
  API-driven provider. It is not a substitute for a state-tracking lifecycle tool for cloud resources.
- **Mixing is normal**: Terraform for foundations, Crossplane or a platform API for team-owned resources, Ansible for
  hosts. Make the ownership boundary explicit so two tools never manage the same object.

## Hands-on

```bash
bash labs/11-terraform/run-e5.sh   # about 20 minutes (most of it waits for Crossplane's default poll); KEEP=1 keeps e5
```

Exercises:

1. Run the drift step again with `pulumi up --refresh` in place of `pulumi up`. What changes?
2. Change the provider's `--poll` to `1m` in `e5/crossplane.yaml` and measure the default Object again.
3. Let Terraform and Crossplane manage the same ConfigMap. What happens on each `apply`?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Console changes survive for weeks | Run-once tool, no scheduled plan | Scheduled drift detection (refresh-only plan, `--check --diff`) or a reconciler |
| `pulumi up` says nothing changed, but the resource is wrong | No refresh | `pulumi up --refresh` or refresh on by default |
| Two tools fight over a resource | Overlapping ownership | One owner per resource; import or abandon in the other |
| A hand fix is reverted minutes later | Crossplane (or GitOps) owns the resource | Change the desired state, or pause reconciliation deliberately |
| Crossplane slow to notice | 10-minute default poll | Per-resource poll annotation, or watches where supported |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Plan-and-apply (Terraform, Pulumi) | Reviewable diffs, change windows | Drift persists between runs |
| Continuous reconciliation (Crossplane) | Drift repaired automatically | Emergency hand fixes are undone; another control plane |
| Procedural (Ansible) | Ordered steps, host configuration | No lifecycle tracking, slower convergence |

## Production and senior notes

- **Decide drift policy per layer**: detect-and-alert for foundations, auto-repair for team resources, never both
  tools on one object.
- **Treat reconcilers as production systems**: provider credentials, upgrades, metrics and alerts on sync failures.
- **Scheduled detection is cheap**: a nightly refresh-only plan or check-mode run finds most drift before it bites.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Pulumi always sees drift because it is code." | Without refresh, `up` left the drift in place (measured). |
| "Crossplane fixes drift instantly." | Only with watches; the default poll took 407 to 441 s here (measured). |
| "Terraform doesn't know about manual changes until refresh-only." | Plan refreshes implicitly and showed the change (measured). |
| "Ansible is declarative like Terraform." | Its modules are idempotent, but nothing runs between playbook runs (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> The difference that matters is what happens between runs. Terraform, Pulumi and Ansible only act when someone
> runs them: in a lab, a hand edit stayed in place for thirteen minutes under all three. Terraform's plan refreshes
> implicitly and showed the drift; Ansible's check mode showed it; Pulumi's preview and even up showed nothing until
> I added refresh. Crossplane is a controller: it put the value back in two seconds with watches, within about thirty
> with a thirty-second poll, and after about seven minutes on the default ten-minute poll. So Terraform stays my
> default for foundations with
> reviewed plans and scheduled drift checks; Crossplane when teams consume resources as Kubernetes APIs or
> continuous enforcement is required; Pulumi when it is really code; Ansible for hosts and procedures.

### Fundamental

**Q1. What is configuration drift?** The real resource differs from the declared desired state because of changes
outside the tool.

### Senior

**Q2. How does each tool find drift?** Terraform: plan's implicit refresh. Pulumi: refresh, or `up --refresh`.
Ansible: `--check --diff`. Crossplane: its controller's poll or watch.

**Q3. Terraform or Crossplane for a platform's database offering?** Crossplane if teams should request databases
through a Kubernetes API with continuous enforcement and GitOps; Terraform modules if requests go through reviewed
pull requests and a pipeline.

### Staff

**Q4. Define the IaC strategy for 30 teams.** Terraform for foundations owned by platform, a self-service API
(Crossplane compositions or a portal over Terraform) for team resources, Ansible for host configuration, one owner
per resource, scheduled drift detection everywhere, and a policy layer (F2, F4) on all of them.

## One-screen cheat sheet

| | Finds drift | Repairs drift | Lab result |
|---|---|---|---|
| Terraform | plan (implicit refresh) | apply | plan exit 2; still red until apply |
| Pulumi | refresh / `--refresh` | `up --refresh` | preview and up "unchanged" without refresh |
| Ansible | `--check --diff` | next run | changed=1 in check mode; still red until run |
| Crossplane | controller poll (default 10 m, jitter 10%) or watch | controller | watch 1 to 2 s · 30 s poll 7 to 31 s · default 407 to 441 s |

## Self-check

1. Why did `pulumi up` not repair the change?
2. What sets how long Crossplane takes to repair drift?

<details markdown="1"><summary>Answers</summary>

1. It compared the program with the stored state, which still said blue; only a refresh reads the live resource.
2. Its detection: watches if enabled, otherwise the poll interval (per-resource annotation or the provider's
   `--poll` default, 10 minutes with jitter for provider-kubernetes).

</details>

## Sources

- Crossplane docs: What's Crossplane <https://docs.crossplane.io/latest/whats-crossplane/>; Managed resources (poll
  interval annotation) <https://docs.crossplane.io/latest/managed-resources/managed-resources/>; provider-kubernetes
  v1.4.1 README and `cmd/provider/main.go` (poll default) <https://github.com/crossplane-contrib/provider-kubernetes>
- Pulumi docs: `pulumi refresh` <https://www.pulumi.com/docs/iac/cli/commands/pulumi_refresh/>; `pulumi up`
  (`--refresh`) <https://www.pulumi.com/docs/iac/cli/commands/pulumi_up/>
- HashiCorp: Use refresh-only mode to sync Terraform state (implicit refresh in plan and apply).
  <https://developer.hashicorp.com/terraform/tutorials/state/refresh>
- Ansible docs: Validating tasks: check mode and diff mode.
  <https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_checkmode.html>
- Handbook lab: `labs/11-terraform/run-e5.sh` (2026-12-03).
