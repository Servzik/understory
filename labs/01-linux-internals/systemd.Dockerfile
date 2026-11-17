# Image for the A6 lab: Debian with systemd as PID 1, to watch unit ordering, restarts, start limits,
# cgroups per unit and the journal. Run privileged with a private cgroup namespace (see run-a6.sh).
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends systemd systemd-sysv procps python3 \
 && rm -rf /var/lib/apt/lists/* \
 && systemctl mask systemd-logind.service getty.target console-getty.service systemd-firstboot.service systemd-modules-load.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
