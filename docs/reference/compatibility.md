---
title: Compatibility
description: What's present, what's missing vs Node and browsers, and the substitutions to use.
order: 3
---

# Compatibility

Fairyfly targets **web-standard** APIs (fetch, URL, WebSocket, Headers)
with a deliberately small Node-shaped subset (`process`, `fs`, `console`).
This page is the gap list.

## What is present

Every global in `Object.getOwnPropertyNames(globalThis)`:

**Web standard:** `fetch` · `Request` · `Response` · `Headers` · `ReadableStream` · `WritableStream` · `TransformStream` · `CountQueuingStrategy` · `ByteLengthQueuingStrategy` · `AbortController` · `AbortSignal` · `structuredClone` · `URL` · `URLSearchParams` · `URLPattern` · `Blob` · `File` · `FormData` · `TextEncoder` · `TextDecoder` · `TextEncoderStream` · `TextDecoderStream` · `CompressionStream` · `DecompressionStream` · `WebSocket` · `Event` · `CustomEvent` · `ErrorEvent` · `MessageEvent` · `CloseEvent` · `PromiseRejectionEvent` · `EventTarget` · `DOMException` · `setTimeout` · `setInterval` · `clearTimeout` · `clearInterval` · `crypto` (`randomUUID`, `getRandomValues`, `subtle.digest`, `subtle.importKey`, `subtle.sign`, `subtle.verify`, `subtle.exportKey`, `bcrypt.hash`, `bcrypt.verify`) · `btoa` · `atob` · `performance` · `queueMicrotask` · `navigator` · `reportError`

**Fairyfly:** `http` · `Router` · `tcp` · `udp` · `dns` · `fs` · `process` · `child_process` · `Database` · `KV` · `Queue` · `pubsub` · `BroadcastChannel` · `TOML` · `CSV` · `CircuitBreaker` · `retry` · `sql` · `SQL` · `redis` · `Redis` · `jwt` · `S3Client` · `Schema` · `validate` · `cookies` · `Cache` · `RateLimiter` · `log` · `Logger` · `escapeHtml` · `Worker` · `ffi` · `ff` (`ff.cron`, `ff.embed`) · `permissions` · `console`

**Engine (QuickJS-ng):** `Promise` · `Map`/`Set`/`WeakMap`/`WeakSet` ·
`Proxy` · `Reflect` · `Symbol` · `Iterator` · `Atomics` ·
`SharedArrayBuffer` · `FinalizationRegistry` · `WeakRef` ·
`AggregateError` · `DisposableStack`/`AsyncDisposableStack` ·
`Float16Array` · `BigInt` · `escape`/`unescape` · `eval`

## Permissions (vs Node and Bun)

Node and Bun run with the process's full authority. Fairyfly is
**deny-by-default**:

| Capability | Node / Bun | Fairyfly |
|---|---|---|
| Read files | always | `--allow-read=<path>` (`--deny-read=<path>`) |
| Write files | always | `--allow-write=<path>` (`--deny-write=<path>`) |
| Outbound network / listen | always | `--allow-net=<host>[:port]` (`--deny-net=<host>[:port]`) |
| `process.env` | full environment | `--allow-env=<name>` |
| Child processes | always | `--allow-run=<program>` |
| Native addons / FFI | always | `--allow-ffi` |

The escape hatch is `--allow-all`, and active permissions can be narrowed or dropped one-way at runtime via `permissions.revoke(...)`. Program loading inside the entry script's directory (`import`, `new Worker(path)` — still subject to `--deny-read`, and requiring `--allow-read` outside `entry_dir`), `process.argv`, `cwd`, `exit`, `pid`, `platform`, `arch`, `on`, `once`, `off`, `removeListener`, `stdout`, `stdin`, `memoryUsage`, `stats`, self-`kill`, and CLI commands (`ff imprint`, `ff fmt`, `ff upgrade`, `ff compile`) are not gated. Full model: [Permissions](/docs/explanation/permissions).

## Missing vs Node

