---
title: Blob and FormData
description: Binary payloads and HTML forms — construct, inspect, send, and parse them.
order: 17
---

# Blob and FormData

`Blob` carries typed binary data; `FormData` carries multipart-style key/value fields (text or `Blob`s). Both are globals, and both come back out of `res.blob()` / `res.formData()`. Sending is a different story: `fetch` stringifies non-string bodies (see Known issue below), so only `string` (and `URLSearchParams`) payloads reach the wire intact.

## Quick look

```js
// upload.js
const form = new FormData();
form.append("name", "ada");
form.append("avatar", new Blob(["<bytes>"], { type: "image/png" }), "avatar.png");

const res = await fetch("https://api.example.com/submit", {
  method: "POST",
  body: form,
});
console.log(res.status);
```

```sh
ff upload.js --allow-net=api.example.com:443
```

> **Known issue:** that `body: form` does **not** send multipart data — `fetch` coerces the `FormData` with `String()`, so the server receives the literal text `"[object Object]"`. Build the payload as an explicit string (JSON, urlencoded, or a hand-built multipart body with a `content-type` header) until form/binary bodies are serialized natively.

## `Blob` reference

```js
const b0 = new Blob();
const b1 = new Blob(["hello", new Uint8Array([32, 33])]);
const b2 = new Blob(["<svg/>"], { type: "image/svg+xml" });
```

| Member | Description |
|--------|-------------|
| `new Blob(parts?, options?)` | `parts`: any iterable of strings / buffers / blobs; `options.type`: MIME string (WHATWG normalized: ASCII-lowercased, `""` if omitted or containing bytes outside `0x20`–`0x7E` — never sniffed); `options.endings`: `"transparent"` (default) or `"native"` |
| `size` | Byte length (number property) |
| `type` | MIME type string (property, `""` when unknown) |
| `slice(start?, end?, type?)` | New `Blob` windowed over the bytes |
| `stream()` | `ReadableStream` yielding the blob's bytes as a `Uint8Array` chunk |
| `textStream()` | `ReadableStream` yielding the blob's UTF-8 decoded text as a string chunk (strips a leading UTF-8 BOM, replaces invalid sequences with `U+FFFD`) |
| `text()` | `Promise<string>` — decode as UTF-8 (strips a leading UTF-8 BOM) |
| `arrayBuffer()` | `Promise<ArrayBuffer>` |
| `bytes()` | `Promise<Uint8Array>` |

```js
const b = new Blob(["hello world"], { type: "text/plain" });
console.log(b.size, b.type); // 11 "text/plain"
console.log(await b.slice(0, 5).text()); // "hello"
console.log((await b.bytes()).length); // 11
```

> **Known issue:** a `Blob` body is stringified to `"[object Blob]"` (and `FormData` to `"[object Object]"`), not sent as bytes — and no `content-type` is inferred. Send the text yourself:

```js
const blob = new Blob([json], { type: "application/json" });
await fetch("https://api.example.com/raw", {
  method: "POST",
  headers: { "content-type": blob.type },
  body: await blob.text(),
});
```

## `File` reference

`File` is a global constructor inheriting from `Blob.prototype`:

```js
const f = new File(["hello"], "hello.txt", {
  type: "text/plain",
  lastModified: Date.now(),
});
f.name;         // "hello.txt"
f.lastModified; // timestamp in ms
f.size;         // 5
f.type;         // "text/plain"
```

- `new File(fileBits, fileName, options?)` supports `{ type?, endings?, lastModified? }` (`lastModified` defaults to `Date.now()`).

## `FormData` reference

```js
const form = new FormData();
form.append("name", "ada");
form.append("tag", "x");
form.append("tag", "y");
form.append("avatar", blob, "avatar.png");
```

| Method | Description |
|--------|-------------|
| `append(name, value, filename?)` | Add a field (third arg names a `Blob` part; file parts from `FormData.get()` read back as plain `Blob`) |
| `set(name, value)` | Replace all values for the field (uses swap-remove; any 3rd arg is ignored) |
| `get(name)` | First value (`string` or `Blob`), or `null` |
| `getAll(name)` | All values as an array |
| `has(name)` | Presence check |
| `delete(name)` | Remove the field (uses swap-remove) |
| `entries()` / `keys()` / `values()` | Return standard JS iterators (`FormData` is iterable via `for (const [k, v] of form)`) |
| `forEach(fn)` | Iterate `(value, key, formData)` |
| `size` | Field count as a **getter property** (`form.size`), matching `Blob.size` and `URLSearchParams.size` |

