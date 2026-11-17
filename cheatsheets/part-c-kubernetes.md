# Night before: Containers and Kubernetes (Part C)

Sections are added as each Part C chapter is written. Written so far: C1.

## C1 Container images

**The 60-second version.** Index → manifest per platform → config + layers, each a blob named by its
SHA-256, so the top digest pins everything. Tags move; deploy and sign digests. Layers only add: a later
delete is a whiteout, the bytes stay. overlayfs stacks read-only layers under one writable layer; opening
a file for writing copies the whole file up. Data goes on volumes.

| | |
|---|---|
| busybox (measured) | index of 17 (9 platform images + 8 attestations); one 2.2 MB layer |
| Layer digest / diff_id | compressed / uncompressed |
| Tag moved (measured) | second push changed `demo:v1`; first digest still pullable |
| Delete later (measured) | 23.2 MB vs 2.2 MB; top layer `.wh.big.bin` |
| overlay (measured) | 2-byte append copied 10 MiB; delete = char device 0:0; opaque xattr |
| Registry API | `/v2/<name>/manifests/<ref>`, `/v2/<name>/blobs/<digest>` |

```text
docker buildx imagetools inspect --raw IMG    crane digest IMG    docker save IMG -o x.tar    docker diff CTR
```
