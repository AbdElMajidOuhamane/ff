---
title: Web events
description: DOMException, Event, CustomEvent, EventTarget, and the specialized event classes — constructors, listener options, and limits.
order: 30
---

# Web events

`DOMException`, `Event`, `CustomEvent`, `ErrorEvent`, `MessageEvent`,
`CloseEvent`, `PromiseRejectionEvent`, and `EventTarget` are available as
globals with **no imports** and **no permission flags**. They are standalone
implementations: `EventTarget` does not extend `WebSocket`, `Worker`,
`AbortSignal`, or any other runtime object.

## Quick look

```js
const target = new EventTarget();

target.addEventListener("greeting", (event) => {
  console.log(event.type, JSON.stringify(event.detail)); // "greeting" {"name":"ada"}
});

target.dispatchEvent(
  new CustomEvent("greeting", { detail: { name: "ada" } }),
);
```

## `DOMException`

```js
new DOMException(message?, name?)
```

| Member | Type | Description |
|---|---|---|
| `name` | `string` | Exception name; `"Error"` when omitted |
| `message` | `string` | Message; `""` when omitted |
| `code` | `number` | Legacy numeric code for a recognised `name`, otherwise `0` |
| `toString()` | `() → string` | `"<name>: <message>"` (or just the name when the message is empty) |

`DOMException` inherits from `Error`, so `e instanceof DOMException` and
`e instanceof Error` are both true. `name`, `message`, and `code` are
brand-checked prototype getters (calling them on a non-`DOMException` receiver
throws `TypeError: Illegal invocation`). Unknown names are accepted with
`code: 0`; `DOMStringSizeError`, `NoDataAllowedError`, and `ValidationError`
also report `code: 0` on instances.

```js
const e = new DOMException("operation aborted", "AbortError");
e.name;    // "AbortError"
e.code;    // 20
e instanceof Error; // true
```

### Legacy code constants

Every recognised name has a matching legacy constant on both the constructor and
the prototype: `DOMException.INDEX_SIZE_ERR === 1`, `HIERARCHY_REQUEST_ERR === 3`,
`NOT_FOUND_ERR === 8`, `INVALID_STATE_ERR === 11`, `SYNTAX_ERR === 12`,
`SECURITY_ERR === 18`, `NETWORK_ERR === 19`, `ABORT_ERR === 20`,
`TIMEOUT_ERR === 23`, `DATA_CLONE_ERR === 25`, and so on. Note that the
constructor/prototype constants `DOMSTRING_SIZE_ERR` (`2`),
`NO_DATA_ALLOWED_ERR` (`6`), and `VALIDATION_ERR` (`16`) retain their
historical numeric values even though `instance.code` returns `0` for those
three names.

| Name | Code | Name | Code |
|---|---|---|---|
| `IndexSizeError` | 1 | `InvalidStateError` | 11 |
| `DOMStringSizeError` | 0 | `SyntaxError` | 12 |
| `HierarchyRequestError` | 3 | `InvalidModificationError` | 13 |
| `WrongDocumentError` | 4 | `NamespaceError` | 14 |
| `InvalidCharacterError` | 5 | `InvalidAccessError` | 15 |
| `NoDataAllowedError` | 0 | `ValidationError` | 0 |
| `NoModificationAllowedError` | 7 | `TypeMismatchError` | 17 |
| `NotFoundError` | 8 | `SecurityError` | 18 |
| `NotSupportedError` | 9 | `NetworkError` | 19 |
| `InUseAttributeError` | 10 | `AbortError` | 20 |
| `URLMismatchError` | 21 | `QuotaExceededError` | 22 |
| `TimeoutError` | 23 | `InvalidNodeTypeError` | 24 |
| `DataCloneError` | 25 | | |

## `Event`

```js
new Event(type, init?)
```

`type` is required and is stringified. `init` may contain `bubbles`,
`cancelable`, and `composed` (all default `false`).

| Member | Type | Description |
|---|---|---|
| `type` | `string` | Event name passed to the constructor |
| `bubbles` / `cancelable` / `composed` | `boolean` | Initialisation flags |
| `defaultPrevented` | `boolean` | `true` after `preventDefault()` on a cancelable event |
| `target` | `EventTarget \| null` | Set to the dispatching target; remains set after dispatch |
| `srcElement` | `null` | Legacy alias; currently always `null` |
| `currentTarget` | `EventTarget \| null` | The target during dispatch, otherwise `null` |
| `eventPhase` | `number` | `2` (`AT_TARGET`) during dispatch, otherwise `0` |
| `isTrusted` | `boolean` | Always `false` — runtime events are never trusted |
| `timeStamp` | `number` | Monotonic milliseconds at construction |
| `returnValue` | `boolean` | Getter/setter shim for `defaultPrevented` |

