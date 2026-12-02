# L10 Working with APIs: pagination, retries, idempotency, rate limits

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L8](08-scheduler-retries.md); [K2](../11-system-design/02-multi-region-active-active.md) for
idempotency across Regions.

**Progress**

- [ ] I can walk a cursor-paginated API to the end
- [ ] I can retry 429 and 503 honouring Retry-After, and not retry 404
- [ ] I can make a POST safe to retry with an idempotency key
- [ ] I ran the tests

## Why this exists

"Write a script that pulls all X from this API" is a common practical prompt (practice). The traps are pagination,
rate limits and retries that duplicate writes.

## How it actually works

### Python

```python
--8<-- "labs/22-coding/py/apiclient.py"
```

### Go

```go
--8<-- "labs/22-coding/go/api/api.go"
```

### Notes

- **Cursors** stay correct when items are added during the walk; page numbers can skip or repeat items (practice).
- **Retry-After** says how long to wait. The tests check two waits of 2 s on 429s, then success, and a single call for
  a 404.
- **Idempotency key**: generated once and reused on every retry. The Python test's server does the work for the first
  request but never answers it, so the client times out and retries; the server sees the same key and returns the
  stored result. One object, not two. K2 measured what happens when the key is only known in one Region.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Missing or duplicated items | Page-number pagination during changes | Cursors |
| 429 storms | Immediate retries | Retry-After, backoff |
| Duplicate charges after a timeout | POST retried without a key | Idempotency key reused on retry |
| Script never ends | No limit on pages or attempts | Bounds and deadlines |

## Interview section

**Q. Pull every repository from an API with 5,000 requests an hour.** Cursor pagination, request budget tracking from
the rate-limit headers, Retry-After on 429, checkpoint the cursor so a restart resumes. **Follow-up**: make writes safe
to retry? Idempotency keys.

## Self-check

1. Why reuse the same idempotency key on a retry?
2. Which statuses does the client retry?

<details markdown="1"><summary>Answers</summary>

1. So the server recognises the retry and returns the first result instead of acting twice.
2. 429 and 503; others fail at once.

</details>

## Sources

- RFC 6585 (429, Retry-After). <https://www.rfc-editor.org/rfc/rfc6585>
- Stripe API reference: idempotent requests. <https://docs.stripe.com/api/idempotent_requests>
- Lab: `labs/22-coding/py/apiclient.py`, `labs/22-coding/go/api`.