| Node API | Status | Use instead |
|---|---|---|
| `Buffer` | absent | `Uint8Array`, `ArrayBuffer` |
| `require()` / `module.exports` | absent | `import` / `export` (ESM only) |
| `__dirname` / `__filename` | absent | `new URL(".", import.meta.url)` |
| `process.nextTick` | absent | `queueMicrotask(fn)` |
| `process.stdout.write` / `process.stdin` | **present** | Direct sync `stdout.write` and 64 KiB `stdin.read` / `readSync` (no Node EventEmitter stream methods or `process.stderr`; `console.*` → **stderr**) |
| `process.exitCode` | absent | `process.exit(n)` |
| `process.on("exit"…)` | partial | `process.on` / `once` / `off` support POSIX signals (`SIGINT`, `SIGTERM`, `SIGHUP`, `SIGUSR1`, `SIGUSR2`), not `"exit"` |
| `setImmediate` | absent | `setTimeout(fn, 0)` |
| `structuredClone` | **present** | Deep binary structured clone (max 4 MB) |
| `path` / `os` / `util` / `events` | absent | string ops, `URL`, arrays |
| `stream` | absent | arrays, `Response.text()`, `ReadableStream` |
| `child_process` | partial | `spawn` / `exec` / `execSync` — no streams, stdin, or fork |
| `net` / `tls` / `http` modules | absent | globals `http.serve` (+ [TLS](/docs/how-to/tls)), `tcp.connect`, `udp.socket` |
| `worker_threads` | absent | global `Worker` |
| `zlib` | partial | `CompressionStream` / `DecompressionStream` (`gzip`, `deflate`, `deflate-raw`, plus `zstd` decompression); use `ffi` for raw zlib bindings |
| `fs.promises` | absent | `fs.readFileAsync()` and friends |
| `crypto.createHash` / `createHmac` | absent | `crypto.subtle.digest` / `crypto.subtle.sign` (HMAC) |
| `AbortController` / `AbortSignal` | **present** | Supported by `fetch`, `Request`, `setTimeout`, `setInterval`, and `http.serve` |
| `setTimeout().unref()` (Node Timer) | partial | returns a `Timeout` **object** on main thread (`t.unref()`, `t.ref()`, `t.refresh()`, `t.hasRef()`), numeric ID in Workers |
| `DOMException` | **present** | Registered by `src/api/web_events.zig` |

## Missing vs browsers

| Browser API | Status | Use instead |
|---|---|---|
| `window`, `document`, DOM | absent | backend runtime |
| `addEventListener` | partial | Present on `EventTarget` and `AbortSignal`; use `on…` properties on `WebSocket` / `Worker` (`ws.onmessage = …`) |
| `localStorage` / `sessionStorage` | absent | `fs` or SQLite |
| `ReadableStream` | **present** | WHATWG stream support (`getReader`, BYOB byte streams, `ReadableStream.from()`, `locked`, `cancel`, `pull`, `controller.enqueue`/`close`/`error`/`desiredSize`). Streams over HTTP/1.1 and HTTP/2 (nghttp2 `DATA` frames) |
| `WritableStream` | **present** | `WritableStream`, `TransformStream`, `CountQueuingStrategy`, `ByteLengthQueuingStrategy` |
| `MessageChannel` / `MessagePort` | **present** | Same-thread entangled ports with structured clone and ArrayBuffer/MessagePort transfer |
| WebCrypto `SubtleCrypto` | **present** | Digest, HMAC, AES-CBC/CTR/GCM/KW, RSA-OAEP/PKCS1/PSS, ECDSA/ECDH (P-256/384/521), Ed25519/X25519, HKDF, PBKDF2, key wrap/unwrap |
| `TextEncoder#encodeInto` | **present** | `enc.encodeInto(source, destination)` |
| `EventSource` (SSE) | absent | raw `http.serve` with `content-type: text/event-stream` |
| `structuredClone` | **present** | |
| `URL.canParse` / `URL.parse` | **present** | |
| `Response.json` / `Response.redirect` / `Response.error` / `Response.file` | **present** | `Response.file(path)` requires `--allow-read` |
| `fetch` `signal` | **present** | `AbortController` / `AbortSignal.timeout(ms)` |

## Behavioural deviations

These are the ones that bite during a port:

