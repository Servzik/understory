# C1 Container images: OCI spec, layers and overlayfs

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A4](../01-foundations/04-cgroups-namespaces.md) (namespaces),
[A7](../01-foundations/07-filesystems-io.md) (inodes, page cache).

**Progress**

- [ ] I can describe an image as index, manifest, config and layer blobs addressed by digest
- [ ] I can explain why a deleted file still costs space, and how overlayfs shows a container its files
- [ ] I can say why production references images by digest, and what signing a digest protects
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Every Kubernetes pod starts by pulling an image, and many incidents and security questions come down to
what an image really is: a tag that silently changed, a 2 GB image from a file "deleted" in a later
step, a node disk full of layers, a database slowed by copy-on-write, a signature that does not cover what
runs. Interviews use images to test whether you understand content addressing, the base of supply-chain
security ([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)) and of every registry and
cache.

## Mental model

An image is not a file; it is a small tree of JSON documents and tarballs, each stored as a **blob** named
by the SHA-256 of its bytes (its **digest**):

```text
  index (optional; platform images + attestations)  sha256:a7db...  "which manifest for linux/amd64?"
    └─ manifest                                     sha256:66a6...  "this config, these layers, in order"
         ├─ config                                  sha256:30ec...  env, entrypoint, user, diff_ids, history
         └─ layers: tar.gz, tar.gz, ...             sha256:68fe...  file-system changes, bottom to top
```

Because each document names its children by digest, the digest of the top document pins every byte
below it. A **tag** (`busybox:1.37.0`) is just a movable name for one of those digests. At run time the
runtime unpacks layers once, stacks them read-only with **overlayfs**, and adds a thin writable layer per
container.

The lab exports images with `docker save` (Docker 29.9.3 with the containerd image store, which writes
the standard OCI layout), checks every digest with Python, pushes to a local `registry:3`, and mounts
overlayfs by hand in a privileged container. All outputs are from the tested run.

## How it actually works

### Blobs, digests and the chain from index to layer

```text
  index sha256:a7dbc319b143... (9535 bytes, hash ok: True): 17 entries, 9 platform images (linux/amd64, linux/arm/v5, linux/arm/v6, linux/arm/v7, linux/arm64/v8, linux/386, linux/ppc64le, linux/riscv64, linux/s390x) and 8 attestation manifests
    blobs present locally for 2 of them (linux/amd64, attestation for sha256:66a6306db78b...); following linux/amd64
    manifest sha256:66a6306db78b... (610 bytes, hash ok: True)
      config sha256:30ecbe150909... (459 bytes, hash ok: True): os linux, arch amd64, Cmd ['sh']
      layer 0: sha256:68fe9bff2ad4...   2211514 bytes compressed (hash ok: True); uncompressed 4659200 bytes, sha256 matches diff_id sha256:5a9bfd996c6d...: True
    history: 1 entries, 0 without a layer
  digest mismatches: 0
```

