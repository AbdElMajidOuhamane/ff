---
title: Documentation
hidden: "true"
---

# Documentation

Fairyfly is a fast backend JavaScript and TypeScript runtime — one `ff` binary, batteries
included (HTTP, fetch, WebSocket, SQLite, Postgres, Redis, JWT, S3, Schema, Logger, workers). Scripts, `.ts` files, and
ES modules all work — the runtime auto-detects per file.

58 pages in five sections. If you're new: read the three getting-started
pages in order, then read [Permissions](/docs/concepts/permissions) before
your first server — it explains the deny-by-default flags. Keep **Concepts**
open while you build; it explains *why* the runtime behaves the way it does.

## Start here

1. [Introduction](/docs/getting-started/introduction) — what it is and when to pick it
2. [Installation](/docs/getting-started/installation) — prebuilt, source, or Docker
3. [Quickstart](/docs/getting-started/quickstart) — first server in five minutes
4. [Permissions](/docs/concepts/permissions) — deny-by-default flags and scopes
5. [HTTP Server](/docs/guides/http-server) — hello-world to a JSON REST API

## Getting started

| Page | What it covers |
|------|----------------|
| [Introduction](/docs/getting-started/introduction) | What Fairyfly is, when to use it, how it compares |
| [Installation](/docs/getting-started/installation) | Prebuilt install, build with Zig 0.17, Docker, I/O backends |
| [Quickstart](/docs/getting-started/quickstart) | Your first script, server, and database in five minutes |

## Concepts

| Page | What it covers |
|------|----------------|
| [Event loop](/docs/concepts/event-loop) | One thread, one loop — ordering, microtasks, what keeps the process alive |
| [Concurrency](/docs/concepts/concurrency) | Loop vs I/O pool vs Workers — which primitive to reach for |
| [Errors and exit codes](/docs/concepts/errors) | What throws, what gets swallowed, how failures surface |
| [Architecture](/docs/concepts/architecture) | Layers, directories, threads, and the hot path |
| [Permissions](/docs/concepts/permissions) | Deny-by-default native access — flags, scopes, enforcement, errors |

## Guides

| Page | What it covers |
|------|----------------|
| [HTTP Server](/docs/guides/http-server) | `http.serve` from hello-world to a JSON REST API |
| [Fetch Client](/docs/guides/fetch-client) | GET, POST, JSON, redirects, HTTPS trust |
| [WebSocket](/docs/guides/websocket) | Server upgrade, broadcast rooms, client API |
| [TLS](/docs/guides/tls) | Serve HTTPS/WSS with cert + key |
| [HTTP/2](/docs/guides/http2) | HTTP/2 over TLS with ALPN — same handler, same port |
| [Workers](/docs/guides/workers) | CPU-bound work on up to 8 threads |
| [Timers](/docs/guides/timers) | `setTimeout`, `setInterval`, `ff.cron`, `unref`, microtasks |
| [Logging](/docs/guides/logging) | `console`, colored output, timers, stderr redirection |
| [Modules](/docs/guides/modules) | ESM resolution rules, extensions, `import.meta.url` |
| [Process](/docs/guides/process) | argv, env, `stdout`/`stdin`, cwd, exit, pid — and what's missing on purpose |
| [Environment variables](/docs/guides/env) | Every `FF_` variable, `--env-file`, and `process.env` |
| [Packages](/docs/guides/packages) | `ff imprint` / `ff sever` for ESM dependencies |
| [Bytecode](/docs/guides/bytecode) | Ship without source via `ff compile` / `--standalone` |
| [TypeScript](/docs/guides/typescript) | Native `.ts`/`.mts`/`.cts` execution, type stripping, and `ff compile` |
| [Testing](/docs/guides/testing) | `ff test` + `test/run.sh` with the `check`/`done` pattern |
| [Deploy](/docs/guides/deploy) | Build, Docker, `ff start`, smoke-test, production TLS |

## API reference

