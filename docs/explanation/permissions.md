---
title: Permissions
description: Deny-by-default native API access — flags, scopes, enforcement points, and the error contract.
order: 5
---

# Permissions

Fairyfly is **deny-by-default** for native capabilities. A script cannot read
files, open sockets, inspect the environment, spawn processes, or load native
libraries unless the launch command grants it.

There is no `ff.json` section and no permission environment variable. Initial policy comes solely from `--allow-*` and `--deny-*` CLI flags; permissions can never be *granted* at runtime, only *narrowed/revoked* via `permissions.revoke()`.

## Quick look

```sh
ff server.js --allow-net=0.0.0.0:3000 --allow-read=./public
ff -e 'console.log(fs.readFile("config.json"))' --allow-read=.
ff test --allow-all
```

Every command that starts a JS runtime accepts the flags: `ff <file>`,
`ff -e`, `ff start`, `ff test`, `ff repl`, and `ff --watch`.

## Flags

| Flag | Grants / Restrictions | Scope |
|---|---|---|
| `--allow-read` | `fs` reads, `process.chdir`, `Response.file`, `Database.open`, TLS file paths in `http.serve`, Postgres `sslrootcert` | paths |
| `--allow-write` | `fs` writes, SQLite database files and their parent directory | paths |
| `--allow-net` | `fetch`, `WebSocket`, `http.serve`, TCP (`tcp.connect`), UDP, `dns`, Postgres, Redis, `S3Client` | `host`, `host:port`, `*.domain` |
| `--allow-env` | `process.env`, Postgres DSN and TLS variables (`PG*`, `DATABASE_URL`, `PGSSL*`) for the global `sql` | exact names |
| `--allow-run` | `child_process.spawn` / `exec` / `execSync`, `process.kill` (external PIDs) | basenames or absolute paths (`kill` for `process.kill`) |
| `--allow-ffi` | every `ffi` entry point except `ffi.allowed` | none — bare only |
| `--allow-all` | every category above, **including FFI** | none |
| `--deny-read=<paths>` | explicitly deny file paths even when covered by `--allow-read` (`=<paths>` required) | paths |
| `--deny-write=<paths>` | explicitly deny file paths even when covered by `--allow-write` (`=<paths>` required) | paths |
| `--deny-net=<hosts>` | explicitly block hosts/ports even when `--allow-net` is active (`=<hosts>` required) | `host`, `host:port`, `*.domain` |
| `--deny-private-net` | deny loopback, RFC1918, CGNAT, link-local/cloud-metadata (`169.254.169.254`), and private IPv6 after DNS resolution across `fetch`, `WebSocket`, `tcp.connect`, outbound `udp`, `dns`, Postgres `sql`, `Redis`, and `S3Client`; pins proxy `CONNECT` targets to validated IPs and fails closed on proxied plain-HTTP hostnames | none — bare only |
| `--simple-sandbox` | enable Linux OS sandbox (`PR_SET_NO_NEW_PRIVS` + Landlock LSM ABI v1–v3, failing closed on ABI `< 3` when write restrictions are active + 25-syscall seccomp-bpf keeping `io_uring_enter` allowed); fails closed on non-Linux OSes (enforced in `ff <file>`, `ff -e`, `ff start`, `--standalone`, and `ff --watch`; not applied in `ff test` or `ff repl`) | none — bare only |

Rules:

- Flags are repeatable and comma-split: `--allow-read=src,test`.
- A bare `--allow-*` flag grants the whole category: `--allow-net` means any host, any port. `--deny-*` flags require `=<scope>` (bare `--deny-read` or unknown `--deny-*` categories such as `--deny-env`/`--deny-run`/`--deny-ffi` fail at startup).
- An empty scope is invalid: `--allow-read=` or `--deny-read=` fails at startup.
- `--deny-*` flags take precedence over `--allow-*` grants (e.g. `--allow-read=. --deny-read=./secrets`).
- Initial scopes are parsed before the JS runtime starts, and permissions can be dropped/narrowed at runtime via `permissions.revoke()`.
- Any argument starting with `--allow-` or `--deny-` is parsed as a permission flag (unknown ones abort startup), though raw arguments still appear in `process.argv`.