| Area | Deviation |
|---|---|
| Native permissions | **Deny-by-default**; Node/Bun run with full access — pass `--allow-*` |
| `console.*` | Writes to **stderr**; all arguments printed; `warn` is yellow, `error` red — non-standard colours |
| Unhandled rejections / jobs | Unhandled Promise rejections (including top-level `await` in `.js`/`.ffbc`/`--standalone`) and uncaught errors in queued microtasks or timer callbacks print to stderr (`Uncaught (in promise): ...`) and exit `1` |
| Sync `fs` failures | Return `undefined` on ordinary **I/O** failure (and on sync `writeFile` > 10 MiB, which currently writes nothing without throwing in JS; `fs.writeFileAsync` > 10 MiB throws `TypeError` synchronously); permission denial **throws** `PermissionDenied` |
| `process.env` | Filtered snapshot — only `--allow-env` names are present |
| `process.chdir` | Needs `read` on the target; outside the scope it throws `PermissionDenied` |
| `fetch` rejection | Ordinary failures reject with a **string** (`"Network error"`); initial permission denial is an `Error`; redirect-hop denial is a string |
| `btoa` / `atob` | Standard WHATWG behavior. `btoa` throws `DOMException` `InvalidCharacterError` for code points above `U+00FF` (encode UTF-8 with `TextEncoder` first); `atob` uses forgiving Base64 and rejects invalid input with `InvalidCharacterError` |
| `Headers.size` / `FormData.size` | **Getter properties** — use `h.size` and `form.size`, matching `URLSearchParams.size`; calling them as functions throws |
| `Headers.getAll(name)` | Non-standard; returns `string[]` |
| `TextDecoder` | Supports UTF-8, UTF-16LE/BE, single-byte encodings, GBK/GB18030, ISO-2022-JP, `x-user-defined`, `fatal`, and `ignoreBOM` |
| `performance.now()` | Origin is the **first call**, not navigation/start |
| `process.exit(300)` | Clamps to `255`; `-5` → `0`; non-numeric → `0` |
| Uncaught error format | `Error: TypeError: msg` + stack, exit `1` |
| `setTimeout(fn, …)` | Returns a `Timeout` **object** on the main thread (numeric ID in Workers) |
| `WebSocket` | Single `on…` handler per event; no `addEventListener` |
| Worker files | Evaluated as **classic scripts** — `import`/`export` throws |
| `child_process` | No streams/events — use `wait()` + captured `stdout`/`stderr`; children are not killed on exit |
| Stream binary chunk ownership | Oversized `Uint8Array` / `ArrayBuffer` stream chunks (`> 16352` bytes, up to 10 MiB) copy their remaining suffix into owned runtime memory, so detaching or mutating the JS buffer mid-stream cannot corrupt pending HTTP slices. |
| HTTP/2 stream body | Supported via nghttp2 deferred data providers (10 MB cap/stream). |
| `EventTarget` | Fully functional standalone class, but dispatch invokes listeners on the target only — no capture/bubble tree propagation. Listener exceptions are swallowed. |
| `URLPattern` | WinterTC pattern compiler + bounded matcher supporting all 8 URL components, `:param`, `:param(regex)`, `*`, `{...}?`, `baseURL`, and `URLPatternInit`. |
| `JSON` | Native `parse`/`stringify` when no `reviver`/`replacer`/`space` is passed: 512-level nesting, 1,000,000-element containers, 64 MiB `stringify` output. Other calls delegate to QuickJS. |
| `Uint8Array` helpers | Non-standard `fromBase64`, `fromHex`, `concat`, `toBase64`, `toHex`, `indexOfBytes` installed on `Uint8Array` only. |
| `navigator` / `reportError` | Minimal: `navigator.userAgent` (`"fairyfly/<version>"`); `reportError(value)` prints `reportError: …` to stderr and returns without dispatching an event. |
| Compression streams | Streaming decompression buffers input until a complete compressed stream is available; output is capped at 64 MiB. |

## Porting checklist

```diff
- const chunks = [];
- res.on("data", (c) => chunks.push(c));
- res.on("end", () => Buffer.concat(chunks));
+ const buf = await res.bytes();

- process.stdin.on("data", (c) => …);
+ const chunk = await process.stdin.read(); // 64 KiB read(), or readSync() (console.* -> stderr)

- try { fs.readFileSync(p); } catch { … }
+ if (fs.exists(p)) fs.readFile(p);       // I/O errors are swallowed; permission denial throws

- require("./util")
+ import { helper } from "./util.js";     // extensions are probed

- process.nextTick(fn)
+ queueMicrotask(fn)
```

Native access needs an explicit grant at launch:

```diff
- ff server.js
+ ff server.js --allow-net=0.0.0.0:3000 --allow-read=./public

- ff tool.js
+ ff tool.js --allow-run=git --allow-env=PATH,HOME
```

## See also

- [Permissions](/docs/explanation/permissions) — flags, scopes, error contract
- [API overview](/docs/reference/api/overview) — every global, linked
- [Limitations](/docs/reference/limitations) — every hard cap
- [Modules](/docs/how-to/modules) — ESM resolution rules
- [Errors and exit codes](/docs/explanation/errors)