| Page | What it covers |
|------|----------------|
| [Overview](/docs/api/overview) | Every global on one page, each linking to its reference |
| [`http`](/docs/api/http) | `http.serve` signatures, `hostname`, routes, chunked streaming, handler contract |
| [`fetch`](/docs/api/fetch) | `fetch()` — init keys, redirects, limits |
| [Request / Response / Headers](/docs/api/request-response) | Constructors, `Response.file`, `res.body`, body readers, `Headers` |
| [`ReadableStream`](/docs/api/streams) | `ReadableStream`, reader, controller, HTTP/1.1 chunked streaming, compression |
| [`WebSocket`](/docs/api/websocket) | Client API and server socket API |
| [`tcp`](/docs/api/tcp) | Direct TCP client sockets (`tcp.connect`) |
| [`udp`](/docs/api/udp) | Datagram sockets — bind, sendto, recvfrom, connected send/recv |
| [Cron (`ff.cron`)](/docs/api/cron) | In-process UTC cron & `@every` interval scheduler |
| [`fs`](/docs/api/fs) | Sync and Promise-based filesystem calls |
| [`console`](/docs/api/console) | Every method, aliases, `time`/`timeLog`/`timeEnd` |
| [`process`](/docs/api/process) | `argv`, `env`, `stdout`, `stdin`, `pid`, `on`/`kill`, `memoryUsage`, `stats` |
| [`child_process`](/docs/api/child-process) | `spawn` / `exec` / `execSync`, output capture, signals |
| [`URL`](/docs/api/url) | `URL`, `URLSearchParams`, `URL.parse`, `URL.canParse` |
| [`crypto`](/docs/api/crypto) | `randomUUID`, `getRandomValues`, `subtle` (`digest`, HMAC `importKey`/`sign`/`verify`/`exportKey`), `bcrypt`, `btoa`/`atob` |
| [Text encoding](/docs/api/text-encoding) | `TextEncoder` / `TextDecoder` |
| [`performance`](/docs/api/performance) | `performance.now()` |
| [`Worker`](/docs/api/worker) | `postMessage`, `terminate`, worker-side globals |
| [Blob and FormData](/docs/api/blobs-formdata) | Binary payloads and HTML forms |
| [SQLite](/docs/api/sqlite) | `Database` — open, query, write, transactions |
| [Postgres](/docs/api/postgres) | `SQL`/`sql` — queries, types, errors, transactions |
| [Redis](/docs/api/redis) | `Redis` — RESP2 client, TTL, hashes, lists, sets, pipelines |
| [JWT](/docs/api/jwt) | `jwt` — HS256/HS384/HS512 `sign`, `verify`, `decode` |
| [S3 / Object Storage](/docs/api/s3) | `S3Client` — AWS SigV4 signing, presigned URLs, S3/R2/MinIO ops |
| [Schema Validation](/docs/api/schema) | `Schema`, `validate` — zero-dep payload validation |
| [Cookies, Cache & RateLimiter](/docs/api/web-store) | `cookies`, LRU+TTL `Cache`, fixed-window `RateLimiter` |
| [Structured Logger](/docs/api/logger) | `Logger`, `log` — JSON logs, child bindings, levels |
| [FFI](/docs/api/ffi) | Load C-ABI shared libraries and call them from JS |
| [Web events](/docs/api/web-events) | `DOMException`, `Event`, `CustomEvent`, `EventTarget`, and specialized events |
| [Global helpers](/docs/api/global-helpers) | `navigator`, `reportError`, `escapeHtml`, `Uint8Array` binary helpers, native `JSON` |

## Reference

| Page | What it covers |
|------|----------------|
| [CLI](/docs/reference/cli) | Every `ff` subcommand with flags and examples |
| [Limitations](/docs/reference/limitations) | Every hard cap in one place |
| [Compatibility](/docs/reference/compatibility) | What's missing vs Node/browser, and what to use instead |
| [Examples](/docs/reference/examples) | Runnable examples with run commands and expected output |

## Every feature, one table

