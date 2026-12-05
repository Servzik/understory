"""I5: Maglev hashing against modulo hashing and a hash ring. A simulation; every figure it prints is computed.

  python i5_maglev.py
Builds Maglev lookup tables (Eisenbud et al., NSDI 2016: each backend has a permutation of the M table slots given by
an offset and a skip; backends take turns claiming their next free preferred slot) for N backends, and reports:
  balance     the most and fewest table slots (Maglev) or flows (the others) any backend gets, relative to the mean
  disruption  the share of 100,000 flows that change backend when one backend is removed
compared with hash mod N and a consistent-hash ring with 100 virtual nodes per backend.
"""
import bisect, hashlib, random

h = lambda s, salt: int.from_bytes(hashlib.blake2b(s.encode(), key=salt, digest_size=8).digest(), 'big')


def maglev(backends, M):
    perm = []
    for b in backends:
        off, skip = h(b, b'offset') % M, h(b, b'skip') % (M - 1) + 1
        perm.append((off, skip))
    table, nxt, filled = [None] * M, [0] * len(backends), 0
    while True:
        for i, (off, skip) in enumerate(perm):
            c = (off + nxt[i] * skip) % M
            while table[c] is not None:
                nxt[i] += 1; c = (off + nxt[i] * skip) % M
            table[c] = backends[i]; nxt[i] += 1; filled += 1
            if filled == M:
                return table


def ring(backends, vnodes=100):
    pts = sorted((h('%s#%d' % (b, v), b'ring'), b) for b in backends for v in range(vnodes))
    keys = [p for p, _ in pts]
    return lambda f: pts[bisect.bisect(keys, h(f, b'flow')) % len(pts)][1]


random.seed(1)
flows = ['10.0.%d.%d:%d' % (random.randrange(256), random.randrange(256), random.randrange(1024, 65536)) for _ in range(100000)]
M = 65537
print('%-10s %-12s %8s %8s %12s' % ('backends', 'method', 'max/mean', 'min/mean', 'disruption'))
for n in (3, 10, 100):
    bes = ['be%d' % i for i in range(n)]
    gone = bes[:-1]
    t1, t2 = maglev(bes, M), maglev(gone, M)
    owned = [t1.count(b) for b in bes]
    mg = lambda t, f: t[h(f, b'flow') % M]
    r1, r2 = ring(bes), ring(gone)
    for name, a, b, bal in (
        ('maglev', lambda f: mg(t1, f), lambda f: mg(t2, f), (max(owned) / (M / n), min(owned) / (M / n))),
        ('mod N', lambda f: bes[h(f, b'flow') % n], lambda f: gone[h(f, b'flow') % (n - 1)], None),
        ('ring', r1, r2, None)):
        moved = sum(1 for f in flows if a(f) != b(f)) / len(flows)
        if bal is None:
            cnt = {}
            for f in flows:
                cnt[a(f)] = cnt.get(a(f), 0) + 1
            bal = (max(cnt.values()) / (len(flows) / n), min(cnt.values()) / (len(flows) / n))
        print('%-10d %-12s %8.3f %8.3f %11.1f%%' % (n, name, bal[0], bal[1], 100 * moved))
print('ideal disruption when one of N backends goes: 1/N of flows (those on the removed backend)')
