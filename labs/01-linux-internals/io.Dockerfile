# Image for the A7 lab: file system tools (e2fsprogs), fio, sysstat (iostat), util-linux (losetup),
# procps and Python. Run privileged so the lab can create loop devices and mount small test file systems.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends e2fsprogs fio sysstat util-linux procps python3 psmisc \
 && rm -rf /var/lib/apt/lists/*
