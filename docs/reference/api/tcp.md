---
title: tcp API
description: Direct TCP client sockets via tcp.connect(hostname, port) — IP literals only, optional TLS upgrade, 16 KB buffers, --allow-net gated.
order: 19
---

# `tcp` API

Non-blocking outbound TCP client sockets exposed on the global `tcp` object. Client-only: no listening servers and no half-close, and **IPv4/IPv6 literals only** with no DNS lookup. Sockets can be TLS-wrapped at connect time or upgraded later with `sock.startTls()`.

## Permissions

`tcp.connect` requires `--allow-net` for the target `<hostname>:<port>`:

```sh
ff client.js --allow-net=127.0.0.1:9000
```

- Denial is synchronous before any socket or Promise is created:
  - `e.name === "PermissionDenied"`, `e.code === "PERMISSION_DENIED"`
  - `e.message`: `tcp.connect requires --allow-net for '<hostname>:<port>'`
- IPv6 ports require brackets in the CLI flag (`--allow-net=[::1]:9000`).
- With `--deny-private-net`, connecting to a private/loopback/link-local/CGNAT IP synchronously throws `PermissionDenied` (`tcp.connect requires --allow-net for '<host>:<port>'`).
- Supplying `ca` as a file path additionally requires `read` on that file (for both `tcp.connect` and `startTls`); inline PEM needs no file permission.
- Full model: [Permissions](/docs/explanation/permissions).

## Quick look

```js
const sock = await tcp.connect("127.0.0.1", 9000);
const sent = await sock.write("HELLO\n");
const chunk = await sock.read();
if (chunk !== null) {
  console.log(sent, new TextDecoder().decode(chunk));
}
sock.close();
```

## `tcp.connect(hostname, port, options?)`

```js
tcp.connect(hostname: string, port: number, options?: TlsOptions) → Promise<Socket>
```

| Detail | Behavior |
|---|---|
| `hostname` | IPv4 or IPv6 literal string (e.g. `"127.0.0.1"`, `"::1"`). Hostnames like `"localhost"` throw `TypeError: invalid IPv4/IPv6 address for tcp.connect`. |
| `port` | Integer `1..65535`. Out of range throws `TypeError: port out of range (1..65535)`. |
| Invalid arguments | Missing or wrong-type arguments throw `TypeError: tcp.connect requires (hostname, port, options?)`. |
| Pool exhaustion | Exceeding `128` concurrent sockets throws `TypeError: max TCP connections exceeded (128)` synchronously. |
| Connection failure | Rejects the returned Promise with a plain string `"connect failed: <ErrorName>"` (and releases the slot). |
| TLS options | `{ tls?: boolean, rejectUnauthorized?: boolean, serverName?: string, ca?: string }`. `tls` defaults to `false`; other options only apply when TLS is active |

`TlsOptions`:

| Option | Default | Meaning |
|---|---|---|
| `tls` | `false` | Perform the TLS handshake during `connect()` |
| `rejectUnauthorized` | `true` | Verify the certificate chain and hostname. Set `false` only for controlled testing |
| `serverName` | `hostname` | SNI and hostname-verification name. Required/non-empty when verification is enabled |
| `ca` | built-in trust store (system roots fallback) | CA bundle as inline PEM, or a file path. Supplying it replaces the default roots. File paths require `read` permission for that file |

```js
// TLS from the start
const tlsSock = await tcp.connect("127.0.0.1", 443, {
  tls: true,
  serverName: "example.com",
  ca: fs.readFile("ca.pem"),
});

// Or upgrade an existing plaintext socket before any read/write is pending
const sock = await tcp.connect("127.0.0.1", 443);
await sock.startTls({ serverName: "example.com", ca: fs.readFile("ca.pem") });
```

`startTls(options?)` always enables TLS, accepts `{ rejectUnauthorized?, serverName?, ca? }`, and rejects/throws if the socket is already TLS, disconnected, or has a pending read or write. IP-literal hosts verify RFC 5280 `iPAddress` SAN entries rather than falling back to a hostname match.

## `Socket` methods

| Method | Signature | Description |
|---|---|---|
| `sock.read()` | `() → Promise<Uint8Array \| null>` | Reads up to `16384` bytes (`16 KB`), returning a `Uint8Array` copy or `null` on EOF. Only 1 concurrent `read()` may be in flight; a second throws `TypeError: concurrent read already in progress`. Rejects with `"read failed: <ErrorName>"` or `"socket closed"`. |
| `sock.write(data)` | `(Uint8Array \| string) → Promise<number>` | Writes up to `16384` bytes (`16 KB`) and resolves with bytes written. Larger payloads throw `TypeError: write payload exceeds buffer size (16KB)`. Only 1 concurrent `write()` may be in flight (`TypeError: concurrent write already in progress`). Rejects with `"write failed: <ErrorName>"` or `"socket closed"`. |
| `sock.startTls(options?)` | `(TlsOptions?) → Promise<undefined>` | Upgrades a connected plaintext socket to TLS and resolves after the handshake. Requires no pending read/write and a socket not already using TLS |
| `sock.close()` | `() → undefined` | Synchronous and idempotent. Cancels pending loop operations, rejects any in-flight `read()` / `write()` Promises with `"socket closed"`, closes the fd, and frees the slot. |

- **Pass `Uint8Array` or `string` to `sock.write()`:** raw `ArrayBuffer` arguments are coerced as objects (`"[object ArrayBuffer]"`). Calling `sock.write()` with no arguments returns `undefined` instead of a Promise.
- Calling `read()` or `write()` on a closed or invalid socket throws `TypeError: socket not connected or invalid` (or `TypeError: socket not connected`).
- Pending `connect()`, `read()`, and `write()` calls keep the event loop alive while in flight. Leaked sockets are also closed when garbage collected.

## Limits

| Area | Cap | When hit |
|---|---|---|
| Concurrent TCP sockets | `128` | `TypeError: max TCP connections exceeded (128)` |
| Read chunk size | `16384` bytes (`16 KB`) | Larger incoming streams arrive across multiple `read()` calls |
| Write payload size | `16384` bytes (`16 KB`) | `TypeError: write payload exceeds buffer size (16KB)` |
| Concurrent ops per socket | `1` read + `1` write | `TypeError: concurrent read already in progress` / `concurrent write already in progress` |
| Addresses | IPv4 / IPv6 literals only | No DNS resolution (`TypeError`) |

## Related

- [`udp` API](/docs/reference/api/udp)
- [`http` API](/docs/reference/api/http)
- [Permissions](/docs/explanation/permissions)
