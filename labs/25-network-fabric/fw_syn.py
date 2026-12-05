"""I9: open N TCP connection attempts to HOST:PORT, each from a new source port, and abandon them (one SYN each).

  python3 fw_syn.py HOST PORT N
Prints how many SYNs were sent and how long it took. With the server dropping SYNs, every attempt leaves one
connection-tracking entry in SYN_SENT on a stateful firewall in between.
"""
import socket, sys, time

host, port, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
t0 = time.time()
held = []                                   # keep every socket open so each attempt has its own source port
for _ in range(n):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setblocking(False)
    s.connect_ex((host, port))
    held.append(s)
print('sent %d SYNs in %.2f s' % (n, time.time() - t0))
for s in held:
    s.close()
