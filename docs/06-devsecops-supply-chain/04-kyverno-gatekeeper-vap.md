# F4 Kyverno vs Gatekeeper vs ValidatingAdmissionPolicy

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [F3](03-kyverno-admission.md) (Kyverno's controllers, rollout, and a generated VAP
enforcing with Kyverno down); [C20](../03-kubernetes/20-pod-security-secrets.md) (admission in the request path).

**Progress**

- [ ] I can compare the three engines by language, where evaluation runs, mutation, generation, audit and failure mode
- [ ] I can say what only a webhook can do
- [ ] I can pick a default and say when the choice flips
- [ ] I know what each engine did, in a lab, when its pods were gone

## Why this exists

"Kyverno or Gatekeeper?" is a standard platform interview question, and since Kubernetes made
`ValidatingAdmissionPolicy` (VAP) stable in 1.30 and `MutatingAdmissionPolicy` (MAP) stable in 1.36
(per the Kubernetes docs), the honest answer includes "or neither". This chapter puts one rule,
"every container sets CPU and memory requests", into all three, and measures the differences that
matter in production rather than in a feature list. Lab: `labs/06-supply-chain/run-f4.sh`, Kubernetes
1.37.0 on kind, Kyverno 1.20.0 (chart 3.10.0), Gatekeeper 3.23.1 (chart 3.23.1).

## Mental model

```text
 request -> mutating webhooks (Kyverno, Gatekeeper) -> MutatingAdmissionPolicy (API server, CEL)
         -> schema validation
         -> ValidatingAdmissionPolicy (API server, CEL) and validating webhooks (Kyverno, Gatekeeper)
 in the API server   VAP/MAP: no extra pods, nothing to go down, CEL only, no external data, no audit of existing objects
 in a webhook        Kyverno (CEL, YAML) or Gatekeeper (Rego or CEL): audit, generation, external data, image
                     verification; one more service on the API server's critical path
 bridges             Kyverno and Gatekeeper can both generate VAPs from their own policies
```

## How it actually works

### The same rule in each engine (measured)

| Engine | Written as | Denial message the user saw |
|---|---|---|
| Kyverno | `ValidatingPolicy`, CEL | `admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy require-requests failed: ...` |
| Gatekeeper, Rego | `ConstraintTemplate` (Rego) + `K8sRequiredRequests` constraint | `admission webhook "validation.gatekeeper.sh" denied the request: [requests-gk-rego] ...` |
| Gatekeeper, CEL | `ConstraintTemplate` with engine `K8sNativeValidation` + constraint | the same webhook first; later also a generated VAP (below) |
| Kubernetes | `ValidatingAdmissionPolicy` + `ValidatingAdmissionPolicyBinding` | `The pods "bad" is invalid: : ValidatingAdmissionPolicy 'require-requests' with binding ... denied request: ...` |

The CEL expression was identical in Kyverno, Gatekeeper's CEL template and the native VAP:

```yaml
--8<-- "labs/06-supply-chain/f4/manifests/native-vap.yaml"
```

Gatekeeper splits a rule into a **template** (the logic and a parameter schema, which creates a new
constraint kind) and **constraints** (where to apply it, with parameters). VAP has the same split:
policy and binding, with `paramKind` for parameters. Kyverno puts the match and the logic in one
object. The split pays off when one platform team writes the logic and many teams apply it with
different parameters.

### Mutation (measured)

The default-requests mutation in three forms, each in its own namespace:

| Engine | Object | Result on a pod with no requests |
|---|---|---|
| Kyverno | `MutatingPolicy`, CEL `ApplyConfiguration` | `requests: {cpu: 50m, memory: 64Mi}` |
| Gatekeeper | two `Assign` mutators, one per field, with `pathTests: MustNotExist` | same |
| Kubernetes | `MutatingAdmissionPolicy` + binding (`admissionregistration.k8s.io/v1` on 1.37) | same |

Gatekeeper's mutators work field by field on a location path such as
`spec.containers[name:*].resources.requests.cpu`; Kyverno and MAP describe the change as a CEL object.
F3 showed Kyverno also autogenerating the mutation for Deployments; MAP and Gatekeeper's `Assign`
target what they match.

### Audit of objects that already exist (measured)

Pods without requests were created in each namespace *before* the policies. Then:

