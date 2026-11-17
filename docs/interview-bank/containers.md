# Containers

Questions on container images, runtimes and image builds: the OCI formats, layers and overlayfs,
containerd and runc, rootless and sandboxed runtimes, and build hygiene. Each entry has a spoken
answer, a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### CON-01 What actually happens, byte by byte, when a node pulls an image?

`Platform, SRE · fundamental · images, registries`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The registry protocol and content addressing.

**Strong spoken answer.** The runtime resolves the reference: for a tag it asks the registry for
`/v2/<name>/manifests/<tag>`, sending `Accept` headers for the index and manifest media types it
understands, and gets back a document and its digest. If it is an index, it picks the entry for its own
platform and fetches that manifest by digest. The manifest names a config blob and the layer blobs by
digest and size; the runtime fetches only the ones it does not already have, in parallel, from
`/v2/<name>/blobs/<digest>`, verifies each against its digest, and unpacks the layers into its snapshotter.
Nothing is trusted because of where it came from; everything is checked against the digest the parent
document named. In a lab, every blob of an exported busybox image hashed to its own name, and three
images shared the same base layer by digest.

**Follow-up chain.**

1. *Why does a second pull of a similar image take seconds?* Shared layers are already present.
2. *What does a mirror need to be trusted?* Nothing extra for integrity: digests are verified; it does
   need to be available.
3. *Where do pull credentials come from in Kubernetes?* `imagePullSecrets`, the node's credential
   provider (for example for ECR), or the runtime's configuration.

**Weak answer and red flags.** "It downloads the image file."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#blobs-digests-and-the-chain-from-index-to-layer).

</details>

---

### CON-02 How can a secret end up in an image even though the Dockerfile deletes it?

`DevOps, Security · fundamental · images, build`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Layers as immutable diffs, and secure builds.

**Strong spoken answer.** If one step copies or creates the secret and a later step deletes it, the secret
is in the earlier layer, and the later layer only adds a whiteout that hides it in the merged view. Anyone
who can pull the image can export it and read that layer. In a lab, a 20 MiB file deleted in the next step
stayed in its layer, and the top layer contained only a `.wh.big.bin` entry. Build arguments can leak the
same way through the image history. The fix is never to put secrets into layers: BuildKit secret mounts
(`RUN --mount=type=secret`) expose a secret to one step without writing it, multi-stage builds keep build
credentials out of the final image, and runtime secrets come from the platform. If it already happened,
the secret must be rotated; deleting the tag is not enough.

**Follow-up chain.**

1. *How would you check an image?* Export it and list each layer, or use a secret scanner on images.
2. *Is a multi-stage build alone safe?* The final stage is, but the builder stage's cache may still
   hold it, so secret mounts are still the right tool.
3. *Does squashing help?* The legacy builder's experimental `--squash` merged the new layers (BuildKit
   ignores it); copies already pushed, and the intermediate layers in the local store, still have it.

**Weak answer and red flags.** "We delete the file at the end, so it's fine."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#layers-why-deleting-a-file-does-not-shrink-the-image).

</details>

---

### CON-03 How does overlayfs give each container its own file system without copying the image?

`Platform · senior · overlayfs`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The lower/upper/merged model and its costs.

**Strong spoken answer.** The image's layers are unpacked once into read-only lower directories and shared
by every container using them. Each container gets its own empty upper directory, and overlayfs presents a
merged view: a read is served from the topmost layer that has the file, writes go to upper. Opening a
file from a lower layer for writing, or changing its metadata, copies the whole file up; in a lab, appending
two bytes copied a 10 MiB file. Deleting a file creates a whiteout, a 0:0 character device in upper, and replacing a directory marks it
opaque with an extended attribute; the lower layers never change. `docker diff` lists the upper layer's
contents. So containers start fast and share disk and page cache for image files, while heavy writes
belong on volumes.

**Follow-up chain.**

1. *Why might two containers from one image use less memory than expected?* They share page cache for the
   same lower files.
2. *What is the work directory for?* Preparing files before moving them into place atomically.
3. *What happens to the upper directory when the container is removed?* It is deleted.

**Weak answer and red flags.** "Each container gets a copy of the image."

**Chapter:** [C1](../03-kubernetes/01-container-images.md#overlayfs-how-a-container-sees-one-file-system).

</details>