## Path scopes

```sh
--allow-read=.                  # launch directory and everything below
--allow-read=./public,./views   # two roots
--allow-read=/etc/hosts         # one file
--allow-write=/tmp/build
```

- Relative scopes resolve against the **launch** cwd, then stay fixed.
- Matching is component-exact: `--allow-read=/srv/app` covers
  `/srv/app/data.json`, not `/srv/app2/data.json`.
- Symlinks are resolved before matching. The resolved target must be inside a
  scope. A symlink inside an allowed directory that points outside is denied.
- Writes through a dangling symlink are denied.
- `..` traversal that resolves outside a scope, NUL bytes, and paths at or beyond `PATH_MAX` (`4096` bytes on Linux, `1024` bytes on macOS) are denied. In-scope `..` is lexically normalized and allowed (`/etc/../etc/hosts` is accepted under `--allow-read=/etc`).
- `process.chdir()` does **not** move the scope roots. After a `chdir`, a
  relative API path resolves against the new cwd and must still land inside a
  scope captured at startup.
- Bare `--allow-read` / `--allow-write` grant every path.

## Network scopes

```sh
--allow-net=api.example.com        # any port
--allow-net=api.example.com:443
--allow-net=*.internal:8080        # subdomains only
--allow-net=127.0.0.1:5432
--allow-net=[::1]:3000
--allow-net                        # every host and port
```

- Hostnames are matched case-insensitively and exactly. There is no DNS
  resolution: `localhost` and `127.0.0.1` are different scopes.
- `*.example.com` matches one or more subdomain labels, but **not** the apex
  `example.com`.
- `*` matches every host and every port. A port suffix on `*` does not narrow
  it; use `*.example.com` for a scoped wildcard.
- When the port is omitted, any port is allowed. `fetch` and `WebSocket`
  default to 80/443 when the URL has no explicit port.
- `http.serve()` binds `0.0.0.0` by default (configurable via `{ hostname }`),
  so match `--allow-net` to the bound `<hostname>:<port>` (default
  `--allow-net=0.0.0.0:<port>`, not `127.0.0.1:<port>`).
- IPv6 literals use brackets: `[::1]:3000`.

## Environment scopes

```sh
--allow-env=HOME,PATH
--allow-env=PG_TEST_DSN,DATABASE_URL,PGHOST,PGPORT,PGUSER,PGPASSWORD,PGDATABASE,PGSSLMODE,PGSSLROOTCERT
--allow-env                       # every variable
```

- Names are exact and case-sensitive. There is no wildcard.
- `process.env` is built once at startup (from OS env plus any `--env-file`)
  with disallowed keys omitted. Reading a disallowed name returns `undefined`;
  it does not throw.
- The runtime still reads its own CLI/runtime configuration (`FF_ECHO`,
  `FF_CERT`, `FF_KEY`, `FF_CA_FILE`, `FF_MAX_HEAP`, `FF_CPU_BUDGET`,
  `FF_WALL_TIMEOUT`, `FF_WATCH_PARENT`, `NO_COLOR`, `REDIS_URL`, and proxy env vars) outside `--allow-env`.
  That does not expose those keys in JavaScript `process.env`. (`REDIS_URL` is used as the default URL when `new Redis()` or the global `redis` client is constructed with no argument, falling back to `redis://127.0.0.1:6379`.)

## Run scopes

```sh
--allow-run=git
--allow-run=/usr/bin/git
--allow-run=/bin/sh
--allow-run                       # every program
```

- A bare name matches the **basename** of `argv[0]` only when resolved via
  `PATH` or inside trusted system bin directories (`/bin`, `/usr/bin`,
  `/usr/local/bin`, `/opt/homebrew/bin`). Untrusted relative or temp paths
  like `./git` or `/tmp/git` are denied.
