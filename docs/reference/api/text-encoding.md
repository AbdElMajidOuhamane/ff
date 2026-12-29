---
title: Text encoding
description: TextEncoder, TextDecoder, TextEncoderStream, and TextDecoderStream — WHATWG multi-encoding, encodeInto, fatal/ignoreBOM, and streaming.
order: 10
---

# Text encoding

WHATWG `TextEncoder`, `TextDecoder`, `TextEncoderStream`, and `TextDecoderStream` are available globally with no imports.

```js
const enc = new TextEncoder();
const dec = new TextDecoder();

const bytes = enc.encode("héllo");        // Uint8Array
const text = dec.decode(bytes);           // "héllo"
```

## `TextEncoder`

| Member | Type | Description |
|---|---|---|
| `encoding` | `string` | Always `"utf-8"` |
| `encode(input?)` | `(string?) → Uint8Array` | Encodes UTF-8 bytes (`encode()` / `encode(undefined)` returns an empty `Uint8Array(0)`) |
| `encodeInto(source, destination)` | `(string, Uint8Array) → { read, written }` | Encodes `source` into `destination`, returning UTF-16 code units `read` and UTF-8 bytes `written` |

```js
const enc = new TextEncoder();
enc.encoding;                     // "utf-8"
[...enc.encode("hi")];            // [104, 105]
[...enc.encode("")];              // []
[...enc.encode()];                // []

const buf = new Uint8Array(8);
const res = enc.encodeInto("héllo", buf);
// res: { read: 5, written: 6 }
```

## `TextDecoder`

```js
new TextDecoder(label?, options?)
```

| Member | Type | Description |
|---|---|---|
| `encoding` | `string` | Canonical WHATWG encoding name (e.g. `"utf-8"`, `"windows-1252"`, `"utf-16le"`) |
| `fatal` | `boolean` | `true` if `fatal: true` was passed (throws `TypeError` on invalid byte sequences) |
| `ignoreBOM` | `boolean` | `true` if `ignoreBOM: true` was passed (preserves leading BOM instead of stripping it) |
| `decode(input?, options?)` | `(ArrayBuffer \| ArrayBufferView?, { stream? }) → string` | Decodes bytes to string (`decode()` and `decode(undefined)` return `""`) |

### Supported encodings

`TextDecoder` supports WHATWG encoding labels:

- **UTF-8** (`"utf-8"`, `"utf8"`, `"unicode-1-1-utf-8"`, etc. — default)
- **UTF-16LE / UTF-16BE** (`"utf-16le"`, `"utf-16"`, `"utf-16be"`)
- **CJK multi-byte:** `"gb18030"`, `"gbk"`, `"euc-jp"`, `"shift_jis"`, `"big5"`, `"euc-kr"`, `"iso-2022-jp"` (note: `big5` and `euc-kr` recognize the label and 2-byte boundaries but currently emit `U+FFFD` — or throw `TypeError` with `fatal: true` — for non-ASCII 2-byte sequences as they have no lookup tables yet; `euc-jp` emits `U+FFFD` for `0x8F` JIS X 0212 sequences)
- **`x-user-defined`**
- **Single-byte encodings:** `"windows-1252"` (`"latin1"`, `"iso-8859-1"`, `"ascii"`), `"iso-8859-2"` through `"iso-8859-16"` (except the nonexistent `"iso-8859-12"`; `"iso-8859-9"` normalizes to `"windows-1254"`, and `"iso-8859-11"` / `"tis-620"` normalize to `"windows-874"`), `"windows-874"`, `"koi8-r"`, `"koi8-u"`, `"windows-1250"` through `"windows-1258"`, `"ibm866"`, `"macintosh"`, `"x-mac-cyrillic"`.

Unknown labels or `"replacement"` throw `RangeError: The given encoding is not supported.`.

```js
new TextDecoder("latin1").encoding;       // "windows-1252"
new TextDecoder("utf-16le").encoding;     // "utf-16le"
```

### `fatal` and `ignoreBOM`

By default, `fatal` is `false` (malformed sequences become U+FFFD `\uFFFD`) and `ignoreBOM` is `false` (leading UTF-8 / UTF-16LE / UTF-16BE BOMs are stripped):

```js
const lossy = new TextDecoder();
lossy.decode(new Uint8Array([0x41, 0xff, 0x42]));
// "A\uFFFDB"

const strict = new TextDecoder("utf-8", { fatal: true });
strict.fatal; // true
strict.decode(new Uint8Array([0xff]));
// TypeError: The encoded data was not valid
```

### Streaming decode

Pass `{ stream: true }` to preserve partial multi-byte UTF-8, UTF-16, and CJK (`gb18030`, `gbk`, `euc-jp`, `shift_jis`, `big5`, `euc-kr`, `iso-2022-jp`) state across chunks, then call `decode()` (or `decode(lastChunk)`) without `stream: true` to flush:

```js
const dec = new TextDecoder();
let out = "";
out += dec.decode(new Uint8Array([0xf0, 0x9f]), { stream: true });
out += dec.decode(new Uint8Array([0x98, 0x80]));
// out === "😀"
```

### Wrong input type throws

```js
dec.decode("not bytes");
// TypeError: TextDecoder.decode requires ArrayBuffer or ArrayBufferView input
```

Strings are rejected — convert with `encode()` first. Both `ArrayBuffer` and any `ArrayBufferView` (`Uint8Array`, `DataView`, etc.) are accepted; detached buffers decode as `""` per WHATWG.

## `TextEncoderStream` and `TextDecoderStream`

Streaming `TransformStream`-compatible wrappers are available globally:

```js
const encStream = new TextEncoderStream();
// encStream.encoding === "utf-8"
// encStream.readable, encStream.writable

const decStream = new TextDecoderStream("utf-8", { fatal: false, ignoreBOM: false });
// decStream.encoding, decStream.fatal, decStream.ignoreBOM
// decStream.readable, decStream.writable
```

Use them with `ReadableStream.pipeThrough()`:

```js
const textStream = byteStream.pipeThrough(new TextDecoderStream());
```

## Patterns

### JSON over bytes

```js
const res = await fetch("https://example.com/api");
const data = JSON.parse(new TextDecoder().decode(await res.arrayBuffer()));
```

### Base64 → bytes → string

```js
const bytes = Uint8Array.fromBase64(base64);
console.log(new TextDecoder().decode(bytes));
```

## Gotchas

- `encode()` allocates a fresh `Uint8Array` per call — use `encodeInto(str, existingBuf)` in hot loops to avoid allocations.
- `new TextDecoder("latin1").encoding` normalizes to `"windows-1252"` per the WHATWG Encoding Standard.
- `decode(undefined)` returns `""` (just like `decode()`), whereas non-buffer values like `"text"` or `123` throw `TypeError`.

## See also

- [`fetch`](/docs/reference/api/fetch) — reading response bodies
- [Blob and FormData](/docs/reference/api/blobs-formdata)
- [Streams](/docs/reference/api/streams)
- [Compatibility](/docs/reference/compatibility)
