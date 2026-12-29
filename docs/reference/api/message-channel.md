---
title: MessageChannel and MessagePort
description: Entangled same-thread message ports with queued delivery, EventTarget listeners, structured clone, and ArrayBuffer/MessagePort transfer.
order: 19
---

# `MessageChannel` and `MessagePort`

`MessageChannel` creates two entangled `MessagePort` objects that exchange structured
cloned values asynchronously. The API follows the HTML `MessageChannel` model and is
available globally with **no permission flag**.

It is useful for building in-process pipelines, request/response handshakes, and
ownership transfer of buffers without shared mutable state.

> **Scope:** `MessageChannel` and `MessagePort` work within the main Fairyfly runtime.
> They are not exposed inside [`Worker`](/docs/reference/api/worker) threads. Use
> `worker.postMessage()` or [`BroadcastChannel`](/docs/reference/api/pubsub) to
> communicate across workers.

## Quick start

```js
const channel = new MessageChannel();

channel.port2.onmessage = (event) => {
  console.log(event.data); // { n: 1 }
  channel.port2.close();
};

channel.port1.postMessage({ n: 1 });
```

Setting `onmessage` implicitly starts the receiving port, so the example does not
need an explicit `start()` call. Messages posted before a port starts are queued and
delivered in order.

## `MessageChannel`

| Member | Description |
|---|---|
| `new MessageChannel()` | Creates an entangled pair; `port1` and `port2` are distinct `MessagePort` instances |
| `port1`, `port2` | Read-only `MessagePort` properties pointing at the two ends |

`MessageChannel` instances are `instanceof MessageChannel` and report
`[object MessageChannel]`.

## `MessagePort`

`MessagePort` is an `EventTarget`. Instances are created by `MessageChannel`; calling
`new MessagePort()` throws `TypeError: Illegal constructor`.

### Methods and properties

| Member | Signature | Description |
|---|---|---|
| `postMessage(message, transfer?)` | `(any, Array<ArrayBuffer \| MessagePort> \| { transfer?: Array<ArrayBuffer \| MessagePort> }) → undefined` | Clones `message` and queues it on the peer port. The optional transfer list may be passed directly or as `{ transfer }` |
| `start()` | `() → undefined` | Begins delivering queued messages to `addEventListener("message", ...)` listeners |
| `close()` | `() → undefined` | Closes this port and disconnects it from its peer. Pending queued messages are discarded |
| `addEventListener(type, listener, options?)` | `EventTarget` method | Register a `"message"`, `"messageerror"`, or custom listener |
| `removeEventListener(type, listener, options?)` | `EventTarget` method | Remove a listener |
| `dispatchEvent(event)` | `EventTarget` method | Dispatch an event on the port |
| `onmessage` | `((event: MessageEvent) => void) \| null` | Handler for delivered messages. Assigning a function implicitly starts the port; assigning `null` clears it |
| `onmessageerror` | `((event: MessageEvent) => void) \| null` | Called if a received payload cannot be deserialized |

### Starting delivery

Messages sent to a port are queued until delivery is enabled:

- Assigning `port.onmessage = fn` starts the port automatically.
- With `addEventListener`, call `port.start()` once to begin delivering messages.
- A port that has never been started retains queued messages until started, closed,
  or garbage-collected.

```js
const { port1, port2 } = new MessageChannel();
port2.addEventListener("message", (event) => {
  console.log("received:", event.data);
});
port1.postMessage("hello"); // queued
port2.start();              // delivery begins on a microtask
```

Delivery is asynchronous: `postMessage` returns before the peer handler runs, even
when both ports are on the same thread.

### Structured clone and transfer

`postMessage` serializes its payload with Fairyfly's structured-clone implementation.
Plain objects, arrays, strings, numbers, booleans, `null`, dates, maps, sets,
`ArrayBuffer`, typed arrays, and other cloneable values are copied. Functions,
promises, symbols, and host objects that are not cloneable throw a `DOMException`
named `DataCloneError`.

The transfer list provides zero-copy ownership transfer:

- **`ArrayBuffer`** — the sender's buffer is detached immediately (`byteLength`
  becomes `0`) and its bytes are delivered to the receiver.
- **`MessagePort`** — the port is detached from the sender and delivered as
  `event.ports[0]`, `event.ports[1]`, and so on. The transferred port keeps its
  entangled peer and any queued messages.

