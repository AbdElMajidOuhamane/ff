---
title: SQLite API
description: Database reference — open, query, write, transactions, and introspection.
order: 3
---

# SQLite API

`Database` is global — no import, no package. One file per database, synchronous calls, WAL mode on, 5s busy timeout by default.

## Permissions

`Database.open` touches the filesystem, so on-disk databases need both
`read` and `write` grants:

| Check | Flag | Why |
|---|---|---|
| Database file | `--allow-read` **and** `--allow-write` | SQLite opens read/write and may create the file |
| Parent directory | `--allow-write` | WAL and `-shm` siblings are created next to the database |

```sh
ff notes.js --allow-read=notes.db --allow-write=.
```

- `:memory:` is exempt — no file is touched, so no flags are needed.
- Both file grants are required even for a query-only workload: the handle is
  opened with `SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE`.
- A write scope naming only the database **file** is not enough. SQLite writes
  `notes.db-wal` and `notes.db-shm` beside it, so the containing directory
  must be writable too.
- Relative paths resolve against the **current** cwd; scopes are resolved
  against the **launch** cwd and never move. If you `process.chdir()` before
  opening, the path lands in the new directory but must still fall inside a
  scope captured at startup.
- Denial happens before `sqlite3_open`, and the error is a real `Error`:

```js
try {
  Database.open("notes.db");
} catch (e) {
  console.error(e.name, e.code); // PermissionDenied PERMISSION_DENIED
  console.error(e.message);      // Database.open requires --allow-read for 'notes.db'
}
```

The three possible messages are:

```text
Database.open requires --allow-read for 'notes.db'
Database.open requires --allow-write for 'notes.db'
Database.open requires --allow-write for '.'
```

The third uses the parent directory exactly as derived from the path passed to
`open` (`.` when there is no directory component).

Full model: [Permissions](/docs/explanation/permissions).

## Quick look

```js
// notes.js
const db = Database.open("notes.db");
db.execNoArgs(`CREATE TABLE IF NOT EXISTS notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  text TEXT NOT NULL
)`);

db.exec("INSERT INTO notes (text) VALUES (?)", ["buy milk"]);
console.log(db.rows("SELECT id, text FROM notes"));
// [ { id: 1, text: "buy milk" } ]

db.close();
```

```sh
ff notes.js --allow-read=notes.db --allow-write=.
```

## `Database.open(path)`

```js
const db = Database.open("app.db");
const mem = Database.open(":memory:");
```

Opens (creating when missing) and returns the handle. Every open enables `PRAGMA journal_mode=WAL` and a 5000ms busy timeout — override the latter per handle with `busyTimeout(ms)`.

Paths must be non-empty, must not contain NUL bytes, and `file:` URI filenames are not supported (they throw a `TypeError`).

> **Caution:** The path is relative to the process cwd. `Database.open("app.db")` in `ff start` lands next to where you launched, not necessarily next to your script. Permission scopes are fixed at launch, so launch from the directory you intend to write to, or pass an absolute path that a scope covers.

`:memory:` gets an ephemeral database that disappears when the handle closes. It
is the easiest option for tests and scratch work because it needs no filesystem
permissions.

## Reading: `row` / `rows`

```js
const one = db.row("SELECT id, text FROM notes WHERE id = ?", [1]);
console.log(one); // { id: 1, text: "buy milk" } — or null when no row matches

const all = db.rows("SELECT id, text FROM notes ORDER BY id");
console.log(all.length); // 0 when empty — never null
```

| Method | Signature | Returns |
|--------|-----------|---------|
| `row` | `row(sql, params?)` | First matching row as an object, or `null` |
| `rows` | `rows(sql, params?)` | Array of row objects (empty array when none) |

Row objects map column names to values. `params` can be:

- an array bound to `?` placeholders in order;
- a plain object for named parameters: `{ id: 42 }` binds `:id`, `$id`, or `@id`, and keys may include the prefix (`{ ":id": 42 }`).

Prefer placeholders over string interpolation — no escaping bugs, no injection. Each `Database` handle maintains an internal 64-entry prepared-statement cache (with pre-interned column property atoms and automatic eviction on `SQLITE_SCHEMA`). Parameter binding maps 32-bit signed integers to `INTEGER`, other JS numbers (`double`) to `REAL`, strings to `TEXT`, `ArrayBuffer`/`Uint8Array` to `BLOB`, booleans to `0`/`1`, and `null`/`undefined`/`BigInt` or other non-buffer objects (plain objects, arrays, other TypedArrays) to `NULL`.