- The **index** (`application/vnd.oci.image.index.v1+json`; Docker's older name is "manifest list") lists
  image manifests for platforms, and may list other artifacts. `busybox:1.37.0` has 17 entries: 9 platform
  images and 8 **attestation manifests** (platform `unknown/unknown`, holding build provenance and SBOMs
  attached by BuildKit; each names its image manifest in the `vnd.docker.reference.digest` annotation,
  and `linux/arm/v6` has none). A client picks its platform's entry: the export held only the amd64
  manifest and its attestation manifest, and only the image manifest's layers.
- The **manifest** lists the config and the layers with media type, digest and size.
- The **config** holds what `docker inspect` shows: environment, entrypoint and command, user, working
  directory, the build history, and `rootfs.diff_ids`.
- Each **layer** is a tar archive of file-system changes, usually gzip-compressed (the spec requires
  support for plain tar and gzip, and recommends zstd).
  Its digest is of the compressed bytes; its **diff_id** in the config is of the uncompressed tar
  (2,211,514 bytes compressed, 4,659,200 uncompressed here). The same content compressed differently gets a
  different layer digest but the same diff_id.

Every blob's SHA-256 equalled its file name: that is the whole integrity model. A registry, cache or node
can verify anything it receives against the digest it asked for. Change one byte of a layer, and its
digest changes, so the manifest changes, so the manifest's digest changes. That is why you **sign a
digest, not a tag**, and why `image: registry/app@sha256:...` in a pod spec runs exactly what was tested.
`docker image ls` shows an ID: with the containerd image store it is the digest of what the image record
points to, the index if there is one (`a7dbc319b143...` here) or else the manifest; with Docker's classic
store it was the config digest.

### Tags move, digests do not

```text
  first push of demo:v1:  sha256:416d441ca6b8ec74fb15e85588ba1d3790fb43b7d8d138f4c64bf8d23f17cb97
  second push of demo:v1: sha256:80ac5ab14c3a68706329d2d96d491c9898d958ea9e2a405a5dd1ab2137f1dfe1
  demo:v1 now resolves to sha256:80ac5ab14c3a68706329d2d96d491c9898d958ea9e2a405a5dd1ab2137f1dfe1
  pull by the first digest: localhost:5055/demo@sha256:416d441ca6b8ec74fb15e85588ba1d3790fb43b7d8d138f4c64bf8d23f17cb97
```

Two different images were pushed under the same tag. The registry simply moved the tag; anyone pulling
`demo:v1` afterwards got different content, and the first image was still reachable by its digest.
Registries can enforce immutable tags (Amazon ECR's tag immutability, Harbor's immutable tag rules), but
the robust answer is to deploy by digest and let tags stay human-friendly. In Kubernetes, a mutable tag lets
two pods of one Deployment run different images: with `IfNotPresent`, nodes that cached the tag at
different times keep different versions; with `imagePullPolicy: Always`, the kubelet asks the runtime to
pull on every container start, and the runtime resolves the tag again. A digest cannot drift.

The registry protocol is a simple HTTP API, normally over TLS with a bearer-token step after a `401`:
`GET /v2/<name>/manifests/<tag-or-digest>` with `Accept` headers for
the media types the client understands, then `GET /v2/<name>/blobs/<digest>` for each config and layer
the node does not already have; the manifest's digest comes back in the `Docker-Content-Digest` header.
Content addressing makes caching trivial: a blob with a given digest
never changes.

### Layers: why deleting a file does not shrink the image

```text
  delete-later: 3 layers, 23189764 bytes of compressed layers
      layer 0: sha256:68fe9bff2ad4...   2211514 bytes compressed
      layer 1: sha256:360840b7b8c5...  20978173 bytes compressed
      layer 2: sha256:e5fc68998cee...        77 bytes compressed
  same-step: 2 layers, 2211622 bytes of compressed layers
      layer 0: sha256:68fe9bff2ad4...   2211514 bytes compressed
      layer 1: sha256:af0f879128a5...       108 bytes compressed
  contents of delete-later's last layer: .wh.big.bin (0 bytes)
```

(Layer lines shortened.) Each `RUN`, `COPY` and `ADD` produces a layer containing only what changed. The
first image wrote 20 MiB of random data in one step and deleted it in the next: the 20 MiB stayed in layer
1, and layer 2 only added a **whiteout**, an empty file named `.wh.big.bin` that tells the runtime to hide
`big.bin` from the layers below. A directory whose old contents must all be hidden gets an **opaque**
marker (`.wh..wh..opq`). Creating and deleting in the same step left nothing behind (a 108-byte layer
with only directory entries, judging by its size). So:

- Clean up in the step that made the mess (`apt-get install ... && rm -rf /var/lib/apt/lists/*`).
- Never "remove" a secret in a later layer: it is still in the earlier layer, readable by anyone who can
  pull the image. Use BuildKit secret mounts (`RUN --mount=type=secret`; C3 covers builds).
- Multi-stage builds copy only the final artifacts into a fresh image, which keeps intermediate files
  out of the final image. Secrets still need secret mounts: a builder stage keeps them in the build cache
  (and in an exported cache), and a careless `COPY --from` can carry them over.

All three images shared layer 0 by digest (`sha256:68fe...`). A node or registry stores it once and pulls
it once, which is why a common base image across services saves disk and pull time.

### overlayfs: how a container sees one file system

```text
  mounted: overlay /ov/merged overlay rw,relatime,lowerdir=/ov/lower,upperdir=/ov/upper,workdir=/ov/work,uuid=on
  before any write: upper holds 0 entries
  after appending 2 bytes to the 10 MiB lower file: upper/data/big.bin is 10485762 bytes, lower/data/big.bin still 10485760
  after rm etc/app.conf in merged: upper has character special file, device 0:0; lower still has it: from the image
  merged view: 0 files in etc
  after replacing the data directory: merged/data has [only.txt ], upper/data opaque xattr = y
  lower/data still has [big.bin keep.txt ]
```

overlayfs merges read-only **lower** directories (the unpacked image layers, topmost first) with one
writable **upper** directory into a **merged** view, using a **work** directory for atomic operations.
Reads come from the topmost layer that has the file. Writes go to upper:

- **Copy-up.** Opening a lower file for writing, or changing its metadata (`chmod`, `chown`, extended
  attributes), copies the **whole file** to upper, even for a 2-byte append: 10 MiB moved. (The
  `metacopy` mount option, off by default and not enabled by Docker, copies only metadata for metadata
  changes.) After that, I/O goes to the real file in upper with little overhead. Large files modified in
  place inside a container (databases, logs written into the image's directories) pay the copy latency and
  space once per file, and their data disappears with the container. Data that changes belongs on a
  **volume**, which bypasses overlayfs.
- **Whiteouts.** Deleting a lower file creates a character device with device number 0:0 in upper; the
  lower file is untouched. This is the kernel's form of the `.wh.` files in image layers.
- **Opaque directories.** Replacing a directory marks it with the `trusted.overlay.opaque=y` extended
  attribute (`user.overlay.opaque` on unprivileged mounts with `userxattr`), so nothing below shows
  through.

```text
  docker diff:
    C /tmp
    A /tmp/new.txt
    C /bin
    D /bin/vi
  overlay lowerdirs of the root: 4 for delete-later (3 image layers), 2 for busybox (1 image layer)
```

A running container is exactly this: its image's layers as lower directories, plus one: Docker's
**init layer**, with placeholders for files and mount points it manages (`/etc/hosts`, `/etc/hostname`,
`/etc/resolv.conf`, `/.dockerenv`, `/dev/console` and similar), and its own upper directory. `docker diff` lists what is in that upper layer: added, changed, deleted.
It disappears with the container unless committed, which is why containers should be treated as
disposable and state kept in volumes.

On a node, unpacked layers live under the runtime's snapshotter directory (for containerd,
`/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/`; Docker Desktop uses its own path). The
kubelet's image garbage collection removes unused images when disk usage passes its high threshold (85%
by default) down to the low threshold (80%).