```js
form.get("name"); // "ada"
form.getAll("tag"); // ["x", "y"]
form.has("avatar"); // true
form.delete("tag");
form.size; // 2
form.forEach((value, key) => console.log(key, value));
```

Note: `delete()` and `set()` use swap-remove internally, so field order is not preserved after deletions.

## Round-tripping: `res.blob()` / `res.formData()`

Both readers work on `Request` and `Response`, and are re-readable like every body reader in Fairyfly:

```js
// server.js — echo an upload back as JSON
http.serve({ port: 3000 }, async (url, method, body, headers) => {
  if (url === "/upload" && method === "POST") {
    const req = new Request("http://localhost/upload", {
      method: "POST",
      headers,
      body,
    });
    const form = await req.formData().catch(() => null);
    if (!form) return Response.json({ error: "need multipart form" }, { status: 400 });
    return Response.json({
      name: form.get("name"),
      avatarBytes: (await form.get("avatar").bytes()).length,
    });
  }
  return new Response("POST /upload");
});
```

One wrinkle: the handler receives `body` as a string, and re-wrapping it in a `Request` re-parses it. Since `fetch` also sends strings as-is, build multipart (or urlencoded) payloads as explicit strings with a matching `content-type` header — `FormData` objects stringify to `"[object Object]"` instead:

```js
// client side of the same server — multipart as an explicit string
const boundary = "ff-boundary";
const CRLF = "\r\n";
const body =
  `--${boundary}${CRLF}` +
  `content-disposition: form-data; name="name"${CRLF}${CRLF}ada${CRLF}` +
  `--${boundary}${CRLF}` +
  `content-disposition: form-data; name="avatar"; filename="a.txt"${CRLF}` +
  `content-type: text/plain${CRLF}${CRLF}abc${CRLF}` +
  `--${boundary}--${CRLF}`;
const res = await fetch("http://127.0.0.1:3000/upload", {
  method: "POST",
  headers: { "content-type": `multipart/form-data; boundary=${boundary}` },
  body,
});
console.log(await res.json()); // { name: "ada", avatarBytes: 3 }
```

Binary parts may not survive the handler's string round-trip — prefer base64 text for binary uploads.

## Practical example: file drop endpoint

Accept a payload as a `Blob`, store its text, and report back (`fs.writeFile` writes string data):

```js
// drop.js
http.serve({ port: 3000 }, async (url, method, body) => {
  if (url === "/drop" && method === "POST") {
    const incoming = new Blob([body], { type: "text/plain" });
    const text = await incoming.text();
    fs.writeFile(`drop-${Date.now()}.txt`, text);
    return Response.json({ received: incoming.size }, { status: 201 });
  }
  return new Response("POST /drop");
});
```

```sh
ff drop.js --allow-net=0.0.0.0:3000 --allow-write=.
curl -X POST http://127.0.0.1:3000/drop --data-binary @photo.png
# {"received":12345}
```

## Troubleshooting

**`get("field")` returns null** — the field name is misspelled (names are exact, case-sensitive) or the request wasn't multipart/urlencoded at all. Check `form.has(name)` and `form.size` first.

**Binary corrupted through the handler** — the `(url, method, body)` handler form stringifies bodies. Keep binary uploads on paths served to real `fetch` clients, or accept base64 text and decode server-side.

**Server rejects an HTTP/1.1 upload over 1 MB with `413`** — HTTP/1.1 requests up to 4 KB (headers + body) use a static buffer, and larger bodies spill to the heap up to **1 MB** per request (64 MB process-wide spill cap; HTTP/2 allows up to 10 MB per stream / 16 MB per session). Responses allow bodies up to 10 MB (a 64 KB stage buffer spills to the heap past that). Chunk HTTP/1.1 uploads larger than 1 MB across requests.
