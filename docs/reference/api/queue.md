---
title: Queue
description: SQLite-backed durable background job queue with retries, backoff, visibility timeouts, and dead-letter handling.
---

# `Queue`

`Queue` is a built-in durable job queue backed by SQLite. It supports delayed jobs, priorities, idempotency keys, concurrent consumers, exponential backoff retries, visibility timeouts, and dead-letter inspection.

## Permissions

- `Queue.open(":memory:")` requires **no permissions**.
- File-backed queues require `--allow-read` and `--allow-write` on the database file, plus `--allow-write` on its parent directory.

Full model: [Permissions](/docs/explanation/permissions).

## Opening a queue

```js
const q = Queue.open("jobs.db", {
  pollIntervalMs: 100,       // 5..60000 (default: 100)
  defaultMaxRetries: 3,      // 0..100 (default: 3)
  baseBackoffMs: 1000,       // 1..3600000 (default: 1000)
  maxBackoffMs: 60000,       // >= baseBackoffMs, up to 86400000 (default: 60000)
  visibilityTimeoutMs: 30000 // 100..86400000 (default: 30000)
});
```

## Methods

| Method | Signature | Description |
|---|---|---|
| `Queue.open(path?, options?)` | `(string?, object?) → Queue` | Open or create a queue (`":memory:"` supported) |
| `q.enqueue(name, payload, options?)` | `(string, any, object?) → number` | Enqueue a job and return its ID |
| `q.consume(name, handler, options?)` | `(string, Function, { concurrency?, pollIntervalMs? }?) → { stop() }` | Register a consumer for jobs of `name`. Returned `stop()` handles and in-flight callbacks are generation-tagged so a stale handle cannot stop or mutate a recycled consumer slot |
| `q.get(id)` | `(number) → Job \| null` | Fetch a job record by ID |
| `q.stats(name?)` | `(string?) → { pending, running, completed, dead, total }` | Return job counts across states (optionally filtered by job `name`) |
| `q.deadLetters(name?, limit?)` | `(string?, number?) → Job[]` | List dead-letter jobs |
| `q.retryDead(id)` | `(number) → boolean` | Move a dead-letter job back to `pending` |
| `q.purge(status?, name?)` | `(string?, string?) → number` | Delete jobs matching `status` and optional `name` |
| `q.close()` | `() → undefined` | Stop all consumers and close the database |

### `enqueue` options

- `delayMs` — delay before the job becomes runnable (`>= 0`).
- `maxRetries` — override `defaultMaxRetries` (`0..100`).
- `priority` — integer priority.
- `idempotencyKey` — deduplicate job creation (`1..128` bytes). Enqueueing with an existing key returns the original job ID.

### Job record shape

`q.get(id)` and `q.deadLetters()` return objects with:

```js
{
  id, name, payload, status, // "pending" | "running" | "completed" | "dead"
  priority, attempts, maxRetries,
  runAt, createdAt, updatedAt,
  lastError, // string | null
}
```

## Limits

| Limit | Value |
|---|---|
| Job name | 1..128 bytes |
| Payload size | 1 MiB |
| Idempotency key | 1..128 bytes |
| Stored error message | 1,024 bytes |
| Max retries | 100 |
| Max consumers per queue | 32 |
| Max concurrency | 16 |
| Max list limit | 1,000 |

## Example

```js
const q = Queue.open(":memory:", { pollIntervalMs: 25 });
const id = q.enqueue("email", { to: "alice@example.com" }, {
  maxRetries: 2,
  priority: 1,
  idempotencyKey: "welcome-alice",
});

const consumer = q.consume("email", async (job) => {
  console.log("Sending to", job.payload.to);
});

// Later:
consumer.stop();
q.close();
```

## See also

- [SQLite](/docs/reference/api/sqlite) — embedded relational database
- [KV](/docs/reference/api/kv) — persistent key-value store
- [Cron](/docs/reference/api/cron) — scheduled recurring jobs (`ff.cron`)
