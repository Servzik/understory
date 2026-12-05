"""H18: sample DCGM Exporter (and nvidia-smi, for comparison) once a second, standard library only.

  python h18_sample.py DCGM_URL SECONDS OUT_JSONL
Writes one JSON object per sample: wall time, the DCGM gauges and counters below (summed over GPUs; this lab has
one), the active clock events in DCGM Exporter's window, and nvidia-smi's own utilisation, power and clock readings.
"""
import json, re, subprocess, sys, time, urllib.request

url, secs, out = sys.argv[1], float(sys.argv[2]), sys.argv[3]
WANT = ('DCGM_FI_DEV_GPU_UTIL_RATIO', 'DCGM_FI_DEV_MEMORY_UTIL_RATIO', 'DCGM_FI_DEV_BOARD_POWER_WATTS',
        'DCGM_FI_DEV_SM_CLOCK_HERTZ', 'DCGM_FI_DEV_SM_MAX_CLOCK_HERTZ', 'DCGM_FI_DEV_MEMORY_CLOCK_HERTZ',
        'DCGM_FI_DEV_GPU_TEMP_CELSIUS', 'DCGM_FI_DEV_GPU_ENERGY_JOULES_TOTAL', 'DCGM_FI_DEV_FB_USED_BYTES',
        'DCGM_FI_DEV_BOARD_POWER_LIMIT_ENFORCED_WATTS', 'DCGM_FI_DEV_GPU_POWER_THROTTLE_SECONDS_TOTAL',
        'DCGM_FI_DEV_GPU_THERMAL_THROTTLE_SECONDS_TOTAL', 'DCGM_EXP_XID_ERRORS_COUNT')
LINE = re.compile(r'^([A-Z_]+)(\{[^}]*\})?\s+(\S+)$')
SMI = 'utilization.gpu,utilization.memory,power.draw,clocks.sm,clocks_event_reasons.active'

end = time.time() + secs
with open(out, 'a') as f:
    while time.time() < end:
        t = time.time()
        s = {'t': t, 'clock_events': {}, 'health_max': 0}
        try:
            body = urllib.request.urlopen(url, timeout=2).read().decode()
            for line in body.splitlines():
                m = LINE.match(line)
                if not m:
                    continue
                name, labels, val = m.group(1), m.group(2) or '', float(m.group(3))
                if name in WANT:
                    s[name] = s.get(name, 0) + val
                elif name == 'DCGM_EXP_CLOCK_EVENTS_COUNT':
                    ev = re.search(r'clock_event="([^"]+)"', labels)
                    if ev:
                        s['clock_events'][ev.group(1)] = val
                elif name == 'DCGM_EXP_GPU_HEALTH_STATUS':
                    s['health_max'] = max(s['health_max'], val)
                    if val > 0:   # keep the watch, code and category of anything not PASS
                        s.setdefault('health', []).append(dict(re.findall(r'(health_[a-z_]+)="([^"]*)"', labels), value=val))
        except Exception as e:
            s['error'] = str(e)
        try:
            r = subprocess.run(['nvidia-smi', '--query-gpu=' + SMI, '--format=csv,noheader,nounits'],
                               capture_output=True, text=True, timeout=5).stdout.strip().split(', ')
            s['smi'] = {'util': float(r[0]), 'mem_util': float(r[1]), 'power_w': float(r[2]), 'sm_mhz': float(r[3]),
                        'event_reasons': r[4]}
        except Exception as e:
            s['smi_error'] = str(e)
        f.write(json.dumps(s) + '\n'); f.flush()
        time.sleep(max(0, 1 - (time.time() - t)))
