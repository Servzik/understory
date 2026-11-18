"""A tiny Kubernetes controller for the C7 lab, using only the Python standard library.

It copies every ConfigMap labelled mirror=yes in SOURCE_NS to a ConfigMap of the same name in
TARGET_NS, keeps the copy's data equal to the source, and deletes the copy when the source is
deleted. Owner references cannot point across namespaces, so it uses a finalizer on the source to
run its cleanup before the source disappears.

The shape is the one client-go controllers use, cut down to fit on a page:
  list, then watch from the list's resourceVersion (an informer without the cache); a watch that
  ends is resumed from the last resourceVersion, and only a 410 or an error causes a new list;
  every event only puts the object's name on a work queue, where a name already waiting is not
  added twice;
  one worker takes a name and reconciles: it reads the current source and target and makes the
  target match, whatever the events were;
  a periodic resync puts every name back on the queue, which repairs drift nobody announced (client-go's
  resync replays its cache instead of listing again; this one lists, which is simpler and costs a call);
  the worker takes a key off the queue before its WORK_DELAY sleep, so events that arrive during the
  sleep queue the key once more (as client-go's queue does for a key being processed).
WORK_DELAY makes each reconcile slow on purpose, so that the lab can see the queue merge events.
"""
import json, os, ssl, threading, time, urllib.error, urllib.parse, urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
API = "https://kubernetes.default.svc"
SRC, DST = os.environ.get("SOURCE_NS", "c7"), os.environ.get("TARGET_NS", "c7-mirror")
FINALIZER = "handbook.example/mirror"
RESYNC = float(os.environ.get("RESYNC_SECONDS", "15"))
WORK_DELAY = float(os.environ.get("WORK_DELAY", "2"))
CTX = ssl.create_default_context(cafile=f"{SA}/ca.crt")


LOG_LOCK = threading.Lock()


def log(**kv):
    with LOG_LOCK:                               # two threads log; keep their lines whole
        print(json.dumps({"t": round(time.time(), 3), **kv}), flush=True)


def call(method, path, body=None, ctype="application/json", stream=False, timeout=30):
    token = open(f"{SA}/token").read()
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method,
                                 headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
    try:
        resp = urllib.request.urlopen(req, context=CTX, timeout=timeout)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")
    return (resp.status, resp) if stream else (resp.status, json.loads(resp.read() or b"{}"))


class Queue:
    """A set-backed FIFO: adding a name that is already waiting does nothing."""
    def __init__(self):
        self.items, self.cv = [], threading.Condition()

    def add(self, name):
        with self.cv:
            if name not in self.items:
                self.items.append(name)
                self.cv.notify()

    def get(self):
        with self.cv:
            while not self.items:
                self.cv.wait()
            return self.items.pop(0)


queue = Queue()
SEL = urllib.parse.quote("mirror=yes")


def list_sources():
    code, body = call("GET", f"/api/v1/namespaces/{SRC}/configmaps?labelSelector={SEL}")
    if code != 200:
        raise RuntimeError(f"list failed: {code} {body}")
    for item in body["items"]:
        queue.add(item["metadata"]["name"])
    # Copies whose source is gone (deleted while nobody watched, without our finalizer) also need a look.
    code, mirrors = call("GET", f"/api/v1/namespaces/{DST}/configmaps?labelSelector={SEL}")
    for item in mirrors.get("items", []):
        queue.add(item["metadata"]["name"])
    return body["metadata"]["resourceVersion"], len(body["items"])


def forever(loop):
    """Keep a background loop alive: log the error, back off, start it again (a reflector does this)."""
    def run():
        while True:
            try:
                loop()
            except Exception as e:
                log(msg="error", loop=loop.__name__, error=str(e))
                time.sleep(2)
    return run


