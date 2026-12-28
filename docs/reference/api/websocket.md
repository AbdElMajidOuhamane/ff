---
title: WebSocket
description: Real-time chat-style messaging — server upgrades, broadcast, and clients.
order: 3
---

# WebSocket

Fairyfly speaks WebSocket on both sides: upgrade HTTP clients with the `websocket` option (server), or dial out with `new WebSocket(url)` (client). Server and client share the frame protocol but have different APIs — this guide covers both.

## Permissions

Both sides are network operations, gated by `--allow-net`:

| Side | What needs the grant |
|---|---|
| Server | The underlying `http.serve({ hostname, port })` — checked as `<hostname>:<port>` (default `0.0.0.0:<port>`). The `websocket` block adds **no** separate flag. |
| Client | The URL passed to `new WebSocket(...)` — checked as `host:port`. |

```sh
ff server.js --allow-net=0.0.0.0:3000
ff client.js --allow-net=127.0.0.1:3000
```

- `ws://` defaults to port `80`, `wss://` to `443`. A scope without a port
  matches any port.
- Matching uses the URL's **literal host**, lowercased. There is no DNS
  resolution and no IP matching: `localhost` and `127.0.0.1` are different
  scopes. `*.example.com` matches subdomains but not the apex; `*` or bare
  `--allow-net` grants every host.
- There are no redirects in the WebSocket handshake, so the client checks once,
  in the constructor.
- TLS trust is separate: `--ca` / `FF_CA_FILE` makes a private CA trusted but
  does **not** grant network access.

An out-of-scope client URL throws **synchronously** from the constructor:

```js
try {
  new WebSocket("ws://127.0.0.1:3000/ws");
} catch (e) {
  console.error(e.name, e.code); // PermissionDenied PERMISSION_DENIED
  console.error(e.message);      // WebSocket requires --allow-net for '127.0.0.1:3000'
}
```

Full model: [Permissions](/docs/explanation/permissions).

## Quick look: echo server + client

Server (`server.js`) — the `websocket` block makes upgrades automatic; echo everything back:

```js
// server.js
const peers = new Set();

http.serve(
  {
    port: 3000,
    websocket: {
      open: (socket) => {
        peers.add(socket);
        socket.send("welcome");
      },
      message: (socket, data) => {
        if (typeof data === "string") socket.send(data);
        else socket.sendBinary(data);
      },
      close: (socket) => peers.delete(socket),
    },
  },
  (url, method, body) => new Response("http here, ws upgrades on this port"),
);
```

Client (`client.js`) — connect, send, print:

```js
// client.js
const ws = new WebSocket("ws://127.0.0.1:3000/ws");
ws.onopen = () => ws.send("hello");
ws.onmessage = (ev) => console.log("got:", ev.data);
```

```sh
ff server.js --allow-net=0.0.0.0:3000
# in another terminal:
ff client.js --allow-net=127.0.0.1:3000
# got: welcome
# (server echoes "hello" back: got: hello)
```

## Server: upgrading connections

Add a `websocket` block to the options. Any request carrying the handshake headers (`Connection: Upgrade`, `Upgrade: websocket`, `Sec-WebSocket-Key`) is upgraded **before your handler runs** — the handler never sees that request, and no `{ status: 101 }` branch is needed (a handler that would return 404 still gets the `101`). The handler serves plain HTTP only:

```js
http.serve(
  { port: 3000, websocket: { open, message, close } },
  (url, method, body) => new Response("not found", { status: 404 }),
);
```

| Handler | Fires | Arguments |
|---------|-------|-----------|
| `open` | Client completes the upgrade | `(socket)` |
| `message` | Per complete message (fragments assembled first) | `(socket, data)` — `string` for text, `Uint8Array` for binary |
| `close` | Client disconnects | `(socket)` |

Always check the type of `data` first — text and binary arrive differently:

```js
message: (socket, data) => {
  if (typeof data === "string") console.log("text:", data);
  else console.log("binary bytes:", data.length);
},
```

The `websocket` option is served by the same listener as plain HTTP, so one
grant covers both: `--allow-net=0.0.0.0:3000`.

## Server: sending and broadcast

Server sockets expose `send`, `sendBinary`, `close`, and the `id`, `readyState`, and `data` properties. You can still identify peers by object reference in a `Set`; `id` is useful as a map key.

| Member | Description |
|---|---|
| `send(text)` | Send a UTF-8 text frame. Non-string input and the empty string are silently ignored |
| `sendBinary(bytes)` | Send a binary frame from an `ArrayBuffer`, `Uint8Array`, or other typed-array view |
| `close(code?, reason?)` | Send a close frame. `code` defaults to `1000` and must be `1000` or `3000`–`4999` (otherwise `RangeError`); `reason` is at most 123 UTF-8 bytes and must be valid UTF-8 |
| `readyState` | Numeric state: `1` open, `2` closing, `3` closed (or `3` for an invalidated handle) |
| `id` | Stable numeric connection identifier for this socket (not the reusable slot index) |
| `data` | Arbitrary per-connection JS value, readable and writable |

