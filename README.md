<div align="center">

<img src="assets/ff.webp" alt="Fairyfly logo" width="120" />

<h1>Fairyfly Runtime</h1>

<p><strong>A lightweight, serverless-first backend JavaScript &amp; TypeScript runtime built with Zig and powered by <a href="https://github.com/quickjs-ng/quickjs">QuickJS-ng</a>.</strong></p>

<p>
  <a href="https://github.com/AbdElMajidOuhamane/ff/actions/workflows/ci.yml"><img src="https://github.com/AbdElMajidOuhamane/ff/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AbdElMajidOuhamane/ff/releases/latest"><img src="https://img.shields.io/github/v/release/AbdElMajidOuhamane/ff" alt="Release" /></a>
  <a href="https://www.fairyfly.dev/"><img src="https://img.shields.io/badge/docs-fairyfly.dev-blue" alt="Docs" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MPL--2.0-blue.svg" alt="License: MPL-2.0" /></a>
  <img src="https://img.shields.io/badge/zig-0.17.1-F7A41D" alt="Zig 0.17.1" />
</p>

<p>
  <a href="https://www.fairyfly.dev/docs">Documentation</a> ·
  <a href="https://www.fairyfly.dev/docs/tutorials/quickstart">Quickstart</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#security--permissions">Permissions</a> ·
  <a href="https://www.fairyfly.dev/docs/reference/api/overview">API Reference</a> ·
  <a href="#cli-at-a-glance">CLI</a>
</p>

</div>

---

> - **~10.4 ms** inside-VM cold start (~8× faster than Bun & Deno, ~11× faster than Node.js)
> - **164,967 req/s** warm throughput at 500 concurrency (5.01 ms p99 across 5M requests)
> - **138k req/sec · 0.66 ms p50 · 5 MB RSS** on Apple silicon
> - **Single zero-dependency binary** with deny-by-default permissions and Linux Landlock/seccomp sandboxing

---

## Why Fairyfly?

Modern backend and serverless workloads don't need a 50+ MB runtime just to boot and serve JSON. Fairyfly is engineered from scratch in Zig for:

- **Instant cold starts** — serverless functions, microVMs, CLI tools, and short-lived jobs boot in milliseconds.
- **Tight memory budgets** — run dense workloads in strictly capped containers without V8 heap overhead.
- **Batteries included** — HTTP/1.1 & HTTP/2, TLS, WebSockets, SQLite, Postgres, Redis, `fetch`, native TypeScript stripping, JWT, S3/R2, Schema validation, `Cache`/`RateLimiter`, structured `Logger`, workers, crypto, and cron all ship in one `ff` binary.
- **Lazy by design** — 36 built-in subsystems are registered via self-replacing globals (`src/engine/lazy_api.zig`), so scripts only pay for the APIs they touch.
- **A codebase that fits in your head** — ~79k lines of auditable Zig across 152 files, running on a single OS thread with `libxev`.

**When NOT to use Fairyfly:** Fairyfly is *not* a browser engine or a Node.js drop-in clone. There is no DOM, no `window`, no `require()` / CommonJS, and no `node:` builtins — only pure-JS ESM packages (`ff imprint`). If you need full npm or browser parity, use Node.js, Bun, or Deno.

---

## Quick Start & Installation

### Prebuilt binary (macOS & Linux)

One command detects your OS and architecture (`ff-macos-aarch64`, `ff-macos-x86_64`, `ff-linux-x86_64`, `ff-linux-aarch64`), verifies the SHA-256 checksum, and installs to `~/.local/bin/ff`:

```sh
curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/ff/main/install.sh | sh
```

Update anytime with:

```sh
ff upgrade
```

### Docker

```sh
docker pull ghcr.io/abdelmajidouhamane/ff:latest
docker run --rm ghcr.io/abdelmajidouhamane/ff:latest ff --version
```

### Try it in 30 seconds

```sh
# Evaluate inline JavaScript
ff -e 'console.log("Hello from Fairyfly", process.platform, process.arch)'

# Scaffold and run a project (writes ff.json)
ff init -y demo
cd demo
ff start

# Live-reload during local development
ff --watch main.js
```

