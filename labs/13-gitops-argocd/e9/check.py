"""E9 analysis job: send N requests to URL, fail (exit 1) if the error rate is above MAX_ERRORS (a fraction)."""
import os, sys, time, urllib.request, urllib.error
url = os.environ['URL']; n = int(os.environ.get('N', '200')); limit = float(os.environ.get('MAX_ERRORS', '0.02'))
bad = 0
for i in range(n):
    try:
        urllib.request.urlopen(url, timeout=2).read()
    except Exception:
        bad += 1
    time.sleep(0.02)
rate = bad / n
print('requests %d errors %d rate %.3f limit %.3f -> %s' % (n, bad, rate, limit, 'FAIL' if rate > limit else 'PASS'))
sys.exit(1 if rate > limit else 0)
