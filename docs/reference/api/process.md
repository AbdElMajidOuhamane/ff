---
title: Process
description: argv, env, cwd, exit, pid, signals (on/once/off/kill) — what process gives you, and what's missing on purpose.
order: 13
---

# Process

`process` is a small global for inspecting and controlling the running program: arguments, environment, working directory, identity, signals, and exit. Subprocesses live on the separate [child_process](/docs/reference/api/child-process) global.

## Quick look

```js
// info.js
console.log("args:", process.argv);
console.log("pid:", process.pid, "on", process.platform, process.arch);
console.log("cwd:", process.cwd());
console.log("home:", process.env.HOME);
```

```sh
ff info.js hello --allow-env=HOME
# args: ["/usr/local/bin/ff", "info.js", "hello", "--allow-env=HOME"]
# pid: 12345 on darwin arm64
# cwd: /Users/ada/demo
# home: /Users/ada
```

## Reference

| Member | Type | Description |
|--------|------|-------------|
| `process.argv` | `string[]` | Full argv **including** the runtime, script name, and any `--allow-*` / `--deny-*` flags (`["/path/to/ff", "main.js", …]`) |
| `process.env` | `object` | Filtered environment snapshot (OS env + optional `--env-file`) — only names granted by `--allow-env` appear |
| `process.stdout` | `{ write, isTTY }` | Synchronous unbuffered writer to fd 1 (`write(str \| Uint8Array) -> boolean`, `isTTY: boolean`) |
| `process.stdin` | `{ read, readSync, isTTY }` | 64 KiB reader on fd 0 (`read() -> Promise<Uint8Array \| null>`, `readSync() -> Uint8Array \| null`, `isTTY: boolean`) |
| `process.cwd()` | `() => string` | Current working directory |
| `process.chdir(path)` | `(path) => void` | Change directory — throws `PermissionDenied` when the target is outside `--allow-read`; on OS failure or missing/non-string argument, returns `undefined` without throwing at the call site while leaving a pending native string exception |
| `process.exit(code?)` | `(code?) => never` | Exit now; code clamped to 0–255, default 0. Also stops the event loop |
| `process.pid` | `number` | OS process id |
| `process.platform` | `string` | `"darwin"`, `"linux"`, `"win32"`, `"freebsd"`, or `"unknown"` |
| `process.arch` | `string` | `"arm64"`, `"x64"`, `"ia32"`, `"riscv64"`, or `"unknown"` |
| `process.on(signal, fn)` | `(string, (sig) => void) => process` | Register a signal listener (`SIGINT`, `SIGTERM`, `SIGHUP`, `SIGUSR1`, `SIGUSR2`; max 8 per signal) |
| `process.once(signal, fn)` | `(string, (sig) => void) => process` | Register a one-shot signal listener |
| `process.off(signal, fn)` / `process.removeListener(signal, fn)` | `(string, Function) => process` | Remove a registered signal listener |
| `process.kill(pid, signal?)` | `(number, (string \| number)?) => boolean` | Send a signal (default `"SIGTERM"`; accepts the 5 named signals or any numeric signal). Signaling `process.pid` is ungated; other PIDs require `--allow-run=kill` |
| `process.memoryUsage()` | `() => { rss: number }` | Peak Resident Set Size (`ru_maxrss`) in bytes |
| `process.stats()` | `() => object` | Internal allocator, spill, and pool counters |

## Permissions

Only three members are gated:

| Member | Flag | Notes |
|--------|------|-------|
| `process.env` | `--allow-env=NAME,…` | Built once at startup (from OS env + optional `--env-file`); disallowed keys are absent |
| `process.chdir(path)` | `--allow-read=<target>` | The target must be inside a read scope |
| `process.kill(pid, sig?)` | `--allow-run=kill` | Only checked when `pid !== process.pid`; self-signaling is always allowed |

Everything else — `argv`, `stdout`, `stdin`, `cwd`, `exit`, `pid`, `platform`,
`arch`, `on`, `once`, `off`, `removeListener`, `memoryUsage`, `stats` — is
always available. `process.exit()` works even when every category is denied.

## Arguments: `argv`

`argv[0]` is the runtime, `argv[1]` is your script — user args start at index 2:

```js
// greet.js
const name = process.argv[2] ?? "world";
console.log(`hello, ${name}`);
```

```sh
ff greet.js ada
# hello, ada
ff greet.js
# hello, world
```

Permission flags are **not stripped** from `argv`: `ff app.js --allow-read=.`
leaves `--allow-read=.` in `process.argv`. They are also interpreted as policy,
so do not use a `--allow-*`-shaped value as an application argument.

A tiny flag parser needs nothing else:

```js
// serve.js
const args = process.argv.slice(2);
const port = Number(args[args.indexOf("--port") + 1] ?? 3000);

http.serve({ port }, () => new Response("ok"));
```

```sh
ff serve.js --port 4242 --allow-net=0.0.0.0:4242
curl http://127.0.0.1:4242/
# ok
```

## Environment: `env`

A plain object with string values, built at startup from the OS environment and
filtered by `--allow-env`. A name outside the grant is absent, so it reads as
`undefined` — fail fast on required ones:

```js
// config.js
const token = process.env.API_TOKEN;
if (!token) throw new Error("API_TOKEN is required");

const port = Number(process.env.PORT ?? 3000);
http.serve({ port }, () => new Response("ok"));
```

```sh
PORT=4242 API_TOKEN=secret ff config.js \
  --allow-env=PORT,API_TOKEN \
  --allow-net=0.0.0.0:4242
```

> **Note:** `process.env` is a startup snapshot, not a live view. By default no `.env` file is auto-loaded, though `--env-file <path>` (max 2 MiB; `#` comments and blank lines skipped; OS env wins; still gated by `--allow-env`) loads pairs into `process.env`. Only granted names are copied into the object; bare `--allow-env` grants all of them. Runtime config vars (`FF_ECHO`, `FF_CERT`, `FF_KEY`, `FF_CA_FILE`, `FF_MAX_HEAP`, `FF_CPU_BUDGET`, `FF_WALL_TIMEOUT`, `FF_RELEASE_PUBKEY`) are read by the runtime itself, and JS only sees them if `--allow-env` includes them.

## Working directory: `cwd` / `chdir`

```js
console.log(process.cwd()); // where ff was launched
process.chdir("/tmp");      // needs --allow-read=/tmp
console.log(process.cwd()); // /private/tmp on macOS, /tmp on Linux
```

```sh
ff move.js --allow-read=/tmp
```

`chdir` has two distinct failure modes:

- **Permission denial** — the target is outside the `read` scopes. It throws an
  `Error` named `PermissionDenied` with `code: "PERMISSION_DENIED"` before the
  working directory changes.
- **OS failure / bad argument** — the path was allowed but is missing or
  unreachable (or `path` is missing/non-string). It returns `undefined` without
  throwing at the call site and the cwd stays put, though it leaves a pending
  native string exception (`"chdir failed"` / `"chdir requires a path argument"`)
  that may surface on a later operation. Verify with `process.cwd()` when the
  path is user-supplied.

Scope roots are fixed at launch. A later `chdir` does **not** move them, so
`--allow-read=.` remains the launch directory. Relative `fs` paths resolve
against the new cwd and must still land inside a scope captured at startup.

Relative file paths in `fs` and module-adjacent lookups resolve against the cwd,
so `chdir` before serving from a data dir is a legitimate pattern. Prefer
absolute paths in long-lived servers to avoid surprises.

## Exiting: `exit`

```js
if (badConfig) {
  console.error("bad config, quitting");
  process.exit(1);
}
```

- Code is clamped to 0–255 (`exit(300)` → 255, `exit(-5)` → 0, `exit()` → 0).
- `exit()` stops the event loop immediately — pending timers, connections, and workers do not drain. The test helper `done()` relies on this to end server-fixture tests cleanly.
- Non-zero codes fail CI (`make test`, `test/run.sh` treat them as failure).
- An **uncaught throw** — at the top level of your script or of an imported module — prints `Error: …` with its stack to stderr and exits `1` on its own; no catch-all needed.

## Signals and graceful shutdown: `on`, `once`, `off`, `kill`

Listen for POSIX signals (`SIGINT`, `SIGTERM`, `SIGHUP`, `SIGUSR1`, `SIGUSR2`)
to drain servers or clean up resources before exiting:

```js
const server = http.serve({ port: 3000 }, () => new Response("ok"));

process.once("SIGTERM", async (sig) => {
  console.log("received", sig, "— draining");
  await server.close();
});
```

- Up to **8** listeners can be attached per signal.
- Signal handlers run asynchronously on the event loop tick after the OS signal arrives.
- When `http.serve` is running and no user listener is registered for `SIGINT` / `SIGTERM`, the runtime automatically triggers `server.close()` on those signals.
- `process.kill(pid, signal?)` sends a signal (`"SIGTERM"` when omitted). Signaling `process.pid` needs no permission flag; signaling another process requires `--allow-run=kill` (or bare `--allow-run`).

## Standard I/O: `stdout` / `stdin`

`process.stdout` and `process.stdin` are plain objects (ungated — no permissions needed):

```js
process.stdout.write("hello\n");                    // boolean
process.stdout.write(new Uint8Array([104, 105, 10]));

if (!process.stdin.isTTY) {
  const chunk = await process.stdin.read();         // Uint8Array (up to 64 KiB) or null on EOF
  if (chunk) console.log("bytes:", chunk.length);
}
const syncChunk = process.stdin.readSync();         // synchronous read (up to 64 KiB) or null
```

