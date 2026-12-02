"""L10: working with APIs: pagination, 429 with Retry-After, idempotency keys. Standard library only."""
import json
import time
import urllib.error
import urllib.request
import uuid


def get_json(url, headers=None, timeout=5):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, dict(r.headers), json.loads(r.read() or b"null")


def paginate(base_url, page_size=50, fetch=get_json):
    """P10-1 Follow cursor pagination until there is no next cursor; yield items. Cursors (not page numbers) stay
    correct when items are added during the walk."""
    cursor = None
    while True:
        url = "%s?limit=%d" % (base_url, page_size) + ("&cursor=%s" % cursor if cursor else "")
        _, _, body = fetch(url)
        yield from body["items"]
        cursor = body.get("next")
        if not cursor:
            return


def call_with_429(url, attempts=4, sleep=time.sleep, fetch=get_json):
    """P10-2 Retry on 429 and 503, honouring Retry-After (seconds) when present, else exponential backoff;
    other errors are raised at once."""
    for n in range(attempts):
        try:
            return fetch(url)
        except urllib.error.HTTPError as e:
            if e.code not in (429, 503) or n == attempts - 1:
                raise
            ra = e.headers.get("Retry-After")
            sleep(float(ra) if ra and ra.isdigit() else 0.1 * 2 ** n)


def post_idempotent(url, payload, attempts=3, sleep=time.sleep, key=None):
    """P10-3 POST with one Idempotency-Key reused on every retry, so a retried request after a lost response does
    not create a second object (the server must store keys; see K2)."""
    key = key or str(uuid.uuid4())
    data = json.dumps(payload).encode()
    for n in range(attempts):
        req = urllib.request.Request(url, data=data, method="POST",
                                     headers={"Content-Type": "application/json", "Idempotency-Key": key})
        try:
            with urllib.request.urlopen(req, timeout=2) as r:
                return r.status, json.loads(r.read())
        except (urllib.error.URLError, TimeoutError):
            if n == attempts - 1:
                raise
            sleep(0.05 * 2 ** n)
