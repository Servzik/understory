# C20 Pod security and secrets

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [A5](../01-foundations/05-capabilities-seccomp-lsm.md) (capabilities, seccomp, LSMs),
[C5](05-etcd.md) (etcd and what it stores), [C19](19-rbac-identity.md) (RBAC and ServiceAccount tokens).

**Progress**

- [ ] I can say what the Baseline and Restricted Pod Security Standards forbid, and how Pod Security
      Admission enforces them
- [ ] I can explain what a privileged pod can do to its node, with evidence
- [ ] I can say what a Secret is and is not, and turn on encryption at rest
- [ ] I can rotate a secret without restarting pods, and say when that does not work
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A pod spec can ask for almost anything the node can give: root, all capabilities, the host's
filesystem, processes and network. Whoever can create such a pod owns the node, and through it every
other pod's credentials on that node. Pod Security Admission is the built-in way to stop that, namespace
by namespace. Secrets are the other half: the name suggests protection, but by default a Secret is
base64 text readable by anyone with `get`, `list` or `watch` on it, or with permission to create a pod
in its namespace (the pod mounts it), and stored in plain text in etcd and in every etcd backup. Interviewers ask "Baseline or Restricted?", "are Secrets encrypted?" and "how do you rotate
a secret without a restart?" because the honest answers are "it depends on configuration you probably
have not checked".

## Mental model

```text
 pod create ──▶ admission: Pod Security Admission (built in) checks the pod against the namespace's labels
                 pod-security.kubernetes.io/enforce=LEVEL   reject violating pods
                 pod-security.kubernetes.io/warn=LEVEL      warn the client, admit
                 pod-security.kubernetes.io/audit=LEVEL     annotate the audit event, admit
                 LEVEL: privileged (anything) < baseline (no host access, no privileged) < restricted (hardened)
                 enforce: Pods (create, update, ephemeral containers); warn and audit also look at
                 workload templates, so a Deployment is admitted with a warning and its pods are rejected
            ──▶ policy engines (ValidatingAdmissionPolicy, Kyverno, Gatekeeper) for anything finer

 Secret: base64 values in the API ── RBAC get/list/watch = read ── etcd: plain text, unless
         EncryptionConfiguration (aescbc, aesgcm, secretbox, KMS v2) on the API server
 Secret in a pod: env var (read at container start) │ volume (updated by the kubelet) │ subPath (not updated)
```

## How it actually works

### Pod Security Admission (measured)

The lab's kind cluster (Kubernetes v1.37.0) runs the API server with `--enable-admission-plugins=NodeRestriction`
and no admission configuration file; Pod Security Admission is on by default regardless, and with no
configuration and no namespace labels (`default` and `kube-system` had none), every namespace is
effectively `privileged`. Namespaces opt in with labels:

