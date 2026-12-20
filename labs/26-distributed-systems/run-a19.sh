#!/usr/bin/env bash
# A19 lab: three things every distributed system has to decide.
#
#   Part 1  A lock with a lease (etcd), a holder that freezes and wakes up, and a store with and without a fencing token.
#           Measured: real etcd, real processes, real SIGSTOP
#   Part 2  Slow or dead: how many false alarms each failure-detection timeout gives (simulated, seeded)
#   Part 3  Backpressure: what TCP accepts when nobody reads (measured on loopback), and three queue policies under
#           1.5x overload (simulated)
#
# Needs: Docker. About 30 seconds. Writes out/a19-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
ETCD=gcr.io/etcd-development/etcd:v3.7.4
SLIM=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/a19-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
cleanup() { docker rm -f a19-etcd >/dev/null 2>&1 || true; docker network rm a19 >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
docker network create a19 >/dev/null
docker run -d --name a19-etcd --network a19 "$ETCD" etcd --name e --listen-client-urls http://0.0.0.0:2379 \
  --advertise-client-urls http://a19-etcd:2379 >/dev/null
for i in $(seq 1 60); do docker exec a19-etcd etcdctl endpoint health >/dev/null 2>&1 && break; sleep 0.5; done
docker exec a19-etcd etcdctl endpoint health
docker run --rm --network a19 -v "$W:/lab:ro" "$SLIM" python /lab/a19_lab.py http://a19-etcd:2379 | tr -d '\r' >"$OUT/result.json"

"$PY" - "$OUT" <<'EOF'
import json, sys
d = sys.argv[1]
r = json.load(open(d + '/result.json'))
f, t, q = r['fencing'], r['tcp'], r['queue']
print('Part 1', json.dumps(f, indent=1))
print('Part 2', json.dumps(r['detector']))
print('Part 3 TCP', json.dumps(t))
for k, v in q.items(): print('Part 3 queue %-12s %s' % (k, json.dumps(v)))
fa = list(r['detector']['false_alarms'].values())
checks = [
  ('B got the lock only after A\'s lease ran out, while A was frozen', f['lease_ttl_s'] - 1.5 <= f['b_locked_after_freeze_s'] <= f['lease_ttl_s'] + 3),
  ('B\'s token is larger than A\'s', f['token_b'] > f['token_a']),
  ('without fencing, A woke up and overwrote B', f['plain_order'] == ['B', 'A']),
  ('with fencing, A\'s late write was refused', f['fenced_order'] == ['B'] and {'who': 'A', 'store': 'fenced', 'accepted': False} in f['writes']),
  ('a longer timeout gives fewer false alarms', fa == sorted(fa, reverse=True) and fa[0] > 100 * max(1, fa[-1]) / 10),
  ('TCP accepted a bounded amount with no reader, and more once it was read', 0 < t['accepted_with_no_reader_bytes'] < 64 << 20 and t['accepted_after_it_was_read_bytes'] > 0),
  ('an unbounded queue ends up doing only useless work', q['unbounded']['answered_in_time_per_s'] < 20 and q['unbounded']['wasted_work_per_s'] > 70),
  ('a queue shorter than the clients\' patience keeps nearly full goodput', q['bounded_100']['answered_in_time_per_s'] > 95 and q['bounded_100']['wasted_work_per_s'] == 0),
  ('a bounded queue longer than their patience does not', q['bounded_300']['answered_in_time_per_s'] < 50),
]
out = [('PASS' if ok else 'FAIL') + '  ' + n for n, ok in checks]
out.append('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
print('== Checks'); print('\n'.join(out))
open(d + '/checks.txt', 'w').write('\n'.join(out) + '\n')
EOF
if grep -q "^FAIL" "$OUT/checks.txt"; then exit 1; fi
