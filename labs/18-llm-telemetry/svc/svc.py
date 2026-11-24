"""One small HTTP service for the G7 tracing lab, instrumented by hand with the OpenTelemetry SDK so every step
of context propagation is visible. The role comes from SERVICE (frontend, checkout, payment):

  frontend  GET /checkout?n=I&run=R  -> checkout GET /checkout?n=I&run=R
  checkout  GET /checkout            -> payment  GET /pay
  payment   GET /pay                 -> an internal "charge card" span; for every request whose n % 50 == 0
                                        the first attempt fails (span status ERROR) and is retried inside
                                        payment, so the request still succeeds; sleeps 600 ms when n % 100 == 7

Each response carries the chain of traceparent headers each hop received. Settings (environment):
  SERVICE, DOWNSTREAM (URL of the next hop), PROPAGATE (0 disables header injection),
  OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_TRACES_SAMPLER and OTEL_TRACES_SAMPLER_ARG (read by the SDK).
"""
import json, os, time, urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from opentelemetry import propagate, trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace import SpanKind, Status, StatusCode

SERVICE = os.environ["SERVICE"]
DOWNSTREAM = os.environ.get("DOWNSTREAM", "")
PROPAGATE = os.environ.get("PROPAGATE", "1") != "0"

provider = TracerProvider(resource=Resource.create({"service.name": SERVICE}))  # sampler from OTEL_TRACES_SAMPLER
provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(), schedule_delay_millis=500))
trace.set_tracer_provider(provider)
tracer = trace.get_tracer("lab.g7")
attempts = {}


def call(url, run, n):
    """A client span around one outgoing request; returns (status, body)."""
    with tracer.start_as_current_span("GET " + urllib.parse.urlparse(url).path, kind=SpanKind.CLIENT) as span:
        headers = {}
        if PROPAGATE:
            propagate.inject(headers)  # writes traceparent (and tracestate, baggage) from the current context
        span.set_attribute("http.request.method", "GET")
        span.set_attribute("server.address", urllib.parse.urlparse(url).hostname)
        span.set_attribute("lab.run", run); span.set_attribute("lab.n", n)
        req = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, body = r.status, r.read().decode()
        except urllib.error.HTTPError as e:
            status, body = e.code, e.read().decode()
        span.set_attribute("http.response.status_code", status)
        if status >= 500:
            span.set_status(Status(StatusCode.ERROR))
        return status, body


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        n, run = int(q.get("n", "0")), q.get("run", "")
        ctx = propagate.extract({k.lower(): v for k, v in self.headers.items()})  # header names arrive as sent (Traceparent)
        with tracer.start_as_current_span("GET " + u.path, context=ctx, kind=SpanKind.SERVER) as span:
            span.set_attribute("http.request.method", "GET"); span.set_attribute("url.path", u.path)
            span.set_attribute("lab.run", run); span.set_attribute("lab.n", n)
            seen = self.headers.get("traceparent", "")
            status, chain = 200, []
            if SERVICE == "payment":
                if n % 100 == 7:
                    time.sleep(0.6)
                # the card provider call, as an internal span; it times out once for every 50th request and is
                # retried inside payment, so the request succeeds and only this span carries the error
                for attempt in (1, 2):
                    with tracer.start_as_current_span("charge card", kind=SpanKind.INTERNAL) as charge:
                        charge.set_attribute("lab.run", run); charge.set_attribute("lab.n", n)
                        charge.set_attribute("lab.attempt", attempt)
                        if n % 50 == 0 and attempt == 1:
                            charge.record_exception(TimeoutError("card provider timed out"))
                            charge.set_status(Status(StatusCode.ERROR, "card provider timed out"))
                            continue
                    break
            else:
                url = "%s?%s" % (DOWNSTREAM, urllib.parse.urlencode({"n": n, "run": run}))
                s, body = call(url, run, n)
                status = 200 if s < 500 else 502
                try:
                    chain = json.loads(body).get("chain", [])
                except ValueError:
                    chain = []
            span.set_attribute("http.response.status_code", status)
            if status >= 500:
                span.set_status(Status(StatusCode.ERROR))
            tid = format(span.get_span_context().trace_id, "032x")
            out = json.dumps({"service": SERVICE, "status": status,
                              "chain": [{"service": SERVICE, "received_traceparent": seen, "trace_id": tid}] + chain}).encode()
        self.send_response(status); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