- An absolute scope matches that path or a directory subtree.
- `exec` and `execSync` always run `/bin/sh -c`. They need `/bin/sh` in scope,
  and granting `/bin/sh` permits any command string. `spawn` checks only
  `argv[0]`, so spawning a shell has the same effect.
- `options.cwd` is **always** validated against `--allow-read` (under both bare and scoped `--allow-run`). Under scoped `--allow-run`, `spawn`, `exec`, and `execSync` also filter inherited parent environment variables (always excluding dangerous loader/toolchain keys even under bare `--allow-env`, and keeping only `PATH` + `--allow-env` keys when `--allow-env` is scoped), and block explicit `env` keys that fail `--allow-env` or match the dangerous
  loader/toolchain blocklist (`PATH`, `LD_*`, `DYLD_*`, `BASH_FUNC_*`, `GIT_*`,
  `PYTHON*`, `PERL5*`, `RUBY*`, `NODE_*`, `NPM_CONFIG_*`, `JAVA_TOOL_OPTIONS`,
  `_JAVA_OPTIONS`, `JDK_JAVA_OPTIONS`, `OPENSSL_CONF`, `OPENSSL_ENGINES`,
  `PROMPT_COMMAND`, `CDPATH`, `EDITOR`, `VISUAL`, `PAGER`, `SSH_ASKPASS`,
  `ASKPASS`, `SSLKEYLOGFILE`, `CURL_HOME`, `WGETRC`, `XDG_CONFIG_HOME`, etc.).
- Even with these checks, allowed binaries execute as the OS user — treat
  `run` as high-privilege (trust-equivalent to full process access).

## FFI

```sh
--allow-ffi
```

- Bare only: `--allow-ffi=.` is invalid.
- `--allow-all` includes FFI.
- `ffi.allowed` is the startup snapshot; every other `ffi` entry point —
  `dlopen`, `callback`, `ptr`, `view`, `cstring`, `read`, `write`,
  `copyBytes`, `writeBytes`, `struct`, `union`, `isNull` — requires the flag.
- Native code runs with the full privileges of the `ff` process. FFI bypasses
  every other permission, so `--allow-ffi` is trust-equivalent to full access.

## Where checks happen

| API | Flag | Checked |
|---|---|---|
| `fs.readFile` / `exists` / `readdir` | `read` | before the syscall or fs job |
| `fs.writeFile` / `mkdir` / `rm` | `write` | before the syscall or fs job |
| `Response.file(path)` | `read` | before reading the file |
| `process.env` | `env` | when the global is built |
| `process.chdir` | `read` on the target | before `chdir` |
| `fetch` | `net` on `host:port` | before the request is submitted, and on every redirect hop |
| `new WebSocket` | `net` on `host:port` | before the socket is created |
| `http.serve` | `net` on `<hostname>:<port>` (default `0.0.0.0:port`) | before the listener starts |
| `http.serve({ tls })` | `read` for file paths | before the TLS files are loaded |
| `tcp.connect(host, port)` | `net` on `host:port` | before connecting |
| `udp.socket(...).bind()` / `.connect()` / `.sendto()` | `net` on the address | before the syscall |
| `dns.resolve*` | `net` on the target DNS server (plus `--deny-private-net` check on custom `options.server` and system failover) | before the query |
| `Database.open` | `read` + `write` on the file, `write` on the parent | before `sqlite3_open` |
| `KV.open` | `read` + `write` on the file, `write` on the parent (`:memory:` exempt) | before opening the log |
| `Queue.open` | `read` + `write` on the file, `write` on the parent (`:memory:` exempt) | before `sqlite3_open` |
| `new SQL(dsn \| options)` | `net` on host/port, plus `read` on `sslrootcert` if TLS is enabled | before the pool is created |
| global `sql` | `net`, `read` on `sslrootcert` (if TLS enabled), plus `env` for `PG*` / `PG_TEST_DSN` / `DATABASE_URL` / `PGSSL*` | before the first query |
| `new Redis` / `redis` | `net` on `host:port` | before connecting |
| `S3Client` | `net` on endpoint `host:port` (delegates to `fetch`) | on each network request |
| `child_process.spawn` / `exec` / `execSync` | `run` on `argv[0]` (+ `read` on `options.cwd` when set) | before the child is created |
| `process.kill(pid, sig?)` | `run` on `"kill"` (when `pid !== process.pid`) | before the signal is sent |
| `ffi.dlopen` / `ffi.callback` / `ffi.*` memory helpers | `ffi` | before `dlopen`, closure creation, pointer creation, or memory access |