| Namespace labels | Pod | Answer |
|---|---|---|
| `enforce=baseline`, `warn=restricted` | `privileged: true` | `Forbidden`: violates PodSecurity "baseline:latest": privileged (container "c" must not set securityContext.privileged=true) |
| same | `hostPath` volume | `Forbidden`: ... "baseline:latest": hostPath volumes (volume "h") |
| same | plain busybox | **created**, with `Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false ..., unrestricted capabilities ..., runAsNonRoot != true ..., seccompProfile ...` |
| `enforce=restricted` | plain busybox | `Forbidden` with the same four reasons |
| `enforce=restricted` | `runAsNonRoot: true`, `runAsUser: 1000`, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` | created |
| none | `privileged: true` | created |

Each message names the field to change, which makes Restricted cheap to adopt for most images: the four
settings in the compliant row are usually all it takes, plus a non-root user. Admission does not know
which user an image runs as: a pod with `runAsNonRoot: true` and the root busybox image was admitted
(no labels) and then stopped at the kubelet with `CreateContainerConfigError: container has runAsNonRoot
and image will run as root` (measured); the lab's compliant pod avoids that with `runAsUser: 1000`.

Two behaviours that surprise people (measured):

- **Labelling a namespace does not touch running pods.** Setting `enforce=restricted` on the namespace
  where the privileged pod was running returned `Warning: existing pods in namespace "psa-none" violate
  the new PodSecurity enforce level "restricted:latest"` and listed the pod's violations; the pod kept
  running. Enforcement applies at creation. `kubectl label ns psa-base
  pod-security.kubernetes.io/enforce=restricted --overwrite --dry-run=server` returned the same warning
  for its running `plain` pod and left the label at `baseline` (measured): the way to find violators
  before enforcing (`--overwrite` is needed when the label already exists).
- **Workloads are not rejected, their pods are.** A Deployment with a plain pod template in the
  restricted namespace was created with a warning; its ReplicaSet then failed to create pods (event
  `Error creating: pods "web-..." is forbidden: violates PodSecurity "restricted:latest"`), leaving 0 pods,
  `Available=False` and `ReplicaFailure=True/FailedCreate`. A CI pipeline that only checks `kubectl apply`
  succeeded will miss this. The namespace had only an `enforce` label, yet the Deployment still drew a
  warning: the admission plugin also warned about the enforce level on the workload resource (measured;
  the documentation describes warn and audit being applied to workload templates).

From the documentation, not measured: each mode can be pinned to a version
(`pod-security.kubernetes.io/enforce-version=v1.37`) so that upgrades do not tighten rules under you;
`latest` follows the cluster. Cluster-wide defaults and exemptions (usernames, runtime classes,
namespaces) are set in the API server's `AdmissionConfiguration` for the `PodSecurity` plugin. The
`audit` mode adds annotations to audit events (`pod-security.kubernetes.io/audit-violations`, with
`enforce-policy` and `exempt` for the other outcomes), which needs an audit policy and backend; kind has
none, so the lab did not measure it. PodSecurityPolicy, its predecessor, was removed in 1.25.

What the levels cover (from the Pod Security Standards): **Baseline** forbids Windows `hostProcess`,
host namespaces (`hostNetwork`, `hostPID`, `hostIPC`), `privileged`, adding capabilities outside a fixed
list (AUDIT_WRITE, CHOWN, DAC_OVERRIDE, FOWNER, FSETID, KILL, MKNOD, NET_BIND_SERVICE, SETFCAP, SETGID,
SETPCAP, SETUID, SYS_CHROOT; note that `NET_RAW`, which runtimes grant by default, is not on it), `hostPath`
volumes, host ports other than 0, AppArmor or seccomp `Unconfined`, SELinux types outside the
`container_*` set or custom users and roles, `procMount` other than `Default`, and sysctls outside the
safe set. **Restricted** adds: volumes limited to configMap, csi, downwardAPI, emptyDir, ephemeral,
persistentVolumeClaim, projected and secret; `allowPrivilegeEscalation: false`; `runAsNonRoot: true` and
`runAsUser` not 0; seccomp `RuntimeDefault` or `Localhost`; and capabilities dropped to `ALL` with only
`NET_BIND_SERVICE` added back. For Windows pods (`spec.os.name: windows`) the privilege-escalation,
capability and seccomp controls do not apply. `readOnlyRootFilesystem` is in neither level, and the
kubelet's `seccompDefault` setting does not satisfy Restricted: the field must be set in the pod.
Anything finer (image registries, required labels, resource limits, which ServiceAccounts a workload may
use) needs a policy engine: ValidatingAdmissionPolicy (built in, CEL), Kyverno or Gatekeeper. The
handbook's supply-chain lab has a Kyverno policy for a subset of these rules (privileged, host namespaces,
hostPath, added capabilities, runAsNonRoot; it reports only the first failure;
`labs/06-supply-chain/policies/pod-security.yaml`, [F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).
Kyverno can also run the Pod Security Standards themselves (its `podSecurity` rule type, from its
documentation).

### What a privileged pod can do to its node (measured)

In a namespace without Pod Security labels, the lab ran pod `breakout` with `privileged: true`,
`hostPID: true` and the node's `/` mounted at `/host`, on the same node as a victim pod in another
namespace whose ServiceAccount may read that namespace's Secret:

| From inside `breakout` | Result |
|---|---|
| `chroot /host cat /etc/hostname` | `c20-worker`: the node's root filesystem |
| `ps` (host PID namespace) | the node's `kubelet` and `containerd` processes |
| ServiceAccount token files under `/host/var/lib/kubelet/pods/*/volumes/kubernetes.io~projected/*/token` | 7 of 8 readable through the `hostPath` view; the eighth was pod `good`'s, mode 0600 owned by uid 1000 (its `runAsUser`), refused even to root there (why was not investigated), and read without trouble after `nsenter -t 1 -m` into the node's mount namespace |
| the victim pod's token, used from outside | authenticated as `system:serviceaccount:victim:victim-sa` and read Secret `victim-db` (`victim-s3cr3t`) |
| `/host/etc/kubernetes/kubelet.conf` | points at `/var/lib/kubelet/pki/kubelet-client-current.pem`, subject `O=system:nodes, CN=system:node:c20-worker`: the kubelet's own identity |
| `nsenter -t 1 -m -u -i -n -p -- crictl exec <victim container> hostname` | `app`: a shell in another namespace's container (with that container's environment) through the node's CRI; `crictl exec` without `nsenter` failed, because its streaming port is on the node's loopback |
| `echo ... > /host/tmp/c20-proof` | the file appeared on the node |

So a privileged pod is the node: it read the tokens of the pods on that node (and so can act as every
ServiceAccount scheduled there), reached the kubelet's credentials, ran commands in another namespace's
container, and wrote to the node's filesystem. From the documentation, not measured: the kubelet's
credentials are limited by the Node authorizer and NodeRestriction to what that node may do, which still
includes reading the Secrets and ConfigMaps of pods bound to it. On kind the "node" is itself a
container, so the lab did not show reaching the real host. How far `hostPID`, `hostPath` or
`CAP_SYS_ADMIN` alone get is left to break-it exercise 2 (for example, reading other processes' memory or
environment through `/proc` also needs `CAP_SYS_PTRACE`). This is why Baseline exists, why "who can
create pods in a privileged namespace" is a node-level question (C19), and why system DaemonSets that
need privilege (CNI, CSI node plugins, log agents) live in their own tightly controlled namespaces. User
namespaces (`hostUsers: false`, measured in [C2](02-runtimes.md)) map container root to an unprivileged
host user; per the documentation they cannot be combined with `hostNetwork`, `hostPID` or `hostIPC`,
and Pod Security relaxes its `runAsNonRoot`/`runAsUser` checks for such pods. Setting
`automountServiceAccountToken: false` where the API is not needed shrinks what a node compromise yields.

### Secrets are base64, and plain text in etcd (measured)

`kubectl get secret -o yaml` showed `data.password: cGxhaW4taW4tZXRjZA==`, which is base64 for
`plain-in-etcd`: an encoding for binary-safe transport, not protection. In etcd, the key
`/registry/secrets/secrets-demo/before-enc` started with `k8s\0` (protobuf) and contained the password in
clear text. Everything that can read etcd or its snapshots (backups, C5) reads every Secret.

What protects a Secret today: RBAC (`get`, `list` and `watch` all return values; and anyone who can
create a pod or workload in the namespace can mount any Secret there; C19), not mounting what a pod does
not need, audit logging of access, and encryption at rest. Measured too: a Secret's volume is a `tmpfs`
(the values never touch the node's disk through the volume), and a Secret of 1,100,000 bytes was refused
(`Too long: may not be more than 1048576 bytes`): Secrets are for small values. Other facts from the
documentation: Secrets have types (`Opaque`, `kubernetes.io/tls`, `kubernetes.io/dockerconfigjson` for
`imagePullSecrets`, `kubernetes.io/service-account-token` for legacy tokens no longer created
automatically since 1.24, C19); environment variables are visible in `/proc/<pid>/environ`, inherited by
child processes, and end up in crash dumps and debug output, so volumes are the safer delivery; and an
image pulled with `imagePullSecrets` stays in the node's cache, where other pods on the node can use it
unless the pull policy or the kubelet's credential verification prevents it.

### Encryption at rest (measured)

The lab wrote an `EncryptionConfiguration` for `secrets` with an `aescbc` key first and `identity` second,
copied it into the control-plane node under `/etc/kubernetes/pki` (kind's API server pod already mounts
that directory; a path that is not mounted makes the API server crash-loop), added
`--encryption-provider-config` to the API server's static pod manifest, and waited for the kubelet to
start a new API server container (back after 37 to 45 s in the runs):

| | In etcd | Through the API |
|---|---|---|
| New Secret `after-enc` | prefix `k8s:enc:aescbc:v1:key1:`, password not found | decrypted transparently |
| Old Secret `before-enc` | still `k8s` protobuf, password readable | unchanged |
| After `kubectl get secrets -A -o json \| kubectl replace -f -` | `before-enc` now `k8s:enc:aescbc:v1:key1:`; Secrets stored without the `k8s:enc:` prefix: 3 of 4 before the rewrite, **0** after (4 replaced, 0 errors) | unchanged |

The first provider in the list encrypts new writes; all listed providers are tried for reads, which is
why `identity` second lets old plain-text values still be read. **Turning encryption on does not encrypt
existing data**: every object must be rewritten. A `replace` with unchanged data still writes because a
value read through a provider that is not first is treated as stale (from the documentation); count the
errors, since a conflict leaves an object unrewritten. Rotating a key follows the same pattern (from the
documentation): add the new key as a second key, restart all API servers, move it first, restart again,
rewrite everything, then remove the old key; `--encryption-provider-config-automatic-reload` makes the
API server pick up file changes without restarts.

What the lab's setup does not give you: the key sits in a file on the control-plane node, next to the
cluster's CA keys and in the same backups, so a local key mostly protects etcd snapshots that leave the
node. Provider guidance from the current documentation: `aescbc` (used here because it is the classic
example) is rated weak and not recommended because of padding-oracle concerns; `aesgcm` must be rotated
every 200,000 writes; `secretbox` is the stronger choice among local-key providers; **KMS v2** is the
recommended one: the key-encryption key stays in an external KMS (cloud KMS, Vault, an HSM), each API
server holds a data-key seed wrapped by it and derives per-write keys, so the KMS is called at startup
and on rotation rather than for every object, and etcd and its backups are useless without the KMS. KMS
v1 is deprecated (since 1.28) and off by default (since 1.29). Managed Kubernetes offers KMS encryption
(EKS envelope encryption with AWS KMS, which AWS turned on by default for newer versions; GKE
application-layer secrets encryption; AKS KMS); check what your provider does today. `identity` alone
means no encryption. Other resource types (ConfigMaps, custom resources) can be listed too.

### Updating a Secret under a running pod (measured)

Pod `reader` consumed Secret `app-config` three ways: as an environment variable, as a volume
(`/etc/secret`), and as a single file with `subPath` (`/etc/token-subpath`). The volume's `token` was a
symlink, `token -> ..data/token`. After the Secret changed from `v1` to `v2`:

| How it was consumed | After the update |
|---|---|
| Volume | `v2` after **66 to 86 s (seven runs)**, with the pod running; the file is a link through `..data` (measured), which the kubelet points at a new timestamped directory (from the documentation) |
| Environment variable | still `v1`: set when the container started, until it restarts |
| `subPath` mount | still `v1`: a bind mount of the old file, not updated until the container restarts |
| `immutable: true` Secret | the change was refused: `Forbidden: field is immutable when \`immutable\` is set` |

