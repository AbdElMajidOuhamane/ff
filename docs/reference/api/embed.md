---
title: Embedded Assets (ff.embed)
description: Read static assets bundled into standalone executables compiled with ff compile.
---

# Embedded assets (`ff.embed`)

When compiling a standalone binary with `ff compile`, static files bundled into the executable are accessible at runtime via `ff.embed`.

## Permissions

Requires **no permission flags** — assets are read directly from memory inside the binary.

## Methods

| Method | Signature | Description |
|---|---|---|
| `ff.embed.read(path, encoding?)` | `(string, string?) → string \| Uint8Array` | Read an embedded asset as UTF-8 text (default) or `"binary"` / `"bytes"` / `"buffer"` |
| `ff.embed.readBytes(path)` | `(string) → Uint8Array` | Read an embedded asset as a `Uint8Array` |
| `ff.embed.has(path)` | `(string) → boolean` | Return `true` if `path` exists in the embedded bundle |
| `ff.embed.list(prefix?)` | `(string?) → string[]` | List embedded asset paths (optionally filtered by prefix) |
| `ff.embed.stat(path)` | `(string) → object \| null` | Return `{ path, size, crc32, contentType }` |

Missing assets throw an `Error` with message `"embedded asset not found: <path>"`.

## Example

```js
if (ff.embed.has("public/index.html")) {
  const html = ff.embed.read("public/index.html");
  const meta = ff.embed.stat("public/index.html");
  console.log(meta.contentType, html.length);
}
```

## See also

- [Bytecode and standalone binaries](/docs/how-to/bytecode) — bundling with `ff compile --standalone`
- [Cron (`ff.cron`)](/docs/reference/api/cron) — other `ff.*` runtime utilities