```js
const { port1, port2 } = new MessageChannel();
const buffer = new ArrayBuffer(4);
new Uint8Array(buffer).set([9, 8, 7, 6]);

port2.onmessage = (event) => {
  console.log(new Uint8Array(event.data)); // Uint8Array [9, 8, 7, 6]
  console.log(event.ports.length);         // 1 when a port was transferred
};
port1.postMessage(buffer, [buffer]);
console.log(buffer.byteLength);            // 0 — sender buffer was detached
```

Transfer validation rejects with `DataCloneError` when:

- the same item appears twice in the transfer list;
- an item in the list is not an `ArrayBuffer` or `MessagePort`;
- a port is closed, detached, or already transferred;
- the source port tries to transfer itself or its current entangled peer;
- the transfer list contains more than `64` items.

Transferring a **typed array** directly is not supported; transfer its underlying
`arrayBuffer` instead. Without transfer, typed arrays are cloned normally.

### Closing ports

`close()` closes the local port and marks the peer as no longer connected.
`postMessage()` on a closed port is a silent no-op, and messages still queued for a
closed port are discarded. A closed port cannot be transferred. Calling `close()`
more than once is safe.

## Events

Delivered messages create a `MessageEvent` with:

| Property | Description |
|---|---|
| `type` | `"message"` |
| `data` | Deserialized payload |
| `ports` | Array of transferred `MessagePort` objects, or `[]` |

A `MessageEvent` is delivered to both `onmessage` and `addEventListener("message", …)`
listeners. Exceptions thrown by a handler are swallowed by the dispatch loop and do
not propagate back to the sender or stop later messages from being delivered.
Custom events can be dispatched on a port with `dispatchEvent()` just like on any
other `EventTarget`.

If deserialization fails, the receiving port fires `"messageerror"` instead of
`"message"`. With `onmessageerror`, the event has no usable payload.

## Common patterns

### Request/response over one channel

```js
function createService() {
  const { port1, port2 } = new MessageChannel();
  port2.onmessage = (event) => {
    const { id, op, args } = event.data;
    try {
      const result = ops[op](...args);
      port2.postMessage({ id, result });
    } catch (error) {
      port2.postMessage({ id, error: String(error) });
    }
  };
  return port1;
}
```

### Moving a port to another subsystem

```js
const input = new MessageChannel();
const output = new MessageChannel();

// Hand the output receiver to a producer; the sender side is detached.
input.port2.onmessage = (event) => {
  const producerPort = event.ports[0];
  producerPort.postMessage("start");
};
input.port1.postMessage("handoff", [output.port2]);
```

Because ports can be transferred through messages, a channel can be built once and
then moved between owners without globals.

## Limits

| Resource | Limit | Behavior when exceeded |
|---|---|---|
| Live ports | `512` per runtime | `new MessageChannel()` throws `RangeError: MessagePort pool exhausted`; transferring a port when the pool is full also throws `RangeError` |
| Queued messages per port | `64` | Additional `postMessage()` calls return `undefined` and the message is dropped |
| Transfer list length | `64` items | Throws `DataCloneError: Transfer list exceeds maximum size` |
| Transferable item types | `ArrayBuffer`, `MessagePort` | Other values throw `DataCloneError` |

Ports occupy runtime slots and retain queued payloads and peer references. Close
ports when they are no longer needed so those resources can be released.

## Gotchas

- **`addEventListener` does not auto-start.** Call `start()`, or use the `onmessage`
  setter.
- **Messages are asynchronous.** Do not expect a handler to have run immediately
  after `postMessage()`; await a Promise resolved from the handler.
- **A transferred `MessagePort` has moved.** The sender-side object is closed and can
  no longer send or receive; use the object delivered in `event.ports`.
- **Queue overflow is silent.** At 64 queued messages, new messages are dropped
  without throwing. Keep backpressure in your own protocol if the receiver may stall.
- **Same runtime only.** These ports do not cross `Worker` threads.

## See also

- [`Worker`](/docs/reference/api/worker) — cross-thread work and worker messaging
- [`pubsub` and `BroadcastChannel`](/docs/reference/api/pubsub) — topic fan-out
- [Web events](/docs/reference/api/web-events) — `MessageEvent` and `EventTarget`
