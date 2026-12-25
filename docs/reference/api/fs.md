---
title: Filesystem
description: File access — sync calls and *Async Promise variants: read, write, exists, mkdir, rm, readdir.
order: 4
---

# Filesystem

File access through the `fs` global. Every operation has two forms: a
**sync** call that blocks the event loop until it completes, and an
`*Async` variant (`readFileAsync`, `writeFileAsync`, `existsAsync`,
`mkdirAsync`, `rmAsync`, `readdirAsync`) that returns a Promise, runs on
a dedicated 4-thread pool, and **rejects with a real `Error`** (e.g.
`message === "FileNotFound"`).

Sync calls return `undefined` on I/O errors without throwing at the call site,
but currently set a pending native string exception (`FileNotFound`, `NotDir`,
etc.) that can surface on a subsequent `import()` or async operation. Guard
with `fs.exists()`, or use the `*Async` form when you want the error.
Permission denial is separate: it throws `PermissionDenied` synchronously before
the operation runs.

## Permissions

`fs` is deny-by-default.

| Operations | Flag |
|---|---|
| `readFile`, `exists`, `readdir`, `glob` (sync and async) | `--allow-read` |
| `writeFile`, `mkdir`, `rm` (sync and async) | `--allow-write` |

```sh
ff script.js --allow-read=. --allow-write=./out
```

- Relative scopes resolve against the **launch** cwd and stay fixed. A later
  `process.chdir()` does not move them.
- Matching is component-exact: `--allow-read=/srv/app` covers
  `/srv/app/data.json`, not `/srv/app2/data.json`.
- `readFile`, `writeFile`, and their `*Async` counterparts use `safe_open` (`O_NOFOLLOW` descriptor-pinned walks). `*Async` calls canonicalize relative paths at submission time so a subsequent `process.chdir()` cannot redirect them outside the checked scope.
- Symlinks are resolved before matching. The target must be inside a scope; a
  symlink inside an allowed directory that points outside is denied. Writes
  through a dangling symlink are denied.
- `..` traversal outside the scope is denied with `PermissionDenied`. NUL bytes and paths at or beyond `PATH_MAX` (`4096` bytes on Linux, `1024` bytes on macOS) are rejected before permission checking with a synchronous string throw (`"path contains a NUL byte"` / `"path too long"`).
- Bare `--allow-read` / `--allow-write` grant every path.
- There are no globs or per-extension rules.

Full model: [Permissions](/docs/explanation/permissions).

## Read a file

```js
const text = fs.readFile("notes.txt");                 // string (default)
const bytes = fs.readFile("image.png", "buffer");      // ArrayBuffer
```

Returns the file content as a string (default or `"utf8"`), or as an `ArrayBuffer`
when `"buffer"` or `"binary"` is passed as the second argument. Returns `undefined`
when the **I/O** fails (missing file, OS permission). Reads cap at 10MB. Without
`--allow-read` on the path, the call throws `PermissionDenied` instead.

```sh
ff read.js --allow-read=notes.txt
# or: --allow-read=.
```

## Write a file

```js
fs.writeFile("out.txt", "Hello from Fairyfly!");
```

Creates the file when missing, overwrites when present. Parent directories must exist — use `mkdir` first. Needs `--allow-write` on the file.

`writeFile` and `writeFileAsync` take string data (UTF-8 text); non-string values such as `Uint8Array` or `ArrayBuffer` are coerced via `String()` rather than written as raw bytes.

Writes are capped at **10 MiB** (`10 * 1024 * 1024` bytes). Passing data larger than 10 MiB writes nothing and returns `undefined` from synchronous `fs.writeFile` without throwing at the call site (though it sets a pending native string exception), while `fs.writeFileAsync` throws `TypeError: fs.writeFileAsync: data exceeds the 10 MiB limit` synchronously before creating a Promise.

## Check existence

```js
if (fs.exists("out.txt")) {
  console.log("found");
}
```

Returns `true` or `false`. It never throws on a missing path, but a path
outside `--allow-read` throws `PermissionDenied` — a missing file inside the
scope returns `false`.

## Make directories

```js
fs.mkdir("a/b", true);
```

The second argument is `recursive`. Pass `true` to create parents as needed, omit it for a single level. Needs `--allow-write` on the target path.

## Remove files and directories

```js
fs.rm("out.txt");
fs.rm("a", true);
```

