---
title: PubSub and BroadcastChannel
description: In-process and cross-Worker topic fan-out via pubsub and BroadcastChannel.
---

# `pubsub` and `BroadcastChannel`

Fairyfly provides a native in-process and cross-`Worker` message broker through two globals:

- `pubsub` — topic-based publish/subscribe (`subscribe`, `once`, `publish`, `unsubscribe`, `stats`).
- `BroadcastChannel` — Web-style named channel API (`postMessage`, `close`, `onmessage`, `addEventListener`, `removeEventListener`).

## Permissions

Requires **no permission flags**.

## `pubsub` methods

| Method | Signature | Description |
|---|---|---|
| `pubsub.subscribe(topic, callback)` | `(string, Function) → Function` | Subscribe to `topic`; returns an unsubscribe function |
| `pubsub.once(topic, callback)` | `(string, Function) → Function` | Subscribe for a single message delivery |
| `pubsub.publish(topic, data)` | `(string, any) → undefined` | Publish a message to all subscribers of `topic` |
| `pubsub.unsubscribe(topic, callback?)` | `(string, Function?) → number` | Remove one handler (or all handlers for `topic`), returning count removed |
| `pubsub.stats()` | `() → { endpoints, subscriptions, published, delivered, dropped }` | Return broker statistics |

Topics must be non-empty strings. Callbacks receive `(data, topic)`.

## `BroadcastChannel`

```js
const ch = new BroadcastChannel("events");
ch.onmessage = (event) => console.log(event.data);
ch.addEventListener("message", (event) => console.log(event.type, event.data));
ch.postMessage({ type: "ping" });
ch.close();
```

| Member | Description |
|---|---|
| `new BroadcastChannel(name)` | Open a channel on topic `name` (non-empty string) |
| `ch.postMessage(data)` | Broadcast `data` to other open channels with the same name (throws after `close()`) |
| `ch.onmessage` | Single message handler (`function \| null`) |
| `ch.addEventListener("message", fn)` | Add a message listener (max 8 per channel) |
| `ch.removeEventListener("message", fn)` | Remove a message listener |
| `ch.close()` | Close the channel and detach it from the broker |

## Notes

- Messages use a native fast path for primitives, strings, `Uint8Array`, and plain objects; errors thrown inside handlers are isolated from other subscribers.
- Both main thread and `Worker` threads share the same broker, so `pubsub` and `BroadcastChannel` work for cross-thread fan-out without manual message routing.
- Max local handlers per thread: `64`.

## See also

- [Worker](/docs/reference/api/worker) — OS-thread workers
- [Workers how-to](/docs/how-to/workers) — running CPU-bound code off the main loop
