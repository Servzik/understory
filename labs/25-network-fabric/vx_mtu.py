"""I4: send one UDP datagram with the don't-fragment bit set and report whether its echo came back.

  python3 vx_mtu.py DEST PORT IP_PACKET_BYTES
Prints 'ok', 'lost' (no echo within 1 s) or 'EMSGSIZE' (the sender's own path MTU is smaller). Pair it with
udp_probe.py echo on the destination.
"""
import socket, sys

dest, port, size = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IP, 10, 2)          # IP_MTU_DISCOVER = IP_PMTUDISC_DO: set DF, never fragment locally
s.settimeout(1.0)
payload = b'x' * (size - 28)                    # 20 bytes of IP header, 8 of UDP
try:
    s.sendto(b'0 0' + payload[3:], (dest, port))
    s.recvfrom(65535)
    print('ok')
except socket.timeout:
    print('lost')
except OSError as e:
    print('EMSGSIZE' if e.errno == 90 else 'error %d' % e.errno)
