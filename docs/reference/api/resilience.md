---
title: Resilience (CircuitBreaker and retry)
description: Built-in CircuitBreaker state machine and exponential-backoff retry helper.
---

# `CircuitBreaker` and `retry`

Fairyfly ships two built-in resilience primitives:

- `CircuitBreaker` — a three-state (`"closed"`, `"open"`, `"half-open"`) circuit breaker.
- `retry` — an `async` exponential-backoff retry helper with optional jitter and `AbortSignal` support.

## Permissions

Requires **no permission flags**.

## `CircuitBreaker`

```js
const cb = new CircuitBreaker({
  failureThreshold: 5,  // >= 1 (default: 5)
  successThreshold: 2,  // >= 1 (default: 2)
  resetTimeoutMs: 30000, // >= 1 (default: 30000)
  halfOpenMaxCalls: 1,  // >= 1 (default: 1)
});
```

### Members

| Member | Signature | Description |
|---|---|---|
| `cb.state` | `string` (getter) | Current effective state: `"closed"`, `"open"`, or `"half-open"` |
| `cb.canExecute()` | `() → boolean` | Check whether a call is allowed (transitions `"open"` → `"half-open"` after `resetTimeoutMs`) |
| `cb.exec(fn)` | `(async () => T) → Promise<T>` | Run `fn()` under the breaker; throws an error with `code: "CIRCUIT_OPEN"` when open |
| `cb.recordSuccess()` | `() → undefined` | Record a successful call |
| `cb.recordFailure()` | `() → undefined` | Record a failed call |
| `cb.reset()` | `() → undefined` | Reset the breaker to `"closed"` |
| `cb.stats()` | `() → object` | Return `{ state, failures, successes, totalCalls, totalFailures, totalRejected }` |

## `retry(fn, options?)`

```js
const data = await retry(
  async (attempt) => {
    const res = await fetch("https://example.com/api");
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return res.json();
  },
  {
    retries: 3,            // 0..100 (default: 3)
    baseDelayMs: 100,      // 0..3600000 (default: 100)
    maxDelayMs: 30000,     // 0..3600000 (default: 30000)
    jitter: true,          // default: true
    signal: ac.signal,     // optional AbortSignal
    shouldRetry: (err, attempt) => true,
    onRetry: (err, attempt, delayMs) => {},
  },
);
```

## See also

- [Fetch](/docs/reference/api/fetch) — outbound HTTP client with `AbortSignal`
- [Errors and exit codes](/docs/explanation/errors) — how errors propagate