- `process.stdout.write(str | Uint8Array) -> boolean` writes synchronously and unbuffered directly to fd 1 (`STDOUT_FILENO`).
- `process.stdin.read() -> Promise<Uint8Array | null>` reads up to 64 KiB asynchronously and keeps the event loop alive while pending (calling a second `read()` before the first settles throws `TypeError: concurrent stdin.read already in progress` synchronously). `readSync()` performs a synchronous blocking 64 KiB read.
- Both expose `.isTTY` (`boolean`). Note that neither is a Node EventEmitter/Stream (no `.on()`, `.pipe()`, `.end()`), and there is no `process.stderr` object (`console.*` writes to stderr).

## Memory and allocator introspection

### `process.memoryUsage()`

Returns an object with the peak process Resident Set Size (`ru_maxrss`) in bytes:

```js
const { rss } = process.memoryUsage();
console.log(`RSS: ${(rss / 1024 / 1024).toFixed(1)} MB`);
```

### `process.stats()`

Returns internal runtime counters tracking heap spills, buffer reuse, and pool activity grouped by subsystem (`fetch`, `http`, `pg`, `child`):

```js
console.log(process.stats());
// {
//   fetch: { bodyHeap: 0, hdrSpill: 0, decompressHeap: 0 },
//   http: { bodySpill: 0, bodySpillReuse: 0, reqSpill: 0, reqSpillReuse: 0 },
//   pg: {
//     submit: 0,
//     jobReuse: 0,
//     jobFresh: 0,
//     wqueueGrow: 0,
//     wqueueShrink: 0,
//     waitEnqueue: 0,
//     arenaResetFail: 0,
//     freelistDestroy: 0
//   },
//   child: { spawned: 0, truncated: 0, outHeap: 0 }
// }
```

Neither call requires permission flags.

## Practical example: CLI with subcommands

```js
// tool.js
const [cmd, ...rest] = process.argv.slice(2);

if (cmd === "greet") {
  console.log(`hello, ${rest[0] ?? "world"}`);
} else if (cmd === "serve") {
  const port = Number(process.env.PORT ?? 3000);
  http.serve({ port }, () => new Response("serving"));
} else {
  console.error("usage: tool.js <greet [name] | serve>");
  process.exit(1);
}
```

```sh
ff tool.js greet ada   # hello, ada
ff tool.js serve --allow-env=PORT --allow-net=0.0.0.0:3000
ff tool.js bogus       # usage… (exit 1)
```

`greet` is pure JS and needs no flags. `serve` needs `net`, plus `env` if it
should read `PORT`.

## What `process` does *not* have

| Missing (vs Node) | Use instead |
|-------------------|-------------|
| `spawn` / `exec` / `execFile` | Provided on the separate [child_process](/docs/reference/api/child-process) global |
| `nextTick` | `queueMicrotask(fn)` |
| `uptime()` / `cpuUsage()` | `performance.now()` for elapsed time |
| Node `stdin` / `stdout` / `stderr` EventEmitter streams | Use `process.stdout.write` and `process.stdin.read` / `readSync` (`console.*` writes **stderr**) |

(`process.memoryUsage()` does exist — its `rss` is a peak counter from `getrusage`, see above.)

Need Postgres? Use the built-in [`SQL` client](/docs/reference/api/postgres) — no driver to install.

## Troubleshooting

**`process.env.X` is undefined** — either the variable wasn't exported (and
not in `--env-file`), or `--allow-env` does not include it. Check both:
`X=1 ff app.js --allow-env=X` (or `--env-file=.env --allow-env=X`). Note that
`.env` files are only read when explicitly passed via `--env-file`.

**`chdir` threw `PermissionDenied`** — the target is outside every `read`
scope. Add `--allow-read=<target>` (or a parent directory). This is different
from a missing directory, which returns `undefined` without throwing at the call site.

**`chdir` didn't move me** — the path is allowed but missing or unreachable
(or the argument was missing/non-string). It returns `undefined` and leaves
the cwd unchanged (while setting a pending native string exception that may
surface later); call `process.cwd()` afterwards when the dir is user-supplied.

**Exit code surprises** — codes clamp to 0–255 and `exit()` skips all draining. For "finish work then quit", drain first, then exit. An uncaught top-level or module throw already exits `1` by itself; errors thrown *inside* an HTTP handler become a `500` response instead.

**`process.spawn is not a function`** — subprocesses live on the separate [child_process](/docs/reference/api/child-process) global: `child_process.exec("…")` or `child_process.spawn(cmd, args)`.
