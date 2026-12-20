"""A19: a worker that takes a lock in etcd, works, and writes its result to a store. Standard library only.

  python a19_worker.py NAME ETCD STORE LEASE_TTL WORK_SECONDS

The lock is an etcd key attached to a lease, created only if it does not exist. The key's create_revision is the fencing
token: etcd's revision only ever grows, so a later holder always has a larger token. The worker does NOT re-check the lock
before writing, and could not do so safely: it can be frozen between the check and the write.
"""
import base64
import json
import sys
import threading
import time
import urllib.request

name, etcd, store, ttl, work = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), float(sys.argv[5])
b64 = lambda s: base64.b64encode(s.encode()).decode()


def log(event, **kw):
    sys.stdout.write(json.dumps({"t": round(time.time(), 2), "who": name, "event": event, **kw}) + "\n")
    sys.stdout.flush()


def post(url, body):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.load(r)


lease = post(f"{etcd}/v3/lease/grant", {"TTL": ttl})["ID"]


def keepalive():
    while True:
        time.sleep(ttl / 3)
        try:
            alive = int(post(f"{etcd}/v3/lease/keepalive", {"ID": lease})["result"].get("TTL", 0)) > 0
        except Exception as e:
            alive = repr(e)
        if alive is not True:
            log("lease_lost", detail=str(alive))
            return


while True:
    r = post(f"{etcd}/v3/kv/txn", {
        "compare": [{"key": b64("lock"), "target": "CREATE", "create_revision": "0"}],
        "success": [{"request_put": {"key": b64("lock"), "value": b64(name), "lease": lease}}],
        "failure": [{"request_range": {"key": b64("lock")}}]})
    if r.get("succeeded"):
        token = int(r["header"]["revision"])
        break
    post(f"{etcd}/v3/lease/keepalive", {"ID": lease})
    time.sleep(0.2)
log("locked", token=token)
threading.Thread(target=keepalive, daemon=True).start()
time.sleep(work)                                     # the launcher freezes worker A in here
for path in ("plain", "fenced"):
    log("wrote", store=path, accepted=post(f"{store}/{path}", {"who": name, "token": token})["accepted"])