```js
db.row("SELECT text FROM notes WHERE id = :id", { id: 1 });
db.rows("SELECT text FROM notes WHERE id = $id", { $id: 1 });
```

## Writing: `exec` / `execNoArgs`

```js
db.exec("INSERT INTO notes (text) VALUES (?)", ["buy milk"]);
db.exec("UPDATE notes SET text = ? WHERE id = ?", ["buy oat milk", 1]);
db.exec("DELETE FROM notes WHERE id = ?", [1]);
db.execNoArgs("CREATE INDEX IF NOT EXISTS idx_notes_id ON notes (id)");
```

| Method | Signature | Returns |
|--------|-----------|---------|
| `exec` | `exec(sql, params?)` | `undefined` — throws the SQLite error message **as a plain string** on failure (not an `Error`) |
| `execNoArgs` | `execNoArgs(sql)` | Same, for statements without parameters (schema, pragmas, indexes) |

SQL errors throw — a bad statement never fails silently. The thrown value is a **plain string**, not an `Error` object:

```js
try {
  db.exec("INSERT INTO missing_table VALUES (?)", [1]);
} catch (e) {
  console.error("write failed:", String(e)); // no such table: missing_table
  console.error(typeof e, e instanceof Error); // "string" false — e.message is undefined
}
```

Permission errors are the exception: they are real `Error` objects thrown by
`Database.open`, with `name` and `code` set.

## Prepared statements: `db.prepare(sql)`

Use an explicit `Statement` when you want to prepare once outside the internal
64-entry cache and run the same SQL repeatedly with different parameters:

```js
const insert = db.prepare("INSERT INTO notes (text) VALUES (:text)");
insert.run({ text: "first" });
const result = insert.run({ text: "second" }); // { changes: 1, lastInsertRowid: 2 }

const find = db.prepare("SELECT id, text FROM notes WHERE id = ?");
find.get([2]);            // { id: 2, text: "second" }
find.all();               // all rows (no parameters)
find.columns();           // ["id", "text"]
find.finalize();
```

| Method | Signature | Description |
|---|---|---|
| `db.prepare(sql)` | `(string) → Statement` | Compiles one statement. `VACUUM INTO` is rejected, and SQL errors throw like other query methods |
| `stmt.run(params?)` | `(array \| object?) → { changes, lastInsertRowid }` | Executes a write statement; bindings reset between calls |
| `stmt.get(params?)` | `(array \| object?) → object \| null` | First row or `null` |
| `stmt.all(params?)` | `(array \| object?) → object[]` | All rows (empty array when none) |
| `stmt.columns()` | `() → string[]` | Column names for the prepared statement |
| `stmt.finalize()` | `() → undefined` | Releases the native statement immediately; idempotent |

Statements are reusable: after each call the statement is reset and its bindings
are cleared. The same statement object cannot be re-entered while a call is in
progress (`TypeError: statement is already in use`), and calling methods after
`finalize()` throws `TypeError: statement is finalized`. Unfinalized statements
are finalized automatically by the GC finalizer.

Named and positional bindings work the same way as the shorter helpers, and the
same JS-to-SQLite type mapping applies.

## Introspection: `changes` / `lastInsertRowId`

Both are **methods** — call them with parentheses, right after the write:

```js
db.exec("INSERT INTO notes (text) VALUES (?)", ["eggs"]);
console.log(db.lastInsertRowId()); // 2

db.exec("UPDATE notes SET text = ? WHERE id < ?", ["x", 100]);
console.log(db.changes()); // rows touched by that UPDATE
```

| Method | Returns |
|--------|---------|
| `lastInsertRowId()` | Rowid of the last successful INSERT on this handle |
| `changes()` | Rows modified by the last write statement |

> **Caution:** `db.lastInsertRowId` without `()` is the function object, not the id. This bites in `Response.json({ id: db.lastInsertRowId })` — always write `db.lastInsertRowId()`.

## Transactions: `transaction(fn)`

```js
db.transaction(() => {
  db.exec("INSERT INTO accounts (name, bal) VALUES (?, ?)", ["a", 100]);
  db.exec("INSERT INTO accounts (name, bal) VALUES (?, ?)", ["b", 100]);
});
```

Semantics: `BEGIN`, then your function runs strictly synchronously (called with the db as `this`, no arguments — do not pass an `async` function, as it commits immediately when the Promise is returned before any `await` runs). Throw inside → `ROLLBACK` and the error propagates. Return cleanly → `COMMIT`. The return value of `transaction()` is whatever your function returned:

```js
const id = db.transaction(() => {
  db.exec("INSERT INTO notes (text) VALUES (?)", ["atomic"]);
  return db.lastInsertRowId();
});
console.log(id);
```