### Pulling at scale

A pull is: resolve tag to digest, fetch the index and manifest, then fetch only the missing blobs, in
parallel, and unpack them. Layers already present are skipped. Large fleets add a pull-through cache or
registry mirror close to the nodes, peer-to-peer distribution (Spegel, Dragonfly), pre-pulling of large
images, and **lazy pulling** (eStargz, SOCI), which starts a container before all layer data is
downloaded by fetching file contents on demand.

## Hands-on

```bash
bash labs/04-containers/run-c1.sh      # about 1 minute; builds handbook-containers-lab:1 once
```

Commands to know:

```bash
docker buildx imagetools inspect busybox:1.37.0          # index and platforms
docker buildx imagetools inspect --raw busybox:1.37.0    # the exact JSON whose SHA-256 is the digest
crane manifest busybox:1.37.0; crane digest busybox:1.37.0   # the same with crane
docker save IMAGE -o img.tar && tar tf img.tar           # OCI layout: index.json, blobs/sha256/...
docker inspect IMAGE --format '{{json .RootFS}}'          # diff_ids
docker history IMAGE; docker diff CONTAINER
skopeo copy --all --preserve-digests docker://SRC docker://DST   # all platforms; fail rather than change a digest
```

Break-it exercises (predict first; the [lab page](../labs/containers.md) lists the files):

