# C1: the same file created and deleted in one step. Nothing reaches a layer.
FROM busybox:1.37.0
RUN head -c 20971520 /dev/urandom > /big.bin && rm /big.bin