Failed transfer rolls everything back — no half-writes:

```js
try {
  db.transaction(() => {
    db.exec("UPDATE accounts SET bal = bal - 50 WHERE name = ?", ["a"]);
    throw new Error("insufficient funds"); // -> ROLLBACK
  });
} catch (e) {
  console.log("aborted:", String(e), "| a still has:", db.row("SELECT bal FROM accounts WHERE name = ?", ["a"]).bal);
}
```

## Tuning: `busyTimeout` / `close`

```js
db.busyTimeout(10000); // wait up to 10s on locked tables (default 5000)
db.close();            // release the handle — queries and a second close() throw (`TypeError: close: invalid database`), while changes()/lastInsertRowId() return 0
```

Raise the timeout when workers or concurrent writers contend; lower it to fail fast on deadlock-prone flows.

## Security & authorizer

Every opened handle (including `:memory:`) installs a SQLite authorizer that blocks filesystem-escape and dynamic-loading statements:

- `ATTACH DATABASE` / `DETACH DATABASE`
- `VACUUM INTO`
- `load_extension`
- `PRAGMA temp_store_directory`, `PRAGMA data_store_directory`, and `PRAGMA temp_store`

`:memory:` databases are pinned to `PRAGMA temp_store = MEMORY` so temporary btrees cannot spill outside `--allow-write` scopes. Native error strings from `execNoArgs` are always freed with `sqlite3_free`.

## Practical example: notes API on disk

```js
// server.js
const db = Database.open("notes.db");
db.execNoArgs(`CREATE TABLE IF NOT EXISTS notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  text TEXT NOT NULL
)`);

http.serve({ port: 3000 }, (url, method, body) => {
  const path = new URL(url, "http://localhost").pathname;

  if (path === "/notes" && method === "GET") {
    return Response.json(db.rows("SELECT id, text FROM notes ORDER BY id"));
  }
  if (path === "/notes" && method === "POST") {
    const data = JSON.parse(body || "{}");
    if (!data.text) return Response.json({ error: "text is required" }, { status: 400 });
    const id = db.transaction(() => {
      db.exec("INSERT INTO notes (text) VALUES (?)", [data.text]);
      return db.lastInsertRowId();
    });
    return Response.json(db.row("SELECT id, text FROM notes WHERE id = ?", [id]), { status: 201 });
  }
  return new Response("not found", { status: 404 });
});
```

```sh
ff server.js \
  --allow-read=notes.db \
  --allow-write=. \
  --allow-net=0.0.0.0:3000
curl -X POST http://127.0.0.1:3000/notes \
  -H "content-type: application/json" -d '{"text":"buy milk"}'
# {"id":1,"text":"buy milk"}
curl http://127.0.0.1:3000/notes
# [{"id":1,"text":"buy milk"}]
```

## Troubleshooting

**`no such table: x`** — the `execNoArgs(CREATE TABLE …)` never ran (fresh cwd? different `open` path?). Paths are cwd-relative — log `process.cwd()` when in doubt.

**`Database.open` throws `PermissionDenied`** — check which message you got.
`...requires --allow-read for 'notes.db'` means the file scope is missing;
`...requires --allow-write for 'notes.db'` means the file write scope is
missing; `...requires --allow-write for '.'` means the **parent directory** is
not writable. A common fix is `--allow-read=notes.db --allow-write=.`.

**Caught error has no `.message`** — SQL failures throw plain strings (`typeof e === "string"`), so `e.message` is `undefined` and `e instanceof Error` is `false`. Log `String(e)`. `Database.open` permission failures are real `Error`s and do have `.message`.

**`database is locked`** — contention beat the busy timeout. Raise `db.busyTimeout(ms)`, shorten write transactions, or serialize writers through one handle.

**`id` comes back as source text in JSON** — you passed `db.lastInsertRowId` instead of calling `db.lastInsertRowId()`. Add the parens.

**Queries after `close()` throw** — by design. Calling `db.close()` twice also throws (`TypeError: close: invalid database`), while `db.changes()` and `db.lastInsertRowId()` return `0` once closed. Open one handle per process (or per worker) and close only at shutdown.

**`transaction requires a function argument`** — you passed a non-function (e.g. the *result* of calling it). Pass the closure: `db.transaction(() => { … })`.

## See also

- [Permissions](/docs/explanation/permissions) — flags, scopes, denial contract
- [Postgres API](/docs/reference/api/postgres) — network database client
- [API overview](/docs/reference/api/overview) — every injected global
- [Limitations](/docs/reference/limitations) — every hard cap