```js
socket.data = { userId: 42, rooms: new Set(["general"]) };
```

```js
// server.js — chat room that broadcasts to everyone
const peers = new Set();

http.serve(
  {
    port: 3000,
    websocket: {
      open: (socket) => peers.add(socket),
      message: (socket, data) => {
        for (const peer of peers) {
          if (typeof data === "string") peer.send(data);
          else peer.sendBinary(data);
        }
      },
      close: (socket) => peers.delete(socket),
    },
  },
  (url, method, body) => new Response(`online: ${peers.size}`),
);
```

```sh
ff server.js --allow-net=0.0.0.0:3000
curl http://127.0.0.1:3000/   # online: 0  (peers counted via Set size)
```

Send binary with `sendBinary` (`Uint8Array` / any `TypedArray` or `ArrayBuffer`):

```js
socket.sendBinary(new Uint8Array([1, 2, 3]));
```

Note: `socket.send(data)` sends UTF-8 strings only (binary payloads passed to `socket.send` and empty `""` strings are silently ignored).

> **Caution:** `socket.send`, `sendBinary`, and `close` after the client disconnected are silent no-ops (generation-checked so retained handles never touch recycled slots). Still remove sockets in `close` to avoid leaking dead references. `socket.id` is a connection identifier and is not reused for a new connection.

## Client: connecting and messaging

```js
// client.js
const ws = new WebSocket("ws://127.0.0.1:3000/ws");

ws.onopen = () => {
  console.log("open, state:", ws.readyState); // 1
  ws.send("hello");
  ws.sendBinary(new Uint8Array([9, 9]).buffer);
};

ws.onmessage = (ev) => console.log("got:", ev.data);
ws.onclose = () => console.log("closed");
ws.onerror = (e) => console.error("ws error:", e.message);
```

```sh
ff client.js --allow-net=127.0.0.1:3000
```

For `wss://`, use the default port or name it explicitly:

```sh
ff client.js --allow-net=api.example.com:443
```

| Member | Description |
|--------|-------------|
| `send(data)` | Send text (`string`, empty string `""` is silently ignored) or binary (`ArrayBuffer` / `Uint8Array` / any `TypedArray` or `ArrayBufferView`); throws `TypeError: WebSocket: send buffer full` if called before `OPEN` or when the send buffer is full; silent no-op after close |
| `sendBinary(buf)` | Send bytes (`ArrayBuffer` / `Uint8Array` / any `TypedArray` or `ArrayBufferView`); throws `TypeError: WebSocket: send buffer full` if called before `OPEN` or when the send buffer is full; silent no-op after close |
| `close(code?, reason?)` | Graceful close, e.g. `ws.close(1000, "done")` |
| `readyState` | `0` connecting, `1` open, `2` closing, `3` closed |
| `CONNECTING` / `OPEN` / `CLOSING` / `CLOSED` | Ready-state constants (`0`, `1`, `2`, `3`) on both the `WebSocket` constructor and instances |
| `onopen` / `onmessage` / `onclose` / `onerror` | Event handlers; `ev.data` is `string` or `Uint8Array` |

Only `ws://` and `wss://` URLs are accepted. For `wss://` to private CAs, the same trust rules as `fetch` apply (`--ca` for scripts, `FF_CA_FILE` for `ff start`). Trust does not replace the `--allow-net` grant — you need both.

### Proxies

