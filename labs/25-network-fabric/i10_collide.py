"""I10: how evenly F large flows land on N equal uplinks under random (hash-based) ECMP. Computed, not measured.

  python i10_collide.py
For each case, 200,000 random placements: the probability that no two flows share an uplink, and the expected load of
the busiest uplink relative to a perfect spread. A synchronous collective finishes when its slowest flow does, so the
busiest uplink sets the step time: efficiency = (F / N) / busiest.
"""
import random

random.seed(3)
print('%7s %6s %22s %22s %12s' % ('uplinks', 'flows', 'P(no shared uplink)', 'busiest / ideal', 'efficiency'))
for n, f in ((4, 4), (4, 16), (8, 8), (8, 64), (64, 64), (64, 512)):
    trials, distinct, busy = 200000, 0, 0.0
    for _ in range(trials):
        load = [0] * n
        for _ in range(f):
            load[random.randrange(n)] += 1
        distinct += max(load) == 1
        busy += max(load)
    ideal = max(1.0, f / n)
    print('%7d %6d %22.4f %22.2f %11.0f%%' % (n, f, distinct / trials, busy / trials / ideal, 100 * ideal / (busy / trials)))
