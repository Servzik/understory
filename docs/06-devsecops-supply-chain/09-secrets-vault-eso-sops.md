# F9 Secrets: Vault, External Secrets, SOPS

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C20](../03-kubernetes/20-pod-security-secrets.md) (Secrets are base64 and plain in etcd
unless encrypted at rest; a running pod and an updated Secret; the delivery options from the docs).

**Progress**

- [ ] I can explain how a pod authenticates to Vault and what each check stops
- [ ] I can explain dynamic secrets: lease, expiry, revocation, and root rotation
- [ ] I can say what External Secrets Operator does on rotation, on errors and on deletion
- [ ] I can say what SOPS protects, what removing a recipient does, and how to rotate
- [ ] I can compare the blast radius of each model and design rotation without downtime

## Why this exists

"Where do your secrets live and how does a pod get one?" is asked in nearly every platform interview.
C20 showed the baseline: a Kubernetes Secret is base64 in etcd. This chapter measures the three common
upgrades: **Vault** with Kubernetes auth and dynamic database credentials, **External Secrets Operator**
syncing from Vault into Secrets, and **SOPS** keeping secrets encrypted in Git. Lab:
`labs/06-supply-chain/run-f9.sh` on kind (Kubernetes 1.37.0) with Vault 2.2.2 in dev mode, PostgreSQL 18.7,
ESO chart 2.15.0, SOPS 3.13.3 and age 1.4.0; 2026-12-02, two runs.

## Mental model

```text
 Vault, pull at runtime    pod token (audience vault) -> Vault TokenReview -> role (SA, namespace) -> policy -> secret
                           dynamic: Vault creates a DB user per lease, drops it at expiry or revocation
 ESO, sync into the cluster  controller authenticates to Vault, writes a Kubernetes Secret every refreshInterval
                           pods consume it as env (frozen at start) or files (updated by the kubelet)
 SOPS, encrypted in Git    values encrypted with a data key; data key wrapped per recipient (age, KMS); MAC over the tree
 blast radius              Vault token: its policy, for its TTL · ESO identity: all it syncs, plus etcd copies
                           SOPS recipient key: every file and every past version encrypted to it
```

## How it actually works

### How a pod authenticates to Vault (measured)

