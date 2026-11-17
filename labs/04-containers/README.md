# Lab: Containers

**Status: tested.** Part C1 (`run-c1.sh`, 6 checks) ran end to end on 2026-11-18 with every check passing
(Docker Desktop 29.9.3 with the containerd image store, WSL2 kernel 6.18; `busybox:1.37.0`, `registry:3`,
and a locally built Debian 13 tool image with Python 3.13 and `attr`). Parts for C2 and C3 are added with
those chapters.
**Time:** about 1 minute to run, 30 minutes to read and try the break-it exercises.
**Teaches:** C1.

## Prerequisites

Docker with the containerd image store (the default in current Docker Desktop), so that `docker save`
writes the standard OCI image layout. Nothing runs on your host except `docker` and `curl`. The script
starts a throwaway registry on `127.0.0.1:5055` and removes it, and the images it builds, at the end.

## Part C1: images, layers and overlayfs

```bash
bash labs/04-containers/run-c1.sh
```

Files: `c1-oci.py` walks an exported layout from `index.json` down to the layers and checks every digest;
`c1-delete-later.Dockerfile` and `c1-same-step.Dockerfile` build the layer comparison; `c1-overlay.sh`
mounts overlayfs by hand in a privileged container on a tmpfs. Results:

| Section | Measured |
|---|---|
| 1. Blobs | `busybox:1.37.0`: index of 17 entries (9 platform images + 8 attestation manifests), blobs present for 2 (amd64 and its attestation); manifest, config and one layer (2,211,514 bytes gzip, 4,659,200 bytes tar); every SHA-256 matched; layer digest ≠ diff_id |
| 2. Delete later | 20 MiB written then deleted in the next step: 3 layers, 23,189,764 bytes; same step: 2 layers, 2,211,622 bytes; the last layer held only `.wh.big.bin` |
| 3. Sharing | all three images had the same layer 0 digest |
| 4. Tags | two pushes to `demo:v1` gave two digests; the tag followed the second; the first was still pullable by digest |
| 5. overlayfs | a 2-byte append copied the 10 MiB file up; a delete became a 0:0 character device; a replaced directory got `trusted.overlay.opaque=y`; lower unchanged |
| 6. Container | `docker diff`: `A /tmp/new.txt`, `D /bin/vi`; 4 overlay lowerdirs for a 3-layer image, 2 for 1-layer busybox (image layers + Docker's init layer) |

First-run lessons kept in the script: on Windows, `docker save -o` needs a Windows path (the script converts
it with `cygpath`); the container's PID comes from `docker inspect`, not `pgrep`, which can match the
helper shell's own command line.

Break it further: edit one byte of a blob and rerun `c1-oci.py`; recover a "deleted" secret from an earlier
layer; `chmod` instead of append in the overlay script; a third push under the same tag.

## Teardown

Nothing to do: the script removes its registry container, the images it built and its temporary files.

## What you should now be able to explain

- Why a digest pins every byte of an image and a tag pins nothing.
- Why a file deleted in a later layer still costs space, and what a whiteout is.
- What overlayfs does on the first write to a file, on a delete and on a replaced directory.