1. Edit one byte of the config blob in the exported layout and rerun `c1-oci.py`. What fails?
2. Add `COPY` of a secret file and a later `RUN rm` of it. Can you recover the secret from the export?
3. In the overlay script, `chmod` a lower file instead of appending. How big is the copy-up (without
   `metacopy`, which is off by default)?
4. Push a third image under `demo:v1` and pull both older digests.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Two pods of one Deployment behave differently | Mutable tag; nodes resolved or cached it at different times (any pull policy; `Always` re-resolves on every start) | Different `imageID` in pod status | Deploy by digest; immutable tags |
| Image much bigger than its contents | Files deleted in a later layer | `docker history`, layer sizes | Clean up in the same step; multi-stage builds |
| Secret found in a public image | It was in an earlier layer | Export and list layers | Rotate it; BuildKit secret mounts |
| Database slow in a container, upper dir huge | Copy-up and overlay writes | `docker diff`, disk usage of the container | Volume for data |
| `exec format error` | Wrong platform's image | `docker image inspect --format '{{.Architecture}}'` | Multi-platform index; build for the node's architecture |
| `manifest unknown` | Tag or digest not in that repository | Registry API 404 | Check the reference; replication to the mirror |
| Node `DiskPressure`, pods evicted | Images and container layers fill the disk | `crictl images`, kubelet GC logs | Smaller images, GC thresholds, a larger disk |
| Slow pod starts after scaling | Pulling large images on many new nodes | `Pulling` events with long durations | Mirror or cache, pre-pull, smaller images, lazy pulling |

## Trade-offs and alternatives

- **Tags or digests in deployments.** Tags are readable and easy to bump; digests are exact and needed for
  signature verification. Default: digests in what runs (CI writes them; Renovate or Argo CD Image Updater
  can resolve and pin them, Kustomize can set them), tags for humans.
- **Many small layers or few large ones.** Layers shared across images save storage and pulls; frequently
  changing content in its own top layer keeps rebuilds and pulls small. Default: stable things (OS,
  dependencies) low, application code on top.
- **gzip or zstd.** zstd decompresses faster and compresses better, but older clients cannot read it.
  Default: gzip unless every consumer supports zstd.
- **overlayfs or a volume for data.** overlay is fine for the read-mostly image; anything written heavily
  goes to a volume.

## Production concerns

- **Pin by digest and verify signatures** at admission ([F8](../06-devsecops-supply-chain/08-signed-image-admission.md)).
- **Registry availability** is a dependency of every pod start and node replacement: mirrors or caches
  close to clusters, and pull rate limits of public registries (Docker Hub) avoided with a cache.
- **Image size and base images**: fewer bytes means faster scaling and fewer vulnerabilities; shared bases
  pay off only if they are actually shared.
- **Node disk**: image GC thresholds, a separate disk or partition for container storage on busy nodes.

## Common misconceptions

- **"A tag identifies an image."** It is a pointer that can move; the digest identifies it.
- **"`rm` in a later step makes the image smaller."** The file stays in the earlier layer.
- **"Containers copy the image."** They share the read-only layers; only changes are copied up.
- **"Copy-up only copies the changed bytes."** It copies the whole file when it is first opened for
  writing or its metadata changes.
- **"The image ID is always the digest you pull by."** It depends on the image store: the config digest in
  Docker's classic store, the index or manifest digest in the containerd store.

## Interview section

### Say it out loud (about 60 seconds)

> An image is a set of blobs named by their SHA-256: an index that lists a manifest per platform, a
> manifest that lists one config and the layers, a config with the entrypoint, environment and the
> uncompressed layer hashes, and the layers, which are tarballs of file changes. Each document names its
> children by digest, so the top digest pins every byte, which is why we sign and deploy digests; tags are
> movable pointers, and in a lab pushing a second image under the same tag simply moved it. Layers only
> add: deleting a 20 MiB file in a later step left it in the earlier layer and added a whiteout. At run
> time overlayfs stacks the layers read-only under one writable layer per container; opening a file for
> writing copies the whole file up, and deletes become whiteouts. Data that changes goes on volumes.