For full setup details (including PATH setup, Docker seccomp notes, and troubleshooting), see the [Installation guide](https://www.fairyfly.dev/docs/tutorials/installation) or [Building from source](#building-from-source).

---

## See It in Action

Three copy-pasteable programs covering the core backend loop — serve, call, store. Each command carries only the minimum permission flags it needs.

### 1. HTTP Server ([HTTP Server guide](https://www.fairyfly.dev/docs/how-to/http-server))

```js
// server.js
http.serve({ port: 3000 }, (url, method, body, headers) => {
  if (url === "/json") return Response.json({ ok: true });
  if (url === "/echo" && method === "POST") return new Response(body);
  return new Response("not found", { status: 404 });
});
```

```sh
ff server.js --allow-net=0.0.0.0:3000
# curl http://127.0.0.1:3000/json  ->  {"ok":true}
```

### 2. Outbound Fetch ([Fetch Client guide](https://www.fairyfly.dev/docs/how-to/fetch-client))

```js
// client.js
const res = await fetch("https://api.example.com/notes", {
  method: "POST",
  headers: { "content-type": "application/json" },
  body: JSON.stringify({ text: "buy milk" }),
});
console.log(res.status, await res.text());
```

```sh
ff client.js --allow-net=api.example.com:443
```

### 3. Built-in SQLite ([SQLite API](https://www.fairyfly.dev/docs/reference/api/sqlite))

```js
// notes.js
const db = Database.open("notes.db");
db.execNoArgs(`CREATE TABLE IF NOT EXISTS notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL)`);

db.exec("INSERT INTO notes (text) VALUES (?)", ["buy milk"]);
console.log(db.rows("SELECT id, text FROM notes"));
// [ { id: 1, text: "buy milk" } ]
db.close();
```

```sh
ff notes.js --allow-read=notes.db --allow-write=.
```

---

## Batteries Included — One Binary

