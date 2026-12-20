#!/usr/bin/env bash
# C2 lab, inside a privileged tool container: run a container with runc alone, no Docker or containerd.
# /w/rootfs.tar is a busybox root file system exported by run-c2.sh.
set -u
B=/tmp/bundle; mkdir -p $B/rootfs; cd $B
tar xf /w/rootfs.tar -C rootfs

echo "--- runc spec writes a default OCI runtime config"
runc spec
jq -c '{ociVersion, args: .process.args, terminal: .process.terminal, namespaces: [.linux.namespaces[].type]}' config.json
# No terminal (we are not attached to one), and a command that stays up.
jq '.process.terminal=false | .process.args=["sleep","300"]' config.json > c && mv c config.json

echo "--- runc create: namespaces and cgroup set up, user process not started"
runc create demo
runc state demo | jq -c '{status, pid}'
P=$(runc state demo | jq .pid)
echo "pid $P runs: $(tr '\0' ' ' < /proc/$P/cmdline)"
echo "net namespace of pid $P: $(readlink /proc/$P/ns/net); ours: $(readlink /proc/self/ns/net)"

echo "--- runc start: the waiting process execs the user command"
runc start demo
sleep 0.5
runc state demo | jq -c '{status, pid}'
echo "pid $P runs: $(tr '\0' ' ' < /proc/$P/cmdline)"
echo "processes named runc: $(pgrep -c runc)"
runc list

echo "--- runc kill and delete"
runc kill demo KILL
sleep 0.5
runc state demo | jq -c '{status}'
runc delete demo
runc list