### Fundamental

**Q1. What is an image digest, and why would you sign a digest rather than a tag?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** content addressing.

**Strong answer.** The digest is the SHA-256 of the manifest (or index) bytes. The manifest names the config
and each layer by their own digests, so the top digest fixes every byte of the image; any change produces
a different digest, and anyone can verify what they downloaded. A tag is a name in a registry that can be
pointed at any manifest at any time: in a lab, pushing a second image under the same tag simply moved it,
while the first image stayed reachable by digest. A signature on a tag would say nothing about what the
tag points to tomorrow; a signature on a digest covers exactly that content. So you sign digests, verify
them at admission and deploy by digest.

**Follow-ups.** *Where do signatures live?* As separate artifacts in the registry that refer to the digest
(cosign, Notation). *Can a registry make tags immutable?* Yes (ECR, Harbor), but it is a policy, not a
property of the reference.

**Weak answer:** "The image ID is always the digest; tags and digests are the same thing."

</details>

**Q2. Why does deleting a file in a later Dockerfile step not make the image smaller?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** layers as additive diffs.

**Strong answer.** Each step makes a layer containing only its changes, and layers are immutable and
stacked. Deleting a file in a later step adds a whiteout entry, `.wh.<name>`, that hides it, but the bytes
stay in the earlier layer and are still pulled and stored. In a lab, writing 20 MiB in one step and
deleting it in the next gave 23 MB of layers with a 77-byte whiteout layer on top; doing both in one step
gave 2.2 MB. It also means a secret removed later is still in the image. The fixes are cleaning up in the
same step, multi-stage builds, and BuildKit secret mounts.

**Follow-ups.** *How would you find what makes an image big?* `docker history`, or a tool such as dive.
*Does `--squash` help?* The legacy builder's experimental `--squash` merges the new layers
(the base stays shared); BuildKit ignores it. Fix the Dockerfile instead.

**Weak answer:** "Docker caches the file."

</details>

### Senior

**Q3. What is in an image index, and what goes wrong without one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** multi-platform images and attestations.

**Strong answer.** An index lists manifests, each with a platform (OS, architecture, variant). A client
resolves the tag to the index, picks its own platform's manifest and downloads only those blobs. `busybox`
had 17 entries: 9 platform images and 8 `unknown/unknown` attestation manifests holding provenance and
SBOM data, each pointing at its platform image by digest. Without an index, a tag points at one platform's image: an arm64 node pulling an
amd64-only image fails with `exec format error`, or runs slowly under emulation on a laptop. Signing should
cover the index digest, or each platform's digest, depending on what admission verifies.

**Follow-ups.** *How do you build one?* `docker buildx build --platform linux/amd64,linux/arm64 --push`.
*Why did a scanner complain about unknown/unknown?* Some tools did not understand attestation manifests.

**Weak answer:** "It is a list of tags."

</details>

**Q4. A database in a container is slow and its container directory keeps growing. What is happening?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** overlayfs copy-up and where data belongs.

**Strong answer.** Its data files are being written inside the container's root file system, so they live
in the overlay upper layer. The first write to any file from the image copies the whole file up (in a lab a
2-byte append copied 10 MiB), so large files cost a slow first write and double the space; deletions only
add whiteouts. The data also vanishes when the container is removed. The fix is a volume (in Kubernetes a
PersistentVolume, or `emptyDir` for scratch data) mounted over the data directory, which is a plain
file system, not overlay. `docker diff` or the size of the upper directory confirms it.

**Follow-ups.** *What is metacopy?* An overlay option that copies only metadata on `chmod`/`chown`, and the
data later. *Why do log files cause the same thing?* Applications writing logs into the image's
directories instead of stdout.

**Weak answer:** "Containers are always slower; use a VM."

</details>

### Staff

**Q5. Pods take minutes to start when a cluster scales out. Design image distribution for a large fleet.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning content addressing into a distribution system.

