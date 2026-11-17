#!/usr/bin/env bash
# C1 lab, overlayfs by hand. Runs INSIDE a privileged container (see run-c1.sh) on a tmpfs, so the
# kernel's overlay driver can be mounted directly. Prints facts; run-c1.sh checks them.
set -u
mkdir -p /ov && mount -t tmpfs tmpfs /ov && cd /ov
mkdir -p lower/etc lower/data upper work merged
head -c 10485760 /dev/zero > lower/data/big.bin
echo "from the image" > lower/etc/app.conf
echo "keep" > lower/data/keep.txt
mount -t overlay overlay -o lowerdir=/ov/lower,upperdir=/ov/upper,workdir=/ov/work /ov/merged
echo "mounted: $(grep ' /ov/merged ' /proc/mounts | cut -d' ' -f1-4 | cut -c1-110)"
echo "before any write: upper holds $(find upper -mindepth 1 | wc -l) entries"

echo x >> merged/data/big.bin
echo "after appending 2 bytes to the 10 MiB lower file: upper/data/big.bin is $(stat -c %s upper/data/big.bin) bytes, lower/data/big.bin still $(stat -c %s lower/data/big.bin)"

rm merged/etc/app.conf
echo "after rm etc/app.conf in merged: upper has $(stat -c '%F, device %t:%T' upper/etc/app.conf); lower still has it: $(cat lower/etc/app.conf)"
echo "merged view: $(ls merged/etc | wc -l) files in etc"

rm -rf merged/data && mkdir merged/data && echo new > merged/data/only.txt
echo "after replacing the data directory: merged/data has [$(ls merged/data | tr '\n' ' ')], upper/data opaque xattr = $(getfattr --only-values -n trusted.overlay.opaque upper/data 2>/dev/null)"
echo "lower/data still has [$(ls lower/data | tr '\n' ' ')]"
umount /ov/merged
