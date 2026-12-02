"""A tiny HTTPS webhook server for the C21 lab (standard library only).

  POST /convert   CRD conversion for Widget: v1 spec.count <-> v2 spec.size
  POST /validate  admission: deny ConfigMaps labelled forbidden=yes, allow everything else
  POST /slow      admission: sleep 5 s, then allow (to test timeoutSeconds)
"""
import json, ssl, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def convert(review):
    req = review['request']
    want = req['desiredAPIVersion']
    out = []
    for obj in req['objects']:
        spec = dict(obj.get('spec') or {})
        if want.endswith('/v2') and 'count' in spec:
            spec['size'] = spec.pop('count')
        elif want.endswith('/v1') and 'size' in spec:
            spec['count'] = spec.pop('size')
        obj = dict(obj, apiVersion=want, spec=spec)
        out.append(obj)
    return {'apiVersion': review['apiVersion'], 'kind': 'ConversionReview',
            'response': {'uid': req['uid'], 'convertedObjects': out, 'result': {'status': 'Success'}}}


def admit(review, slow=False):
    req = review['request']
    if slow:
        time.sleep(5)
    labels = ((req.get('object') or {}).get('metadata') or {}).get('labels') or {}
    resp = {'uid': req['uid'], 'allowed': True}
    if labels.get('forbidden') == 'yes':
        resp = {'uid': req['uid'], 'allowed': False,
                'status': {'code': 403, 'message': 'c21 webhook: label forbidden=yes is not allowed'}}
    return {'apiVersion': 'admission.k8s.io/v1', 'kind': 'AdmissionReview', 'response': resp}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path.startswith('/convert'):
            out = convert(body)
        elif self.path.startswith('/validate'):
            out = admit(body)
        elif self.path.startswith('/slow'):
            out = admit(body, slow=True)
        else:
            self.send_response(404); self.end_headers(); return
        data = json.dumps(out).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        sys.stderr.write('%s %s\n' % (self.path, fmt % args))


if __name__ == '__main__':
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain('/tls/tls.crt', '/tls/tls.key')
    srv = ThreadingHTTPServer(('0.0.0.0', 8443), Handler)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    srv.serve_forever()