No `npm install` required for core backend primitives. Full signatures live in the [API Overview](https://www.fairyfly.dev/docs/reference/api/overview).

| Capability | What's built in | Reference |
|---|---|---|
| **TypeScript** | Zero-dependency `.ts`/`.mts`/`.cts` type stripping (`src/util/ts_strip.zig`) + `ff compile` | [TypeScript](https://www.fairyfly.dev/docs/how-to/typescript) |
| **HTTP/1.1 & HTTP/2** | `http.serve`, 512-slot SoA server (configurable up to 65534 via `--max-connections`), declarative routes, `Router`, streaming on HTTP/1.1 and HTTP/2, `nghttp2` | [`http`](https://www.fairyfly.dev/docs/reference/api/http) |
| **TLS** | BoringSSL TLS 1.2 & TLS 1.3 for HTTPS, WSS, Postgres `sslmode=verify-full`, and Redis `rediss://` | [TLS guide](https://www.fairyfly.dev/docs/how-to/tls) |
| **SQLite, Postgres & Redis** | Embedded `Database` (WAL, positional/named bindings, explicit `prepare()` statements), native `sql`/`SQL` Postgres pool, and `Redis` RESP2 client | [SQLite](https://www.fairyfly.dev/docs/reference/api/sqlite) · [Postgres](https://www.fairyfly.dev/docs/reference/api/postgres) · [Redis](https://www.fairyfly.dev/docs/reference/api/redis) |
| **KV, Queue & PubSub** | Persistent CRC-framed `KV`, SQLite-backed `Queue`, and in-process/cross-Worker `pubsub` & `BroadcastChannel` | [KV](https://www.fairyfly.dev/docs/reference/api/kv) · [Queue](https://www.fairyfly.dev/docs/reference/api/queue) · [PubSub](https://www.fairyfly.dev/docs/reference/api/pubsub) |
| **TOML, CSV & Resilience** | Native `TOML`, batch/streaming `CSV`, `CircuitBreaker`, and exponential-backoff `retry()` | [TOML](https://www.fairyfly.dev/docs/reference/api/toml) · [CSV](https://www.fairyfly.dev/docs/reference/api/csv) · [Resilience](https://www.fairyfly.dev/docs/reference/api/resilience) |
| **Auth & Object Storage** | Constant-time `jwt` (`HS256`/`384`/`512`) and AWS SigV4 `S3Client` with `presignGet()`/`presignPut()` (S3 / R2 / MinIO) | [JWT](https://www.fairyfly.dev/docs/reference/api/jwt) · [S3](https://www.fairyfly.dev/docs/reference/api/s3) |
| **Validation, Web Store & Logging** | `Schema`/`validate`, `cookies`, LRU+TTL `Cache`, `RateLimiter`, structured JSON `Logger`/`log` | [Schema](https://www.fairyfly.dev/docs/reference/api/schema) · [Web Store](https://www.fairyfly.dev/docs/reference/api/web-store) · [Logger](https://www.fairyfly.dev/docs/reference/api/logger) |
| **WebSocket, TCP, UDP & DNS** | Automatic server upgrades, server socket `close`/`readyState`/`id`/`data`, `WebSocket` client, `tcp.connect` (128 slots, optional TLS / `startTls()`), `udp` datagrams, async `dns` wire resolver | [`WebSocket`](https://www.fairyfly.dev/docs/reference/api/websocket) · [`tcp`](https://www.fairyfly.dev/docs/reference/api/tcp) · [`udp`](https://www.fairyfly.dev/docs/reference/api/udp) · [`dns`](https://www.fairyfly.dev/docs/reference/api/dns) |
| **Fetch & Streams** | `fetch` with `AbortSignal`, `Request`/`Response`/`Headers`, `Response.file`, byte streams with BYOB readers, `ReadableStream.from()`, `WritableStream`/`TransformStream`, `CompressionStream`/`DecompressionStream`, HTTP/1.1 & HTTP/2 streaming | [`fetch`](https://www.fairyfly.dev/docs/reference/api/fetch) · [Streams](https://www.fairyfly.dev/docs/reference/api/streams) |
| **Messaging & Workers** | Up to 8 OS-thread `Worker`s, `MessageChannel`/`MessagePort` with structured clone and transferables, `child_process` (`spawn`/`exec`/`execSync`), `ffi` (source builds) | [MessageChannel](https://www.fairyfly.dev/docs/reference/api/message-channel) · [`Worker`](https://www.fairyfly.dev/docs/reference/api/worker) · [`child_process`](https://www.fairyfly.dev/docs/reference/api/child-process) |
| **Crypto & Web APIs** | `randomUUID`, `getRandomValues`, WebCrypto Level 2 `subtle` (SHA/HMAC/AES/RSA/EC/Ed25519/X25519/HKDF/PBKDF2/key wrap), `bcrypt`, `URL`, `Blob`, `FormData`, `TextEncoder`, `EventTarget`/`DOMException`, `navigator`, `escapeHtml`, `Uint8Array` helpers | [`crypto`](https://www.fairyfly.dev/docs/reference/api/crypto) · [`URL`](https://www.fairyfly.dev/docs/reference/api/url) · [Web events](https://www.fairyfly.dev/docs/reference/api/web-events) · [Global helpers](https://www.fairyfly.dev/docs/reference/api/global-helpers) |
| **FS, Timers, Cron & Metrics** | Sync & `*Async` `fs`, `setTimeout`/`setInterval`, `queueMicrotask`, `ff.cron` (UTC cron & `@every`), and on-demand `ff.metrics()` snapshots/Prometheus text | [`fs`](https://www.fairyfly.dev/docs/reference/api/fs) · [`ff.cron`](https://www.fairyfly.dev/docs/reference/api/cron) · [Metrics](https://www.fairyfly.dev/docs/reference/api/metrics) |
| **Packaging, Embed & Binaries** | Pure-JS ESM package manager (`ff imprint`/`sever`), bytecode & standalone executables (`ff compile`), and `ff.embed` assets | [Packages](https://www.fairyfly.dev/docs/how-to/packages) · [Bytecode](https://www.fairyfly.dev/docs/how-to/bytecode) · [`ff.embed`](https://www.fairyfly.dev/docs/reference/api/embed) |

---

## Security & Permissions

Native APIs are **deny-by-default**. Permissions can only be granted via CLI flags at launch — never through `ff.json` or environment variables — and can only be narrowed one-way at runtime via `permissions.revoke()`. Missing access throws `PermissionDenied` (`code: "PERMISSION_DENIED"`) before any I/O starts.

```sh
ff server.js --allow-net=0.0.0.0:3000 --allow-read=./public
ff client.js --allow-net=api.example.com:443 --deny-private-net
ff test --allow-all
```

> Note: `http.serve` binds `0.0.0.0` by default (unless `{ hostname }` is set), so grant `--allow-net=0.0.0.0:<port>`.

| Flag | Purpose |
|---|---|
| `--allow-read`, `--allow-write` | Filesystem, `Response.file`, SQLite files & parent dir, `process.chdir`, TLS certs (`=<paths>`) |
| `--allow-net` | `fetch`, `WebSocket`, `http.serve`, `tcp.connect`, `udp`, `dns`, Postgres, `Redis`, `S3Client` (`host`, `host:port`, `*.domain`) |
| `--allow-env` | `process.env` and `PG*` / `DATABASE_URL` / `PGSSL*` (`=<names>`) |
| `--allow-run`, `--allow-ffi`, `--allow-all` | Subprocesses & external `process.kill`; native `ffi`; or all categories |
| `--deny-read=<paths>`, `--deny-write=<paths>`, `--deny-net=<hosts>` | Explicitly block paths or hosts even when covered by an `--allow-*` grant |
| `--deny-private-net` | Post-DNS SSRF blocking (loopback, RFC1918, CGNAT, link-local / `169.254.169.254`, private IPv6) across `fetch`, `WebSocket`, `tcp.connect`, `udp`, `dns`, Postgres, `Redis`, and `S3Client`; pins proxy `CONNECT` targets to validated IPs |
| `--simple-sandbox` | Linux kernel sandbox (Landlock LSM ABI v1–v4+, failing closed below v3 on write restrictions, TCP port rules on v4+ + seccomp-bpf blocking 25 syscalls, `clone3`, and `clone` namespace flags; fails closed on non-Linux) |
| `--max-heap`, `--worker-heap`, `--max-stack` | Memory & stack caps (`64MB` default heap, `min(32MB, max-heap)` worker heap, `1MB` JS stack) |
| `--cpu-budget`, `--wall-timeout`, `--max-log-bytes`, `--max-connections`, `--env-file` | Sync JS CPU interrupt (ms), process timeout (exits `124`), `console.*` byte cap, HTTP/WS connection cap, `.env` loader |

Full model and denial contract: [Permissions](https://www.fairyfly.dev/docs/explanation/permissions).

---

## Benchmarks

### Linux `io_uring` Serverless HTTP (`arm64`, 8 cores, `oha 1.17.0`, `c=64`)

| Metric | **`ff v0.6.0` (`.ffbc` / JS)** | Bun 1.5.0 | Deno 2.9.9 | Node.js v26.15.1 |
|---|---|---|---|---|
| **Cold Start TTFR (p50)** | **2.25 ms** / **2.33 ms** | 4.95 ms | 10.22 ms | 34.64 ms |
| **Peak RSS (under load)** | **10.48 MB** / **13.64 MB** | 54.29 MB | 83.91 MB | 131.01 MB |
| **`GET /ping`** | **169,985 req/s** (`0.37 ms`) | 131,485 req/s | 142,598 req/s | 37,346 req/s |
| **`GET /json`** | **172,084 req/s** (`0.37 ms`) | 123,266 req/s | 90,453 req/s | 33,095 req/s |
| **`POST /verify` (WebCrypto HMAC)** | **63,742 req/s** (`0.99 ms`) | 52,326 req/s | 28,527 req/s | 12,355 req/s |

Full results & methodology: [`bench/serverless/results/linux_REPORT.md`](bench/serverless/results/linux_REPORT.md).

Current `ReleaseFast`, stripped binary size: **8.6 MB** on macOS arm64 · **8.3 MB** on Linux arm64 (musl, `-Dffi=false`). See [`bench/suite/results/REPORT.md`](bench/suite/results/REPORT.md) and [`bench/suite/results/linux_iouring_REPORT.md`](bench/suite/results/linux_iouring_REPORT.md) for the full native, JS-feature, and live HTTP benchmark reports.

### Serverless MicroVM (2 vCPUs, 1 GB RAM)
Measured in isolated microVMs comparing cold-start boot and sustained high-concurrency HTTP throughput (`oha`, 5,000,000 requests @ 500 concurrent connections).

#### Phase 1: Isolated Cold Start (First Request Wake)

| Metric | **Fairyfly** | Deno | Bun | Node.js |
|---|---|---|---|---|
| **Total E2E Time** | **36.14 ms** | 98.54 ms | 118.51 ms | 183.54 ms |
| **Total TTFB (Wake)** | **26.41 ms** | 82.43 ms | 82.55 ms | 121.56 ms |
| **Inside-VM App Cold Start** | **~10.41 ms** ⚡ | ~79.43 ms | ~80.55 ms | ~118.56 ms |

#### Phase 2: Warm High-Concurrency Load (5M Requests @ 500 Concurrency)

| Runtime | Warm RPS | Avg Latency | p50 Latency | p99 Latency | Max Outlier |
|---|---|---|---|---|---|
| **Fairyfly** | **164,967 /s** | **3.02 ms** | **2.93 ms** | **5.01 ms** | 25.5 ms |
| Bun | 163,610 /s | 3.04 ms | 2.94 ms | 5.29 ms | 21.8 ms |
| Deno | 163,566 /s | 3.04 ms | 2.93 ms | 5.27 ms | 117.2 ms |
| Node.js | 15,523 /s | 32.19 ms | 32.33 ms | 34.17 ms | 7,982.9 ms |

> **Apple silicon baseline:** **138k req/sec · 0.66 ms p50 · 5 MB RSS** ([Introduction](https://www.fairyfly.dev/docs/explanation/introduction)). Run local HTTP comparisons with `make bench-http` ([`bench/httpbench`](bench/httpbench)).

---

## Architecture

```
┌──────────────────────────────────────────────────┐
│ JavaScript / TypeScript (.js / .ts via ts_strip) │
└──────────────────┬───────────────────────────────┘
                   │ QuickJS-ng parser
┌──────────────────▼───────────────────────────────┐
│ QuickJS bytecode + JS runtime (gc, value stack)  │
└──────────────────┬───────────────────────────────┘
                   │ C ABI (src/c.zig → quickjs_shim.zig)
┌──────────────────▼───────────────────────────────┐
│ Zig API layer (Lazy Global API Registry)         │
│   engine/   engine, lazy_api, quickjs_shim       │
│   api/      console, fs, process, permissions,   │
│             crypto, url, fetch, sqlite, sql,     │
│             redis, kv, queue, pubsub, dns, embed,│
│             toml_native, csv_native, resilience, │
│             jwt, s3, schema, web_store, logger,  │
│             router, websocket, udp,              │
│             child_process, cron, stdio, ffi      │
│   net/      http_native (SoA server, 512 slots default),│
│             http2_server, pg_client, redis_client,│
│             async_fetch, dns_native, dns_wire,   │
│             tcp_api, ws_client, ws_native, tls*  │
│   security/ permissions, deny, safe_open, sandbox│
│   event/    loop, timers, microtasks             │
│   types/    Headers, Request, Response, Blob,    │
│             FormData, ReadableStream, PoolSlice  │
│   worker/   worker, message_port, serialize      │
│   commands/ init, imprint, sever, start, test,   │
│             repl, compile, fmt, upgrade, watch   │
└──────────────────┬───────────────────────────────┘
                   │
┌──────────────────▼───────────────────────────────┐
│ libxev event loop (io_uring / epoll, kqueue)     │
└──────────────────────────────────────────────────┘
```

**Hot-path & startup design:** 36 subsystems (71 globals) are registered via self-replacing lazy getters in `src/engine/lazy_api.zig` (`u64` `initialized_mask`) so unused APIs and `libxev` aren't booted until touched; Structure-of-Arrays (SoA) connection table (512 slots by default, configurable up to 65534 via `--max-connections`; TLS/HTTP/2 capped at 512) with packed 2-byte `ConnFlags`; static per-slot 64 KB response staging buffers (spilling to heap up to 10 MB); refcounted `HeadersData` shared across threads; zero-copy URL slices; generation-tagged native handles (`Timeout`, `Worker`, `Child`, `Queue` consumers, `AbortSignal.timeout`); 52-bit monotonic HTTP async park tokens; and per-job Postgres arenas. Deep dive: [Architecture](https://www.fairyfly.dev/docs/explanation/architecture).

---

## Ecosystem: Stateful Actors with Eggs

[**`eggs`**](https://eggs.fairyfly.dev) is an open-source (**MPL-2.0**) single-binary Zig + `libxev` stateful actor daemon built specifically for Fairyfly. Because `ff` boots in milliseconds with tight memory and deny-by-default permissions, `eggs` runs each active entity ID (user workspace, chat room, workflow, or AI agent) in its own sandboxed `ff` OS process with a private SQLite database (`egg.db`) — hibernating idle actors down to **0 MiB RAM** and waking them on the next request or alarm.

- **One-line install** (standalone binary with `ff` and bootstrappers embedded, no telemetry):
  ```sh
  curl -fsSL https://eggs.fairyfly.dev/install.sh | sh
  ```
- **Per-ID isolation & persistence:** deny-by-default `--allow-*` flags, resource caps, Linux Landlock/seccomp-bpf, WAL-mode SQLite per actor (`ctx.db`), plus optional `--zygote-pool` and `--isolation=pool`.
- **Realtime, alarms & multi-node sync:** WebSocket tunneling (with optional `--ws-hibernate-ms`), durable `ctx.setAlarm` / `onAlarm` wake-ups, optional S3-compatible object storage (60 s TTL CAS leases, snapshots + WAL deltas, cluster-wide `alarm.json`, keep-alive peer forwarding), and rolling `eggs deploy`.

Read the guide in [docs/how-to/eggs.md](docs/how-to/eggs.md), browse [eggs.fairyfly.dev](https://eggs.fairyfly.dev), or view the source at [github.com/AbdElMajidOuhamane/eggs](https://github.com/AbdElMajidOuhamane/eggs).

---

## Documentation

The full guide set lives at **[fairyfly.dev](https://www.fairyfly.dev/docs)** (and locally in [`docs/`](docs/index.md) — 68 pages, organized by the [Diátaxis framework](https://documentation.ai/blog/diataxis-framework)):

| Quadrant | What it covers |
|---|---|
| [Tutorials](https://www.fairyfly.dev/docs/tutorials/quickstart) | Installation and 5-minute quickstart |
| [How-to Guides](https://www.fairyfly.dev/docs/how-to/http-server) | HTTP server, fetch, WebSocket, TLS, HTTP/2, workers, timers, packages, bytecode, TypeScript, testing, deploy, [eggs (stateful actors)](docs/how-to/eggs.md) |
| [Reference](https://www.fairyfly.dev/docs/reference/api/overview) | Every global API, CLI commands, environment variables, hard limitations, compatibility, examples |
| [Explanation](https://www.fairyfly.dev/docs/explanation/introduction) | Introduction, permissions, event loop, concurrency, errors, architecture |

---

## CLI at a Glance

```text
ff init [-y|--yes] [<dir>]                  Initialize a new project (writes ff.json)
ff imprint [pkg[@ver]|github:…|url ...]     Add pure-JS ESM deps from npm, GitHub, Codeberg, or URL
ff sever [pkg ...] [--force]                Remove deps and prune orphans
ff start [--allow-*] [--cert --key]         Run ff.json's "main" (TLS enabled with cert + key)
ff --watch <file|start> [args...]           Restart child on file changes (200 ms poll)
ff test [filter] [--allow-*]                Run test/*.test.js
ff repl                                     Interactive REPL
ff compile <f.js|ts> [--standalone] [--embed <p>] [-o o]  Bytecode (.ffbc) or standalone binary
ff upgrade [--check] [--require-sig] [--pubkey=<hex>]       Self-update from GitHub Releases
ff fmt [--write|-w|--check] <files...>      Format via prettier (--check default)
ff -e <code> [--allow-*]                    Run inline JavaScript
ff <file.js|ts> [--allow-*]                 Run a JavaScript or TypeScript file
```

Full flags, environment variables (`FF_*`, `HTTP_PROXY`/`HTTPS_PROXY`), and exit codes: [CLI Reference](https://www.fairyfly.dev/docs/reference/cli).

---

## Building from Source

Requires **Zig 0.17** (`0.17.1`) and a POSIX system (macOS or Linux). Vendored C dependencies (`quickjs-ng`, `BoringSSL`, `SQLite`, `nghttp2`) are gitignored — fetch them first:

```sh
./scripts/fetch-vendors.sh   # pinned versions
make install                 # builds ReleaseFast and installs to ~/.local/bin/ff
ff -e 'console.log("hello")'
```

Or build the static musl container image:

```sh
docker build -t fairyfly .
```

> Linux uses **io_uring** by default (requires Linux 5.1+; under Docker, pass `--security-opt seccomp=unconfined` or build with `-Dio_uring=false` for `epoll`). Prebuilt binaries and the Docker image ship with `-Dffi=false`; build from source if you need `ffi.dlopen`.

<details>
<summary>Build options &amp; Make targets</summary>

```sh
zig build -Doptimize=ReleaseFast   # default for `make build`
zig build -Dboringssl=false        # drop TLS support
zig build -Dio_uring=false         # Linux: use epoll instead of io_uring
zig build -Dffi=false              # disable ffi.dlopen / ffi.callback
zig build -Dstrip=false            # keep debug symbols
zig build -Dsanitize-c=true        # enable C UBSan
zig build -Dversion=1.2.3          # set `ff --version`
```

| Target | What it does |
|---|---|
| `make build` | `zig build -Doptimize=ReleaseFast` |
| `make install` / `make uninstall` | Install to or remove `~/.local/bin/ff` |
| `make fmt` | `zig fmt --check build.zig src/` |
| `make test` | Build + fixtures + `zig build test` + `test/run.sh` |
| `make ci` | Format check + build + Zig/JS tests + fuzz smoke |
| `make doctor` | Print toolchain/SDK state and probe Zig's libc++ |

</details>

---

## Good to Know

Three rules to keep in mind when writing Fairyfly code:

1. **ESM only** — use `import` / `export` and `import.meta.url` (relative `.js` extensions are optional). There is no `require()`, `module.exports`, `__dirname`, or `__filename`.
2. **No `Buffer` or browser DOM** — use standard `Uint8Array` / `ArrayBuffer`.
3. **No `process.nextTick`** — use `queueMicrotask()`.

For all hard resource caps (512 default HTTP connections — configurable via `--max-connections`, 128 timers, 8 workers, 1 MB HTTP/1.1 request body cap, 10 MB response cap) and Node/browser differences, see [Limitations](https://www.fairyfly.dev/docs/reference/limitations) and [Compatibility](https://www.fairyfly.dev/docs/reference/compatibility).

---

## Contributing & License

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), [SECURITY.md](SECURITY.md), and [SPONSORS.md](SPONSORS.md).

Licensed under **MPL-2.0** (Mozilla Public License Version 2.0) — see [LICENSE](LICENSE).

### Acknowledgments

- [QuickJS](https://bellard.org/quickjs/) / [quickjs-ng](https://github.com/quickjs-ng/quickjs) — Fabrice Bellard & contributors
- [BoringSSL](https://boringssl.googlesource.com/boringssl/) — Google BoringSSL team
- [libxev](https://github.com/mitchellh/libxev) — Mitchell Hashimoto
- [nghttp2](https://nghttp2.org) — HTTP/2
- [SQLite](https://www.sqlite.org) — embedded database
- Inspired by Node.js, Bun, and Deno — implemented from scratch in Zig.