`Database.open(":memory:")` is exempt from all path checks. Inline PEM passed to
`http.serve({ tls: { cert, key } })` is exempt from `read`; a path is not.

## Errors

Most gates throw an `Error` with a stable name and code:

```js
try {
  fs.readFile("/etc/passwd");
} catch (e) {
  console.log(e.name);    // "PermissionDenied"
  console.log(e.code);    // "PERMISSION_DENIED"
  console.log(e.message); // "fs.readFile requires --allow-read for '/etc/passwd'"
}
```

The message shape is:

```text
<api> requires --allow-<kind> for '<detail>'
```

Details:

- `e instanceof Error` is true, but there is no global `PermissionDenied`
  constructor. Check `e.code` or `e.name`; `instanceof PermissionDenied`
  will not work.
- Denials are thrown **before** I/O, jobs, promises, children, or sockets are
  created. The `*Async` fs variants throw synchronously, before returning a
  promise. Inside an `async` function that becomes a rejected promise.
- Initial `fetch` denial throws synchronously. A denial on a **redirect hop**
  rejects the fetch promise with a plain string:
  `PermissionDenied: fetch requires --allow-net`. That string has no `.code`.
- FFI uses the same error shape but has no scope suffix:
  `ffi.read requires --allow-ffi`. `ffi.allowed` is `false` without the flag.

## Lifetime and inheritance

- The initial policy is parsed before any runtime object exists; grants can never be added at runtime, only dropped or narrowed one-way via `permissions.revoke()`.
- `globalThis.permissions` exposes dynamic booleans for the six categories:
  `read`, `write`, `net`, `env`, `run`, `ffi`. A category is `true` when it has
  any active grant.
- `permissions.revoke(descriptor)` synchronously returns `undefined` and updates the process-global atomic policy (shared with workers):
  ```js
  permissions.revoke({ name: "read" }); // drops all read permissions
  permissions.revoke({ name: "write", path: "/tmp/init" }); // revokes specific path scope
  permissions.revoke({ name: "net", host: "169.254.169.254" }); // revokes specific network scope
  permissions.revoke({ name: "env", variable: "SECRET_KEY" }); // revokes env scope (see caveats)
  permissions.revoke({ name: "run" }); // revokes all run permissions (category-only)
  permissions.revoke({ name: "ffi" }); // revokes all FFI permissions (category-only)
  ```
  Revocation caveats:
  - Scoped revocation works for `read`/`write` (`path`), `net` (`host`), and `env` (`variable`); `run` and `ffi` revoke whole-category only.
  - Under bare `--allow-env`, revoking `{ name: "env", variable: "X" }` drops **all** `env` permissions (per-variable removal only applies when `--allow-env=A,B` was scoped).
  - Revoking `env` **live-deletes** the revoked keys from `process.env` (per-variable when `--allow-env` was scoped, or all keys on a full revoke) in addition to updating `permissions.env` and subsequent runtime `checkEnv` calls.
  - `ffi.allowed` is a startup snapshot boolean and stays `true` after `permissions.revoke({ name: "ffi" })`, whereas `permissions.ffi` flips to `false` and `ffi.*` calls throw `PermissionDenied`.
- Workers share the process-global policy dynamically.
- `ff --watch` forwards permission flags (placed after `--watch`) to the child it restarts.
- `ff start` accepts permission flags anywhere in argv; `--cert` / `--key` are CLI
  configuration reads and are not gated by `--allow-read`.