| Method | Signature | Description |
|---|---|---|
| `preventDefault()` | `() → undefined` | Sets `defaultPrevented` when `cancelable`; ignored for passive listeners |
| `stopPropagation()` | `() → undefined` | Sets the propagation flag only; since there is no propagation tree, dispatch continues with the remaining listeners |
| `stopImmediatePropagation()` | `() → undefined` | Stops the remaining listener loop immediately |
| `composedPath()` | `() → EventTarget[]` | Returns `[currentTarget]` during dispatch, otherwise `[]` |
| `initEvent(type, bubbles?, cancelable?)` | `(string, boolean?, boolean?) → undefined` | Re-initialises an event in place |

Phase constants are available on the constructor and prototype:
`Event.NONE === 0`, `CAPTURING_PHASE === 1`, `AT_TARGET === 2`,
`BUBBLING_PHASE === 3`.

> **No tree propagation.** Dispatch invokes listeners registered on the target
> only. `bubbles`/`composed` are stored but do not cause ancestors (there is no
> parent-node model) to receive the event. Capture-phase registration is
> accepted by `addEventListener`, but capture and bubble listeners are all
> invoked in registration order at the target.

## Specialized events

| Constructor | Extra members | Constructor requirement |
|---|---|---|
| `new CustomEvent(type, init?)` | `detail` (default `null`) | `type` |
| `new ErrorEvent(type, init?)` | `message` (`""`), `filename` (`""`), `lineno` (`0`), `colno` (`0`), `error` (`undefined`) | `type` |
| `new MessageEvent(type, init?)` | `data` (`null`), `origin` (`""`), `lastEventId` (`""`), `source` (`null`), `ports` (always `[]`; `init.ports` is ignored by the constructor — `MessagePort` delivery attaches transferred ports separately) | `type` |
| `new CloseEvent(type, init?)` | `reason` (`""`), `code` (`0`, masked to 16 bits), `wasClean` (`false`) | `type` |
| `new PromiseRejectionEvent(type, init)` | `promise`, `reason` | `type` and an object `init` |

All of them inherit from `Event`, so the table above applies too.

```js
const e = new ErrorEvent("error", {
  message: "boom",
  filename: "app.js",
  lineno: 12,
  colno: 4,
  error: new Error("boom"),
});

const ce = new CloseEvent("close", { code: 1000, reason: "done", wasClean: true });
const me = new MessageEvent("message", { data: { ok: true }, origin: "https://x.dev" });
```

## `EventTarget`

```js
const target = new EventTarget();
new EventTarget();
```

| Method | Signature | Description |
|---|---|---|
| `addEventListener(type, callback, options?)` | `(string, Function \| { handleEvent }, object \| boolean?) → undefined` | Registers a listener |
| `removeEventListener(type, callback, options?)` | `(string, Function \| object, object \| boolean?) → undefined` | Removes a matching listener |
| `dispatchEvent(event)` | `(Event) → boolean` | Invokes matching listeners synchronously; returns `false` when `defaultPrevented` is set, otherwise `true` |

`options` accepts `{ capture?, once?, passive?, signal? }`, or a boolean
shorthand for `capture`.

- **Deduplication** — registering the same `(type, callback, capture)` pair
  again is a no-op.
- **`once: true`** — the listener is removed before its first invocation.
- **`passive: true`** — `event.preventDefault()` from that listener is ignored.
- **`signal`** — when the `AbortSignal` aborts, the listener is removed. If the
  signal is already aborted, the listener is never registered.
- **`handleEvent`** — `callback` may be an object with a `handleEvent(event)`
  method. Non-function, non-object callbacks are ignored.
- **Listener errors** — exceptions thrown by a listener are swallowed; dispatch
  continues with the remaining listeners.
- **Synchronous** — `dispatchEvent` runs listeners before returning.
- **No `on<event>` properties** — use `addEventListener`. (`WebSocket` and
  `Worker` still expose their own `onopen` / `onmessage` / `onerror`
  properties.)

```js
const ac = new AbortController();
const target = new EventTarget();

function onPing(e) {
  console.log("ping", e.type);
}

target.addEventListener("ping", onPing, { once: true, signal: ac.signal });
target.dispatchEvent(new Event("ping")); // logs "ping"
target.dispatchEvent(new Event("ping")); // nothing — once consumed it
ac.abort();
```

## Limits

| Area | Cap | When hit |
|---|---|---|
| Listeners per `EventTarget` | `256` | `addEventListener` throws `RangeError: EventTarget listener limit exceeded` |
| Event subclass `code` | 16 bits | `CloseEvent.code` is masked with `& 0xFFFF` |
| `PromiseRejectionEvent` init | object required | Throws `TypeError` when the second argument is missing or not an object |

## See also

- [`AbortSignal`](/docs/reference/api/fetch) — cancellation signals also expose `addEventListener`
- [`WebSocket`](/docs/reference/api/websocket) and [`Worker`](/docs/reference/api/worker) — their own `on…` handlers
- [Errors and exit codes](/docs/explanation/errors) — how `DOMException` fits the error model
- [Compatibility](/docs/reference/compatibility) — what is and is not browser-parity