The WebSocket client shares the runtime's HTTP client, so the proxy
environment variables apply exactly as they do for `fetch` (see
[fetch Proxies](/docs/reference/api/fetch#proxies)): `HTTP_PROXY` / `HTTPS_PROXY` /
`ALL_PROXY` / `NO_PROXY`, read once at process start. `wss://` tunnels
through `CONNECT`. `ws://` also needs a proxy that accepts `CONNECT` for the
target port — a forward-only HTTP proxy will reject the connection.

> **Permissions caveat:** proxy variables are read by the runtime directly, so
> they need no `--allow-env`. `--allow-net` is checked against the **target**
> URL, not the proxy host; an allowed target may connect to a proxy host that
> is absent from every scope. Clear the proxy variables (or set `NO_PROXY`)
> when that is not intended.

### Client errors

Three shapes, depending on when the failure happens. Synchronous mistakes
throw immediately — every message starts with a `WebSocket: ` prefix:

```js
new WebSocket("http://localhost:3000/");
// TypeError: WebSocket: invalid WebSocket URL (expected ws:// or wss://)
new WebSocket();
// TypeError: WebSocket: WebSocket constructor requires a URL
```

A denied target also throws synchronously, but is a `PermissionDenied` error
rather than a `TypeError`:

```js
new WebSocket("ws://127.0.0.1:3000/");
// Error: WebSocket requires --allow-net for '127.0.0.1:3000'
// e.name === "PermissionDenied", e.code === "PERMISSION_DENIED"
```

A failed connection at runtime (refused, unreachable, handshake failure)
does **not** throw and does **not** fire `onerror` — the internal
error-message length is never populated, so every failure surfaces as
`onclose` alone. The close event carries numeric `.code` (`1006` for
connect/handshake failures; `1002`/`1007`/`1009` for protocol errors the
client detects) and string `.reason`:

```js
ws.onerror = (ev) => console.error("ws error:", ev.message);
ws.onclose = (ev) => console.log("closed:", ev.code, ev.reason);
```

## Practical example: presence counter

Track who's online and push the count to every client on join/leave:

```js
// presence.js
const peers = new Set();
const count = () => `online: ${peers.size}`;
const broadcast = () => {
  for (const peer of peers) peer.send(count());
};

http.serve(
  {
    port: 3000,
    websocket: {
      open: (socket) => {
        peers.add(socket);
        broadcast();
      },
      message: (socket, data) => socket.send(`echo: ${data}`),
      close: (socket) => {
        peers.delete(socket);
        broadcast();
      },
    },
  },
  (url, method, body) => new Response(count()),
);
```

```sh
ff presence.js --allow-net=0.0.0.0:3000
curl http://127.0.0.1:3000/   # online: 0
# connect two clients -> each receives "online: 1", then "online: 2"
```

Connect clients with `--allow-net=127.0.0.1:3000`.

## Reference: limits

| Area | Limit | When hit |
|------|-------|----------|
| Client sockets | 64 per process | Extra connects throw synchronously `TypeError: WebSocket: WebSocket: no connection slots available` |
| Message size | `16384` bytes (`16 KB`) per message | Server and client RX close with `1009` when a frame or assembled fragmented message exceeds `16384` bytes (server RX streams single frames > 4 KiB across reads into the `16384`-byte message buffer; client frames over the 64 KiB `RDBUF` close with `1006` first). Server TX fits at most `16370` bytes of payload (16 KiB write buffer minus the 14-byte frame header); larger sends close with `1009`. Client TX silently truncates at `16384` bytes |
| Handshake URL path (client) | 512 bytes | Longer paths fail; CRLF/control characters rejected. The server has no 512-byte path limit — the whole request head must fit 4 KiB |
| Frame masking | Required from clients per RFC 6455 | Server rejects unmasked client frames and closes socket |
| Control frames | Max 125 bytes payload, no reserved opcodes | Malformed control frames close connection |
| Text encoding | Strict UTF-8 validation | Invalid UTF-8 text message closes connection |
| Socket handles | Generation-tagged `{slot, gen}` | Retained JS handles cannot address recycled slots |
| Server socket API | `send`, `sendBinary`, `close(code?, reason?)`, plus `id`, `readyState`, and `data` | `close` code must be `1000` or `3000`–`4999`; reason ≤ 123 UTF-8 bytes |
| Client send buffer | 32 KB per socket (`TX_BUF_SIZE = 32768`) | Outbound queue full or sending before `OPEN` throws `TypeError: WebSocket: send buffer full` |

## Troubleshooting

**`new WebSocket` throws `PermissionDenied`** — the URL's host and port are
outside every `--allow-net` scope. Add the target exactly as written:
`ws://127.0.0.1:3000` needs `--allow-net=127.0.0.1:3000`; `localhost` will not
match `127.0.0.1`. The constructor throws before any socket is opened.

**Server starts but clients cannot connect** — `http.serve` is checked as
`0.0.0.0:<port>`, even for loopback clients. Grant
`--allow-net=0.0.0.0:3000`, not `127.0.0.1:3000`.

**Upgrade never fires** — the `websocket` block must be present, and the client must send the handshake headers (`Connection: Upgrade`, `Upgrade: websocket`, `Sec-WebSocket-Key` — any real WS client does). No handler branch is needed: the upgrade happens before the handler runs.

**`socket.id` is undefined** — by design. Use a `Set` of socket objects; `peers.has(socket)` is the identity check.

**Binary arrives as `Uint8Array`, not string** — check `typeof data === "string"` first, per the table above.

**Client connect fails** — confirm the `ws://`/`wss://` scheme, the 512-byte path limit, and (for `wss://`) the CA trust setup from the fetch guide. With `--deny-private-net`, connections resolving to a private/loopback/link-local/CGNAT IP close with code `1006` and an **empty** reason (no `onerror` fires; the denial text is not exposed to JS).
