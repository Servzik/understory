# C1: a file added in one layer and deleted in the next. The image does not get smaller.
FROM busybox:1.37.0
RUN head -c 20971520 /dev/urandom > /big.bin
RUN rm /big.bin
