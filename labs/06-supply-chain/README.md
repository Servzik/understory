# Lab: from misconfigured code to a cluster that admits only signed images

**Status: tested.** Static part (`run-static.sh`): ran end to end with exit code 0 on 2026-11-17
(Git Bash on Windows 11; Checkov 3.4.5, Kyverno CLI 1.20.0, Cosign 3.1.4, Syft 1.55.0, Grype 0.121.3,
crane 0.22.1, Go 1.27.4). The OpenVEX comparison is skipped when Docker Hub is unreachable and was
verified by hand the same day. Cluster part (`cluster/setup.sh`): tested on 2026-11-17 on kind v0.33.0
(`kindest/node:v1.37.0`) with Docker Desktop 29.9.3 and Kyverno 1.20.0 (chart 3.10.0). The GitHub
Actions workflow (`ci/release.yaml`) is **untested**; see `LABS.md`.
**Time:** 1.5 hours static, 1.5 hours cluster. **Teaches:** Part F, chapter F8.
**Also:** E6 (`run-e6.sh`, 6 checks, 6/6 on its seventh and eighth runs on 2026-11-23; act 0.2.97, Tekton
Pipelines v1.18.0 on kind with `kindest/node:v1.37.0`, `registry:3`; about 4 minutes). See the E6 part below.
**Also:** E7 (`run-e7.sh`, 5 checks, 5/5 on its fifth and sixth runs on 2026-11-23; act 0.2.97 with
`actions/cache` v6.1.0, BuildKit v0.35.1 in a `docker-container` builder, `registry:3`; about 5 minutes). See
the E7 part below.
**Also:** F2 (`run-f2.sh`, runs 4 and 5 on 2026-12-02; Checkov 3.4.5, Trivy 0.76.2 and Conftest 0.71.1
pinned by digest, Terraform 1.17.1 with AWS provider 6.74.0 for offline plans; about 5 minutes). See the F2 part below.
**Also:** F3 (`run-f3.sh`, runs 1 and 2 on 2026-12-02; Kyverno 1.20.0, chart 3.10.0, kind with
`kindest/node:v1.37.0`; about 12 minutes). See the F3 part below.
**Also:** F4 (`run-f4.sh`, runs 2 and 3 on 2026-12-02; Kyverno 1.20.0, Gatekeeper 3.23.1, Kubernetes 1.37.0 on
kind; about 12 minutes). See the F4 part below.
**Also:** F5 (`run-f5.sh`, runs 1 and 2 on 2026-12-02; Syft 1.55.0, Grype 0.121.3, Trivy 0.76.2; about 6
minutes). See the F5 part below.
**Also:** F6 (`run-f6.sh`, runs 2 and 3 on 2026-12-02; Cosign 3.1.4 as a container image pinned by digest;
about 1.5 minutes). See the F6 part below.
**Also:** F7 (`run-f7.sh`, runs 1 and 2 on 2026-12-02; Cosign 3.1.4 image, Go 1.27.4 image, buildx 0.38.1 with
BuildKit 0.34.2; about 2 minutes). See the F7 part below.
**Also:** F9 (`run-f9.sh`, runs 1 and 2 on 2026-12-02; Vault 2.2.2 dev mode, PostgreSQL 18.7, ESO chart 2.15.0,
SOPS 3.13.3, age 1.4.0, kind with `kindest/node:v1.37.0`; about 10 minutes). See the F9 part below.
**Also:** F10 (`run-f10.sh`, runs 1 and 2 on 2026-12-02; Falco 0.45.2 modern eBPF, Tetragon 1.8.0, kube-bench
v0.17.0, kind on Docker Desktop's WSL2 kernel 6.18; about 8 minutes). See the F10 part below.

## Goal

Walk one artefact through every control in the chain and watch each control catch something:

1. **Checkov** finds misconfigured Terraform, Kubernetes YAML and a Dockerfile, including two gaps
   in the built-in rules that you close with custom policies.
2. **Kyverno** policies, tested in CI with `kyverno test`, block privileged, host-mounting,
   root-running, unbounded and unpinned pods.
3. An image is built, given an **SBOM** with Syft, and **scanned** with Grype.
4. It is **signed by digest** and given a signed **SBOM attestation** with Cosign.
5. A Kyverno **ImageValidatingPolicy** admits the signed image and rejects an unsigned image, an image
   signed with the wrong key, and a tag that was moved.

## Prerequisites

Static part (no Docker, any OS with bash): Python 3.10+ with `pip install checkov`, and `kyverno`,
`cosign`, `syft`, `grype`, `crane`, `go` and `curl` on `PATH`. Internet access to pull the distroless
base image and the Grype database.

Cluster part: everything above plus Docker, kind v0.33, kubectl and helm, about 4 GB of memory.

## Part A: static (tested)

```bash
make lab-supply-chain-static          # or: bash labs/06-supply-chain/run-static.sh
```

The script prints a banner per part and stops on the first unexpected result. Every check that
*should* fail is wrapped so that the script fails if it unexpectedly passes. Read the output with
the chapter open; the excerpts below are from the tested run.

### 1. Checkov

| Input | Built-in result | What it shows |
|---|---|---|
| `iac/terraform/main.tf` | 13 failed, 9 passed | SSH open to the world, mutable ECR tags, unencrypted bucket, and also "noise" checks such as cross-region replication that a team may reasonably decline |
| `iac/k8s/deployment.yaml` | 20 failed, 69 passed | Privileged, host network, `latest` tag, no probes, no limits |
| `iac/docker/Dockerfile` | 3 failed, 26 passed | `latest` base, no `USER`, no `HEALTHCHECK` |

Two things the built-in rules **missed**: the `hostPath: /` volume (the whole node filesystem) and
the `ARG API_TOKEN` build argument (secrets in build arguments end up in image history). The custom
policies in `iac/checkov-custom/` catch both:

```text
Check: CKV2_SHOP_1: "Workloads must not mount hostPath volumes"
	FAILED for resource: Pod.shop.cart.app-cart
Check: CKV_SHOP_2: "Do not pass secrets as build arguments; use a BuildKit secret mount"
```

Two findings from building them, both explained in chapter F8: Checkov evaluates a Deployment's pod
template as a synthetic `Pod` resource, so the YAML policy targets `Pod` and `spec.volumes`; and a
directory of Python checks needs an `__init__.py` or it is silently ignored.

Then: justified inline skips (`iac/terraform-skip/`) appear in the report with their reasons; a
baseline makes old findings pass while a newly added bucket fails with 7 findings; SARIF output is
written for a code-scanning UI.

### 2. Kyverno policy tests

```text
Test Summary: 18 tests passed and 0 tests failed
```

and `kyverno apply` shows the denial message per bad pod, for example:

```text
policy pod-security -> resource shop/Pod/bad-host failed:
1 - validation Sharing the host's network, PID or IPC namespace is not allowed.
```

`bad-host` also mounts `hostPath`, but only the first failing validation of a policy is reported.

### 3. Build, SBOM, scan

The image is built **without Docker**: `go build` for linux/amd64, a one-file layer tarball, then
`crane append` onto a digest-pinned distroless base and `crane mutate` to set the entrypoint and a
non-root user. It is pushed to a local registry served by `crane registry serve` on `localhost:5000`.

Syft lists 7 packages (Debian base packages, the Go standard library and the module itself) and
writes CycloneDX 1.7 and SPDX 2.3 SBOMs. Grype found nothing in this image on 2026-11-17, and six
Go standard-library findings on 2026-12-20, when Go 1.27.5 had fixed problems that the pinned 1.27.4 build still has:
the image did not change, the database did. The script prints the gate's verdict and goes on. It also scans
an end-of-life `alpine:3.14.0` to show real triage: 136 matches (12 critical, 70 high), only 48 with
a fix available, and `--fail-on high` exiting with code 2.

### 4. Sign, attest, verify

Signing uses a lab key pair and a **signing config with no transparency log**, so nothing from this
lab is published to the public Rekor log (`signing/no-tlog-signing-config.json`; Cosign v3 refuses
the older `--tlog-upload=false` when a signing config is in use). Then:

| Case | Result |
|---|---|
| Signed image, by digest | Verified; SBOM attestation verified |
| Unsigned image | `Error: no signatures found` (exit 10) |
| Wrong public key | `accepted signatures do not match threshold, Found: 0, Expected 1` (exit 1) |
| Tag `1.0.0` moved to the unsigned image | `no signatures found` by tag; the original digest still verifies |

`crane ls` then shows a tag `sha256-<digest>`: the lab registry does not implement the OCI referrers
API, so Cosign v3 used the referrers *tag schema* fallback.

### 5. Kyverno ImageValidatingPolicy against the registry

The Kyverno CLI evaluates the rendered policy (`out/verify-images-key.yaml`) against the real
registry:

```text
policy verify-cart-key -> resource shop/Pod/unsigned failed:
1 - verify-cart-key Image must be signed by the shop release key.; verification details: image "localhost:5000/shop/cart@sha256:ad51...", attestor "labkey": failed to verify cosign signatures: no signatures found
policy verify-cart-key -> resource shop/Pod/by-tag failed:
1 - verify-cart-key image localhost:5000/shop/cart:1.0.0 does not have a digest
pass: 1, fail: 2, warn: 0, error: 0, skip: 0
```

The by-tag pod fails because the CLI does not run the mutating step that, in a cluster, rewrites the
tag to a digest before verification.

### Break it (static)

1. **Attestation-only image.** Attest an image without signing it, then run `cosign verify` on it.
   Predict, then run. (Observed on 2026-11-17: it passes, and so does Kyverno's
   `verifyImageSignatures`. Chapter F8 explains why and what to do about it.)
2. **Broaden the identity.** In `cluster/verify-images-keyless.yaml`, change the subject regexp to
   `https://github.com/shop-example/.*` and list three workflows an attacker could use to get a
   certificate that matches.
3. **Strip the binary.** Grype warns that the Go binary has no function symbols. Rebuild without
   `-ldflags '-s -w'`, regenerate the SBOM, and compare.

## Part B: cluster (tested)

```bash
bash labs/06-supply-chain/run-static.sh        # keeps the registry on localhost:5000 running
bash labs/06-supply-chain/cluster/setup.sh
source labs/06-supply-chain/out/cluster-env
export MSYS_NO_PATHCONV=1                        # Git Bash on Windows only
```

Setup creates a kind cluster and a registry container `kind-registry` on the kind network (host port
5001) **with TLS**, using a certificate from a lab-only CA that containerd on each node and Kyverno
both trust. It installs Kyverno 1.20.0 with chart 3.10.0 (one admission replica, PolicyExceptions
enabled in the `kyverno` namespace, the lab CA passed through `global.caCertificates.data`),
re-signs the image there, and applies all four policies in **Audit** mode.

Why TLS: the first tested version used a plain-HTTP registry with Kyverno's `--allowInsecureRegistry`.
Tags resolved, but every image was denied with `no signatures found`, because the verifier still
fetched signature manifests over HTTPS (the admission controller's log said
`server gave HTTP response to HTTPS client`). That failure is now break-it exercise 5.

Two things you will see during setup, both expected: a warning that one admission replica is not
highly available, and possibly one `failed calling webhook "validate-policy.kyverno.svc" ...
connection refused` followed by a retry. Kyverno validates policies through its own webhook, and the
Deployment can report available a moment before that webhook accepts connections.

### Steps

1. **Audit first.** Create the six test pods and read the reports instead of denials:

    ```bash
    kubectl apply -f labs/06-supply-chain/policies/resources/pods.yaml
    kubectl get policyreports -n shop
    ```

    Tested: all six pods were created; each `bad-*` pod's report shows `FAIL 1` and `good` shows
    `PASS 4`, with the same messages as the CLI.

2. **Enforce.** Delete the pods, switch every policy to Deny and try again:

    ```bash
    kubectl -n shop delete pods --all
    for p in $(kubectl get validatingpolicies,imagevalidatingpolicies -o name); do
      kubectl patch "$p" --type merge -p '{"spec":{"validationActions":["Deny"]}}'
    done
    kubectl -n shop run bad --image=docker.io/library/nginx:latest
    kubectl apply -f labs/06-supply-chain/iac/k8s/deployment.yaml
    ```

    Tested output for the pod (the Deployment is refused the same way, through autogen):

    ```text
    Error from server: admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy
    pod-security failed: Containers must set runAsNonRoot to true, in the pod or the container
    securityContext.; Policy workload-hygiene failed: Every container needs CPU and memory requests and
    a memory limit.; Policy image-hygiene failed: Images must come from an approved registry
    (ghcr.io/shop-example/, kind-registry:5000/shop/). Rejected: docker.io/library/nginx:latest
    ```

3. **Signed, unsigned, by tag, moved tag.**

    ```bash
    pod() { kubectl -n shop run "$1" --image="$2" --overrides='{"spec":{"securityContext":{"runAsNonRoot":true},"containers":[{"name":"'"$1"'","image":"'"$2"'","readinessProbe":{"httpGet":{"path":"/readyz","port":8080}},"resources":{"requests":{"cpu":"50m","memory":"32Mi"},"limits":{"memory":"64Mi"}}}]}}'; }
    pod signed   "$SIGNED"
    pod unsigned "$UNSIGNED"
    pod bytag    "$BYTAG"
    kubectl -n shop get pod bytag -o jsonpath='{.spec.containers[0].image}'; echo
    crane tag --insecure localhost:5001/shop/cart:unsigned 1.0.0     # move the tag
    pod moved    "$BYTAG"
    ```

    Tested:

    | Pod | Result |
    |---|---|
    | `signed` | Admitted, Ready, logs `cart 1.0.0 listening on :8080` |
    | `unsigned` | Denied: `failed to verify cosign signatures: no signatures found` |
    | `bytag` | Admitted; stored image is `kind-registry:5000/shop/cart:1.0.0@sha256:360facef...` (digest pinned by the mutating webhook) |
    | `moved` | Denied: the tag now resolves to the unsigned digest |

4. **An exception.** Create a debug pod in `ops` with a netshoot image, apply the exception, try again,
   then try a different pod name:

    ```bash
    dbg() { kubectl -n ops run "$1" --image=nicolaka/netshoot:v0.9 --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000},"containers":[{"name":"x","image":"nicolaka/netshoot:v0.9","command":["sleep","3600"],"readinessProbe":{"exec":{"command":["true"]}},"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}}}]}}'; }
    dbg debug                                              # denied by image-hygiene
    kubectl apply -f labs/06-supply-chain/cluster/policy-exception.yaml
    dbg debug                                              # admitted
    dbg other                                              # still denied
    ```

    Tested exactly as commented.

### Break it (cluster)

1. **Kyverno unreachable.** Point Kyverno's Service at nothing, so the webhooks stay registered but
   cannot be called:

    ```bash
    kubectl -n kyverno patch svc kyverno-svc --type merge -p '{"spec":{"selector":{"lab.example/unreachable":"true"}}}'
    kubectl -n shop run t1 --image="$UNSIGNED"
    kubectl -n kube-system run t2 --image=registry.k8s.io/pause:3.10
    kubectl -n kyverno patch svc kyverno-svc --type json -p '[{"op":"remove","path":"/spec/selector/lab.example~1unreachable"}]'
    ```

    Tested: the `shop` pod was rejected with `failed calling webhook "ivpol.mutate.kyverno.svc-fail" ...
    connect: connection refused`; the `kube-system` pod was admitted (namespace exclusion). Note that
    the restore uses a JSON patch: a merge patch adds keys to the selector but does not remove them.

2. **Kyverno stopped gracefully.** Predict first, then:

    ```bash
    kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=0
    kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations | grep kyverno
    kubectl -n shop run t3 --image="$UNSIGNED"
    kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=1
    ```

    Tested: on shutdown the controller **removed its resource webhook configurations** (only the
    cleanup controller's two remained), and the **unsigned** pod was admitted. They came back when it
    restarted. Explain why this is not a contradiction of exercise 1, and what you would put in place
    so that all replicas never stop at once.

3. **Registry down.** `docker stop kind-registry`, then create a pod with `$SIGNED`.

    Tested: admitted immediately, because Kyverno caches verified images for 60 minutes by default
    (`--imageVerifyCacheTTLDuration`). Predict what happens with a digest Kyverno has never verified,
    and how long the cache should be in your organisation. `docker start kind-registry` afterwards.

4. **Lock yourself out, then recover (think it through; do not run on a shared cluster).** If the
   namespace exclusions were removed, what would happen to the Kyverno pods themselves after a node
   failure? How do you recover? (`kubectl delete validatingwebhookconfiguration,mutatingwebhookconfiguration`
   for Kyverno's configurations; it recreates them when healthy.)

5. **The insecure-registry trap.** Recreate the first tested setup: a plain-HTTP registry and
   `--set admissionController.container.extraArgs.allowInsecureRegistry=true` instead of the CA. Watch
   every image, signed or not, get denied with `no signatures found`, and find the real cause with
   `kubectl -n kyverno logs deploy/kyverno-admission-controller | grep 'skipping referrer'`.

### Teardown

```bash
bash labs/06-supply-chain/cluster/teardown.sh
kill "$(cat labs/06-supply-chain/out/registry.pid)"   # the static lab's registry, if the script started it
rm -rf labs/06-supply-chain/out
```

## What you should now be able to explain

- What each control can and cannot see: Checkov sees code, Kyverno sees API objects, Grype sees
  package versions, Cosign sees who signed which digest.
- Why policies are rolled out in Audit before Deny, and why they are tested with `kyverno test` in CI.
- Why you sign a digest and not a tag, and why admission rewrites tags to digests.
- What "keyless" means, what the certificate identity proves, and why the identity pattern must be
  narrow.
- What happens to the cluster when the policy engine is down, under fail-closed and fail-open.
- Why an image with only an attestation passed `cosign verify`, and how a policy should be written
  so that this does not matter.

## Part E6: CI/CD execution models and pipeline trust (`run-e6.sh`, runs 7 and 8)

```bash
go install github.com/nektos/act@v0.2.97   # once; the script looks for act on PATH or in ~/go/bin
bash labs/06-supply-chain/run-e6.sh
```

act runs the GitHub Actions workflows locally, one Docker container per job (`node:22-bookworm-slim`); it
imitates GitHub's runner, so its masking and timing results are act's. The script creates a Git repository
for the workflows, a bare "action" repository, a local registry (`e6-registry` on port 5002) and a kind
cluster `e6` with Tekton; it refuses to start if the cluster or registry exist, and removes both at the end.

| Section | Measured |
|---|---|
| 1. Job graph | three matrix shards started 0.54 to 0.56 s after `build` ended, within 0.01 to 0.02 s of each other; `deploy` 0.52 to 0.56 s after the last shard; whole workflow 4.69 to 4.71 s; the `build` output reached the shards; with shard 2 failing: act exit 1, `deploy` not run, the `if: always()` job printed `REPORT test result was failure`, shards 1 and 3 finished (act did not apply `fail-fast`) and act marked all three `test` jobs failed |
| 2. Injection | title through `env:` printed as text; the same title in `${{ }}` inside `run:` wrote `/tmp/pwned` with `INJECTED-uid-0` (act's container runs as root); job succeeded |
| 3. Masking | value `***`; base64 `czNjcjN0LUxhYi1WYWx1ZS00Mg==`, spaced, reversed and 6-character prefix in clear; base64 `***` after `::add-mask::` |
| 4. Moved tag | force-push of `v1` exit 0; by tag the new `env \| base64 -w0 > /tmp/exfil` line, by SHA the old line |
| 5. Digests | plain rebuilds: different indexes and amd64 manifests; `SOURCE_DATE_EPOCH` + `rewrite-timestamp`: amd64 `23462a245414...` both times, indexes different (provenance on); with `--provenance=false`: a single manifest `23462a245414...` both times; promoting that manifest: pull-tag-push kept it, `imagetools create` gave `81c2f38bd953...` (an index wrapping it); promoting an index: both kept its digest; a pushed tag moved, and `docker pull` of the old digest (removed locally first) exit 0 |
| 6. Tekton | ready 78 to 85 s after `kind create`; PipelineRuns 43.8 to 47.8 s (first) and 27.1 to 28.1 s; TaskRuns build 8 to 9 s (2 s of sleep), unit and lint 9 to 10 s (5 s) in parallel, publish 9 s (5 s); build pod scheduled 3 s after creation; init `prepare`, `place-scripts`; `step-compile` `-wait_file /tekton/downward/ready -post_file /tekton/run/0/out`, `step-digest` `-wait_file /tekton/run/0/out -post_file /tekton/run/1/out`, both started in the same second, the TaskRun recorded `digest` 2 s after `compile`; result in the termination message and `status.results`; one new affinity-assistant pod per PipelineRun |

What the earlier runs taught:

- **Runs 1 and 2:** with `MSYS_NO_PATHCONV=1` (needed for docker and kubectl), Windows-native `git` and
  `curl` could not use `/d/...` paths, so the work repository was never created and act silently used the
  handbook's own repository; the script now runs `git` and `curl` without that variable. Run 2 also
  repeated matrix lines from act's echo of the script.
- **Run 3:** the moved-tag check compared a truncated line; it now compares the whole `run:` line. A check
  that steps are really sequenced (2 s apart) was added.
- **Runs 4 and 5 passed; then a review.** Its findings, now in the script: the masking result is act's
  (GitHub's runner masks base64 too); `imagetools create` had only been tried on a single manifest (an
  index promotion added: both methods kept it); the "old digest still pulls" line only inspected the
  registry (now a real `docker pull`); only the first step container's arguments were checked (both now,
  with `-post_file`); the affinity-assistant count included the previous run's pod; the report check
  matched act's echo of the command rather than the job's output; act's lack of `fail-fast` is now stated.
  Run 6 passed with these.

## Part E7: runners, caches and registry retention (`run-e7.sh`, runs 5 and 6)

```bash
go install github.com/nektos/act@v0.2.97   # once
bash labs/06-supply-chain/run-e7.sh         # KEEP=1 keeps the registry and the builder
```

Containers stand in for runners: a persistent runner is one long-lived `node:22-bookworm-slim` container
that runs every job with `docker exec` (as root, with no orphan-process cleanup; GitHub's runner kills
processes carrying the job's `RUNNER_TRACKING_ID`); ephemeral runners are a new container per job. act runs
`actions/cache` (pinned by SHA to v6.1.0, with `actions/checkout` v7.0.1) against its own cache server,
which imitates GitHub's. BuildKit runs in a dedicated builder `e7-builder` (`docker-container` driver, host
network) so its cache can be emptied without touching Docker Desktop's. The script creates the builder,
registries `e7-registry` (port 5003, volume `e7-regdata`) and `e7-registry-nodel` (port 5005, deletes
disabled), runner containers `e7-runner` and `e7-runner2`, `e7-joba`, and a web server `e7-web` (port
5004); it refuses to start if any exist and removes them all at the end.

| Section | Measured (runs 5 and 6) |
|---|---|
| 1. Runners | persistent: job B read job A's file, resolved `node` to job A's wrapper `/usr/local/sbin/node` (which logged the token argument), and job A's loop took job B's token from both `/proc/PID/environ` and `/proc/PID/cmdline`; after `rm -rf /tmp/work`, job C's token was taken the same way; job A as uid 1000 and job B as uid 1001: the file and the loop remained, the wrapper could not be written, the environment was unreadable, the command line still gave the token; ephemeral: none of these; container overhead (median of 5): new container 526 to 564 ms, exec 281 to 352 ms; a `docker:29-cli` job with the Docker socket read another container's `DEPLOY_TOKEN` and listed the host's 6 running containers |
| 2. `actions/cache` (act) | key on `package.json`: run 2 hit exactly (`cache-hit=true`) and used `lib 1.0` after the lock file moved to 2.0, and the post step did not save; key on the lock file with `restore-keys`: run 2 restored the old entry (`cache-hit=false`), installed 2.0, saved a new key; run 3 hit it exactly; a miss left `cache-hit` empty, as the action's README documents |
| 3. Layer cache | after a source change: `COPY .` before the install step 5.16 to 5.22 s (install ran 4.1 s), dependency file first 0.99 to 1.14 s (install cached); the server changed from 1.0 to 1.1: cached `RUN wget` 1.0, `ADD` of the URL 1.1, `--no-cache-filter fetch` 1.1; `ARG BUILD_ID` 1 to 2 above an unrelated `RUN`: ran (2.1 s), below it: cached; a secret mount's value from 4 to 10 bytes: cached, the image still recorded 4 |
| 4. Registry cache | (the install step writes a nonce) cold with export 8.1 to 8.6 s (min), 8.1 to 8.2 s (max); builder emptied, source unchanged: min 2.2 to 2.4 s and max 2.0 to 2.1 s, both with the cold build's nonce; builder emptied, source changed: min 7.7 to 7.8 s, install ran, new nonce; max 2.0 to 2.1 s, install layer imported, the cold nonce; no import 7.6 to 7.7 s; cache sizes 1 blob of 0.1 kB (min) and 6 blobs of 2,212 kB (max); a cache mount: empty, then `run-1` in the same builder, then empty after prune and a `mode=max` import |
| 5. Registry GC | `PUT` of v1's manifest as `prod` 201; `DELETE` of a tag 202 (only the tag removed; the manifest still pullable by digest); `DELETE` of v1's digest 202 removed `v1` and `prod`; blobs unchanged until `garbage-collect` (3 blobs, 12,172 to 7,264 kB); an overwritten tag kept the old manifest through a default collection and lost it to `--delete-untagged` (19,100 to 19,104 kB to 9,284 to 9,288 kB), while a two-platform index and its 4 children stayed; the tagged BuildKit cache still imported (same nonce); with deletes disabled: 405 `UNSUPPORTED` |

What the earlier runs taught:

- **Run 1:** two script bugs and a parser fix. The count of job A's background processes matched the `grep`
  that counted them (now `[w]hile true`); the Dockerfile path for `-f` was a POSIX path that Docker for
  Windows could not resolve (now converted with `cygpath`); a layer imported from a registry cache printed
  `extracting` and `DONE`, not `CACHED`, so the parser reported it as run.
- **Runs 2 and 3 passed; then a review.** Its findings, now in the script: "imported" was inferred from any
  blob line under a step, which a step that really ran on lazily pulled parents could also show (the install
  step now writes a nonce, compared with the cold build's, and "imported" needs a step under 1 s); a broken
  `mode=min` import would have looked the same as `min` not caching the stage (a control with an unchanged
  source added); the runner test ran as one user with nothing between jobs (a wiped workspace, separate uids
  and a command-line read added); "listed every container" was `docker ps` without `-a` (now "running");
  build exit codes were ignored and a failed export could leave an old file in place (now checked, outputs
  removed first); the cleanup removed every `act-` container on the host (now only this lab's). Also added:
  build arguments, secrets, `ADD` of a URL, cache mounts, a multi-platform index, a registry with deletes
  disabled.
- **Run 4:** exporting a whole busybox filesystem with `-o type=local` to a Windows folder failed on its
  symlinks (`symlinkat lib lib64: A required privilege is not held by the client`), so the exported stages
  are now `FROM scratch` with only the needed file; and a third build of an `ADD` of the URL failed with
  `invalid not-modified ETag` (busybox's web server answered the conditional request with 304 and no ETag),
  so `ADD` now has its own Dockerfile built only before and after the change.
- **Separate check:** the two-platform index's 4 children were 2 platform manifests and 2 provenance
  attestation manifests (a one-off push with the same builder setup, not part of the script).
- **Also found:** the E6 script and `cluster/teardown.sh` removed their registry containers without `-v`,
  leaving one anonymous volume per run; both now use `docker rm -fv`, and the E6 and E7 scripts remove act's
  per-job volumes and containers for their own workflows only.

## Part F2: what a static IaC scan can see (`run-f2.sh`)

```bash
bash labs/06-supply-chain/run-f2.sh
```

Eleven Terraform directories in `f2/cases/` each open SSH (port 22) to `0.0.0.0/0` in a different way.
The script scans them with Checkov and Trivy, plans the ones Checkov missed with fake credentials (plan
only, never apply) and scans the plan JSON, measures `--hard-fail-on` and `--soft-fail-on`, shows a
suppression without a reason and a lint that refuses it (`f2/lint-skips.sh`), and runs a Rego hostPath
rule with unit tests (`f2/rego/`). It stops on the first result that differs from chapter F2's table.

Two things to know: the AWS provider (about 180 MB) is downloaded once over IPv4 into
`out/tf-mirror/` and checked against HashiCorp's `SHA256SUMS`; and Checkov's external-module download
is retried up to 25 times because a failed download only logs a warning and scans nothing.

## Part F3: Kyverno admission control (`run-f3.sh`)

```bash
bash labs/06-supply-chain/run-f3.sh          # KEEP=1 keeps the cluster f3
```

A fresh kind cluster `f3` with Kyverno 1.20.0 (exceptions enabled only in the `kyverno` namespace).
Manifests are in `f3/manifests/`. The script rolls a requests policy from Audit to Warn to Deny and
shows what Deny does to an existing violator; tests exceptions in the right and wrong namespace and
with `expiresAt`; shows 1.20 refusing and not enforcing a legacy `ClusterPolicy`; runs a
MutatingPolicy, a GeneratingPolicy (synchronize on and off) and a DeletingPolicy (first without the
RBAC it needs); compares a generated ValidatingAdmissionPolicy with webhook policies while Kyverno's
admission controller is scaled to zero; and times Kyverno recreating deleted webhook configurations.
Helm uses a private repository config in `out/` so a stale entry in your own Helm config cannot break
the install.

## Part F4: three admission engines side by side (`run-f4.sh`)

```bash
bash labs/06-supply-chain/run-f4.sh          # KEEP=1 keeps the cluster f4
```

One rule (containers must request CPU and memory) as a Kyverno `ValidatingPolicy`, a Gatekeeper Rego
template, a Gatekeeper CEL template and a native `ValidatingAdmissionPolicy`, each bound to its own
namespace; the same default as a Kyverno `MutatingPolicy`, Gatekeeper `Assign` mutators and a native
`MutatingAdmissionPolicy`. The script reads each engine's webhook defaults, audits pods that existed
before the policies, scales each engine to zero, and reads per-webhook and per-policy admission latency
from the API server's `/metrics` (`f4/admission_metrics.py`). Manifests are in `f4/manifests/`.

## Part F5: SBOM coverage, scanner disagreement and VEX (`run-f5.sh`)

```bash
bash labs/06-supply-chain/run-f5.sh
```

Builds `f5-pip` (Python 3.9.0 base, `requests` 2.19.1 by pip) and `f5-vendored` (the same code without
`dist-info`) from `f5/pip` and `f5/vendored`; writes Syft SBOMs in three formats; scans both images and
`alpine:3.14.0` with Grype and Trivy and compares them (`f5/compare.py`); scans Syft's and Trivy's SBOMs
of one image with Grype; prints gate counts; and runs one OpenVEX statement through both scanners in
several identifier forms (`f5/make_vex.py`, `f5/alpine-both-scanners.openvex.json`). Counts change as
the databases update, so it asserts relations only.

## Part F6: Sigstore taken apart (`run-f6.sh`)

```bash
bash labs/06-supply-chain/run-f6.sh
```

No identity of our own is needed: the script verifies the keyless signatures Sigstore's release
pipeline put on `ghcr.io/sigstore/cosign/cosign:v3.1.4` and on that release's `cosign_checksums.txt`.
It lists the two signature referrers, decodes the Fulcio certificate with openssl, runs `verify` and
`verify-blob` with right, wrong and wildcard identities and a tampered file, verifies offline with a
cached TUF root and with an explicit `trusted_root.json`, checks the Rekor inclusion proof and
checkpoint signature by hand (`f6/rekor_proof.py`) and a consistency proof against today's log
(`f6/rekor_consistency.py`).

## Part F7: provenance and reproducible builds (`run-f7.sh`)

```bash
bash labs/06-supply-chain/run-f7.sh
```

Downloads npm's attestations and tarball for `sigstore@5.0.1`, decodes the in-toto statements and the
SLSA provenance (`f7/provenance.py`), checks the subject digest against the tarball, and verifies the
provenance with Cosign under several identity and certificate-field pins. Then builds `app/` with Go in
two directories with and without `-trimpath`, and a one-file image from `f7/image/` with BuildKit with
and without cache, `SOURCE_DATE_EPOCH` and `rewrite-timestamp`, comparing digests.

## Part F9: secrets with Vault, ESO and SOPS (`run-f9.sh`)

```bash
bash labs/06-supply-chain/run-f9.sh          # KEEP=1 keeps the cluster f9
```

A kind cluster `f9` with Vault in **dev mode** (root token `root`; lab only), PostgreSQL and External
Secrets Operator (`f9/manifests/`). The script tests Vault's Kubernetes auth from two client pods
(`f9/login.sh`), issues, expires and revokes dynamic PostgreSQL users and rotates the root credential,
syncs a Vault secret with ESO and times the Secret, a mounted file and an env var after a rotation, breaks
ESO's access and deletes the key and the ExternalSecret, and runs SOPS with age in a container
(`f9/sops-lab.sh`): recipients, tampering, `updatekeys` and `rotate`. SOPS is checked against its
release checksums file; the age archive's SHA-256 is printed.

## Part F10: runtime security (`run-f10.sh`)

```bash
bash labs/06-supply-chain/run-f10.sh         # KEEP=1 keeps the cluster f10
```

Needs a kernel with BTF (`/sys/kernel/btf/vmlinux`; Docker Desktop's WSL2 kernel 6.18 has it). Installs
Falco (modern eBPF probe) and Tetragon on kind cluster `f10`, triggers five Falco default rules from a pod,
kills reads of `/etc/shadow` in one namespace with a Tetragon `TracingPolicyNamespaced`
(`f10/manifests/kill-shadow-read.yaml`), compares Pod Security "restricted" pods with and without a
read-only root filesystem, quarantines a pod with a NetworkPolicy, and runs kube-bench's Job.
