"""L3: Python for infrastructure. Standard library only."""
import concurrent.futures
import os
import subprocess
import tempfile
import time
import urllib.error
import urllib.request


def run(cmd, timeout):
    """P3-1 Run a command without a shell, with a timeout. Returns (returncode, stdout, stderr); returncode is None on
    timeout. Never pass untrusted strings through a shell."""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        out = e.stdout.decode() if isinstance(e.stdout, bytes) else (e.stdout or "")
        return None, out, "timeout after %ss" % timeout


def atomic_write(path, data):
    """P3-2 Write a file so readers see either the old or the new content, never a partial one: write a temporary
    file in the same directory, flush and fsync it, then rename over the target (os.replace is atomic on one
    filesystem)."""
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tmp-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(data); f.flush(); os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def check_urls(urls, timeout=2.0, workers=8):
    """P3-3 Check many URLs concurrently with a per-request timeout. Returns {url: status or error string}. Threads
    suit I/O-bound work; the pool bounds concurrency."""
    def one(u):
        try:
            with urllib.request.urlopen(u, timeout=timeout) as r:
                return u, r.status
        except urllib.error.HTTPError as e:
            return u, e.code
        except Exception as e:  # timeout, refused, DNS
            return u, "error: %s" % type(e).__name__
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        return dict(ex.map(one, urls))


def follow(path, poll=0.05, stop_after=None):
    """P3-4 Yield lines appended to a file, like tail -f, starting at its current end; handles truncation (log
    rotation by copytruncate) by starting again from the top. stop_after (seconds) ends the generator for tests."""
    start = time.time()
    with open(path) as f:
        f.seek(0, os.SEEK_END)
        while stop_after is None or time.time() - start < stop_after:
            pos = f.tell()
            line = f.readline()
            if line.endswith("\n"):
                yield line.rstrip("\n")
                continue
            f.seek(pos)                       # partial line: wait for the rest
            if os.path.getsize(path) < pos:   # truncated
                f.seek(0)
            time.sleep(poll)
