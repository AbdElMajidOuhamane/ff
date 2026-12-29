---
title: Quickstart
description: Run your first script and server in five minutes.
order: 3
---

# Quickstart

Get the binary, run a script, start a server, open a database. Native APIs are
deny-by-default, so the server and database commands carry the flags they need.

## Install (once)

```sh
curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/ff/main/install.sh | sh
```

Prebuilt for macOS (Apple silicon / Intel) and Linux (x86_64 / ARM64),
SHA-256 verified, installs to `~/.local/bin/ff`. Docker and source builds:
[Installation](/docs/tutorials/installation).

## Permissions

`ff hello.js` needs no flags: it touches only core JS. Anything native needs a
grant on the launch command:

```sh
ff server.js --allow-net=0.0.0.0:3000
ff todos.js --allow-read=app.db --allow-write=.
ff tool.js --allow-run=git
ff addon.js --allow-ffi
```

- Initial policy flags (`--allow-*` and `--deny-*`) are CLI-only. There is no `ff.json` field or environment variable that
  grants access; permissions can only be revoked one-way at runtime via `permissions.revoke()`.
- Scopes are comma-split and repeatable: `--allow-read=src,views`.
- A bare flag grants the whole category: `--allow-net` means any host and port.
- Missing access throws `PermissionDenied` (`code: "PERMISSION_DENIED"`) before
  I/O starts. FFI uses the same shape without a scope suffix:
  `ffi.dlopen requires --allow-ffi`.
- `--allow-run` and `--allow-ffi` are trust-equivalent to full access.
  Permissions catch mistakes; they are not an OS sandbox.

Full model: [Permissions](/docs/explanation/permissions).

## Run a file

Create `hello.js`:

```js
// hello.js
console.log("hello from fairyfly");
```

Run it:

```sh
ff hello.js
# hello from fairyfly
```

> **Note:** If you installed the prebuilt binary without cloning the repo, create the file first (or scaffold with `ff init -y demo`).

## Run inline code

```sh
ff -e 'console.log("hello from fairyfly")'
# hello from fairyfly
```

## Minimal server

Create `server.js`:

```js
// server.js
http.serve({ port: 3000 }, (url, method, body, headers) => {
  const path = url.split("?")[0];
  if (path === "/") return { status: 200, body: "hello from fairyfly" };
  return { status: 404, body: "not found" };
});
```

Run it with the listener scope:

```sh
ff server.js --allow-net=0.0.0.0:3000
```

Test it in another terminal:

```sh
curl http://127.0.0.1:3000/
# hello from fairyfly
curl http://127.0.0.1:3000/nope
# not found
```

The listener binds `0.0.0.0` by default (unless `{ hostname }` is passed), so the scope must name `0.0.0.0:3000`;
`--allow-net=127.0.0.1:3000` does not match unless `hostname: "127.0.0.1"` is configured.

`http.serve` accepts two call shapes: `http.serve(3000, handler)` and
`http.serve({ port: 3000 }, handler)`. The one-argument
`http.serve(handler)` form is not supported — it throws
`TypeError: http.serve: http.serve requires (options, handler)`.

The handler receives `(url, method, body, headers)` (`url`, `method`, `body` strings and a `Headers` instance) and returns a `Response` (or a `{ status, body }` object, as above). You can also pass a routes object as the second argument; route handlers receive `(url, method, body, headers, params)`. Full contract: [HTTP Server guide](/docs/how-to/http-server).

## SQLite

```js
// todos.js
const db = Database.open("app.db");
db.execNoArgs("CREATE TABLE IF NOT EXISTS todos (id INTEGER PRIMARY KEY, text TEXT, done INTEGER)");
db.exec("INSERT INTO todos (text, done) VALUES (?, ?)", ["Buy milk", 0]);
console.log(JSON.stringify(db.rows("SELECT * FROM todos"), null, 2));
db.close();
```

```sh
ff todos.js --allow-read=app.db --allow-write=.
# [
#   {
#     "id": 1,
#     "text": "Buy milk",
#     "done": 0
#   }
# ]
```

SQLite opens the database read/write and creates `app.db-wal` and `app.db-shm`
beside it, so the parent directory needs `--allow-write`. `:memory:` is exempt
from all path checks.

No packages to install. SQLite is built into the runtime — full reference: [SQLite API](/docs/reference/api/sqlite).

## Timers

```js
setTimeout(() => console.log("once"), 100);
const iv = setInterval(() => console.log("tick"), 50);
setTimeout(() => clearInterval(iv), 250);
```

Max 128 live timers. Full guide: [Timers](/docs/how-to/timers).

## Console

```js
console.log("plain", 1, true, null);
console.info("info", "line");
console.debug("debug", "line");
console.warn("warned", "here");
console.error("errored", 42);
```

Methods: `log`, `info`, `debug`, `warn`, `error`, `slops`, `redbal`, `detail`, `time`, `timeLog`, `timeEnd`. All return `undefined`.

## Microtasks

```js
queueMicrotask(() => console.log("microtask"));
console.log("sync");
```

Output:

```text
sync
microtask
```

No `process.nextTick`. Use `queueMicrotask`.

## Next steps

- [Permissions](/docs/explanation/permissions) — deny-by-default rules, scopes, denial contract
- [Examples](/docs/reference/examples) — runnable snippets with their flags
- [HTTP Server guide](/docs/how-to/http-server) — routing, JSON APIs, TLS
- [Testing](/docs/how-to/testing) — the `check`/`done` pattern
- [CLI](/docs/reference/cli) — `init`, `start`, `imprint`, `test`, and the rest
