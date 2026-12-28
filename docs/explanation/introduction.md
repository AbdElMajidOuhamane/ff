---
title: Introduction
order: 1
description: What Fairyfly is, when to use it, and the three rules every developer must know.
---

# Introduction

Fairyfly is a lightweight backend JavaScript runtime built with Zig and QuickJS. It runs on a single OS thread with an event loop powered by libxev (io_uring on Linux by default, or epoll via `-Dio_uring=false`, kqueue on macOS).

> 138k req/sec · 0.66ms p50 · 5MB RSS on Apple silicon

## When to use Fairyfly

- Cold start matters (CLI tools, edge functions, short-lived jobs)
- Memory is capped (strict container limits)
- You want the whole runtime to fit in your head (~79k lines of Zig across 152 files)

## When NOT to use Fairyfly

- Browser parity — no DOM, no `window` object
- Full npm ecosystem — only pure-JS ESM packages work (`ff imprint`; no CommonJS, no `node:` builtins)

If you need those, use Node.js, Bun, or Deno instead.

## What's inside

Everything ships in a single binary. No `npm install` needed for core features.

| Feature | Details |
|---------|---------|
| TypeScript | Native `.ts` / `.mts` / `.cts` execution with zero-dependency type stripping |
| HTTP/HTTPS Server | 512 connection slots by default (configurable up to 65534 via `--max-connections`), SoA layout, HTTP/2 via nghttp2, declarative routes, `Router`, HTTP/1.1 chunked streaming |
| TLS | BoringSSL, zero-alloc hot path, TLS 1.2 & TLS 1.3 (HTTPS, WSS, Postgres `verify-full`, Redis `rediss://`) |
| SQLite | Embedded database, single-file amalgamation |
| KV, Queue & PubSub | Persistent CRC-framed `KV`, SQLite-backed `Queue`, and in-process/cross-Worker `pubsub` & `BroadcastChannel` |
| Postgres & Redis | Built-in wire clients, connection pools, transactions, TLS `verify-full` (Postgres) / `rediss://` (Redis), RESP2 pipelines |
| TOML, CSV & Resilience | Native `TOML`, batch/streaming `CSV`, `CircuitBreaker`, and exponential-backoff `retry()` |
| Auth, S3 & Validation | `jwt` (`HS256`/`384`/`512`), `S3Client` (S3/R2/MinIO SigV4 + presigned URLs), `Schema`/`validate`, `cookies`, `Cache`, `RateLimiter`, `Logger`/`log` |
| WebSocket, Sockets & DNS | Server & client WebSocket, `tcp.connect` (128 slots), `udp.socket` (64 slots), async `dns` wire resolver |
| Streams & Compression | `ReadableStream` (on-demand `pull`, `pipeTo`, `pipeThrough`, `tee`), `WritableStream`, `TransformStream`, `CompressionStream`/`DecompressionStream`, `Response.file(path)` |
| Workers | Up to 8 threads, cooperative concurrency, configurable `--worker-heap` |
| Fetch | Outbound HTTP client with async + `AbortSignal` support |
| Crypto | `randomUUID`, `getRandomValues`, WebCrypto Level 2 `subtle` (digest, HMAC, AES, RSA, ECDSA/ECDH, Ed25519/X25519, HKDF/PBKDF2, key wrap), `bcrypt` (`hash`/`verify`), `btoa`/`atob` |
| File System & Stdio | Sync read/write/mkdir/rm/readdir (+ `*Async` variants), `process.stdout.write`, `process.stdin.read`/`readSync` |
| Subprocesses & FFI | `child_process` (`spawn`/`exec`/`execSync`) and `ffi` (`dlopen` on source builds) |
| Permissions & Sandbox | Deny-by-default `--allow-*`, `--deny-*`, `--deny-private-net`, Linux `--simple-sandbox` (Landlock + seccomp-bpf), one-way `permissions.revoke()` |
| Timers & Cron | `setTimeout`, `setInterval`, `queueMicrotask`, `ff.cron` (UTC cron & `@every` intervals) |
| Limits, Packaging & Embed | `--max-heap`, `--max-stack`, `--worker-heap`, `--cpu-budget`, `--wall-timeout`, `--max-log-bytes`, `--env-file`, `ff compile --standalone [--embed]`, `ff.embed` |
| URL | Full WHATWG URL API |

## Three rules

### Rule 1: ESM only, extensions optional

Imports are ESM (there is no `require`). A relative specifier may omit
the extension — the loader probes `X.ts`, `X.js`, `X/index.ts`, then `X/index.js`
(and an explicit `.js` specifier falls back to `.ts` if `.js` is missing):

```js
// math.js
export function add(a, b) {
  return a + b;
}

// main.js
import { add } from "./math.js";   // "./math" works too
console.log(add(2, 3)); // 5
```

Other extensions (`.mjs`, `.mts`, …) are **not** probed — write those out.

Bare specifiers like `import "marked"` resolve by walking up `node_modules/` directories, but only pure-JS ESM packages work.

### Rule 2: No CommonJS, no require()

There is no `require()` function. No `module.exports`. No `__dirname` or `__filename` globals.

Use `import`/`export` and `import.meta.url` instead.

```js
// Wrong — these do not exist
const fs = require("fs");
const __dirname = path.dirname(__filename);

// Right
import { readFile } from "./utils.js";
const dir = new URL(".", import.meta.url).pathname;
```

### Rule 3: No process.nextTick

Use `queueMicrotask()` instead. It runs before the next timer or I/O event, just like `process.nextTick` in Node.js.

```js
queueMicrotask(() => console.log("runs next"));
console.log("runs first");
```

Output:

```text
runs first
runs next
```
