"""Part I: timed fabric events, run inside a router container so that every timestamp uses the Docker VM's clock.

  python3 fab_events.py now                         print the time in ms
  python3 fab_events.py linksdown PREFIX            take down every interface with an address in PREFIX (e.g. 10.255.)
                                                    and print the time just before, in ms
  python3 fab_events.py blackhole PREFIX            drop everything leaving the interfaces with an address in PREFIX
                                                    (tc netem loss 100%): a silent failure, links stay up and the
                                                    router announces nothing; print the time just before, in ms
  python3 fab_events.py unblackhole PREFIX          remove those qdiscs
  python3 fab_events.py waitpaths DEST PATHS SECS   poll 'ip route show DEST' every 50 ms until it has PATHS next hops
                                                    (1 = a single 'via'); print the time it happened, in ms, or -1
"""
import re, subprocess, sys, time

ms = lambda: int(time.time() * 1000)
cmd = sys.argv[1]
if cmd == 'now':
    print(ms())
elif cmd == 'linksdown':
    out = subprocess.run(['ip', '-o', '-4', 'addr', 'show'], capture_output=True, text=True).stdout
    ifs = sorted({l.split()[1] for l in out.splitlines() if l.split()[3].startswith(sys.argv[2])})
    t = ms()
    for i in ifs:
        subprocess.run(['ip', 'link', 'set', i, 'down'])
    print(t)
elif cmd in ('blackhole', 'unblackhole'):
    out = subprocess.run(['ip', '-o', '-4', 'addr', 'show'], capture_output=True, text=True).stdout
    ifs = sorted({l.split()[1] for l in out.splitlines() if l.split()[3].startswith(sys.argv[2])})
    t = ms()
    for i in ifs:
        if cmd == 'blackhole':
            subprocess.run(['tc', 'qdisc', 'replace', 'dev', i, 'root', 'netem', 'loss', '100%'], check=True)
        else:
            subprocess.run(['tc', 'qdisc', 'del', 'dev', i, 'root'])
    print(t)
elif cmd == 'waitpaths':
    dest, want, secs = sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    end = time.time() + secs
    while time.time() < end:
        r = subprocess.run(['ip', 'route', 'show', dest], capture_output=True, text=True).stdout
        n = r.count('nexthop via') or (1 if ' via ' in r else 0)
        if n == want:
            print(ms()); break
        time.sleep(0.05)
    else:
        print(-1)
