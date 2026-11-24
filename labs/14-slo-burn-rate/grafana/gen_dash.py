"""Dashboards as code for the G6 lab: generate a RED dashboard (requests, errors, duration) plus saturation
for one service as Grafana dashboard JSON, from a few parameters. The lab uses Prometheus's own HTTP API as
the service, because Prometheus instruments it with a request counter by handler and code and a latency
histogram.

  gen_dash.py OUT.json UID TITLE [TAG ...]
"""
import json, sys

DS = {"type": "prometheus", "uid": "prom"}


def target(expr, legend, ref):
    return {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref, "range": True}


def panel(pid, title, kind, targets, x, y, w=12, h=8, unit=None, desc="", red_above=None):
    p = {"id": pid, "type": kind, "title": title, "description": desc, "datasource": DS,
         "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets,
         "fieldConfig": {"defaults": {}, "overrides": []}, "options": {}}
    if unit:
        p["fieldConfig"]["defaults"]["unit"] = unit
    if red_above is not None:  # meaningful colour: green below the threshold, red above it
        p["fieldConfig"]["defaults"]["thresholds"] = {"mode": "absolute", "steps": [
            {"color": "green", "value": None}, {"color": "red", "value": red_above}]}
        p["fieldConfig"]["defaults"]["custom"] = {"thresholdsStyle": {"mode": "line"}}
    return p


def red_dashboard(uid, title, tags):
    sel = 'job="prometheus", handler=~"$handler"'
    rate = "[$__rate_interval]"
    panels = [
        panel(1, "Requests per second by handler", "timeseries",
              [target('sum by (handler) (rate(prometheus_http_requests_total{%s}%s))' % (sel, rate), "{{handler}}", "A")],
              0, 0, unit="reqps", desc="Rate: how much work the service is doing."),
        panel(2, "Error ratio (5xx)", "timeseries",
              [target('sum(rate(prometheus_http_requests_total{%s, code=~"5.."}%s)) / sum(rate(prometheus_http_requests_total{%s}%s))'
                      % (sel, rate, sel, rate), "5xx ratio", "A")],
              12, 0, unit="percentunit", desc="Errors: share of requests that failed (5xx); the red line is 1%.", red_above=0.01),
        panel(3, "Latency p50, p90, p99", "timeseries",
              [target('histogram_quantile(%s, sum by (le) (rate(prometheus_http_request_duration_seconds_bucket{%s}%s)))' % (q, sel, rate),
                      "p%s" % int(float(q) * 100), ref) for q, ref in (("0.5", "A"), ("0.9", "B"), ("0.99", "C"))],
              0, 8, unit="s", desc="Duration: from the histogram; quantiles interpolate within buckets (G4)."),
        panel(4, "Saturation: query engine concurrency in use", "timeseries",
              [target('prometheus_engine_queries{job="prometheus"} / prometheus_engine_queries_concurrent_max{job="prometheus"}', "in use", "A")],
              12, 8, unit="percentunit", desc="Saturation: queries running against the concurrency limit; above it, queries queue.", red_above=0.8),
        panel(5, "Head series", "stat",
              [target('prometheus_tsdb_head_series{job="prometheus"}', "head series", "A")],
              0, 16, w=6, h=4, unit="short", desc="Cardinality of this Prometheus (G3)."),
    ]
    return {
        "uid": uid, "title": title, "tags": tags, "editable": False, "schemaVersion": 41,
        "time": {"from": "now-1h", "to": "now"}, "refresh": "30s",
        "links": [{"title": "Prometheus targets", "type": "link", "url": "http://localhost:9098/targets", "targetBlank": True},
                  {"title": "Runbook (placeholder)", "type": "link", "url": "https://example.com/runbooks/prometheus-api", "targetBlank": True}],
        "templating": {"list": [{
            "name": "handler", "type": "query", "datasource": DS, "includeAll": True, "multi": True,
            "allValue": ".*", "current": {"text": "All", "value": "$__all"},
            "query": {"query": "label_values(prometheus_http_requests_total{job=\"prometheus\"}, handler)", "refId": "V"},
            "refresh": 2}]},
        "panels": panels,
    }


if __name__ == "__main__":
    out, uid, title = sys.argv[1], sys.argv[2], sys.argv[3]
    d = red_dashboard(uid, title, sys.argv[4:] or ["red", "generated"])
    with open(out, "w", newline="\n") as f:
        json.dump(d, f, indent=2)
    n_t = sum(len(p["targets"]) for p in d["panels"])
    print("%s: %d panels, %d queries" % (uid, len(d["panels"]), n_t))
