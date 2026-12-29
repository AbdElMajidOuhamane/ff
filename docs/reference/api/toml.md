---
title: TOML
description: Native zero-dependency TOML parser and serializer (TOML.parse / TOML.stringify).
---

# `TOML`

`TOML` provides a native, zero-dependency TOML parser and serializer with bounded limits and prototype-pollution protection (`"__proto__"` keys, tables, dotted paths, and arrays of tables never follow `Object.prototype` and are always defined as own data properties).

## Permissions

Requires **no permission flags**.

## Methods

| Method | Signature | Description |
|---|---|---|
| `TOML.parse(input)` | `(string) → object` | Parse a TOML document into a plain JS object |
| `TOML.stringify(value)` | `(object) → string` | Serialize a plain JS object into TOML |

## Limits

| Limit | Value |
|---|---|
| Max nesting depth | 64 |
| Max input size | 16 MiB |
| Max output size | 16 MiB |
| Max keys | 100,000 |
| Max array length | 100,000 |
| Max dotted key parts | 32 |

Syntax errors, invalid escapes, duplicate/conflicting table definitions, and cyclic objects during `stringify` throw errors.

## Example

```js
const config = TOML.parse(`
[server]
host = "0.0.0.0"
port = 3000
`);
console.log(config.server.port); // 3000
console.log(TOML.stringify(config));
```

## See also

- [CSV](/docs/reference/api/csv) — native batch & streaming CSV parser
- [Global helpers](/docs/reference/api/global-helpers) — native `JSON` engine
