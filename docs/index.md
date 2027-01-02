---
title: Documentation
hidden: "true"
---

# Documentation

Fairyfly is a fast backend JavaScript and TypeScript runtime — one `ff` binary, batteries included (HTTP, fetch, WebSocket, SQLite, Postgres, Redis, KV, Queue, PubSub, DNS, TOML, CSV, JWT, S3, Schema, Logger, workers, resilience). Scripts, `.ts` files, and ES modules all work — the runtime auto-detects per file.

This documentation is organized using the **Diátaxis framework** — four distinct sections based on what you are trying to do:

| Quadrant | Intent | Use it when… |
|---|---|---|
| [**Tutorials**](#tutorials) | Learning-oriented | You are new to Fairyfly and want a step-by-step path to your first working app |
| [**How-to Guides**](#how-to-guides) | Goal-oriented | You have a specific task to complete (serve HTTPS, use Workers, deploy, test) |
| [**Reference**](#reference) | Information-oriented | You need exact signatures, CLI flags, env vars, limits, or compatibility facts |
| [**Explanation**](#explanation) | Understanding-oriented | You want to understand *why* Fairyfly works the way it does |

## Start here

1. [Installation](/docs/tutorials/installation) — prebuilt binary, source build, or Docker
2. [Quickstart](/docs/tutorials/quickstart) — first script, HTTP server, and database in five minutes
3. [Introduction](/docs/explanation/introduction) — what Fairyfly is, when to pick it, and the three rules
4. [Permissions](/docs/explanation/permissions) — deny-by-default flags and scopes
5. [HTTP Server](/docs/how-to/http-server) — hello-world to a JSON REST API

## Tutorials

Learning-oriented lessons that take you from zero to a working result.

| Page | What it covers |
|------|----------------|
| [Installation](/docs/tutorials/installation) | Prebuilt install, build with Zig 0.17, Docker, I/O backends |
| [Quickstart](/docs/tutorials/quickstart) | Your first script, server, and database in five minutes |

## How-to Guides

Goal-oriented recipes for solving specific real-world tasks.

| Page | What it covers |
|------|----------------|
| [HTTP Server](/docs/how-to/http-server) | `http.serve` from hello-world to a JSON REST API |
| [Fetch Client](/docs/how-to/fetch-client) | GET, POST, JSON, redirects, HTTPS trust |
| [WebSocket](/docs/how-to/websocket) | Server upgrade, broadcast rooms, client API |
| [TLS](/docs/how-to/tls) | Serve HTTPS/WSS with cert + key |
| [HTTP/2](/docs/how-to/http2) | HTTP/2 over TLS with ALPN — same handler, same port |
| [Workers](/docs/how-to/workers) | CPU-bound work on up to 8 threads |
| [Timers](/docs/how-to/timers) | `setTimeout`, `setInterval`, `ff.cron`, `unref`, microtasks |
| [Logging](/docs/how-to/logging) | `console`, colored output, timers, stderr redirection |
| [Modules](/docs/how-to/modules) | ESM resolution rules, extensions, `import.meta.url` |
| [Process](/docs/how-to/process) | argv, env, `stdout`/`stdin`, cwd, exit, pid — and what's missing on purpose |
| [Packages](/docs/how-to/packages) | `ff imprint` / `ff sever` for ESM dependencies |
| [Bytecode](/docs/how-to/bytecode) | Ship without source via `ff compile` / `--standalone` |
| [TypeScript](/docs/how-to/typescript) | Native `.ts`/`.mts`/`.cts` execution, type stripping, and `ff compile` |
| [Testing](/docs/how-to/testing) | `ff test` + `test/run.sh` with the `check`/`done` pattern |
| [Deploy](/docs/how-to/deploy) | Build, Docker, `ff start`, smoke-test, production TLS |
| [Eggs (Stateful Actors)](/docs/how-to/eggs) | Isolated stateful actors powered by Fairyfly — per-ID OS processes, private SQLite, hibernation, alarms, and multi-node S3 sync |

## Reference

Information-oriented technical descriptions — APIs, CLI flags, environment variables, hard limits, and compatibility.

### Runtime & CLI

| Page | What it covers |
|------|----------------|
| [CLI](/docs/reference/cli) | Every `ff` subcommand with flags and examples |
| [Environment variables](/docs/reference/env) | Every `FF_` variable, `--env-file`, and `process.env` |
| [Limitations](/docs/reference/limitations) | Every hard cap in one place |
| [Compatibility](/docs/reference/compatibility) | What's missing vs Node/browser, and what to use instead |
| [Examples](/docs/reference/examples) | Runnable examples with run commands and expected output |

### API Reference

| Page | What it covers |
|------|----------------|
| [Overview](/docs/reference/api/overview) | Every global on one page, each linking to its reference |
| [`http`](/docs/reference/api/http) | `http.serve` signatures, `hostname`, routes, chunked streaming, handler contract |
| [`fetch`](/docs/reference/api/fetch) | `fetch()` — init keys, redirects, limits |
| [Request / Response / Headers](/docs/reference/api/request-response) | Constructors, `Response.file`, `res.body`, body readers, `Headers` |
| [Streams](/docs/reference/api/streams) | `ReadableStream` (default, byte/BYOB, `from()`), `WritableStream`, `TransformStream`, compression, HTTP/1.1 and HTTP/2 streaming |
| [`MessageChannel` / `MessagePort`](/docs/reference/api/message-channel) | Entangled same-thread ports with queued delivery, structured clone, and transferables |
| [`WebSocket`](/docs/reference/api/websocket) | Client API and server socket API |
| [`tcp`](/docs/reference/api/tcp) | Direct TCP client sockets (`tcp.connect`) |
| [`udp`](/docs/reference/api/udp) | Datagram sockets — bind, sendto, recvfrom, connected send/recv |
| [`dns`](/docs/reference/api/dns) | Direct async DNS record resolution |
| [Cron (`ff.cron`)](/docs/reference/api/cron) | In-process UTC cron & `@every` interval scheduler |
| [Embedded assets (`ff.embed`)](/docs/reference/api/embed) | Read assets bundled into standalone executables |
| [`fs`](/docs/reference/api/fs) | Sync and Promise-based filesystem calls |
| [`console`](/docs/reference/api/console) | Every method, aliases, `time`/`timeLog`/`timeEnd` |
| [`process`](/docs/reference/api/process) | `argv`, `env`, `stdout`, `stdin`, `pid`, `on`/`kill`, `memoryUsage`, `stats` |
| [`child_process`](/docs/reference/api/child-process) | `spawn` / `exec` / `execSync`, output capture, signals |
| [`URL`](/docs/reference/api/url) | `URL`, `URLSearchParams`, `URL.parse`, `URL.canParse` |
| [`crypto`](/docs/reference/api/crypto) | `randomUUID`, `getRandomValues`, WebCrypto Level 2 `subtle` (digest, HMAC, AES, RSA, ECDSA/ECDH, Ed25519/X25519, HKDF/PBKDF2, key wrap), `bcrypt`, `btoa`/`atob` |
| [Text encoding](/docs/reference/api/text-encoding) | `TextEncoder` / `TextDecoder` |
| [`performance`](/docs/reference/api/performance) | `performance.now()` |
| [Runtime metrics (`ff.metrics`)](/docs/reference/api/metrics) | On-demand memory, HTTP, event-loop, and CPU snapshots plus Prometheus text |
| [`Worker`](/docs/reference/api/worker) | `postMessage`, `terminate`, worker-side globals |
| [`pubsub` & `BroadcastChannel`](/docs/reference/api/pubsub) | In-process and cross-Worker topic fan-out |
| [Blob and FormData](/docs/reference/api/blobs-formdata) | Binary payloads and HTML forms |
| [SQLite](/docs/reference/api/sqlite) | `Database` — open, query, write, transactions |
| [`KV`](/docs/reference/api/kv) | Persistent native key-value store with TTL and batches |
| [`Queue`](/docs/reference/api/queue) | Durable SQLite-backed background job queue |
| [Postgres](/docs/reference/api/postgres) | `SQL`/`sql` — queries, types, errors, transactions |
| [Redis](/docs/reference/api/redis) | `Redis` — RESP2 client, TTL, hashes, lists, sets, pipelines |
| [JWT](/docs/reference/api/jwt) | `jwt` — HS256/HS384/HS512 `sign`, `verify`, `decode` |
| [S3 / Object Storage](/docs/reference/api/s3) | `S3Client` — AWS SigV4 signing, presigned URLs, S3/R2/MinIO ops |
| [Schema Validation](/docs/reference/api/schema) | `Schema`, `validate` — zero-dep payload validation |
| [Cookies, Cache & RateLimiter](/docs/reference/api/web-store) | `cookies`, LRU+TTL `Cache`, fixed-window `RateLimiter` |
| [Structured Logger](/docs/reference/api/logger) | `Logger`, `log` — JSON logs, child bindings, levels |
| [`TOML`](/docs/reference/api/toml) | Native TOML parser and serializer |
| [`CSV`](/docs/reference/api/csv) | Native batch and streaming RFC 4180 CSV parser |
| [Resilience](/docs/reference/api/resilience) | `CircuitBreaker` state machine and exponential-backoff `retry()` |
| [FFI](/docs/reference/api/ffi) | Load C-ABI shared libraries and call them from JS |
| [Web events](/docs/reference/api/web-events) | `DOMException`, `Event`, `CustomEvent`, `EventTarget`, and specialized events |
| [Global helpers](/docs/reference/api/global-helpers) | `navigator`, `reportError`, `escapeHtml`, `Uint8Array` binary helpers, native `JSON` |

## Explanation

Understanding-oriented discussions of architecture, design choices, and runtime behavior.

| Page | What it covers |
|------|----------------|
| [Introduction](/docs/explanation/introduction) | What Fairyfly is, when to use it, and the three core rules |
| [Event loop](/docs/explanation/event-loop) | One thread, one loop — ordering, microtasks, what keeps the process alive |
| [Concurrency](/docs/explanation/concurrency) | Loop vs I/O pool vs Workers — which primitive to reach for |
| [Errors and exit codes](/docs/explanation/errors) | What throws, what gets swallowed, how failures surface |
| [Architecture](/docs/explanation/architecture) | Layers, directories, threads, and the hot path |
| [Permissions](/docs/explanation/permissions) | Deny-by-default native access — flags, scopes, enforcement, errors |