The delay comes from the kubelet (from the documentation; the lab measured only the total): its
`configMapAndSecretChangeDetectionStrategy` is `Watch` by default (`Cache` and `Get` are the others), and
mounted volumes are refreshed on the pod sync, every `syncFrequency` (1 minute by default), which fits
the measured one to one and a half minutes. So "rotate without restart" works only if the application
reads the file again: it re-reads on each use, or watches the **directory** (the link is swapped; the file
is never modified in place, so an inotify watch on the file misses it), or something restarts it, such as
a controller that rolls a Deployment when a referenced Secret changes. A checksum annotation in the pod
template only helps when the template is re-rendered (a Helm upgrade), not when someone or an operator
changes the Secret in the cluster. Immutable Secrets are not watched by the kubelet at all and cannot
be changed by mistake; rotation then means a new Secret name and a rollout (and existing pods keep the
old content even if the Secret is deleted and recreated).

### External secret stores (from documentation, not measured)

| Approach | How it works | Trade-offs |
|---|---|---|
| External Secrets Operator | a controller reads AWS Secrets Manager, GCP Secret Manager, Vault, Azure Key Vault and writes ordinary Secrets on a refresh interval | Apps unchanged; the value still lands in etcd (so encrypt it); the operator's identity can read everything it syncs |
| Secrets Store CSI Driver | a CSI volume mounts values from the store into the pod at start (optional sync to a Secret) | No etcd copy unless synced; needs the store at pod start; rotation via its own polling |
| Vault Agent injector or sidecar | a sidecar authenticates (Kubernetes auth with the pod's token) and renders files | Dynamic secrets and leases; one more container per pod |
| Workload identity, no secret at all (C19) | the pod exchanges its token for cloud credentials | Best when the "secret" is cloud access |

### Related settings worth knowing (from documentation, not measured)

- **RuntimeClass sandboxes** (gVisor, Kata Containers) put a pod behind a user-space kernel or a VM; Pod
  Security can exempt runtime classes, and sandboxes suit untrusted workloads that a namespace boundary
  should not be trusted to contain.
- **Ephemeral containers** (`kubectl debug`) are checked by Pod Security too: a debug container that asks
  for privileges is refused in a restricted namespace.
- **Projected ServiceAccount tokens** are bound to the pod and die with it (C19); a token copied off a
  node is useful only while its pod exists, although the default extended expiration keeps it valid for
  a year otherwise.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c20.sh                  # about 5 minutes; one two-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c20.sh   # keep cluster c20; the script refuses to run on it again
                                                               # (its API server is encrypted): delete it first
```

Commands to know:

```bash
kubectl label ns NS pod-security.kubernetes.io/enforce=restricted --overwrite --dry-run=server   # who would violate?
kubectl label ns NS pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/audit=restricted
kubectl get secret NAME -o jsonpath='{.data.KEY}' | base64 -d
kubectl -n kube-system exec etcd-NODE -- etcdctl --cacert=... --cert=... --key=... get /registry/secrets/NS/NAME
kubectl get secrets -A -o json | kubectl replace -f -     # rewrite after enabling or rotating encryption
kubectl get events -n NS --field-selector reason=FailedCreate
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Pin `enforce-version` to an older release and create a pod that only newer rules forbid.
2. Give `breakout` only `hostPID: true` (no privilege, no hostPath). What can it still see?
3. Remove `identity` from the EncryptionConfiguration before rewriting the old Secrets. What happens to
   reading `before-enc`?
4. Delete the encryption key file and restart the API server. What do reads of encrypted Secrets return?
5. Mount the Secret with `defaultMode: 0400` and run the pod as user 1000. Can the process read it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Deployment applied, no pods | Pod Security rejects the ReplicaSet's pods | `FailedCreate` events; `ReplicaFailure` condition | Fix the pod template's securityContext, or the namespace level |
| `Forbidden: violates PodSecurity` | Pod breaks the namespace's level | The message lists fields | Set them; move host-level agents to a dedicated namespace |
| Cluster upgrade starts rejecting pods | `latest` level got stricter | Warnings after upgrade | Pin `enforce-version`; use `warn` and `audit` first |
| Secret visible in a backup | No encryption at rest, or not rewritten | `etcdctl get` shows plain text | Enable encryption (KMS v2), rewrite all Secrets |
| API server fails to start after a config change | Bad EncryptionConfiguration path or key | Static pod logs | Fix the file; keep the old key until rewrite |
| App still uses the old secret | Env var or `subPath` consumption, or app caches the file | Compare file and env in the pod | Mount as a volume and re-read, or restart on change |
| Pod admitted, then `CreateContainerConfigError` | `runAsNonRoot: true` with an image that runs as root | Container status message | Set `runAsUser`, or use a non-root image |
| Rotated secret never arrives | Immutable Secret, or an external sync interval | Secret `immutable`, operator status | New Secret name and rollout; shorter refresh |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| Restricted everywhere | Strongest default, simple | Some images need changes; host agents need exemptions |
| Baseline plus a policy engine | Blocks host access, adds custom rules | Two systems to maintain |
| Policy engine only (Kyverno, Gatekeeper, VAP) | Fine-grained, mutation, reporting | You own correctness and failure modes (F8) |
| Secrets in etcd with KMS v2 | Native, works with every app | Values still reach nodes and pods; RBAC still decisive |
| External store with CSI mount | No etcd copy, central audit and rotation | Runtime dependency on the store; per-app integration |

## Production concerns

- **Label every namespace** with an explicit level; `warn` and `audit` at `restricted` everywhere, `enforce`
  at `restricted` for application namespaces and `baseline` or `privileged` only for named system ones.
- **Pin versions** for `enforce`, and test upgrades with `warn` at the next version.
- **Treat "create pods in a privileged namespace" like node root**, and keep such namespaces few.
- **Encrypt Secrets at rest with KMS v2**, rewrite after enabling, and test restores (an etcd backup
  without the KMS is unreadable, which is the point, and also a recovery risk).
- **Minimise Secret readers**: no `list` on Secrets for humans or controllers that do not need it; audit
  Secret reads.
- **Rotation is an application feature**: design apps to re-read mounted files, or automate rollouts on
  change; prefer short-lived credentials (workload identity, dynamic secrets) over rotation.

## Common misconceptions

- **"Secrets are encrypted."** Base64 in the API and plain text in etcd unless you configure encryption
  (measured).
- **"Enabling encryption encrypts my Secrets."** Only new writes; old ones stayed readable until rewritten.
- **"Pod Security rejected my Deployment."** It accepted it and rejected its pods.
- **"Labelling a namespace restricted evicts violators."** It only warned; the privileged pod kept running.
- **"Updating a Secret updates the app."** Volumes updated after one to one and a half minutes; env vars
  and `subPath` mounts only when the container restarts.
- **"A privileged pod is only dangerous to itself."** It read other namespaces' tokens and the kubelet's
  credentials from the node, and ran commands in another namespace's container.

## Interview section

### Say it out loud (about 60 seconds)

> Pod Security Admission checks pods against a namespace's labels: privileged allows anything, baseline
> blocks host access and privilege, restricted also requires non-root, no privilege escalation, dropped
> capabilities and a seccomp profile. In a lab, baseline rejected privileged and hostPath pods with
> messages naming the field, restricted rejected a plain busybox for four reasons and admitted it once
> those were set; labelling a namespace only warned about running violators, and a Deployment was
> accepted while its ReplicaSet could not create pods. A privileged pod with hostPID and the host's
> filesystem read the tokens on its node, used another namespace's to read a Secret, ran commands in
> another namespace's container and reached the kubelet's credentials. Secrets are base64 and were plain
> text in etcd; with an aescbc
> EncryptionConfiguration new Secrets were stored encrypted, old ones only after a rewrite; in production
> use KMS v2. A mounted Secret updated in about a minute without a restart; environment variables and
> subPath mounts did not until a restart.

### Fundamental

**Q1. Baseline versus Restricted: what is the difference, and how do you roll out Restricted?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing the levels, the modes and a safe rollout.

**Strong answer.** Baseline stops known privilege escalation: privileged containers, host namespaces,
hostPath, host ports, extra capabilities, unsafe sysctls. Restricted adds hardening: run as non-root,
`allowPrivilegeEscalation: false`, drop all capabilities, a RuntimeDefault or Localhost seccomp profile,
`runAsUser` not 0, and limited volume types; the kubelet also refuses to start a `runAsNonRoot` container
whose image runs as root (measured). In a lab, a plain busybox passed Baseline but failed Restricted for exactly
those four settings, and passed once they were set. Roll out with `warn` and `audit` at restricted first
(warnings come back on every apply), `kubectl label --overwrite --dry-run=server` to list violators (measured), fix images and
templates, then `enforce`, pinned to a version. Keep host-level agents in their own namespaces.

**Follow-ups.** *Does enforcing evict running pods?* No; it warned and the pod kept running.

**Weak answer:** "Restricted means no root, Baseline means some root."

</details>

**Q2. Are Kubernetes Secrets encrypted?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** base64 versus encryption, etcd, and what fixes it.

**Strong answer.** Not by default. The API returns base64, which is an encoding; anyone with `get`, `list`
or `watch` reads them, and so does anyone who can create a pod in the namespace; and etcd stores them in plain text: in a lab, `etcdctl get` on the Secret's key
showed the password. Encryption at rest is an API server setting, an EncryptionConfiguration: with
`aescbc` new Secrets were stored as `k8s:enc:aescbc:v1:key1:...`, but existing ones stayed readable
until every Secret was rewritten. A key in a local file mostly protects backups; KMS v2 keeps the key in
an external KMS, and the documentation now rates `aescbc` weak and recommends KMS v2 (or `secretbox`
for a local key). Encryption at rest does nothing against someone with RBAC access or root on a node
where the Secret is mounted.

**Follow-ups.** *Managed clusters?* EKS, GKE and AKS offer KMS envelope encryption (AWS enables it by
default on newer EKS versions); check what your cluster actually does.

**Weak answer:** "Yes, they're base64-encoded."

</details>

### Senior

**Q3. What can a privileged pod do to the node?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** concrete impact, not "it's dangerous".

**Strong answer.** Everything root on the node can. With `privileged`, `hostPID` and the host's `/`
mounted, a lab pod read the node's filesystem and processes, read the pods' ServiceAccount tokens under
`/var/lib/kubelet/pods` (7 of 8 through the mount, the last after entering the node's mount namespace),
used one from another namespace to read that namespace's Secret, read the kubelet's client certificate
(identity `system:node:<name>`), ran `hostname` inside another namespace's container through the CRI
after `nsenter` into the node's namespaces, and wrote a file onto the node. So the blast radius is every workload that
can be scheduled on that node and their cloud roles. Defences: Baseline or Restricted enforced, system
agents in dedicated namespaces with tight RBAC, node pools separating sensitive workloads, user
namespaces for unprivileged pods, and runtime detection of host mounts and namespace escapes.

**Follow-ups.** *Is `hostPath` alone dangerous?* A `hostPath` of `/` or `/var/lib/kubelet` already
exposes tokens; read-only does not help for secrets.

**Weak answer:** "It can use more CPU."

</details>

**Q4. How do you rotate a secret without restarting pods?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the consumption modes and what the application must do.

**Strong answer.** Only volume-mounted Secrets update in a running pod: in a lab the file changed one to
one and a half minutes after the Secret was updated (through its `..data` link; watch the directory, not
the file); an environment variable and a `subPath` mount kept the old value until a restart. So the application must re-read the file (watch it, or read per use),
and support two valid values during the overlap (the old and new password both accepted by the
database, then the old revoked). Otherwise automate a rolling restart when the Secret changes (a
controller, or a checksum annotation in the template). With an external store, the sync or CSI driver
adds its own refresh interval. The better answer is often to avoid rotation: short-lived credentials
from workload identity or a secrets engine.

**Follow-ups.** *Immutable Secrets?* They cannot change (measured), so rotation is a new name plus a
rollout; in exchange the kubelet stops watching them.

**Weak answer:** "Update the Secret; Kubernetes pushes it to the pods."

</details>

### Staff

**Q5. Design secrets management and pod hardening for a 50-team platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** layering, ownership and operations.

**Strong answer.** Hardening: every namespace labelled, `restricted` enforced and version-pinned for
application namespaces, `warn`/`audit` at restricted everywhere; a few system namespaces at `privileged`
for CNI, CSI and agents, with RBAC so only the platform deploys there; a policy engine for the rest
(trusted registries, signed images, required probes and limits, allowed ServiceAccounts). Secrets: the
source of truth is an external store (one per cloud) with per-team paths and access through workload
identity; delivery by External Secrets Operator (simple for apps) or the CSI driver (no etcd copy) per
sensitivity; etcd encryption with KMS v2 regardless; no human `list` on Secrets; audit and alert on Secret
reads. Rotation: dynamic or short-lived credentials where possible, otherwise documented overlap windows
and automated rollouts. Measure it: dashboards of namespaces by level, violations from audit annotations
(with an audit policy that records them),
secrets age, and restore tests that include the KMS.

**Follow-ups.** *Where does this fail?* Exceptions that grow (a namespace left privileged), and operators
whose identity can read every synced secret.

**Weak answer:** "Use Vault." (with nothing about delivery, RBAC, etcd or rotation)

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| PSA labels | `pod-security.kubernetes.io/{enforce,warn,audit}=privileged|baseline|restricted`, `...-version=vX.Y` |
| Default (measured) | no labels, no config: anything admitted |
| Baseline (measured) | rejected `privileged` and `hostPath` with the field named |
| Restricted (measured) | needs `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `runAsNonRoot: true`, seccomp RuntimeDefault |
| Surprises (measured) | relabelling only warns; Deployments accepted, pods `FailedCreate` |
| Privileged pod (measured) | node filesystem and processes, the pods' tokens on the node (7 of 8 through the mount), kubelet credentials, exec into another pod via CRI, writes to the node |
| Secrets (measured) | base64 in the API; plain text in etcd |
| Encryption (measured) | new writes `k8s:enc:aescbc:v1:key1:`; 3 of 4 Secrets plain until `get -o json \| replace`, then 0; aescbc rated weak: KMS v2 |
| Updates (measured) | volume after 66 to 86 s (seven runs); env and `subPath` only after a restart; immutable refused; tmpfs; 1 MiB limit |

## Self-check

<details markdown="1"><summary>1. A Deployment applied cleanly in a restricted namespace but has no pods. Why?</summary>

Pod Security checks pods; the Deployment was admitted with a warning and its ReplicaSet's pod creations
were rejected (`FailedCreate`).

</details>

<details markdown="1"><summary>2. You labelled a namespace enforce=restricted. What happened to its privileged pod?</summary>

Nothing: the label command warned about it, and it kept running. Enforcement applies to new pods.

</details>

<details markdown="1"><summary>3. Why were old Secrets still readable in etcd after enabling encryption?</summary>

Encryption applies on write; existing objects must be rewritten (`get -o json | replace`).

</details>

<details markdown="1"><summary>4. Which consumers of a Secret saw the new value, and which did not?</summary>

The volume did after one to one and a half minutes; the environment variable and the `subPath` mount did
not (until the container restarts).

</details>

<details markdown="1"><summary>5. How did the privileged pod read another namespace's Secret?</summary>

It read that namespace's pod's ServiceAccount token from the node's filesystem and used it against the
API server.

</details>

## Sources

- Kubernetes documentation: Pod Security Standards; Pod Security Admission; enforcing standards with
  namespace labels; migrating from PodSecurityPolicy. <https://kubernetes.io/docs/concepts/security/pod-security-standards/>,
  <https://kubernetes.io/docs/concepts/security/pod-security-admission/>, <https://kubernetes.io/docs/tasks/configure-pod-container/enforce-standards-namespace-labels/>
- Kubernetes documentation: Secrets; good practices for Secrets; encrypting confidential data at rest;
  KMS provider for data encryption. <https://kubernetes.io/docs/concepts/configuration/secret/>,
  <https://kubernetes.io/docs/concepts/security/secrets-good-practices/>, <https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/>,
  <https://kubernetes.io/docs/tasks/administer-cluster/kms-provider/>
- External Secrets Operator; Secrets Store CSI Driver; Vault Agent injector. <https://external-secrets.io/>,
  <https://secrets-store-csi-driver.sigs.k8s.io/>, <https://developer.hashicorp.com/vault/docs/platform/k8s/injector>
