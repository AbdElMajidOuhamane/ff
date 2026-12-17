---
title: Structured Logger
description: Native JSON Logger and global log instance with child bindings and log levels.
order: 29
---

# Structured Logger (`Logger`, `log`)

Fairyfly includes a fast structured JSON logger via the `Logger` class and a default `log` global. Output is written as single-line JSON to `stdout`.

## Basic Usage

```js
log.info("server_started", { port: 3000 });
// {"level":"info","time":1796731000000,"msg":"server_started","port":3000}

const appLog = new Logger({
  level: "warn", // "debug" | "info" | "warn" | "error" | "silent"
  bindings: { service: "api" },
});

const reqLog = appLog.child({ reqId: "r-42" });
reqLog.warn("slow_query", { ms: 142 });
```

## Methods

| Method | Signature | Description |
| --- | --- | --- |
| `debug` / `info` / `warn` / `error` | `(msg, fields?) → undefined` | Emit JSON log line if active level allows |
| `child(bindings)` | `(object) → Logger` | Create a child logger inheriting level and merged bindings |
| `setLevel(level)` | `(string) → undefined` | Change log threshold (`"debug"`, `"info"`, `"warn"`, `"error"`, `"silent"`) |
| `getLevel()` | `() → string` | Return current log level |

## Defaults & Limits

- Default log level is `"info"`.
- Line length is capped at `16 KiB` (`MAX_LOG_LINE_BYTES`); objects are capped at `64` fields (`MAX_LOG_FIELDS`).
- Reserved keys `"level"`, `"time"`, and `"msg"` in `bindings` or `fields` are silently skipped.
