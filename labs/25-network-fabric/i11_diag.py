"""I11: diagnose "A cannot reach B" layer by layer, from A, and name the first layer that fails.

  python3 i11_diag.py NAME PORT EXPECTED_IP
Runs, in order, and stops interpreting at the first failure (but prints every result):
  1 name     resolve NAME (the system resolver: /etc/hosts, then DNS); is the answer EXPECTED_IP?
  2 route    does this host have a route to the address (ip route get)?
  3 reach    do small ICMP echoes get answers (ping)?
  4 path     where does a traceroute stop?
  5 port     does a TCP connection to PORT succeed, get refused (RST), or time out?
  6 size     does a large response arrive (HTTP GET of 100 kB with a 5 s timeout), or only a small one?
Prints one JSON object with each layer's result and "verdict": the first failing layer and a short reason.
"""
import json, socket, subprocess, sys, time

name, port, expected = sys.argv[1], int(sys.argv[2]), sys.argv[3]
r = {}
run = lambda *c: subprocess.run(list(c), capture_output=True, text=True)

try:
    addr = socket.gethostbyname(name)
except OSError as e:
    addr = None
r['name'] = {'address': addr, 'ok': addr == expected}
target = addr or expected
rt = run('ip', 'route', 'get', target)
r['route'] = {'output': (rt.stdout or rt.stderr).strip().splitlines()[0] if (rt.stdout or rt.stderr) else '', 'ok': rt.returncode == 0 and 'unreachable' not in rt.stdout}
pg = run('ping', '-c', '3', '-W', '1', '-q', target)
r['reach'] = {'ok': ' 0% packet loss' in pg.stdout or (' 0 received' not in pg.stdout and 'received' in pg.stdout and pg.returncode == 0)}
tr = run('traceroute', '-n', '-q', '1', '-w', '1', '-m', '8', target)
hops = [l.split()[1] for l in tr.stdout.splitlines()[1:] if len(l.split()) > 1 and l.split()[1] != '*']   # '*': no answer
r['path'] = {'hops': hops, 'reached': target in hops}
s = socket.socket(); s.settimeout(3)
t0 = time.time()
try:
    s.connect((target, port)); state = 'open'
except ConnectionRefusedError:
    state = 'refused'
except (socket.timeout, OSError) as e:
    state = 'timeout' if isinstance(e, socket.timeout) else 'error: %s' % e
s.close()
r['port'] = {'state': state, 'ok': state == 'open', 'seconds': round(time.time() - t0, 2)}
big = None
if state == 'open':
    small = run('curl', '-s', '-o', '/dev/null', '-w', '%{http_code} %{size_download}', '--max-time', '5', 'http://%s:%d/small' % (target, port)).stdout
    big = run('curl', '-s', '-o', '/dev/null', '-w', '%{http_code} %{size_download}', '--max-time', '5', 'http://%s:%d/big' % (target, port)).stdout
    r['size'] = {'small': small, 'big': big, 'ok': big.startswith('200 102400')}
else:
    r['size'] = {'ok': None}

if not r['name']['ok']:
    v = ('name', 'resolved to %s, expected %s' % (addr, expected))
elif not r['route']['ok']:
    v = ('route', 'no route on the client: %s' % r['route']['output'])
elif not r['reach']['ok'] and not r['path']['reached']:
    v = ('network path', 'no ICMP answer; traceroute stopped after %s' % (r['path']['hops'][-1] if r['path']['hops'] else 'the first hop'))
elif state == 'refused':
    v = ('service', 'host reachable, port %d refused: nothing listening' % port)
elif state != 'open':
    v = ('filter', 'host reachable, port %d %s: something drops the connection' % (port, state))
elif not r['size']['ok']:
    v = ('MTU', 'small responses work, a 100 kB response does not (%s): likely an MTU black hole' % big)
else:
    v = ('none', 'everything works')
r['verdict'] = {'layer': v[0], 'reason': v[1]}
print(json.dumps(r))