| Engine | Reported the existing violation? |
|---|---|
| Gatekeeper | Yes: the constraint's `status.totalViolations` was 1 after the next audit run (3 to 27 s after the check started, in three runs; the interval is 60 s), with the pod and message in `status.violations` |
| Kyverno | Yes: a `PolicyReport` with `fail` from the background scan |
| Native VAP | **No**: VAP only acts on admission requests; the pod stayed and nothing recorded it |

Gatekeeper's audit runs every 60 seconds by default and stores at most 20 violations per constraint
(chart defaults `auditInterval: 60`, `constraintViolationsLimit: 20`; its docs say the excess is
counted in `totalViolations` but not listed). Kyverno writes one report per resource. With VAP alone,
you need something else to find old violators before you deny (F3 showed why that matters).

### When the engine is gone (measured)

Each engine's admission pods were scaled to zero, and a bad pod was created in each namespace:

| Engine down | Namespace | Result |
|---|---|---|
| Gatekeeper | `gk-rego` (Rego, webhook only) | **Admitted**, in 0.25 to 0.4 s: the webhook configuration was still there, but its `failurePolicy` is `Ignore` by default |
| Gatekeeper | `gk-cel` (CEL template) | **Denied** by the VAP Gatekeeper had generated, `gatekeeper-k8srequiredrequestscel` |
| Kyverno | `ky` | **Admitted**: Kyverno removed its webhooks on shutdown (F3, F8) |
| none needed | `native` | Denied by the VAP, as always |

Gatekeeper's chart defaults are `validatingWebhookFailurePolicy: Ignore` and a 3-second timeout; its
documentation explains the choice (a fail-closed webhook can make a cluster unable to heal) and that
audit is expected to catch what gets in. Kyverno's default is `Fail`, but a graceful scale-down
removes the webhooks (its webhook showed `Fail` with a 10-second timeout in the lab). Different
mechanisms, the same result: **both webhook engines admitted the bad
pod while down, and only the VAPs kept denying.**

### Gatekeeper's generated VAP: a delay (measured)

Gatekeeper 3.23.1 generated the VAP for the CEL template within seconds, but the **binding** for the
constraint appeared about 28 seconds after the constraint. Until then the rule was enforced only by
Gatekeeper's webhook. The docs describe the generation flags and that both resources are needed;
they do not mention the delay. Plan for it in tests that check enforcement right after applying a
constraint.

### Cost on the request path (measured)

The API server's own metrics (`apiserver_admission_webhook_admission_duration_seconds` per webhook,
`apiserver_validating_admission_policy_check_duration_seconds` per policy) were read before and after
40 server-side dry-run pod creations in each namespace.

| Namespace (40 denied pods) | Calls and mean time per call |
|---|---|
| `control` (no policy) | Gatekeeper validating webhook 64 calls, 0.87 ms; Gatekeeper mutating webhook 64, 0.87 ms |
| `ky` | Kyverno `vpol.validate` 40 calls, 1.27 ms; Gatekeeper validating 99, 0.69 ms |
| `gk-rego` | Gatekeeper validating 55 calls, 1.01 ms |
| `gk-cel` | generated VAP 40 checks, **0.01 ms**; Gatekeeper validating 16 calls |
| `native` | VAP 40 checks, **0.03 ms**; Gatekeeper validating 16 calls |

