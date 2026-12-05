"""I8: one service, two front doors (standard library only).

  python3 zt_server.py CERT KEY CA
  :8080  plain HTTP that trusts the network: anyone who can reach it is served
  :8443  mutual TLS: the client must present a certificate from CA; access is decided per request from the
         workload identity in the certificate's URI SAN (SPIFFE style):
           /health  any authenticated workload
           /orders  only spiffe://lab.test/frontend
Every decision is printed as one JSON line (port, identity, path, decision) to stdout.
"""
import http.server, json, ssl, sys, threading

cert, key, ca = sys.argv[1:4]
POLICY = {'/health': None, '/orders': {'spiffe://lab.test/frontend'}}   # None: any authenticated identity


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ident, port = None, self.server.server_address[1]
        if isinstance(self.connection, ssl.SSLSocket):
            sans = self.connection.getpeercert().get('subjectAltName', ())
            ident = next((v for t, v in sans if t == 'URI'), None)
            allowed = self.path in POLICY and (POLICY[self.path] is None or ident in POLICY[self.path])
        else:
            allowed = True                                                  # the network is the credential
        print(json.dumps({'port': port, 'identity': ident, 'path': self.path, 'decision': 'allow' if allowed else 'deny'}), flush=True)
        body = (b'orders: 42\n' if self.path == '/orders' else b'ok\n') if allowed else b'forbidden\n'
        self.send_response(200 if allowed else 403); self.send_header('Content-Length', str(len(body))); self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


plain = http.server.ThreadingHTTPServer(('0.0.0.0', 8080), H)
tls = http.server.ThreadingHTTPServer(('0.0.0.0', 8443), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
ctx.load_verify_locations(ca)
ctx.verify_mode = ssl.CERT_REQUIRED
tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
threading.Thread(target=plain.serve_forever, daemon=True).start()
tls.serve_forever()
