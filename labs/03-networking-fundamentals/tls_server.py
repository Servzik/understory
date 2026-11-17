"""Minimal HTTPS server for the A13 lab.

usage: tls_server.py PORT CHAIN_PEM KEY_PEM [--sni NAME=CHAIN:KEY ...] [--client-ca CA_PEM] [--max-tls 1.2]

CHAIN_PEM is what the server sends: the leaf certificate, optionally followed by intermediates.
--sni adds another certificate chosen when the client's SNI equals NAME.
--client-ca makes the server REQUIRE a client certificate signed by that CA (mutual TLS).
Every response body says which certificate was used and the client certificate's subject, if any.
"""
import argparse
import http.server
import ssl

p = argparse.ArgumentParser()
p.add_argument("port", type=int)
p.add_argument("chain")
p.add_argument("key")
p.add_argument("--sni", action="append", default=[])
p.add_argument("--client-ca")
p.add_argument("--max-tls", choices=["1.2", "1.3"], default="1.3")
p.add_argument("--nagle", action="store_true", help="leave Nagle's algorithm on (no TCP_NODELAY)")
a = p.parse_args()


def make_ctx(chain, key):
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(chain, key)
    c.maximum_version = ssl.TLSVersion.TLSv1_2 if a.max_tls == "1.2" else ssl.TLSVersion.TLSv1_3
    if a.client_ca:
        c.verify_mode = ssl.CERT_REQUIRED
        c.load_verify_locations(a.client_ca)
    return c


default_ctx = make_ctx(a.chain, a.key)
by_name = {}
for spec in a.sni:
    name, files = spec.split("=", 1)
    chain, key = files.split(":", 1)
    by_name[name] = make_ctx(chain, key)


def pick(sock, server_name, _ctx):
    if server_name in by_name:
        sock.context = by_name[server_name]


default_ctx.sni_callback = pick


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        peer = self.connection.getpeercert()
        who = dict(x[0] for x in peer.get("subject", ())).get("commonName", "-") if peer else "-"
        body = f"tls={self.connection.version()} client_cert_cn={who}\n".encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


srv = http.server.ThreadingHTTPServer(("0.0.0.0", a.port), H)
if not a.nagle:
    # Accepted sockets inherit TCP_NODELAY from the listening socket on Linux. Without it, the
    # server's handshake flight, written in several pieces, can wait an extra round trip (A11).
    import socket
    srv.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
srv.socket = default_ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
