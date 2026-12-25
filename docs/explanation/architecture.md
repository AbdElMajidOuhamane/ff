---
title: Architecture
description: Layers from QuickJS down to libxev, where each subsystem lives, and how the fast path (0-arity handlers, small requests and responses) stays allocation-free.
order: 4
---

# Architecture

One binary, four layers, no plugins. Understanding the shape of the
codebase makes the rest of the documentation predictable.

## The layers

```
┌──────────────────────────────────────────────────┐
│ JavaScript / TypeScript source (.js / .ts files) │
└──────────────────┬───────────────────────────────┘
                   │ QuickJS parser
┌──────────────────▼───────────────────────────────┐
│ QuickJS bytecode + JS runtime (gc, value stack)  │
└──────────────────┬───────────────────────────────┘
                   │ C ABI (src/c.zig → quickjs_shim.zig)
┌──────────────────▼───────────────────────────────┐
│ Zig runtime & API layer                          │
│   engine/  engine, lazy_api, quickjs_shim,       │
│            interrupt                             │
│   util/    cli, limits, env_file, ts_strip,      │
│            counting_allocator                    │
│   api/     console, fs, process, stdio, crypto,  │
│            url, whatwg_url, text_encoding,       │
│            encoding_tables, text_utils, fetch,   │
│            websocket, websocket_client, udp,     │
│            cron, child_process, sqlite, sql,     │
│            redis, kv, kv_store, queue,           │
│            queue_store, pubsub, pubsub_broker,   │
│            dns, embed, embed_bundle, toml_native,│
│            csv_native, resilience, s3, jwt,      │
│            schema, web_store, logger, router,    │
│            web_events, compression,              │
│            binary_native, json_native, ffi,      │
│            permissions                           │
│   net/     http, http_native (512-slot default,  │
│            up to 65534), http2_server, pg_client,│
│            redis_client, resp2, async_fetch,     │
│            dns_native, dns_wire, tcp_api,        │
│            udp_native, ws_*, tls*, proxy         │
│   security/ permissions, deny, safe_open, sandbox│
│   event/   loop, timers, microtasks              │
│   types/   Headers, Request, Response, Blob/File,│
│            FormData, ReadableStream,             │
│            WritableStream, PoolSlice             │
│   worker/  worker, message_port, serialize,      │
│            thread_marker                         │
│   commands/ init, imprint, sever, start, test,   │
│            repl, compile, fmt, upgrade, watch,   │
│            semver                                │
└──────────────────┬───────────────────────────────┘
                   │
┌──────────────────▼───────────────────────────────┐
│ libxev event loop (io_uring / epoll, kqueue)     │
└──────────────────────────────────────────────────┘
```

## Where things live

| Directory | Contents | Read when |
|---|---|---|
| `src/engine/` | QuickJS runtime init, C shims, `--cpu-budget` / `--wall-timeout` monitor | Startup limits or interrupt/timeout watchdog |
| `src/util/` | CLI UI helpers, `--max-heap`/`--max-stack` limits, `--env-file` | Flag parsing, limits, or `.env` loading |
| `src/api/` | Every JS global (`cron`, `stdio`, `fs`, `process`, `ffi`, …) | Looking up a global's behaviour |
| `src/crypto/` | Dedicated `crypto.bcrypt` worker pool (`bcrypt_pool.zig`) | Password hashing pool and job slots |
| `src/net/` | HTTP server, HTTP/2, fetch, TCP, UDP, Postgres, TLS, WebSocket | Networking limits or protocol details |
| `src/security/` | Permission policy, pinned file I/O, and Linux sandbox (`permissions.zig`, `deny.zig`, `safe_open.zig`, `sandbox.zig`) | `--allow-*` / `--deny-*` / `--deny-private-net`, `permissions.revoke`, `O_NOFOLLOW` descriptor-pinned file reads/writes, or `--simple-sandbox` (Landlock ABI v1–v3 + seccomp-bpf) |
| `src/event/` | Loop, timers, microtasks | Ordering or liveness questions |
| `src/types/` | `Headers`, `Request`, `Response`, `Blob`, `File`, `FormData`, `ReadableStream`, `WritableStream` | Fetch/stream API semantics |
| `src/worker/` | Workers + structured clone | Worker limits |
| `src/commands/` | CLI subcommands | CLI flags |
| `src/modules/` | ESM resolver | Import resolution rules |
| `vendor/` | QuickJS, BoringSSL, SQLite, nghttp2 (gitignored) | Build problems |

## Threads

| Thread | Count | Work |
|---|---|---|
| JS thread | 1 | All JavaScript, all Promise settlements |
| Event-loop pool (`libxev`) | 4 | General loop work |
| `fs.*Async` pool | 4 + 16 job slots | File I/O; a 17th concurrent job throws `OutOfMemory` immediately |
| `crypto.bcrypt` pool | 2–4 (`min(4, max(2, cpu - 1))`, 1 MB stack) + 16 job slots | Off-loop password hashing; a 17th concurrent job rejects immediately |
| `ffi` pool | 4 + 32 job slots | `nonblocking: true` native calls (33rd throws `OutOfMemory`; sync calls run on JS thread) |
| `fetch` workers | 16 (1 MB stack each) | One thread per slot; outbound HTTP connections |
| `std.Io.Threaded` pool | up to 32 (1 MB stack each) | Backing I/O for `fetch` / client TLS DNS, connect, and reads |
| WebSocket client worker | 1 (1 MB stack, lazy) | Drives all 64 client `WebSocket` connections (`ws://` / `wss://`) |
| `--cpu-budget` / `--wall-timeout` monitor | 1 (1 MB stack, 20 ms poll) | Interrupts runaway JS loops (`--cpu-budget`) and enforces process wall-clock exit `124` (`--wall-timeout`) |
| `--watch` parent watchdog | 1 (1 MB stack, 500 ms poll) | Exits watched children if supervisor dies |
| Postgres / Redis / server TLS | none | Event-driven on the loop thread |
| `Worker` | up to 8 | Your CPU-bound JS, each with its own runtime |