(Second run of the final script; the first run's webhook means were similar, 0.9 to 1.6 ms.)

What the table shows:

1. **A VAP check cost tens of microseconds; a webhook call about a millisecond,** on kind with
   everything on one node. Real clusters add TLS and network distance to every webhook call.
2. **Gatekeeper's webhook was called for every request,** including in the namespace with no policy
   (its webhook rules match all resources on CREATE and UPDATE), and for other controllers' writes in
   the same window, which is why its call counts exceed 40.
3. **Kyverno's webhook was called only for the namespace its policy matched**: Kyverno narrows its
   webhook configuration to what installed policies select.
4. **When a VAP denied the pod, the validating webhooks were not called for it** (Gatekeeper's 16 calls
   in `gk-cel` and `native` are other requests). Inferred from the counts: the API server evaluated the
   VAP before calling validating webhooks, and the denial ended admission. Mutating webhooks, which run
   earlier, were still called.

The API server recorded the VAP duration metric only for denied requests in this version (40 admitted
pods left no series), which is why this part of the lab uses pods that every engine denies.

### What only a webhook can do (documentation and measured)

| Need | VAP / MAP | Kyverno | Gatekeeper |
|---|---|---|---|
| Validate with CEL | yes | yes | yes (CEL templates) |
| Rego | no | no | yes |
| Mutate | MAP | yes | yes (Assign, AssignMetadata, ModifySet, AssignImage) |
| Generate other objects | no | yes (F3) | no |
| Scheduled deletion | no | yes (F3) | no |
| Report on existing objects | no | PolicyReports | constraint status, metrics |
| Look up other cluster objects or call out | params only | `resource.Get`, HTTP calls (its docs) | synced data, external data providers (its docs) |
| Verify image signatures | no | `ImageValidatingPolicy` (F8) | via external data providers (its docs) |
| Keep enforcing with the engine's pods gone | yes | only rules it generated as VAP | only CEL rules, after the binding appears |
| Exceptions | binding selectors | `PolicyException` (F3) | match exclusions, `excludedNamespaces` |
| Test offline | `kubectl --dry-run=server` | `kyverno test` | `gator verify` (its docs) |

Kyverno's own docs publish a similar table for `ValidatingPolicy` against VAP, listing background
scans, exceptions, external data, reports, auto-generation and CLI testing as additions; treat a
vendor's comparison as a starting point and test what you depend on.

## Hands-on

```bash
bash labs/06-supply-chain/run-f4.sh       # about 12 minutes; KEEP=1 keeps the cluster f4
```

Parts: install both engines and read their webhook defaults; the same bad pod in each namespace; three
mutations; audit of pre-existing pods; each engine scaled to zero; admission latency from metrics.

Exercises:

1. Set Gatekeeper's `validatingWebhookFailurePolicy` to `Fail`, repeat Part 5, and then try to create a
   pod in `gatekeeper-system` while Gatekeeper is down. What does its docs' warning about self-healing
   mean in practice?
2. Add `paramKind` to the native VAP so the CPU minimum comes from a ConfigMap per namespace.
3. Rewrite the Rego template's rule to also check `initContainers`, then test it with `gator verify`.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Gatekeeper rules silently not enforced during an incident | Default `failurePolicy: Ignore` | Decide per rule; CEL templates with generated VAP for must-not-fail-open rules; alert on webhook errors |
| A CEL constraint not enforced natively right after apply | VAP binding generated about 28 s later | Wait for the binding in tests and rollouts |
| Old violators never reported | Only VAP in use | Add an audit (Gatekeeper, Kyverno reports, or a periodic `kubectl` scan) |
| API latency rises with policy count | Webhooks on the critical path; Gatekeeper's matches every resource | Scope webhooks; move simple rules to VAP |
| Two engines give two answers | Overlapping policies in Kyverno and Gatekeeper | One engine per concern; inventory both |

## Trade-offs and alternatives

| Default | Choose when | Flips when |
|---|---|---|
| Native VAP/MAP | Simple validation and mutation, no extra pods, must not fail open | You need audit, generation, external data, image verification or rich reporting |
| Kyverno | Kubernetes-native YAML/CEL, generation, cleanup, image verification, reports | The organisation standardises on Rego across Kubernetes, Terraform and APIs |
| Gatekeeper | Rego already in use (OPA, conftest on Terraform as in E4), template/constraint split | You need generation or simpler authoring for application teams |

A defensible answer: write rules in CEL; put rules that must never fail open into VAP (directly or
generated by your engine); use one webhook engine for what VAP cannot do; never run two engines for
the same concern.

## Production and senior notes

- **Every webhook is on the API server's critical path** for what it matches. Scope it narrowly, give
  it a short timeout, run several replicas with a PDB, and alert on admission latency and errors.
- **Choose the failure mode per rule,** not per engine: deny-when-down for security rules (VAP),
  allow-when-down for hygiene rules with audit behind them.
- **One source of truth.** If you migrate from Gatekeeper to Kyverno or to VAP, run both in audit, compare
  findings, then switch enforcement, never both enforcing.
- **CEL is the common denominator** across all three; it makes later migration cheap.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Gatekeeper fails closed." | Its chart default is `failurePolicy: Ignore`; with it down, the Rego rule admitted the bad pod (measured). |
| "VAP replaces Kyverno and Gatekeeper." | It does not audit existing objects, generate, verify images or call out. |
| "A webhook only costs time for objects its policies match." | Gatekeeper's webhook was called for every request, including in a namespace with no policy (measured). |
| "Generated VAPs enforce the moment the constraint is applied." | Gatekeeper's binding appeared about 28 seconds later (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> All three can validate with CEL. VAP and MAP run inside the API server, so nothing extra can go down
> and there is no network hop, but they cannot audit existing objects, generate resources, verify
> images or call out. Kyverno adds generation, cleanup, image verification and reports; Gatekeeper adds
> Rego and a template/constraint split. In a lab with one rule in each, scaling the engines to zero let
> bad pods through both webhooks (Gatekeeper defaults to Ignore; Kyverno removes its webhooks on
> shutdown) while the VAPs, including ones the engines generated, kept denying. So: CEL everywhere, VAP
> for must-not-fail-open rules, one webhook engine for the rest, and an audit for existing objects.

### Fundamental

**Q1. What is a ValidatingAdmissionPolicy and how does it differ from a webhook?** A CEL policy the API
server evaluates itself, bound to resources by a binding. No external service, no network call, nothing
to go down; but no audit of existing objects, no generation, no external data.

### Senior

**Q2. Kyverno or Gatekeeper for a new platform?** Depends on language and features: Kyverno for
Kubernetes-only teams wanting generation, cleanup, image verification and reports; Gatekeeper if Rego
is already the organisation's policy language. Either way, use CEL where possible and generate VAPs for
critical rules.

**Q3. What can only a webhook do?** Generate or delete other objects, audit existing objects, verify
image signatures, look up other objects or external data beyond params, and report.

### Staff

**Q4. Design admission policy for 40 clusters that must not fail open and must not slow the API
server.** Critical rules as VAP (written directly or generated), tested offline and in CI; one webhook
engine for mutation, generation and image verification, narrowly scoped, short timeouts, replicas, PDBs;
audit for existing objects with reports as metrics; latency and error SLOs on admission; a documented
break-glass for webhook lockouts.

## One-screen cheat sheet

| | VAP / MAP | Kyverno | Gatekeeper |
|---|---|---|---|
| Language | CEL | CEL (YAML) | Rego or CEL |
| Runs | in the API server | webhook + controllers | webhook + audit |
| Down (lab) | nothing to go down | admitted (webhooks removed) | admitted (`Ignore` default) |
| Audit existing | no | PolicyReports | constraint status, every 60 s, 20 listed |
| Generates VAP | n/a | yes (`autogen.validatingAdmissionPolicy`) | yes for CEL templates; binding about 28 s later |
| Webhook scope | n/a | only what policies match | every resource, CREATE and UPDATE |

## Self-check

1. Gatekeeper is down for ten minutes. Which of your constraints were enforced?
2. Why might a team keep Gatekeeper even after moving its rules to CEL?
3. What do you lose by moving a Kyverno ValidatingPolicy to a plain VAP?

<details markdown="1"><summary>Answers</summary>

1. Only CEL-template constraints whose generated VAP and binding existed; Rego constraints were not
   enforced (default `Ignore`), and audit reports the gap afterwards.
2. Audit with constraint status and metrics, Rego for other rules, mutation, and the template/constraint
   split that lets other teams apply shared logic with parameters.
3. Background reports on existing objects, exceptions, autogen for pod controllers, external data, and
   `kyverno test`.

</details>

## Sources

- Kubernetes docs: Validating Admission Policy. <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>;
  Mutating Admission Policy (stable since 1.36). <https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/>
- Gatekeeper docs (v3.23): How to use Gatekeeper. <https://open-policy-agent.github.io/gatekeeper/website/docs/howto>;
  Failing closed. <https://open-policy-agent.github.io/gatekeeper/website/docs/failing-closed>;
  Audit. <https://open-policy-agent.github.io/gatekeeper/website/docs/audit>;
  Mutation. <https://open-policy-agent.github.io/gatekeeper/website/docs/mutation>;
  Integration with VAP. <https://open-policy-agent.github.io/gatekeeper/website/docs/validating-admission-policy>;
  External data (providers such as Ratify and a Cosign provider for signatures). <https://open-policy-agent.github.io/gatekeeper/website/docs/externaldata>;
  Replicating data (SyncSet). <https://open-policy-agent.github.io/gatekeeper/website/docs/sync>;
  gator CLI (`gator verify`). <https://open-policy-agent.github.io/gatekeeper/website/docs/gator>
- Kyverno docs: ValidatingPolicy (comparison with VAP). <https://kyverno.io/docs/policy-types/validating-policy/>
- Handbook lab: `labs/06-supply-chain/run-f4.sh` (Kyverno 1.20.0, Gatekeeper 3.23.1, Kubernetes 1.37.0 on
  kind; 2026-12-02).