- Permission, deny, limit, and `--simple-sandbox` flags are parsed anywhere
  before `--`. Wrapper scripts that forward untrusted trailing arguments should
  place `--` before script arguments so user input cannot be parsed as runtime
  flags.

## Programmatic sandbox (`ff.Sandbox`)

For executing untrusted JavaScript snippets or files from inside a running
application, use `ff.Sandbox`:

```js
const sbx = new ff.Sandbox({
  timeoutMs: 5000,
  maxHeapMb: 32,
  maxOutputBytes: 1024 * 1024,
  allowRead: [],
  allowWrite: [],
  allowNet: [],
  allowEnv: [],
  denyPrivateNet: false,
  kernelSandbox: "auto", // "auto" | "required" | "off"
});

const res = await sbx.run("console.log(1 + 2)");
// { stdout, stderr, exitCode, signal, timedOut, truncated, kernelSandboxed }
const fileRes = await sbx.runFile("./plugin.js");
await sbx.close();
```

Key security invariants:

- **Requires `--allow-run`**: constructing or running `ff.Sandbox` spawns a
  child `ff` process and therefore requires `--allow-run` (bare `--allow-run`,
  `--allow-all`, or an explicit absolute path to the `ff` binary when it is
  outside trusted system bin directories).
- **Parent-death and timeout enforcement**: each child receives
  `--wall-timeout=<timeoutMs>` and `FF_WATCH_PARENT=<parent_pid>`, and active
  sandbox children are killed on `process.exit()` and runtime shutdown.
- **Stateless per run**: every `run()` / `runFile()` spawns a fresh child `ff`
  process (self-exec only) and reaps it on exit, timeout (`SIGKILL`), or
  `close()`. No JS state or heap persists between runs.
- **Strict privilege attenuation**: requested `allowRead`, `allowWrite`,
  `allowNet`, and `allowEnv` scopes must be subsets of the live parent policy
  (re-checked at every run so `permissions.revoke()` takes effect immediately).
  `run` and `ffi` are never granted inside a sandbox, and parent `--deny-*`
  rules and `--deny-private-net` are always propagated.
- **Scrubbed environment**: the child starts with an empty environment and only
  receives explicitly allowed, non-dangerous keys (loader, proxy, toolchain, and
  `FF_*` keys are always blocked).
- **Kernel confinement**: `kernelSandbox: "auto"` enables Linux
  `--simple-sandbox` (Landlock + seccomp-bpf) on Linux and runs process-isolated
  without kernel LSM elsewhere. `kernelSandbox: "required"` fails closed on
  non-Linux OSes.

## Program-loading carve-out

Loading code inside the entry script's directory (`entry_dir`) does not require
`--allow-read`:

- `import` / `export` resolution and module file reads inside `entry_dir`.
- `ff start` reading `ff.json` and its `main` file.
- `ff test` loading `test/*.test.js`.
- `new Worker("./worker.js")` loading a worker file inside `entry_dir`.

`--deny-read` is **always** enforced on `import` and `new Worker(path)`, and
loading a module or worker script from outside `entry_dir` throws
`PermissionDenied` unless covered by `--allow-read`. Permissions gate what
loaded code does at runtime as well (Workers expose a restricted
CPU/crypto/timers/pubsub/console global set without `fs` or native I/O APIs;
`permissions.*` is not exposed in workers, though shared policy state applies
across the runtime).

`ff imprint`, `ff fmt`, `ff upgrade`, and `ff compile` are CLI operations, not
runtime APIs. They are not gated by these flags.

## Security model

Permission flags alone are an **in-process policy layer, not an OS sandbox**.