**Strong answer.** First measure: pull time from kubelet events, image sizes, registry latency and rate
limits. Then reduce bytes: smaller images, shared base layers, application code in the top layer so
updates pull little. Then bring blobs closer: a pull-through cache or mirror per region or cluster, and
peer-to-peer distribution between nodes (Spegel, Dragonfly), which works because every blob is verified
by digest regardless of where it came from. For very large images, lazy pulling (eStargz or SOCI) starts
containers before all data arrives, and pre-pulling on node images or with a DaemonSet removes the pull
from the critical path. Deploy by digest so caches hit and nothing resolves tags under load, and keep
the registry and mirrors out of the blast radius of the incident you are scaling for.

**Follow-ups.** *Risk of P2P?* Node-to-node traffic and trust; digests make content tampering detectable.
*Docker Hub limits?* Unauthenticated pulls are limited per IPv4 address or IPv6 /64 (100
per 6 hours at the time of writing), authenticated accounts get more; a cache with credentials helps, but
abuse limits per IP still apply.

**Weak answer:** "Make the registry bigger."

</details>

More entries: [interview bank, containers](../interview-bank/containers.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Chain | index → manifest (per platform) → config + layers; each named by SHA-256 |
| Measured busybox | index 17 entries (9 platform images + 8 attestations); 1 layer, 2.2 MB gz, 4.7 MB tar |
| Layer digest vs diff_id | compressed bytes vs uncompressed tar |
| Tag vs digest (measured) | second push moved `demo:v1`; first digest still pullable |
| Deleted later (measured) | 23.2 MB vs 2.2 MB; top layer only `.wh.big.bin` |
| Whiteouts | layers: `.wh.<name>`, `.wh..wh..opq`; overlay: char device 0:0, `trusted.overlay.opaque=y` |
| Copy-up (measured) | 2-byte append copied 10 MiB; also on chmod/chown without metacopy |
| Container root (measured) | image layers + Docker's init layer as lowerdirs (4 for 3 layers, 2 for 1), one upperdir; `docker diff` |
| Registry API | `GET /v2/<name>/manifests/<ref>`, `GET /v2/<name>/blobs/<digest>` |
| Node | kubelet image GC 85% high / 80% low disk thresholds |

## Self-check

<details markdown="1"><summary>1. Why did every blob's SHA-256 equal its file name?</summary>

Blobs are stored by content address: the name is the digest of the bytes.

</details>

<details markdown="1"><summary>2. Why are the layer digest and the diff_id different?</summary>

The layer digest is of the compressed blob; the diff_id is of the uncompressed tar.

</details>

<details markdown="1"><summary>3. Why was the delete-later image 23 MB when its final file system had no big file?</summary>

The 20 MiB file is in layer 1; layer 2 only adds a whiteout that hides it.

</details>

<details markdown="1"><summary>4. Why was the first image still pullable after the tag moved?</summary>

Its manifest and blobs were still in the registry under their digests; only the tag changed.

</details>

<details markdown="1"><summary>5. Why did a 2-byte append put 10 MiB in the upper directory?</summary>

overlayfs copies the whole file up when it is first opened for writing.

</details>

<details markdown="1"><summary>6. What does a 0:0 character device in an upper directory mean?</summary>

A whiteout: the file with that name in the lower layers is deleted in the merged view.

</details>

## Sources

- OCI Image Format Specification: image index, manifest, configuration, layers (whiteouts). <https://github.com/opencontainers/image-spec>
- OCI Distribution Specification (registry API). <https://github.com/opencontainers/distribution-spec>
- Linux kernel documentation, Overlay Filesystem. <https://docs.kernel.org/filesystems/overlayfs.html>
- Docker documentation: containerd image store; storage drivers; `docker save`. <https://docs.docker.com/engine/storage/containerd/>
- Docker documentation, attestations (provenance and SBOM). <https://docs.docker.com/build/metadata/attestations/>
- Kubernetes documentation: images, image pull policy, garbage collection of unused images. <https://kubernetes.io/docs/concepts/containers/images/>
- Amazon ECR image tag mutability. <https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-tag-mutability.html>
