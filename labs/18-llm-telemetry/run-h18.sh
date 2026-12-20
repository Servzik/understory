#!/usr/bin/env bash
# H18 lab: GPU and node signals from DCGM Exporter, and why "GPU utilisation 100%" says little about useful work.
# DCGM Exporter 4.10.0 (DCGM 4.8.0) on the lab GPU, collecting every second, with dcgm/h18-counters.csv (the default
# rows plus throttle counters, clock events, XID counts, health and the SM profiling fields).
#
#   1  Which fields the exporter can serve on this GPU (profiling fields need a data-centre GPU)
#   2  Idle, then six workloads for 20 s each (h18_load.py in the pinned PyTorch image), sampling the exporter and
#      nvidia-smi every second: matmul, wide, narrow, copy, stall, launch (see h18_load.py)
#   3  Per workload: median GPU utilisation, memory utilisation, power, SM clock and temperature, clock events and
#      throttle time, against the useful work done (TFLOPS, GB/s or kernels per second)
#
# Needs: NVIDIA GPU, Docker with --gpus. About 4 minutes. Writes out/h18-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
DCGM=nvcr.io/nvidia/k8s/dcgm-exporter:4.8.0-4.10.0@sha256:6cb85cec88759cd5c71565db2dc9b77588ab3a43981bdc87ac5258589bdee1ed
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
M=http://127.0.0.1:19400/metrics
SECS=20
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h18-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
cleanup() { docker rm -f h18-dcgm h18-load >/dev/null 2>&1 || true; }
cleanup; trap cleanup EXIT

docker run -d --name h18-dcgm --gpus all --cap-add SYS_ADMIN -p 127.0.0.1:19400:9400 \
  -v "$W/dcgm/h18-counters.csv:/etc/dcgm-exporter/h18.csv:ro" "$DCGM" \
  -f /etc/dcgm-exporter/h18.csv -c 1000 --clock-events-count-window-size 2000 >/dev/null
for i in $(seq 1 60); do curl -sf "$M" >/dev/null 2>&1 && break; sleep 1; done
sleep 3
echo "== 1: fields served"
docker logs h18-dcgm >"$OUT/exporter.log" 2>&1
grep -E 'Profiling is not supported|Skipping configured metric' "$OUT/exporter.log" | sed -E 's/.*msg="([^"]+)".*field=([A-Z_0-9]+).*/  skipped: \2 (\1)/; s/.*(Profiling is not supported[^"]*)".*/  \1/' | tee "$OUT/skipped.txt"
curl -s "$M" | grep '^# HELP' | awk '{print $3}' | tee "$OUT/served.txt" | tr '\n' ' '; echo

echo "== 2: workloads"
"$PY" h18_sample.py "$M" 10 "$OUT/samples-idle.jsonl"
for mode in matmul wide narrow copy stall launch; do
  "$PY" h18_sample.py "$M" $(( SECS + 40 )) "$OUT/samples-$mode.jsonl" &
  SP=$!
  docker run --rm --name h18-load --gpus all -v "$W:/lab:ro" -e TRITON_CACHE_DIR=/tmp/triton "$TORCH" \
    python /lab/h18_load.py $mode $SECS 2>"$OUT/load-$mode.err" | tee "$OUT/load-$mode.json"
  kill $SP 2>/dev/null || true; wait $SP 2>/dev/null || true
  sleep 5   # let clocks and power settle between workloads
done

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, statistics, sys
d = sys.argv[1]
def window(mode):
    s = [json.loads(l) for l in open('%s/samples-%s.jsonl' % (d, mode)) if l.strip()]
    if mode == 'idle':
        return s, {}
    w = json.load(open('%s/load-%s.json' % (d, mode)))
    return [x for x in s if w['t_start'] + 2 <= x['t'] <= w['t_end']], w   # skip the first 2 s of the window
