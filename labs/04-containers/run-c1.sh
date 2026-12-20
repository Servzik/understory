#!/usr/bin/env bash
# C1 lab: container images as content-addressed blobs, layers and whiteouts, tags versus digests,
# and overlayfs by hand. Needs only Docker (with the containerd image store, the Docker Desktop
# default), busybox:1.37.0 and registry:3 (pulled if missing).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
TOOL=handbook-containers-lab:1
REG=c1-registry; PORT=5055
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"; WSRC="$WORK"
command -v cygpath >/dev/null 2>&1 && WSRC="$(cygpath -w "$WORK")"
cleanup() { docker rm -f $REG >/dev/null 2>&1; docker rmi -f c1/delete-later:1 c1/same-step:1 localhost:$PORT/demo:v1 >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
tool() { docker run --rm -v "$SRC:/lab:ro" -v "$WSRC:/w" "$TOOL" "$@"; }

docker image inspect "$TOOL" >/dev/null 2>&1 || docker build -q -t "$TOOL" -f "$SRC/containers.Dockerfile" "$SRC" >/dev/null
docker image inspect busybox:1.37.0 >/dev/null 2>&1 || docker pull -q busybox:1.37.0 >/dev/null
docker version --format 'Docker {{.Server.Version}}'; docker info --format 'storage: {{.Driver}} {{json .DriverStatus}}'

section "1. An image is a tree of content-addressed blobs"
docker save busybox:1.37.0 -o "$WSRC/bb.tar"
tool sh -c 'mkdir -p /w/bb && tar xf /w/bb.tar -C /w/bb && ls /w/bb && python3 /lab/c1-oci.py /w/bb linux/amd64' | sed 's/^/  /' | tee "$WORK/s1.txt"
echo "  docker image ls ID: $(docker image inspect busybox:1.37.0 --format '{{.Id}}' | cut -c1-26)..."
grep -q 'digest mismatches: 0' "$WORK/s1.txt" && grep -q 'matches diff_id .*: True' "$WORK/s1.txt" && [ "$(grep -o 'layer 0: sha256:[0-9a-f]*' "$WORK/s1.txt" | cut -c10-23)" != "$(grep -o 'diff_id sha256:[0-9a-f]*' "$WORK/s1.txt" | cut -c9-22)" ] \
  && ok "every blob's SHA-256 equalled its name; the layer digest (compressed) differs from its diff_id (uncompressed)" \
  || bad "digest walk failed"

section "2. Deleting a file in a later layer does not shrink the image"
docker build -q -t c1/delete-later:1 -f "$SRC/c1-delete-later.Dockerfile" "$SRC" >/dev/null
docker build -q -t c1/same-step:1 -f "$SRC/c1-same-step.Dockerfile" "$SRC" >/dev/null
for img in delete-later same-step; do
  docker save c1/$img:1 -o "$WSRC/$img.tar"
  tool sh -c "mkdir -p /w/$img && tar xf /w/$img.tar -C /w/$img && python3 /lab/c1-oci.py /w/$img linux/amd64 | grep -E 'layer [0-9]'" > "$WORK/$img.txt"
  tot=$(awk '{for(i=1;i<=NF;i++) if($i=="bytes" && $(i+1)=="compressed") s+=$(i-1)} END{print s}' "$WORK/$img.txt")
  echo "  $img: $(wc -l < "$WORK/$img.txt") layers, $tot bytes of compressed layers"
  sed 's/^/    /' "$WORK/$img.txt" | cut -c1-120
  eval "tot_${img//-/_}=$tot"
done
wh=$(tool python3 -c '
import json, tarfile, sys
root = "/w/delete-later"
idx = json.load(open(root + "/index.json"))
d = idx["manifests"][0]["digest"]
m = json.load(open(root + "/blobs/" + d.replace(":", "/")))
while "manifests" in m:
    m = json.load(open(root + "/blobs/" + [x for x in m["manifests"] if x.get("platform", {}).get("architecture") == "amd64"][0]["digest"].replace(":", "/")))
last = m["layers"][-1]["digest"].replace(":", "/")
print(" ".join(f"{t.name} ({t.size} bytes)" for t in tarfile.open(root + "/blobs/" + last)))')
echo "  contents of delete-later's last layer: $wh"
awk -v a="$tot_delete_later" -v b="$tot_same_step" 'BEGIN{exit !(a > b + 20000000)}' && echo "$wh" | grep -q '\.wh\.big\.bin' \
  && ok "the 20 MiB file stayed in its layer; the later layer only added a whiteout (.wh.big.bin)" \
  || bad "layer sizes or whiteout not as expected"

section "3. Layers are shared by digest"
b0=$(grep -o 'layer 0: sha256:[0-9a-f.]*' "$WORK/s1.txt" | head -1 | cut -d' ' -f3)
d0=$(grep -o 'layer 0: sha256:[0-9a-f.]*' "$WORK/delete-later.txt" | cut -d' ' -f3)
s0=$(grep -o 'layer 0: sha256:[0-9a-f.]*' "$WORK/same-step.txt" | cut -d' ' -f3)
echo "  layer 0 of busybox: $b0   of delete-later: $d0   of same-step: $s0"
[ -n "$b0" ] && [ "$b0" = "$d0" ] && [ "$b0" = "$s0" ] \
  && ok "both builds reuse the base layer by digest: stored and pulled once" || bad "base layer not shared"

section "4. Tags move; digests do not"
docker rm -f $REG >/dev/null 2>&1
docker run -d --name $REG -p 127.0.0.1:$PORT:5000 registry:3 >/dev/null
for i in $(seq 1 30); do curl -sf "http://127.0.0.1:$PORT/v2/" >/dev/null 2>&1 && break; sleep 0.5; done
docker tag c1/delete-later:1 localhost:$PORT/demo:v1
p1=$(docker push localhost:$PORT/demo:v1 2>&1 | grep -o 'digest: sha256:[0-9a-f]*' | cut -d' ' -f2)
docker tag c1/same-step:1 localhost:$PORT/demo:v1
p2=$(docker push localhost:$PORT/demo:v1 2>&1 | grep -o 'digest: sha256:[0-9a-f]*' | cut -d' ' -f2)
now=$(docker buildx imagetools inspect localhost:$PORT/demo:v1 2>/dev/null | awk '/^Digest:/ {print $2}')
echo "  first push of demo:v1:  $p1"
echo "  second push of demo:v1: $p2"
echo "  demo:v1 now resolves to $now"
docker rmi -f localhost:$PORT/demo:v1 >/dev/null 2>&1
old=$(docker pull -q localhost:$PORT/demo@$p1 2>&1 | tail -1)
echo "  pull by the first digest: $old"
[ -n "$p1" ] && [ "$p1" != "$p2" ] && [ "$now" = "$p2" ] && echo "$old" | grep -q "$p1" \
  && ok "the same tag pointed at different content after the second push; the first content was still reachable by digest" \
  || bad "tag/digest behaviour not as expected"

section "5. overlayfs by hand: copy-up, whiteouts, opaque directories"
docker run --rm --privileged -v "$SRC:/lab:ro" "$TOOL" bash /lab/c1-overlay.sh | sed 's/^/  /' | tee "$WORK/s5.txt"
grep -q 'upper/data/big.bin is 10485762 bytes' "$WORK/s5.txt" && grep -q 'character special file, device 0:0' "$WORK/s5.txt" \
  && grep -q 'opaque xattr = y' "$WORK/s5.txt" && grep -q 'lower/data still has \[big.bin keep.txt \]' "$WORK/s5.txt" \
  && ok "a 2-byte append copied the whole 10 MiB file up; a delete became a 0:0 character device; a replaced directory was marked opaque; lower never changed" \
  || bad "overlay behaviour not as expected"

section "6. A running container: its layers as overlay lowerdirs, its changes in the upper layer"
cid=$(docker run -d c1/delete-later:1 sh -c 'echo hi > /tmp/new.txt; rm /bin/vi; sleep 30')
sleep 1
echo "  docker diff:"; docker diff "$cid" | sed 's/^/    /' | tee "$WORK/s6.txt"
nlower() {  # number of overlay lowerdirs of a running container's root, read from the host PID namespace
  local pid; pid=$(docker inspect -f '{{.State.Pid}}' "$1")
  docker run --rm --privileged --pid=host "$TOOL" sh -c "grep ' / / ' /proc/$pid/mountinfo | grep -o 'lowerdir=[^,]*' | tr ':' '\n' | wc -l"
}
bid=$(docker run -d busybox:1.37.0 sleep 30)
lowers=$(nlower "$cid"); blowers=$(nlower "$bid")
echo "  overlay lowerdirs of the root: $lowers for delete-later (3 image layers), $blowers for busybox (1 image layer)"
docker rm -f "$cid" "$bid" >/dev/null
grep -q 'A /tmp/new.txt' "$WORK/s6.txt" && grep -q 'D /bin/vi' "$WORK/s6.txt" && [ "$lowers" = 4 ] && [ "$blowers" = 2 ] \
  && ok "the container's own changes (added, changed, deleted) live in its writable layer; its root has one lowerdir per image layer plus Docker's init layer" \
  || bad "docker diff not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