- All `fs` operations (`readFile`, `writeFile`, `exists`, `mkdir`, `rm`, `readdir`, `glob`, and `*Async`), `KV.open`/`compact`, `Response.file`, `http.serve` TLS cert/key loads, `tls` CA bundle loads, and Postgres `sslrootcert` reads are pinned through `safe_open` (`O_NOFOLLOW` descriptor walks and `*at` syscalls). `http.serve` caches validated PEM bytes in memory (`addCaPem`) so later outbound TLS setup never re-opens a saved path.
- `Database.open` and `Queue.open` canonicalize paths once, verify no symlink components, and open through the `ff_safe_vfs` SQLite VFS wrapper, which rejects symlinks on main DB and sibling `-wal`/`-shm`/`-journal` paths.
- `fs.*Async()` and `new Worker()` canonicalize relative paths at submission time so a subsequent `process.chdir()` cannot redirect the operation outside the checked scope.
- `run` and `ffi` are trust-equivalent to full access; native code and child processes are not confined unless OS sandboxing is enabled.
- Module loading inside `entry_dir` is a carve-out (still subject to
  `--deny-read`). Importing untrusted code gives that code the permissions of
  the process.
- Scopes are process-global. There is no per-request or per-user narrowing.

For OS-level isolation on Linux and SSRF hardening:

- **`--simple-sandbox`** enables kernel-level confinement (`PR_SET_NO_NEW_PRIVS` +
  Landlock LSM ABI v1–v4+ matching your `--allow-read`/`--allow-write` scopes,
  failing closed on ABI `< 3` when write restrictions are active so
  `LANDLOCK_ACCESS_FS_TRUNCATE` is enforced, and adding TCP port rules on
  ABI v4+ when `--allow-net` is denied or every scope names an explicit port +
  seccomp-bpf blocking 25 dangerous syscalls including `io_uring_setup`,
  `io_uring_register`, `execve`, `execveat`, `ptrace`, `mount`, `umount2`,
  `bpf`, `init_module`, `finit_module`, `delete_module`, `kexec_load`,
  `kexec_file_load`, `reboot`, `unshare`, `setns`, `open_by_handle_at`,
  `process_vm_readv`, `process_vm_writev`, `pidfd_open`, `pidfd_getfd`,
  `userfaultfd`, `perf_event_open`, `pivot_root`, and `chroot`, returning
  `ENOSYS` on `clone3`, and rejecting `clone` with namespace flags while
  keeping `io_uring_enter` fast); it fails closed on non-Linux OSes.
- **`--deny-private-net`** performs post-DNS IP checks to block loopback,
  RFC1918, CGNAT, link-local/cloud-metadata (`169.254.169.254`), and private
  IPv6 addresses even when DNS resolves an external hostname to an internal IP.
  When an HTTP proxy is configured, `CONNECT` tunnels pin to the validated IP
  literal (keeping the hostname for TLS SNI/cert verification) and plain HTTP
  proxy requests fail closed for non-IP-literal hostnames.

## Migration

| Task | Command |
|---|---|
| Static server | `ff server.js --allow-net=0.0.0.0:3000 --allow-read=./public` |
| Fetch client | `ff client.js --allow-net=api.example.com:443` |
| SQLite app | `ff app.js --allow-read=. --allow-write=.` |
| Postgres app | `ff app.js --allow-net=127.0.0.1:5432 --allow-env=PG_TEST_DSN` |
| Child process | `ff tool.js --allow-run=git` |
| Native library | `ff app.js --allow-ffi` |
| Full test suite | `ff test --allow-all` |

Start with the narrowest scope that works and widen only when the runtime tells
you which flag and detail were denied.

## See also

- [CLI](/docs/reference/cli)
- [Errors and exit codes](/docs/explanation/errors)
- [`fs`](/docs/reference/api/fs) · [`process`](/docs/reference/api/process) · [`fetch`](/docs/reference/api/fetch)
- [`http`](/docs/reference/api/http) · [`WebSocket`](/docs/reference/api/websocket) · [UDP](/docs/reference/api/udp)
- [SQLite](/docs/reference/api/sqlite) · [Postgres](/docs/reference/api/postgres)
- [`child_process`](/docs/reference/api/child-process) · [FFI](/docs/reference/api/ffi)
- [Workers](/docs/how-to/workers)
- [Limitations](/docs/reference/limitations)