facts = {}
print('%-7s %6s %6s %6s %7s %6s %5s  %-22s %-24s %s' % ('mode', 'util', 'smi', 'memutl', 'power', 'SM MHz', 'temp', 'clock events (share)', 'throttle s (power/therm)', 'useful work'))
for mode in ('idle', 'matmul', 'wide', 'narrow', 'copy', 'stall', 'launch'):
    s, w = window(mode)
    med = lambda k: statistics.median(x[k] for x in s if k in x)
    ev = {}
    for x in s:
        for k, v in x['clock_events'].items():
            if v > 0:
                ev[k] = ev.get(k, 0) + 1
    evs = ','.join('%s %.0f%%' % (k, 100 * v / len(s)) for k, v in sorted(ev.items())) or '-'
    thr = lambda k: (s[-1].get(k, 0) - s[0].get(k, 0)) if s else 0
    f = {'n': len(s), 'util': med('DCGM_FI_DEV_GPU_UTIL_RATIO'), 'smi_util': statistics.median(x['smi']['util'] for x in s if 'smi' in x) / 100,
         'mem_util': med('DCGM_FI_DEV_MEMORY_UTIL_RATIO'), 'power': med('DCGM_FI_DEV_BOARD_POWER_WATTS'),
         'sm_mhz': med('DCGM_FI_DEV_SM_CLOCK_HERTZ') / 1e6, 'sm_max_mhz': med('DCGM_FI_DEV_SM_MAX_CLOCK_HERTZ') / 1e6,
         'temp': med('DCGM_FI_DEV_GPU_TEMP_CELSIUS'), 'events': ev, 'power_throttle_s': thr('DCGM_FI_DEV_GPU_POWER_THROTTLE_SECONDS_TOTAL'),
         'thermal_throttle_s': thr('DCGM_FI_DEV_GPU_THERMAL_THROTTLE_SECONDS_TOTAL'), 'power_limit': med('DCGM_FI_DEV_BOARD_POWER_LIMIT_ENFORCED_WATTS'),
         'health_max': max(x['health_max'] for x in s), 'xid': max(x.get('DCGM_EXP_XID_ERRORS_COUNT', 0) for x in s),
         'health_codes': sorted({'%s/%s/%s' % (h.get('health_watch'), h.get('health_error_code'), h.get('health_error_severity')) for x in s for h in x.get('health', [])}),
         'span_s': s[-1]['t'] - s[0]['t'] if s else 0}
    work = ''
    for k, unit in (('tflops', 'TFLOPS'), ('gb_per_s', 'GB/s'), ('kernels_per_s', 'kernels/s')):
        if k in w:
            f[k] = w[k]; work = '%.2f %s' % (w[k], unit)
    facts[mode] = f
    print('%-7s %6.2f %6.2f %6.2f %6.1fW %6.0f %5.0f  %-22s %5.1f / %-17.1f %s' % (mode, f['util'], f['smi_util'], f['mem_util'], f['power'], f['sm_mhz'], f['temp'], evs[:22], f['power_throttle_s'], f['thermal_throttle_s'], work))
print('health results other than PASS: %s' % {k: v['health_codes'] for k, v in facts.items() if v['health_codes']})
print('SM max clock %.0f MHz; enforced power limit %.0f W; samples per window %s' % (facts['matmul']['sm_max_mhz'], facts['matmul']['power_limit'], {k: v['n'] for k, v in facts.items()}))
json.dump(facts, open(d + '/facts.json', 'w'), indent=1)
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
f = json.load(open(d + '/facts.json')); served = open(d + '/served.txt').read(); skipped = open(d + '/skipped.txt').read()
checks = [
  ('the exporter served utilisation, power, SM clock, temperature, energy and health', all(m in served for m in ('DCGM_FI_DEV_GPU_UTIL_RATIO', 'DCGM_FI_DEV_BOARD_POWER_WATTS', 'DCGM_FI_DEV_SM_CLOCK_HERTZ', 'DCGM_FI_DEV_GPU_TEMP_CELSIUS', 'DCGM_FI_DEV_GPU_ENERGY_JOULES_TOTAL', 'DCGM_EXP_GPU_HEALTH_STATUS'))),
  ('the SM profiling fields were refused on this GPU (profiling not supported)', 'Profiling is not supported' in skipped and 'DCGM_FI_PROF_SM_UTIL_RATIO' in skipped),
  ('every compute workload read >= 90% GPU utilisation (matmul, wide, narrow, copy)', all(f[m]['util'] >= 0.9 for m in ('matmul', 'wide', 'narrow', 'copy'))),
  ('narrow did <= 1/20 of the work of wide at a GPU utilisation within 10 points', f['narrow']['tflops'] <= f['wide']['tflops'] / 20 and abs(f['narrow']['util'] - f['wide']['util']) <= 0.1),
  ('power told them apart: narrow drew under 60% of the power of wide', f['narrow']['power'] < 0.6 * f['wide']['power']),
  ('memory utilisation separated memory-bound copy from compute-bound matmul (higher, and >= 0.5)', f['copy']['mem_util'] > f['matmul']['mem_util'] and f['copy']['mem_util'] >= 0.5),
  ('a stalled input pipeline showed as lower utilisation (0.3 to 0.85)', 0.3 <= f['stall']['util'] <= 0.85),
  ('DCGM and nvidia-smi agreed on utilisation within 15 points for every workload', all(abs(v['util'] - v['smi_util']) <= 0.15 for v in f.values())),
  ('matmul ran at the power cap: power_cap clock event in >= 50% of samples, power within 5% of the enforced limit', f['matmul']['events'].get('power_cap', 0) >= 0.5 * f['matmul']['n'] and f['matmul']['power'] >= 0.95 * f['matmul']['power_limit']),
  ('the power cap lowered the SM clock: matmul ran below wide and narrow', f['matmul']['sm_mhz'] < min(f['wide']['sm_mhz'], f['narrow']['sm_mhz'])),
  ('health: no FAIL; every WARN was the POWER watch reporting clock throttling (MONITOR); no XID errors', all(v['health_max'] <= 10 and v['xid'] == 0 and all(c == 'POWER/DCGM_FR_CLOCK_THROTTLE_POWER/MONITOR' for c in v['health_codes']) for v in f.values())),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
