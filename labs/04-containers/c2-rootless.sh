#!/usr/bin/env bash
# C2 lab, inside a privileged tool container: a rootless container. runc runs as an ordinary user
# (uid 1000); the container's "root" is that user, mapped through a user namespace.
# Prepares as root, then switches to uid 1000 for everything runc does.
set -u
useradd -m -u 1000 alice 2>/dev/null
mkdir -p /srv/share /srv/rootfile
echo "owned by real root" > /srv/rootfile/secret.txt; chmod 644 /srv/rootfile/secret.txt
chown alice:alice /srv/share
# The mounted work folder is private to the host user, so hand alice her own copy of the image's files.
install -o alice -g alice -m 600 /w/rootfs.tar /tmp/rootfs.tar
cat > /tmp/rootless-inner.sh <<'EOF'
set -u
B=/tmp/rl; mkdir -p $B/rootfs; cd $B
tar xf /tmp/rootfs.tar -C rootfs 2>/dev/null
runc spec --rootless
jq -c '{uidMappings: .linux.uidMappings, namespaces: [.linux.namespaces[].type]}' config.json
jq '.process.terminal=false
  | .process.args=["sh","-c","echo id: $(id); echo uid_map: $(cat /proc/self/uid_map); touch /share/made-inside; ls -ln /rootfile/secret.txt; echo appended >> /rootfile/secret.txt && echo WRITE-OK || echo write refused"]
  | .mounts += [{"destination":"/share","type":"bind","source":"/srv/share","options":["rbind","rw"]},
                {"destination":"/rootfile","type":"bind","source":"/srv/rootfile","options":["rbind","rw"]}]' config.json > c && mv c config.json
echo "runc runs as: $(id)"
runc --root /tmp/runc-rootless run demo-rl
EOF
chown -R alice:alice /tmp/rootless-inner.sh
su alice -s /bin/bash -c 'bash /tmp/rootless-inner.sh'
echo "--- seen from outside the container"
ls -ln /srv/share/made-inside
cat /srv/rootfile/secret.txt