def watch_loop():
    rv, n = list_sources()
    log(msg="listed", resourceVersion=rv, objects=n)
    while True:                                  # a watch that ends (timeoutSeconds) resumes from rv
        code, resp = call("GET", f"/api/v1/namespaces/{SRC}/configmaps?watch=1&labelSelector={SEL}"
                          f"&resourceVersion={rv}&allowWatchBookmarks=true&timeoutSeconds=60",
                          stream=True, timeout=90)
        if code != 200:
            rv, n = list_sources(); log(msg="relisted", reason=code, objects=n); continue
        for line in resp:
            ev = json.loads(line)
            if ev["type"] == "ERROR":            # 410 Gone: our resourceVersion is too old
                rv, n = list_sources(); log(msg="relisted", reason=ev["object"].get("code"), objects=n)
                break
            rv = ev["object"]["metadata"]["resourceVersion"]
            if ev["type"] == "BOOKMARK":
                continue
            name = ev["object"]["metadata"]["name"]
            log(msg="event", type=ev["type"], name=name, rv=rv)
            queue.add(name)


def resync_loop():
    while True:
        time.sleep(RESYNC)
        _, n = list_sources()
        log(msg="resync", objects=n)


def reconcile(name):
    code, src = call("GET", f"/api/v1/namespaces/{SRC}/configmaps/{name}")
    code_d, dst = call("GET", f"/api/v1/namespaces/{DST}/configmaps/{name}")
    if code not in (200, 404) or code_d not in (200, 404):   # unknown state: do nothing, retry
        raise RuntimeError(f"read source {code}, copy {code_d}")
    gone = code == 404 or src.get("metadata", {}).get("labels", {}).get("mirror") != "yes"
    deleting = code == 200 and "deletionTimestamp" in src["metadata"]
    if gone or deleting:
        if code_d == 200:
            c, _ = call("DELETE", f"/api/v1/namespaces/{DST}/configmaps/{name}")
            if c not in (200, 202, 404):         # cleanup failed: keep the finalizer, retry later
                raise RuntimeError(f"delete copy: {c}")
        if code == 200 and FINALIZER in src["metadata"].get("finalizers", []):
            rest = [f for f in src["metadata"]["finalizers"] if f != FINALIZER]
            c, _ = call("PATCH", f"/api/v1/namespaces/{SRC}/configmaps/{name}",
                        {"metadata": {"finalizers": rest or None, "resourceVersion": src["metadata"]["resourceVersion"]}},
                        "application/merge-patch+json")
            if c not in (200, 404):
                raise RuntimeError(f"removing finalizer: {c}")
        return "deleted copy" if code_d == 200 else "nothing to do"
    if FINALIZER not in src["metadata"].get("finalizers", []):
        fins = src["metadata"].get("finalizers", []) + [FINALIZER]
        code, src = call("PATCH", f"/api/v1/namespaces/{SRC}/configmaps/{name}",
                         {"metadata": {"finalizers": fins, "resourceVersion": src["metadata"]["resourceVersion"]}},
                         "application/merge-patch+json")
        if code != 200:
            raise RuntimeError(f"adding finalizer: {code}")
    want = src.get("data", {})
    if code_d == 404:
        c, _ = call("POST", f"/api/v1/namespaces/{DST}/configmaps",
                    {"metadata": {"name": name, "labels": {"mirror": "yes"}}, "data": want})
        if c != 201:
            raise RuntimeError(f"create copy: {c}")
        return "created copy"
    if dst.get("data", {}) != want:
        dst["data"] = want
        code, _ = call("PUT", f"/api/v1/namespaces/{DST}/configmaps/{name}", dst)
        if code != 200:
            raise RuntimeError(f"update: {code}")
        return "updated copy"
    return "in sync"


def worker():
    while True:
        name = queue.get()
        time.sleep(WORK_DELAY)
        try:
            log(msg="reconcile", name=name, result=reconcile(name))
        except Exception as e:                   # retry later, as a rate-limited queue would
            log(msg="error", name=name, error=str(e))
            threading.Timer(2, queue.add, [name]).start()


if __name__ == "__main__":
    log(msg="start", source=SRC, target=DST, resync=RESYNC, work_delay=WORK_DELAY)
    threading.Thread(target=forever(watch_loop), daemon=True).start()
    threading.Thread(target=forever(resync_loop), daemon=True).start()
    worker()
