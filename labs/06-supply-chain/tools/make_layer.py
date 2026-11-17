#!/usr/bin/env python3
"""Write a single-file image layer tarball with Unix permissions.

Usage: make_layer.py <binary> <path-in-image> <out.tar>

Used by build-image.sh so the lab can build an image with `crane append` on machines
without Docker. Ownership is set to 65532 (the distroless `nonroot` user) and the mode to
0755. A fixed mtime keeps the layer digest reproducible for the same binary.
"""
import sys
import tarfile

src, dest, out = sys.argv[1], sys.argv[2].lstrip("/"), sys.argv[3]
with tarfile.open(out, "w", format=tarfile.PAX_FORMAT) as tar:
    info = tar.gettarinfo(src, arcname=dest)
    info.mode, info.uid, info.gid, info.uname, info.gname, info.mtime = 0o755, 65532, 65532, "", "", 0
    with open(src, "rb") as fh:
        tar.addfile(info, fh)
