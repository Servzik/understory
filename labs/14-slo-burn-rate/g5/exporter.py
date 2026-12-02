"""G5: a Prometheus exporter with a cardinality knob (standard library only).
Serves SERIES series of g5_items_total{shard="0".."SERIES-1"} on :9100/metrics; each value grows by one per scrape.
GET /set?series=N changes the number of series at run time (to push a tenant over its limit).
"""
import os, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
state = {'series': int(os.environ.get('SERIES', '200')), 'n': 0}
lock = threading.Lock()

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        if u.path == '/set':
            state['series'] = int(parse_qs(u.query)['series'][0]); body = 'series=%d\n' % state['series']
        else:
            with lock:
                state['n'] += 1; n = state['n']
            body = '# TYPE g5_items_total counter\n' + ''.join('g5_items_total{shard="%d"} %d\n' % (i, n) for i in range(state['series']))
        self.send_response(200); self.send_header('Content-Type', 'text/plain; version=0.0.4'); self.end_headers(); self.wfile.write(body.encode())
    def log_message(self, *a): pass

ThreadingHTTPServer(('0.0.0.0', 9100), H).serve_forever()
