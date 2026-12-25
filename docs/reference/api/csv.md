---
title: CSV
description: Native batch and streaming RFC 4180 CSV parser and serializer.
---

# `CSV`

`CSV` provides a zero-dependency RFC 4180 parser and serializer with both batch helpers and an incremental streaming `CSV.Parser`.

## Permissions

Requires **no permission flags**.

## Methods

| Method | Signature | Description |
|---|---|---|
| `CSV.parse(input, options?)` | `(string \| Uint8Array, object?) → Array` | Parse a full CSV payload |
| `CSV.stringify(rows, options?)` | `(Array, object?) → string` | Serialize rows (arrays or objects) to CSV |
| `new CSV.Parser(options?)` | `(object?) → Parser` | Create an incremental streaming parser |
| `parser.push(chunk)` | `(string \| Uint8Array) → Array` | Feed a chunk and return completed rows |
| `parser.finish()` | `() → Array` | Flush any trailing row at EOF |

## Options

| Option | Type | Default | Description |
|---|---|---|---|
| `delimiter` | `string` | `","` | Field delimiter character |
| `quote` | `string` | `'"'` | Quote character |
| `headers` | `boolean \| string[]` | `false` | Use first row as object keys or provide custom header names |
| `skipEmptyLines` | `boolean` | `true` | Skip empty lines |
| `trim` | `boolean` | `false` | Trim leading/trailing spaces and tabs on unquoted fields |
| `comment` | `string` | — | Comment line prefix character |

## Limits

| Limit | Value |
|---|---|
| Max fields per row | 10,000 |
| Max field bytes | 4 MiB |
| Max output bytes | 64 MiB |

## Example

```js
const rows = CSV.parse("name,role\nalice,admin\n", { headers: true });
console.log(rows[0]); // { name: "alice", role: "admin" }

const parser = new CSV.Parser({ headers: true });
const part1 = parser.push("a,b\n1,");
const part2 = parser.push("2\n").concat(parser.finish());
```

## See also

- [TOML](/docs/reference/api/toml) — native TOML parser and serializer
- [Streams](/docs/reference/api/streams) — Web Streams API