| Feature | Page |
|---------|------|
| `console` (11 methods, colored aliases, timers) | [API: console](/docs/api/console) · [Logging](/docs/guides/logging) |
| `setTimeout` / `setInterval` / `ff.cron` / `queueMicrotask` | [API: Cron](/docs/api/cron) · [Timers](/docs/guides/timers) · [Event loop](/docs/concepts/event-loop) |
| `performance.now()` | [API: performance](/docs/api/performance) |
| `http.serve` (HTTP, TLS, HTTP/2, WebSocket, routes, streaming) | [API: http](/docs/api/http) · [HTTP Server](/docs/guides/http-server) |
| `Router` / `URLPattern` | [API: http](/docs/api/http#router-and-urlpattern) |
| `fetch`, `Request`, `Response`, `Headers`, `ReadableStream` | [API: fetch](/docs/api/fetch) · [API: Request/Response](/docs/api/request-response) · [API: ReadableStream](/docs/api/streams) |
| `WritableStream` / `TransformStream` / `CompressionStream` | [API: Streams](/docs/api/streams) |
| `WebSocket` client | [API: WebSocket](/docs/api/websocket) · [WebSocket](/docs/guides/websocket) |
| `tcp` client & UDP datagram sockets | [API: tcp](/docs/api/tcp) · [API: UDP](/docs/api/udp) |
| `fs` sync + `*Async` | [API: fs](/docs/api/fs) |
| `Database` (SQLite) | [API: SQLite](/docs/api/sqlite) |
| `sql` / `SQL` / `Tx` (Postgres) | [API: Postgres](/docs/api/postgres) |
| `Redis` / `redis` | [API: Redis](/docs/api/redis) |
| `jwt` (`sign`, `verify`, `decode`) | [API: JWT](/docs/api/jwt) |
| `S3Client` (S3 / R2 / MinIO) | [API: S3 / Object Storage](/docs/api/s3) |
| `Schema` / `validate` | [API: Schema Validation](/docs/api/schema) |
| `cookies`, `Cache`, `RateLimiter` | [API: Cookies, Cache & RateLimiter](/docs/api/web-store) |
| `Logger` / `log` | [API: Structured Logger](/docs/api/logger) |
| Native `.ts` / `.mts` / `.cts` execution | [TypeScript](/docs/guides/typescript) · [Bytecode](/docs/guides/bytecode) |
| `Worker` | [API: Worker](/docs/api/worker) · [Workers](/docs/guides/workers) |
| `URL` / `URLSearchParams` | [API: URL](/docs/api/url) |
| `crypto` (including `bcrypt`), `btoa`, `atob` | [API: crypto](/docs/api/crypto) |
| `TextEncoder` / `TextDecoder` | [API: Text encoding](/docs/api/text-encoding) |
| `Blob` / `FormData` | [Blob and FormData](/docs/api/blobs-formdata) |
| `Event` / `EventTarget` / `DOMException` | [Web events](/docs/api/web-events) |
| `navigator` / `reportError` / `escapeHtml` | [Global helpers](/docs/api/global-helpers) |
| `Uint8Array` binary helpers, native `JSON` | [Global helpers](/docs/api/global-helpers) |
| `process` (`env`, `stdout`, `stdin`, signals) | [API: process](/docs/api/process) · [Process](/docs/guides/process) |
| `child_process` | [API: child_process](/docs/api/child-process) |
| `ffi` (needs `--allow-ffi`) | [API: FFI](/docs/api/ffi) |
| Permission flags (`--allow-*`, `--deny-*`, `permissions.revoke`) | [Permissions](/docs/concepts/permissions) · [CLI](/docs/reference/cli) |
| Runtime limits (`--max-heap`, `--max-stack`, `--worker-heap`, `--cpu-budget`) | [CLI](/docs/reference/cli) · [Limitations](/docs/reference/limitations) |
| ESM resolution, `import.meta.url` | [Modules](/docs/guides/modules) |
| Packages: `ff imprint` / `ff sever` | [Packages](/docs/guides/packages) |
| Bytecode & standalone: `ff compile` / `--standalone` | [Bytecode](/docs/guides/bytecode) |
| Environment variables & `--env-file` | [Environment](/docs/guides/env) |
| CLI commands | [CLI](/docs/reference/cli) |
| Hard limits | [Limitations](/docs/reference/limitations) |
| Node/browser gaps | [Compatibility](/docs/reference/compatibility) |
