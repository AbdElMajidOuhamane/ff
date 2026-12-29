---
title: DNS
description: Direct async DNS record resolution via the global dns namespace.
---

# `dns`

The global `dns` namespace performs async DNS queries directly over UDP/TCP wire protocol without spawning threads per query.

## Permissions

Every call checks `--allow-net` against the target DNS server (`<ip>:<port>`, typically port `53`) and enforces `--deny-private-net` against custom `options.server` values and system nameserver failover. UDP replies are validated against the expected source IP/port and question section (QNAME/QTYPE/QCLASS) to reject spoofed responses.

```sh
ff app.js --allow-net=8.8.8.8:53
```

Full model: [Permissions](/docs/explanation/permissions).

## Methods

| Method | Signature | Description |
|---|---|---|
| `dns.resolve(host, rrtype?, options?)` | `(string, string?, object?) → Promise<Array>` | Resolve any supported DNS record type (`A`, `AAAA`, `CNAME`, `MX`, `NS`, `PTR`, `SRV`, `TXT`) |
| `dns.resolve4(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve IPv4 (`A`) records |
| `dns.resolve6(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve IPv6 (`AAAA`) records |
| `dns.resolveTxt(host, options?)` | `(string, object?) → Promise<string[][]>` | Resolve `TXT` records (array of chunk arrays) |
| `dns.resolveMx(host, options?)` | `(string, object?) → Promise<{ exchange, priority }[]>` | Resolve `MX` records |
| `dns.resolveCname(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `CNAME` records |
| `dns.resolveSrv(host, options?)` | `(string, object?) → Promise<{ name, port, priority, weight }[]>` | Resolve `SRV` records |
| `dns.resolveNs(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `NS` records |
| `dns.resolvePtr(host, options?)` | `(string, object?) → Promise<string[]>` | Resolve `PTR` records |

Up to `64` concurrent DNS queries are supported (default timeout `5000` ms). Truncated UDP replies (`TC=1`) automatically retry over TCP.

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