There is no single shared pool — loop, `fs`, and `ffi` each own a
separate 4-thread pool. See [Concurrency](/docs/explanation/concurrency) for
the full inventory.

## Hot-path design

- **SoA connection table** — 512 slots by default (configurable up to 65534 via
  `--max-connections`; TLS/HTTP/2 connections remain capped at 512) stored as
  parallel arrays with packed 2-byte flags (`ConnFlags` is a `packed struct(u16)`),
  so the hot loop touches cache lines, not objects.
- **Static per-slot buffers** — 4 KB request read buffer (spills to the
  heap up to 1 MB per request, retaining up to 64 KB per slot within a 64 MB
  global budget) and 64 KB response staging per connection (spills to the
  heap up to 10 MB, retaining up to 256 KB for reuse).
- **`HeadersData` refcount** — one heap object with an atomic refcount,
  shared by `Request` / `Response` / `Headers` across thread boundaries.
- **Zero-copy URLs** — one allocation per URL; components are pooled slices.
- **Worker messages** — one small allocation plus a `memcpy` per message.
- **Postgres arenas** — per-job arena with a 32 KB retain cap plus a job
  freelist, so a warm query path allocates nothing.
- **Generation-tagged native handles** — `Timeout`, `Worker`, and `Child` pack
  `(generation, slot)` directly into their native QuickJS opaque pointers (zero
  heap allocation, tamper-proof from JS); `Queue` consumers and
  `AbortSignal.timeout` self-timers likewise carry monotonic `u32` generations so
  stale handles or callbacks never target recycled slots.
- **52-bit HTTP async park tokens** — parked async handlers carry a monotonic
  52-bit token alongside the slot ID via `JS_NewCFunctionData`, eliminating
  15-bit wraparound collisions and saving 64 KiB of static BSS.

"Allocation-free" above means the fast path: a 0-arity handler (`() => ...`)
with a request head <= 4 KB and a response <= 64 KB makes no Zig heap call.
Everything outside it uses the documented pooled/gpa paths: `headers`
parsing for handlers with arity >= 4 allocates a pooled `HeadersData`,
request bodies above 4 KB spill to the heap, response bodies above 64 KB
spill to the heap, and every HTTP/2 connection allocates a `Session`.

## Lazy Global API Registry

To keep cold starts fast even with 34 built-in subsystems, `src/engine/lazy_api.zig` registers 63 globals on `globalThis` as lightweight, self-replacing getter/setter accessors backed by a single shared C callback (`magic` index into a `comptime` table):

- **Zero eager setup** — unused APIs allocate no prototypes, C function tables, or sockets at boot.
- **Deferred event loop** — entries mark `needs_loop: bool`; purely synchronous scripts never even initialize `libxev`.
- **Self-replacing** — first property read deletes the lazy accessor for that `ApiId`, runs `setup(ctx)` once, sets a bit in a `u64` `initialized_mask`, and installs the real data property so subsequent accesses have zero indirection.
- **Mock-friendly** — assigning to an uninitialized global (e.g. `globalThis.fetch = mock`) triggers `lazySetter`, replacing the accessor without booting the native subsystem.

## Zero-Dep TypeScript Stripping

Before passing `.ts`, `.mts`, or `.cts` source to QuickJS-ng (in both `ff <file.ts>` and `ff compile`), `src/util/ts_strip.zig` performs a single-pass, in-place scan that blanks TypeScript-only syntax (`interface`, `type`, `import type`, `export type`/`interface`, type annotations, generics, `as`, `satisfies`, `?`, `!`) with ASCII spaces, preserving line and column numbers without an external transpiler.

## Build options

```sh
zig build -Doptimize=ReleaseFast   # what `make build` uses
zig build -Dboringssl=false        # drop TLS (HTTPS/WSS/Postgres TLS unavailable)
zig build -Dffi=false              # keep the `ffi` global, but `dlopen`/`callback` throw (needs `--allow-ffi` at runtime regardless)
zig build -Dio_uring=false         # Linux: use epoll instead of io_uring
zig build -Dstrip=false            # keep debug symbols in ReleaseFast/ReleaseSmall builds
zig build -Dsanitize-c=true        # enable C UBSan for debugging C sources
zig build -Dversion=1.2.3          # version reported by `ff --version`
```

| Vendor | Version | Role |
|---|---|---|
| quickjs-ng | 0.16.2 | JS engine |
| BoringSSL | 0.20261208.0 | TLS 1.2 & TLS 1.3 for HTTPS, WSS, Postgres (`verify-full`), and Redis (`rediss://`) |
| SQLite | 3.53.4 | `Database` |
| nghttp2 | 1.70.0 | HTTP/2 framing + HPACK |

All four are fetched by `./scripts/fetch-vendors.sh` — they are not
committed. See [Installation](/docs/tutorials/installation).

## I/O backends

| Platform | Backend |
|---|---|
| macOS | kqueue |
| Linux | io_uring by default; `-Dio_uring=false` → epoll |
| Docker's default seccomp profile | blocks io_uring — use `--security-opt seccomp=unconfined` or an epoll build |

## See also

- [Event loop](/docs/explanation/event-loop)
- [Concurrency](/docs/explanation/concurrency)
- [HTTP Server](/docs/how-to/http-server)
- [Installation](/docs/tutorials/installation)
