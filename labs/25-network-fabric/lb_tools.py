"""I5: small servers and clients for the load-balancer lab (standard library only).

  python3 lb_tools.py serve PORT            HTTP: /id returns the host name; /big returns 50 MB
  python3 lb_tools.py echo PORT             TCP: echoes each line prefixed with the host name
  python3 lb_tools.py ok PORT               HTTP: 200 "ok" for any GET or POST (a stand-in application, I9)
  python3 lb_tools.py sizes PORT            HTTP: /small returns 3 bytes, /big 100 kB (I11)
  python3 lb_tools.py hold HOST PORT SECS   one TCP connection; sends a numbered line every 100 ms and prints one JSON
                                            object: lines answered, backends that answered, how it ended
  python3 lb_tools.py many HOST PORT N      N short HTTP requests to /id; prints the count per backend as JSON
"""
import collections, http.server, json, socket, socketserver, sys, time

mode = sys.argv[1]
HOST = socket.gethostname()
if mode == 'serve':
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = HOST.encode() if self.path == '/id' else b'x' * 50_000_000
            self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers()
            self.wfile.write(body)
        def log_message(self, *a):
            pass
    http.server.ThreadingHTTPServer(('0.0.0.0', int(sys.argv[2])), H).serve_forever()
elif mode == 'sizes':   # I11: /small returns 3 bytes, /big returns 100 kB
    class Z(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = b'x' * 102400 if self.path == '/big' else b'ok\n'
            self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers()
            self.wfile.write(body)
        def log_message(self, *a):
            pass
    http.server.ThreadingHTTPServer(('0.0.0.0', int(sys.argv[2])), Z).serve_forever()
elif mode == 'ok':
    class O(http.server.BaseHTTPRequestHandler):
        def reply(self):
            n = int(self.headers.get('Content-Length') or 0)
            if n:
                self.rfile.read(n)
            self.send_response(200); self.send_header('Content-Length', '3'); self.end_headers(); self.wfile.write(b'ok\n')
        do_GET = do_POST = reply
        def log_message(self, *a):
            pass
    http.server.ThreadingHTTPServer(('0.0.0.0', int(sys.argv[2])), O).serve_forever()
elif mode == 'echo':
    class E(socketserver.StreamRequestHandler):
        def handle(self):
            for line in self.rfile:
                self.wfile.write(HOST.encode() + b' ' + line)
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    socketserver.ThreadingTCPServer(('0.0.0.0', int(sys.argv[2])), E).serve_forever()
elif mode == 'hold':
    host, port, secs = sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    s = socket.create_connection((host, port), timeout=2)
    f = s.makefile('rwb')
    answered, backends, end, t0, i = 0, [], 'completed', time.time(), 0
    while time.time() - t0 < secs:
        try:
            f.write(b'%d\n' % i); f.flush()
            reply = f.readline()
            if not reply:
                end = 'closed by peer'; break
            answered += 1
            b = reply.split()[0].decode()
            if not backends or backends[-1] != b:
                backends.append(b)
        except ConnectionResetError:
            end = 'reset'; break
        except socket.timeout:
            end = 'timed out (no reply in 2 s)'; break
        i += 1; time.sleep(0.1)
    print(json.dumps({'sent': i + 1 if end != 'completed' else i, 'answered': answered, 'backends': backends, 'end': end}))
elif mode == 'many':
    host, port, n = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
    c = collections.Counter()
    for _ in range(n):
        s = socket.create_connection((host, port), timeout=5)
        s.sendall(b'GET /id HTTP/1.0\r\n\r\n')
        data = b''
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
        s.close()
        c[data.split(b'\r\n\r\n', 1)[1].decode()] += 1
    print(json.dumps(dict(sorted(c.items()))))
