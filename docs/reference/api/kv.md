---
title: KV
description: Persistent native key-value store backed by an append-only CRC-framed log (KV.open).
---

# `KV`

`KV` is a built-in persistent key-value store backed by an append-only, CRC32-framed binary log (`FFKV0001`). It supports strings, binary values (`Uint8Array` / `ArrayBuffer`), JSON-serializable values, integer counters, TTL expiration, prefix listing, and atomic batches.

## Permissions

- `KV.open(":memory:")` (or `KV.open()` with no path) requires **no permissions**.
- File-backed stores require `--allow-read` and `--allow-write` on the file, plus `--allow-write` on its parent directory.

Full model: [Permissions](/docs/explanation/permissions).

## Opening a store

```js
const kv = KV.open("data.kv", {
  maxEntries: 65536, // 1..1048576 (default: 65536)
  sync: "full",      // "full" | "none" (default: "full")
  autoCompact: true, // optional boolean
});
```

Passing no path or `":memory:"` opens an in-memory store. URI filenames (`file:...`), empty paths, and paths containing NUL bytes throw `TypeError`.

## Methods

| Method | Signature | Description |
|---|---|---|
| `KV.open(path?, options?)` | `(string?, object?) → KV` | Open or create a KV store (`":memory:"` by default) |
| `kv.get(key)` | `(string) → any \| undefined` | Return the stored value, or `undefined` if missing/expired |
| `kv.getEntry(key)` | `(string) → { key, value, version, expiresAt } \| null` | Return full entry metadata (`expiresAt` in `ms`, or `null` if no TTL) |
| `kv.set(key, value, options?)` | `(string, any, { ttlMs? }?) → undefined` | Store a string, binary buffer, or JSON value |
| `kv.has(key)` | `(string) → boolean` | Check whether a live key exists |
| `kv.delete(key)` | `(string) → boolean` | Delete a key |
| `kv.incr(key, delta?, options?)` | `(string, number?, { ttlMs? }?) → number` | Increment an integer counter atomically |
| `kv.list(options?)` | `(object?) → Array` | List entries matching `{ prefix?, start?, end?, limit?, reverse?, keysOnly? }` (up to `10000` per call) |
| `kv.batch(ops)` | `(Array) → { ok, version }` | Apply up to `256` operations atomically: `{ type: "check", key, version }`, `{ type: "set", key, value, ttlMs? }`, `{ type: "delete", key }`, `{ type: "incr", key, delta?, ttlMs? }` |
| `kv.compact()` | `() → { liveEntries, bytesBefore, bytesAfter }` | Rewrite the log file to reclaim dead bytes |
| `kv.stats()` | `() → { entries, liveBytes, totalBytes, deadBytes, version, closed }` | Return store statistics and state |
| `kv.clear()` | `() → undefined` | Delete all entries |
| `kv.close()` | `() → undefined` | Close the store handle |

## Limits

| Limit | Value |
|---|---|
| Key size | 1..1024 UTF-8 bytes |
| Value size | 1 MiB |
| Max batch size | 256 operations |
| Max list limit | 10,000 |
| Default `maxEntries` | 65,536 |
| Hard `maxEntries` cap | 1,048,576 |
| Max WAL record size | 4 MiB |

## Example

```js
const kv = KV.open(":memory:");
kv.set("session:1", { user: "alice" }, { ttlMs: 60_000 });
console.log(kv.get("session:1")); // { user: "alice" }
console.log(kv.incr("hits", 1));  // 1
console.log(kv.incr("hits", 4));  // 5
kv.close();
```

## See also

- [SQLite](/docs/reference/api/sqlite) — relational embedded database
- [Queue](/docs/reference/api/queue) — durable SQLite-backed job queue
- [Limitations](/docs/reference/limitations) — runtime-wide hard caps
