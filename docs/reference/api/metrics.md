---
title: Runtime metrics (`ff.metrics`)
description: On-demand process, memory, HTTP/2, event-loop, and CPU snapshots as a JS object or Prometheus text.
order: 20
---

# Runtime metrics (`ff.metrics`)

`ff.metrics()` returns a point-in-time runtime snapshot as a plain object. It is
computed on demand and requires **no permission flag**. Nothing is sampled in the
background, so calling it on every request measures the current process but adds
that request to `totalRequests`.

```js
const snapshot = ff.metrics();
console.log(snapshot.memory.heapUsed, snapshot.http.activeConnections);
```

The `ff` global is available on the main thread; workers do not expose it.

## `ff.metrics()` — object snapshot

| Field | Type | Description |
|---|---|---|
| `uptimeMs` | `number` | Milliseconds since runtime startup |
| `memory.heapUsed` | `number` | QuickJS heap bytes currently used |
| `memory.heapLimit` | `number` | Configured QuickJS heap limit |
| `memory.mallocSize` | `number` | QuickJS-tracked malloc bytes |
| `memory.objCount` | `number` | Live QuickJS object count |
| `memory.rssBytes` | `number` | Peak resident set size from `getrusage` |
| `http.activeConnections` | `number` | Live HTTP and WebSocket connections |
| `http.activeWebSockets` | `number` | Live server-side WebSocket connections |
| `http.parkedHandlers` | `number` | In-flight async HTTP handlers waiting to settle |
| `http.totalRequests` | `number` | HTTP requests dispatched since startup |
| `http.totalErrors5xx` | `number` | 5xx responses emitted |
| `http.maxConnections` | `number` | Configured connection limit |
| `eventLoop.lagMs` | `number` | Duration of the most recent event-loop tick |
| `eventLoop.maxLagMs` | `number` | Maximum observed event-loop tick duration |
| `eventLoop.ticks` | `number` | Event-loop ticks processed |
| `eventLoop.activeTimers` | `number` | Active timers in the main timer table |
| `process.pid` | `number` | Process id |
| `process.cpuUserUs` | `number` | User CPU time in microseconds |
| `process.cpuSystemUs` | `number` | System CPU time in microseconds |

`eventLoop.lagMs` measures tick duration, not scheduling delay relative to an ideal
timer deadline; use `maxLagMs` to spot stalls such as synchronous crypto operations
or large JSON processing.

## Prometheus exposition format

Use `ff.metrics("prometheus")` (or `ff.metrics("text")`, and the alias
`ff.metrics.prometheus()`) to get a Prometheus text exposition string:

```js
http.serve({ port: 3000 }, (url) => {
  if (url === "/metrics") {
    return new Response(ff.metrics("prometheus"), {
      headers: { "content-type": "text/plain; version=0.0.4" },
    });
  }
  return new Response("ok");
});
```

Exported metric names:

- `ff_uptime_seconds`
- `ff_memory_heap_used_bytes`, `ff_memory_heap_limit_bytes`,
  `ff_memory_malloc_bytes`, `ff_memory_objects_count`, `ff_memory_rss_bytes`
- `ff_http_active_connections`, `ff_http_active_websockets`,
  `ff_http_parked_handlers`, `ff_http_requests_total`,
  `ff_http_errors_5xx_total`
- `ff_event_loop_lag_seconds`, `ff_event_loop_max_lag_seconds`,
  `ff_event_loop_ticks_total`, `ff_event_loop_active_timers`
- `ff_process_cpu_user_seconds_total`, `ff_process_cpu_system_seconds_total`

Passing any other string format throws `TypeError: Invalid metrics format
(expected 'prometheus')`. The formatted output is built into a fixed 4 KiB buffer;
the standard metric set fits, while unusually large numeric values can result in an
empty string rather than a partial exposition.

## See also

- [`performance`](/docs/reference/api/performance) — high-resolution timing
- [`http`](/docs/reference/api/http) — server limits and connection handling
- [Limitations](/docs/reference/limitations) — process-wide caps