Vault's Kubernetes auth method receives a ServiceAccount token, asks the API server's TokenReview who it
belongs to (Vault's own ServiceAccount needs `system:auth-delegator`), and maps it to a role. The lab's
role `web` allowed ServiceAccount `web` in namespace `app`, audience `vault`, policy `app-read` (read
`secret/data/app/*`), token TTL 10 minutes. Four attempts:

| Pod and token | Result |
|---|---|
| SA `web`, projected token with audience `vault` | Logged in (`app-read`, 600 s); read `secret/app/db` |
| SA `web`, the default token (audience: the API server) | Denied: `invalid audience (aud) claim` |
| SA `other`, projected token with audience `vault` | Denied: `service account name not authorized` |
| SA `web`, reading `secret/billing/db` | Logged in, then `permission denied` |

Each check closes a different hole: the audience stops a token meant for the API server (or for another
service) being replayed to Vault; the role binds identity to one ServiceAccount in one namespace; the
policy limits what the identity can read. The client token Vault returned expires on its own TTL.

### Dynamic database credentials (measured)

With the database secrets engine, Vault holds a privileged PostgreSQL login and creates a new user for
each request. The lab's role issued users with a 45-second default TTL:

| Step | Result |
|---|---|
| Read `database/creds/app` | A new user `v-token-app-...`, lease 45 s, renewable |
| Log in with it through the Service | Succeeded; a wrong password failed |
| Wait for the lease to expire | Vault dropped the role about 45 s after issue; the login then failed |
| Issue another and `vault lease revoke` it at once | Login failed immediately |
| Issue three, then `vault lease revoke -prefix database/creds/app` | All three roles dropped |
| `vault write -f database/rotate-root/pg` | The original `postgres` password stopped working; Vault still issued credentials |

What this buys: a leaked credential is useful only until its lease ends; one command revokes every
credential a role issued (incident response); after root rotation, only Vault knows the privileged
password. Vault's documentation warns that after `rotate-root` the old password is no longer accessible,
and recommends a dedicated user for Vault rather than the real superuser.

**A lab finding worth remembering.** The first version of this test logged in from inside the
PostgreSQL pod and every password "worked": the image's `pg_hba.conf` trusts connections from
`127.0.0.1`. Only connections through the Service used `scram-sha-256`. Test credentials the way a
client really connects.

### External Secrets Operator: sync and rotation (measured)

ESO authenticated to Vault as ServiceAccount `eso-reader` (its own Vault role, audience `vault`) and
wrote the Kubernetes Secret `db-creds`, owned by the ExternalSecret, every 10 seconds. A pod read it
both as an environment variable and as a mounted file. After the value changed in Vault:

| Consumer | Saw the new value after |
|---|---|
| The Kubernetes Secret | 8 to 10 s (refreshInterval 10 s) |
| The mounted file in the running pod | 63 to 82 s (the kubelet's sync, as in C20) |
| The environment variable in the running pod | **never**: it keeps the value from container start |

So rotation with ESO is not finished when Vault changes: env-var consumers need a restart (a rollout
triggered by a checksum annotation or a reloader), and file consumers need to re-read the file. Plan
rotation as overlap: issue the new credential, let every consumer pick it up, then revoke the old one.

### ESO when things go wrong (measured and documentation)

| Event | ExternalSecret status | Kubernetes Secret |
|---|---|---|
| Vault refuses ESO (its role deleted) and the value changes | `SecretSyncedError: could not get secret data from provider` | **kept the last value**; the change did not arrive |
| Role restored | `SecretSynced` | updated to the new value |
| Key deleted in Vault | `SecretSyncedError` | **kept** (ESO's default `deletionPolicy` is `Retain`, per its docs) |
| ExternalSecret deleted | (gone) | **deleted** with it: the default `creationPolicy: Owner` sets an owner reference |
| A new pod that needs it | | `CreateContainerConfigError: secret "db-creds" not found` |

Failing static is a good default for availability, and it means a revoked upstream secret can live on in
the cluster: monitor `SecretSyncedError`. Deleting an ExternalSecret during a refactor deletes the Secret
and breaks the next pod start; choose `creationPolicy: Orphan` where that matters.

### SOPS with age (measured)

SOPS encrypts the *values* of a structured file with a random data key (AES-256-GCM), wraps that data key
for each recipient (here age keys), and stores a MAC over the whole tree. With
`encrypted_regex: ^(data|stringData)$` a Kubernetes Secret stays readable except its values:

```yaml
stringData:
    username: ENC[AES256_GCM,data:...,iv:...,tag:...,type:str]
    password: ENC[AES256_GCM,data:...,iv:...,tag:...,type:str]
sops:
    age:
        - recipient: age1pq1...      # one entry per recipient, each with the wrapped data key
    encrypted_regex: ^(data|stringData)$
    mac: ENC[AES256_GCM,data:...]
```

| Test | Result |
|---|---|
| age 1.4 `age-keygen` default | a **post-quantum hybrid** key (ML-KEM-768 + X25519), 1,960-character recipient; SOPS 3.13.3 used it without complaint (`-pq=false` gives a classic key) |
| Decrypt with a recipient's key (team, CI) | worked |
| Decrypt with any other key | failed: no key could decrypt the data key |
| Encrypt the same plain text twice | different ciphertext (random IVs): every re-encryption is a Git diff |
| Change an **unencrypted** field (`metadata.name`) | `MAC mismatch`: the MAC covers the whole file |
| Change one character of a ciphertext | decryption error |
| Remove the CI recipient, `sops updatekeys` | CI can no longer decrypt the new file, **but still decrypts the old copy** |
| Value ciphertext after `updatekeys` | **unchanged**: the same data key, re-wrapped for the remaining recipients |
| `sops rotate` | a new data key; value ciphertext changed |

The last three rows are the operational lesson. Git keeps every old version, and a removed recipient can
still decrypt all of them; `updatekeys` did not even change the data key, so whoever once held it can
read the "new" file too. Removing someone's access to SOPS secrets therefore means: `updatekeys`, then
`rotate` (new data key), **and rotate the secret values themselves** at their source.

### Blast radius and rotation (practice, from the measurements)

| Model | If the identity or key leaks | Rotation |
|---|---|---|
| Vault, dynamic credentials | One credential, until its lease ends; revocable at once, by prefix | Built in: short leases, renewal, `rotate-root` |
| Vault, static KV read at runtime | Whatever the policy allows, for the token's TTL | Change in Vault; consumers re-read |
| ESO into Kubernetes Secrets | Everything the ESO identity can read, plus every synced copy in etcd and in pods | Change upstream; Secret in a refresh interval; pods restart or re-read |
| SOPS in Git | Every file and **every historical version** encrypted to that recipient | `updatekeys`, `rotate`, then change the values at the source |

Rotation without downtime is the same pattern everywhere: two valid credentials overlap (Vault issues a
new one while the old lease runs; a database user gets a second password; a key provider supports two
keys), consumers move to the new one (file re-read or rolling restart), and only then is the old one
revoked.

## Hands-on

```bash
bash labs/06-supply-chain/run-f9.sh     # about 10 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps f9
```

Exercises:

1. Renew a database lease with `vault lease renew` until it reaches the role's `max_ttl` of 90 seconds.
   What happens at the limit?
2. Add a Reloader-style restart: put a checksum of `db-creds` into the Deployment's pod template and show
   the env var updating through a rollout.
3. Set `creationPolicy: Orphan` on the ExternalSecret and repeat the deletion test.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Vault login: `invalid audience` | Pod used its default token | Project a token with the role's audience |
| Vault login: `service account name not authorized` | Role bound to another SA or namespace | Fix the role binding, not the policy |
| App still uses the old password after rotation | Env var read at container start | Rolling restart, or read from a file |
| ExternalSecret `SecretSyncedError` but app works | ESO keeps the last value | Alert on the condition; fix ESO's access |
| Secret vanished, new pods fail | ExternalSecret deleted (owner reference) | `creationPolicy: Orphan`, or recreate |
| Ex-team-member can still read secrets | Old SOPS versions in Git; data key unchanged after `updatekeys` | `rotate`, then rotate the values at the source |
| Every password "works" in a test | Testing from inside the database pod (`trust` for 127.0.0.1) | Test over the network as clients do |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Vault agent or direct API (runtime pull) | No copy in etcd; dynamic secrets | Vault on the critical path; app or sidecar changes |
| ESO | Apps unchanged; many providers | Copies in etcd and pods; ESO identity is powerful |
| Secrets Store CSI driver | Files without an etcd copy | Mount-time dependency on the provider |
| SOPS in Git | GitOps-friendly; reviewable diffs of structure | Key distribution; history keeps old secrets; manual rotation |
| Plain Kubernetes Secrets + encryption at rest | Simple | No rotation story; RBAC on Secrets is the whole defence |

## Production and senior notes

- **Vault in production** is not dev mode: HA storage (integrated Raft), TLS, auto-unseal with a cloud
  KMS or HSM, audit devices, and short token TTLs. Treat Vault's availability as part of every
  dependent service's availability.
- **Least privilege per workload:** one Vault role per ServiceAccount, policies by path, audiences set.
- **ESO's identity is a crown jewel.** Scope each SecretStore to a namespace and a narrow Vault policy
  rather than one ClusterSecretStore that can read everything.
- **SOPS keys:** prefer KMS recipients with IAM over long-lived age keys on laptops; keep a break-glass key
  offline; rotate data keys on membership changes.
- **Monitor:** Vault lease counts and errors; ESO sync errors; who decrypted what (KMS audit logs).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Vault means the secret never touches the cluster." | With ESO it becomes a Kubernetes Secret in etcd and in pods. |
| "Rotating in Vault rotates the app's password." | The running pod's env var kept the old value (measured). |
| "Removing a SOPS recipient revokes their access." | They still decrypted the old version, and the data key was unchanged until `rotate` (measured). |
| "If Vault is unreachable, ESO-synced secrets disappear." | ESO kept the last value (measured). |
| "Dynamic secrets are just short passwords." | They are separate users per lease, revocable individually or by prefix (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A pod authenticates to Vault with a projected ServiceAccount token for Vault's audience; Vault checks
> it with TokenReview and maps the ServiceAccount and namespace to a role and policy. In a lab, the
> default token failed on audience, another ServiceAccount failed on the role, and the right identity
> was still denied outside its policy. Dynamic database credentials were dropped when their 45-second
> lease ended or at once on revocation, and after rotate-root only Vault knew the admin password. ESO
> syncs into Secrets: a rotation reached the Secret in 10 seconds and the mounted file in about a minute,
> but never the env var. With SOPS, removing a recipient left old Git versions readable and the data key
> unchanged, so I rotate the data key and the values themselves.

### Fundamental

**Q1. How does a pod authenticate to Vault?** It sends a ServiceAccount token (projected for Vault's
audience); Vault validates it with the TokenReview API and maps ServiceAccount and namespace to a role,
which grants policies and a token with a TTL.

**Q2. What is a dynamic secret?** A credential Vault creates on request with a lease, and deletes at
lease expiry or on revocation.

### Senior

**Q3. What is the blast radius of ESO, Vault-at-runtime and SOPS?** ESO: everything its identity can
read plus copies in etcd and pods. Vault at runtime: the policy, for the token TTL. SOPS: every file and
historical version encrypted to a leaked recipient key.

**Q4. How do you rotate a database password without downtime?** Overlap: create the new credential
while the old still works, move consumers (re-read files or rolling restart), verify, then revoke the
old. With Vault dynamic secrets, short leases do this continuously.

### Staff

**Q5. A SOPS age key from a departed engineer's laptop may be compromised. What do you do?** Treat every
secret ever encrypted to that key as exposed, including history: remove the recipient with `updatekeys`,
`rotate` data keys, rotate every affected secret at its source, move to KMS recipients with audit logs,
and check KMS or Git access logs for use.

## One-screen cheat sheet

| | |
|---|---|
| Vault login | projected token, `audience: vault`; role = SA + namespace; policy = paths |
| Dynamic DB | `vault read database/creds/ROLE`; `vault lease revoke [-prefix]`; `vault write -f database/rotate-root/NAME` |
| ESO | SecretStore + ExternalSecret; `refreshInterval`; defaults `creationPolicy: Owner`, `deletionPolicy: Retain` |
| Consumers | Secret ~10 s; file ~1 min; env var never (restart) |
| SOPS | `.sops.yaml` with `encrypted_regex`; `sops updatekeys`; `sops rotate`; MAC covers the whole file |
| Remove access | updatekeys + rotate + change the values at the source |

## Self-check

1. Why did the pod's default token fail to log in to Vault?
2. After a rotation in Vault, which consumers are already using the new value one minute later?
3. You removed a recipient from a SOPS file. What can they still read?

<details markdown="1"><summary>Answers</summary>

1. Its audience was the API server's; the Vault role required audience `vault`.
2. The Kubernetes Secret (after the refresh interval) and, within roughly a minute, the mounted file;
   environment variables only after the pod restarts.
3. Every older version in Git, and the new file's values too if they kept the old data key, because
   `updatekeys` re-wraps the same data key. Run `sops rotate` and rotate the values themselves.

</details>

## Sources

- Vault docs: Kubernetes auth method. <https://developer.hashicorp.com/vault/docs/auth/kubernetes>;
  Database secrets engine (root rotation). <https://developer.hashicorp.com/vault/docs/secrets/databases>;
  Leases. <https://developer.hashicorp.com/vault/docs/concepts/lease>; Dev server.
  <https://developer.hashicorp.com/vault/docs/concepts/dev-server>
- External Secrets Operator: ExternalSecret API. <https://external-secrets.io/latest/api/externalsecret/>;
  Lifecycle: creation and deletion policies. <https://external-secrets.io/latest/guides/ownership-deletion-policy/>
- SOPS documentation. <https://getsops.io/docs/>; command help from `sops` 3.13.3 (`updatekeys`, `rotate`).
- age 1.4.0 `age-keygen` help (post-quantum default, `-pq=false`).
- Handbook: [C20](../03-kubernetes/20-pod-security-secrets.md).
- Handbook lab: `labs/06-supply-chain/run-f9.sh` (Vault 2.2.2, PostgreSQL 18.7, ESO 2.15.0, SOPS 3.13.3,
  age 1.4.0, kind with Kubernetes 1.37.0; 2026-12-02).
