---
title: DNS
description: Direct async DNS record resolution via the global dns namespace.
---

# `dns`

The global `dns` namespace performs async DNS queries directly over UDP/TCP wire protocol without spawning threads per query.

## Permissions

Every call checks `--allow-net` against the target DNS server (`<ip>:<port>`, typically port `53`).

```sh
ff app.js --allow-net=8.8.8.8:53
```

Full model: [Permissions](/docs/explanation/permissions).

## Methods

| Method | Signature | Description |
|---|---|---|
| `dns.resolve(host, rrtype?, options?)` | `(string, string?, object?) → Promise<Array>` | Resolve any supported DNS record type |
| `dns.resolve4(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve IPv4 (`A`) records |
| `dns.resolve6(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve IPv6 (`AAAA`) records |
| `dns.resolveTxt(host, options?)` | `(string, object?) → Promise<Array>` | Resolve `TXT` records |
| `dns.resolveMx(host, options?)` | `(string, object?) → Promise<Array>` | Resolve `MX` records |
| `dns.resolveCname(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `CNAME` records |
| `dns.resolveSrv(host, options?)` | `(string, object?) → Promise<Array>` | Resolve `SRV` records |
| `dns.resolveNs(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `NS` records |
| `dns.resolvePtr(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `PTR` records |

## Options

| Option | Type | Description |
|---|---|---|
| `server` | `string` | Custom nameserver address (e.g. `"1.1.1.1:53"` or `"[::1]:5353"`). Defaults to system nameserver. |
| `timeoutMs` | `number` | Query timeout in milliseconds (must be `> 0`). |
| `tcp` | `boolean` | Force DNS over TCP instead of UDP. |

## Example

```js
const addrs = await dns.resolve4("example.com", { server: "1.1.1.1:53", timeoutMs: 2000 });
console.log(addrs);
```

## See also

- [Fetch](/docs/reference/api/fetch) — outbound HTTP client
- [TCP](/docs/reference/api/tcp) — raw TCP sockets
- [UDP](/docs/reference/api/udp) — raw UDP sockets