The second argument is `recursive`. Pass `true` to delete a directory tree, omit it for a single file or empty directory. Needs `--allow-write` on the target path.

## List a directory

```js
console.log(fs.readdir("."));
```

Returns an array of names (files and directories), or `undefined` when
the path is missing or not a directory. Needs `--allow-read` on the directory.

> **Note:** Sync `fs` I/O failures (`readFile`, `writeFile` I/O errors and > 10 MiB
> writes, `mkdir`, `rm`, and `readdir` on a file or missing path) all return
> `undefined` without throwing at the call site, but currently set a pending
> native string exception (e.g. `NotDir` / `FileNotFound`) that can surface on
> a subsequent `import()` or async operation. Use `fs.glob()` when walking
> directory trees for files.

## Glob matching (`fs.glob` / `fs.matchGlob`)

```js
const matches = fs.glob("*.ts", "src");     // walks "src" (default ".")
const ok = fs.matchGlob("src/**/*.ts", "src/api/fs.ts"); // true
```

- `fs.glob(pattern, rootPath?)` — walks `rootPath` (default `"."`), requires `--allow-read` on `rootPath`, and returns an array of matching **file** paths only (directories are skipped; capped at `100_000` results). Throws `TypeError` on missing pattern or unreadable directory, and `PermissionDenied` when read access is denied.
- `fs.matchGlob(pattern, str)` — pure pattern match returning `boolean` (no permission flag required).

## Async variants

Same names with an `Async` suffix, each returning a Promise:

```js
const text = await fs.readFileAsync("notes.txt");          // string (default)
const bytes = await fs.readFileAsync("data.bin", "buffer"); // ArrayBuffer
const ok = await fs.existsAsync("notes.txt");               // boolean
await fs.writeFileAsync("out.txt", "hello");
await fs.mkdirAsync("a/b", true);
await fs.rmAsync("out.txt");
const names = await fs.readdirAsync(".");
```

Failures **reject** instead of being swallowed (permission denial throws `PermissionDenied`, NUL bytes / over-long paths throw a plain string, and invalid args or `fs.writeFileAsync` with data > 10 MiB throw `TypeError` — all **synchronously** before creating a Promise):

```js
try {
  await fs.readFileAsync("missing.txt");
} catch (e) {
  console.error(e.message); // "FileNotFound"
}
```

Permission denial (as well as `writeFileAsync` > 10 MiB or bad args) is thrown **synchronously**, before the Promise is created:

```js
try {
  const p = fs.readFileAsync("/etc/passwd"); // throws here
} catch (e) {
  console.error(e.name, e.code); // "PermissionDenied" "PERMISSION_DENIED"
}
```

Inside an `async` function that synchronous throw becomes a rejected promise.
The flag and scope rules are identical to the sync calls.

The second argument of `readFileAsync` is a mode: `"buffer"` / `"binary"`
returns bytes; anything else returns a string. Once all async FS jobs settle, the
idle internal async watcher is excluded by the event loop so short scripts exit
cleanly (`0` on completion, `1` on unhandled rejection).

## Full example

```js
fs.writeFile("out.txt", "Hello from Fairyfly!");
console.log(fs.exists("out.txt"));
console.log(fs.readFile("out.txt"));
fs.mkdir("a/b", true);
console.log(fs.readdir("."));
fs.rm("out.txt");
```

```sh
ff example.js --allow-read=. --allow-write=.
```

## Limits you will hit

- Max path is OS-dependent (`4096` bytes on Linux, `1024` bytes on macOS `PATH_MAX`).
- Max read 10 MiB per call.
- Max write 10 MiB per call — `fs.writeFileAsync` throws `TypeError` synchronously above 10 MiB; sync `fs.writeFile` writes nothing and returns `undefined` without throwing at the call site (setting a pending native string exception).
- Max **16 concurrent** `fs.*Async` calls in flight (backed by a 4-thread pool); submitting a 17th throws `OutOfMemory` synchronously.
- Sync **I/O** failures (`readFile`, `writeFile` I/O errors and > 10 MiB writes, `mkdir`, `rm`, and `readdir`) return `undefined` without throwing at the call site, so a `try/catch` catches nothing, though they currently leave a pending native string exception that can surface on a subsequent `import()` or async operation. Permission denial throws `PermissionDenied` synchronously.
- Scope roots are fixed at launch; `process.chdir()` does not move them.
- No file watching — poll with timers instead.
