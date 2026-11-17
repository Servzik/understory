# Lab: from misconfigured code to a cluster that admits only signed images

**Status.** Static part: **tested**. `run-static.sh` ran end to end with exit code 0 on
2026-11-17 (Windows 11, Git Bash; Checkov 3.4.5, Kyverno CLI 1.20.0, Cosign 3.1.4, Syft 1.55.0,
Grype 0.121.3, crane 0.22.1, Go 1.27.4). The VEX comparison was skipped in that run because Docker
Hub was unreachable, and was verified by hand the same day. Cluster part (`cluster/setup.sh`) and the
GitHub Actions workflow (`ci/release.yaml`): **untested**; see `LABS.md`.
**Time:** 1.5 hours static, 1.5 hours cluster. **Teaches:** Part F, chapter F8.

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
writes CycloneDX 1.7 and SPDX 2.3 SBOMs. Grype finds nothing in this image, so the script also scans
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

## Part B: cluster (untested)

```bash
bash labs/06-supply-chain/run-static.sh        # keeps the registry on localhost:5000 running
bash labs/06-supply-chain/cluster/setup.sh
source labs/06-supply-chain/out/cluster-env
```

Setup creates a kind cluster, a plain-HTTP registry container `kind-registry` on the kind network
(host port 5001), installs Kyverno 1.20.0 with chart 3.10.0 (one admission replica,
`allowInsecureRegistry` on because the lab registry has no TLS, PolicyExceptions enabled in the
`kyverno` namespace), re-signs the image there, and applies all four policies in **Audit** mode.

### Steps

1. **Audit first.** Create the bad pods and read the reports instead of denials:

    ```bash
    kubectl apply -f labs/06-supply-chain/policies/resources/pods.yaml || true
    kubectl get policyreports -A
    kubectl -n shop get policyreport -o yaml | grep -E 'policy:|result:|message:' | head -40
    ```

2. **Enforce.** Switch every policy to Deny and try again:

    ```bash
    for p in $(kubectl get validatingpolicies,imagevalidatingpolicies -o name); do
      kubectl patch "$p" --type merge -p '{"spec":{"validationActions":["Deny"]}}'
    done
    kubectl -n shop run bad --image=docker.io/library/nginx:latest
    ```

    Expected (illustrative, format from the Kyverno docs): an error beginning
    `admission webhook "vpol.validate.kyverno.svc-fail" denied the request:` followed by the policy
    name and message.

3. **Signed, unsigned, by tag, moved tag.**

    ```bash
    pod() { kubectl -n shop run "$1" --image="$2" --overrides='{"spec":{"securityContext":{"runAsNonRoot":true},"containers":[{"name":"'"$1"'","image":"'"$2"'","readinessProbe":{"httpGet":{"path":"/readyz","port":8080}},"resources":{"requests":{"cpu":"50m","memory":"32Mi"},"limits":{"memory":"64Mi"}}}]}}'; }
    pod signed   "$SIGNED"      # admitted
    pod unsigned "$UNSIGNED"    # denied: no signatures found
    pod bytag    "$BYTAG"       # admitted, and look at the image field afterwards:
    kubectl -n shop get pod bytag -o jsonpath='{.spec.containers[0].image}'; echo   # rewritten to @sha256:...
    crane tag --insecure "localhost:5001/shop/cart:unsigned" 1.0.0                   # move the tag
    pod moved    "$BYTAG"       # denied: the tag now resolves to an unsigned digest
    ```

4. **An exception.** Apply `cluster/policy-exception.yaml`, then create `ops/debug` with a netshoot
   image: allowed. Create `ops/other` with the same image: denied.

### Break it (cluster)

1. **Kyverno down, fail closed.** `kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=0`,
   then create a pod in `shop` and one in `kube-system`. Predict both results. Explain why the second
   is allowed (namespace exclusion) and what would happen to the cluster if it were not.
2. **Lock yourself out, then recover.** With the controller still at zero, try to scale it back
   with a policy that also matched the `kyverno` namespace. Explain why the default exclusion of the
   Kyverno namespace exists, and how to recover by deleting the webhook configurations
   (`kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations | grep kyverno`).
3. **Registry unreachable.** `docker stop kind-registry`, create a pod with `$SIGNED`. What fails
   first, admission or the image pull, and with which message?
4. **Webhook timeout.** Lower `spec.webhookConfiguration.timeoutSeconds` on the image policy to 1
   and add network latency to the registry (`tc` in the registry container). What does the user see
   with `failurePolicy: Fail`, and what would they see with `Ignore`?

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
