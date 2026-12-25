---
title: Global helpers
description: navigator, reportError, escapeHtml, Uint8Array binary helpers, and the native JSON engine — signatures and hard bounds.
order: 31
---

# Global helpers

Small runtime globals that do not belong to a larger module: `navigator`,
`reportError`, `escapeHtml`, the `Uint8Array` binary helpers, and the native
`JSON` engine. All are available with **no imports** and **no permission
flags**.

## `navigator`

| Member | Type | Description |
|---|---|---|
| `navigator.userAgent` | `string` | `"fairyfly/<version>"` (for example `"fairyfly/0.6.0"`) |

It is a plain object with no other members (`platform`, `language`, `hardwareConcurrency`, …).

```js
console.log(navigator.userAgent); // "fairyfly/0.6.0"
```

## `reportError(error)`

Reports a value to stderr and returns `undefined`. It never throws.

```js
reportError(new Error("cache refresh failed"));
// stderr: reportError: cache refresh failed

reportError("plain text");
// stderr: reportError: plain text
```

- For an object, the `message` property is printed when present, otherwise the
  value is stringified.
- No global `error` event is dispatched and the process does not exit.
- Uncaught exceptions and unhandled rejections are separate (see
  [Errors](/docs/explanation/errors)).

## `escapeHtml(value)`

Escapes the five HTML-sensitive characters in a string and returns the result.
With no argument it returns `""`.

```js
escapeHtml(`<a href="x" & 'y'>`);
// "&lt;a href=&quot;x&quot; &amp; &#39;y&#39;&gt;"

escapeHtml("hello world"); // unchanged
escapeHtml(123);           // "123" — non-strings are stringified
```

| Escape | Replacement |
|---|---|
| `&` | `&amp;` |
| `<` | `&lt;` |
| `>` | `&gt;` |
| `"` | `&quot;` |
| `'` | `&#39;` |

It is implemented with a SIMD scan over the input; a clean string is returned
without allocating a new JS string. Input is capped at **64 MiB**
(`RangeError: escapeHtml input exceeds 64 MiB`).

## `Uint8Array` extensions

These helpers are installed on the `Uint8Array` constructor/prototype by the
runtime. The implementations consume raw bytes, so you can borrow them onto
another typed array (`Uint8Array.prototype.toHex.call(uint16Array)`), but the
other `TypedArray` prototypes do not expose the methods themselves.

| Member | Signature | Description |
|---|---|---|
| `Uint8Array.fromBase64(str)` | `(string) → Uint8Array` | Decodes standard padded base64 |
| `Uint8Array.fromHex(str)` | `(string) → Uint8Array` | Decodes hex; length must be even |
| `Uint8Array.concat(arrays)` | `(TypedArray[]) → Uint8Array` | Concatenates raw bytes in order |
| `u8.toBase64()` | `() → string` | Encodes standard padded base64 |
| `u8.toHex()` | `() → string` | Encodes lowercase hex |
| `u8.indexOfBytes(needle, start?)` | `(TypedArray \| string, number?) → number` | Byte-wise substring search; `-1` when absent |

```js
const bytes = new TextEncoder().encode("Hello");
bytes.toBase64();                 // "SGVsbG8="
bytes.toHex();                    // "48656c6c6f"
Uint8Array.fromBase64("SGVsbG8=").toHex(); // "48656c6c6f"
Uint8Array.fromHex("4869");       // <48 69>

const buf = new TextEncoder().encode("Hello Fairyfly");
buf.indexOfBytes("Fairyfly");     // 6
buf.indexOfBytes("Missing");      // -1

Uint8Array.concat([new Uint8Array([1, 2]), new Uint8Array([3])]); // <01 02 03>
```

### Errors and caps

| Situation | Result |
|---|---|
| Non-string passed to `fromBase64` / `fromHex` | `TypeError` |
| Invalid base64 or hex character / odd hex length | `SyntaxError` (`Uint8Array.fromBase64: invalid base64 string`, `Uint8Array.fromHex: odd hex string length`, `Uint8Array.fromHex: invalid hex char`) |
| Non-array or non-typed-array element passed to `concat` | `TypeError` |
| Empty input | Empty `Uint8Array` / `""` |
| `fromBase64` / `fromHex` input over `64 MiB` | `RangeError` (messages `fromBase64 input exceeds 64 MiB` / `fromHex input too large`) |
| `toBase64` over `64 MiB`, `toHex` over `32 MiB`, `concat` result over `64 MiB` | `RangeError` |
| `start` omitted or `<= 0` | Search starts at byte `0`; negative starts are not relative to the end |
| Empty `needle` | Returns `start` when `start <= length`, otherwise `-1` |

> Standard padded base64 only — URL-safe `-`/`_` alphabets are not accepted by
> `fromBase64`, and `toBase64` emits `+`/`/`.

## Native `JSON`

`JSON.parse` and `JSON.stringify` use a native SIMD-accelerated engine for the
common path. They fall back to the engine implementation when a `reviver`
(`parse`) or a `replacer`/`space` (`stringify`) is supplied.

```js
JSON.stringify({ ok: true });           // native path
JSON.stringify({ ok: true }, null, 2); // engine path (space)
JSON.parse('{"ok":true}');              // native path
JSON.parse('{"ok":true}', reviver);     // engine path (reviver)
```

The native path preserves spec behaviour for `toJSON`, omitted values
(`undefined`, functions, symbols), `BigInt` rejection, circular-structure
detection, and `__proto__` handling (parsed as an own property, not a prototype
mutation).

| Bound | Value | When hit |
|---|---|---|
| Nesting depth (`parse` and `stringify`) | `512` | `RangeError: JSON.parse: maximum nesting depth exceeded` / `RangeError: JSON.stringify maximum nesting depth exceeded` |
| Container size (`parse` and `stringify`) | `1,000,000` array elements or object properties | `RangeError` (`JSON.parse: array exceeds maximum length`, `JSON.stringify object exceeds maximum property count`, …) |
| `JSON.stringify` output | `64 MiB` | `RangeError: JSON.stringify output exceeds maximum size` |
| `BigInt` values | — | `TypeError: Do not know how to serialize a BigInt` |
| Circular objects | — | `TypeError: Converting circular structure to JSON` |

## See also

- [Text encoding](/docs/reference/api/text-encoding) — `TextEncoder` / `TextDecoder` for UTF-8 and legacy encodings
- [Streams](/docs/reference/api/streams) — `CompressionStream` / `DecompressionStream`
- [Worker](/docs/reference/api/worker) — `structuredClone` and its 4 MB message cap
- [Compatibility](/docs/reference/compatibility) — browser gaps