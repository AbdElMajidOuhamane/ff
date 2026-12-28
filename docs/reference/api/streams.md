---
title: Streams
description: ReadableStream (default and byte/BYOB), WritableStream, TransformStream, compression, and HTTP streaming integration.
order: 18
---

# Streams

Fairyfly implements the WHATWG streams surface globally with **no imports** and **no
permission flags**: `ReadableStream`, `WritableStream`, `TransformStream`, their
readers/controllers, queuing strategies, `CompressionStream`, and
`DecompressionStream`.

## Quick look

```js
const stream = new ReadableStream({
  start(controller) {
    controller.enqueue("chunk-1\n");
  },
  pull(controller) {
    controller.enqueue("chunk-2\n");
    controller.close();
  },
});

for await (const chunk of stream) {
  process.stdout.write(chunk);
}
```

## `ReadableStream`

```js
new ReadableStream(underlyingSource?, queuingStrategy?)
```

`underlyingSource` supports:

| Member | Behavior |
|---|---|
| `start(controller)` | Runs synchronously during construction with `this === underlyingSource`. A returned Promise is ignored, and synchronous throws are not automatically routed to `controller.error()` |
| `pull(controller)` | Called when the queue is empty during `read()`, iteration, piping, or HTTP streaming. Synchronous throws automatically error the stream. A returned Promise is **not awaited** by the core stream, so async pulls must attach their own `.then(..., error => controller.error(error))` handling |
| `type: "bytes"` | Creates a **byte stream** whose `controller` is a `ReadableByteStreamController` and which supports BYOB readers |
| `autoAllocateChunkSize` | Positive integer for byte streams; automatically allocates a `Uint8Array` of that size for each pull and exposes it through `controller.byobRequest` |
| `cancel` | Ignored by the core stream implementation |

The queuing strategy argument is accepted but the native queue uses its fixed slot
capacity rather than a configurable high-water mark.

### Constructors and helpers

| Member | Description |
|---|---|
| `new ReadableStream(source?)` | Default readable stream |
| `new ReadableStream({ type: "bytes" })` | Byte stream for binary data and BYOB reads |
| `ReadableStream.from(iterable)` | Creates a stream that pulls from a synchronous or async iterable (`[Symbol.asyncIterator]` preferred over `[Symbol.iterator]`) |
| `stream.locked` | `true` while a reader or HTTP response owns the stream |
| `stream.getReader()` / `getReader({ mode: "byob" })` | Acquires a default or BYOB reader; throws if locked, or if BYOB is requested for a non-byte stream |
| `stream.cancel(reason?)` | Closes and drains the stream and resolves `undefined`; throws if locked |
| `stream.pipeTo(writable)` | Pipes chunks to a `WritableStream`; rejects if either side is locked |
| `stream.pipeThrough(transform)` | Pipes through `{ writable, readable }` and returns its `readable` |
| `stream.tee()` | Returns two readable branches that both receive every chunk |
| `stream.values()` / `stream[Symbol.asyncIterator]()` | Async iteration over chunks |

`ReadableStream.from()` handles both iterable kinds:

```js
const fromArray = ReadableStream.from([1, 2, 3]);
const fromAsync = ReadableStream.from(async function* () {
  yield "a";
  yield "b";
}());
```

The returned stream is lazy: iterator `.next()` is called only as chunks are pulled.
An iterable whose `.next()` rejects errors the stream.

### `ReadableStreamDefaultReader`

| Member | Description |
|---|---|
| `read()` | Resolves `{ value, done }`; pulls from the source when empty and queues pending reads (max `4`) |
| `releaseLock()` | Unlocks the stream and invalidates the reader. Throws while reads are pending or if already released |
| `cancel(reason?)` | Closes the stream, unlocks it, and invalidates the reader |
| `closed` | Promise that resolves on close/cancel or rejects on error |

An active reader retains its parent stream until it is released, cancelled, or
closed, so the stream cannot be collected while the reader can still observe it.
Reads issued after release throw `TypeError: Stream is closed, released, or invalid`.
A fifth concurrent pending read throws `TypeError: Max concurrent reads exceeded`.

### Byte streams and BYOB

A stream created with `{ type: "bytes" }` supports `getReader({ mode: "byob" })`.
The resulting `ReadableStreamBYOBReader` reads into the caller-provided buffer:

```js
const bytes = new ReadableStream({
  type: "bytes",
  pull(controller) {
    controller.enqueue(new Uint8Array([1, 2, 3]));
    controller.close();
  },
});

const reader = bytes.getReader({ mode: "byob" });
const view = new Uint8Array(8);
const { value, done } = await reader.read(view);
console.log(value); // Uint8Array(3) [1, 2, 3]
```

- `getReader({ mode: "byob" })` on a non-byte stream throws `TypeError`.
- `reader.read(view)` requires an `ArrayBufferView` with `byteLength > 0`.
- The result is a view over the supplied buffer containing exactly the bytes filled.
- Byte-stream `controller.enqueue()` accepts `ArrayBufferView` / `ArrayBuffer` data and
  appends to an internal byte buffer with a 64 KiB target window.
- With `autoAllocateChunkSize`, the controller exposes `byobRequest` and pull can call
  `controller.byobRequest.respond(n)` to fill the pending view.

Globals exposed for this surface:

- `ReadableStreamDefaultReader`, `ReadableStreamBYOBReader`
- `ReadableStreamDefaultController`, `ReadableByteStreamController`
- `ReadableStreamBYOBRequest` (`view`, `respond(bytesWritten)`, `respondWithNewView(view)`)

### `ReadableStreamDefaultController`

| Member | Description |
|---|---|
| `enqueue(chunk)` | Delivers to a waiting reader or appends to the native queue (`8` chunks). Throws `TypeError: Stream queue full or stream not readable` when full or no longer readable |
| `close()` | Marks the stream closed; waiting reads finish with `{ done: true }` once queued chunks are drained |
| `error(err?)` | Errors the stream and rejects current and future reads (default error is a new `Error`) |
| `desiredSize` | Approximate remaining queue capacity when readable, `0` when closed/errored, `null` on an invalid controller |

## `WritableStream`

```js
const chunks = [];
const writable = new WritableStream({
  write(chunk) {
    chunks.push(chunk);
  },
  close() {
    console.log("done:", chunks.length);
  },
  abort(reason) {
    console.log("aborted:", reason);
  },
});

const writer = writable.getWriter();
await writer.write("hello");
await writer.close();
```

`new WritableStream(underlyingSink?, strategy?)` accepts `{ write?, close?, abort? }`.
`start` is not called and the strategy argument is accepted but not used for
backpressure. The runtime allows at most `512` live writable streams; exceeding the
limit throws `RangeError: WritableStream limit exceeded`.

`WritableStreamDefaultWriter` provides `write(chunk)`, `close()`, `abort(reason?)`,
`releaseLock()`, and a `closed` Promise. A writer's returned Promise settles when the
corresponding sink callback completes or rejects.

## `TransformStream`

```js
const upper = new TransformStream({
  transform(chunk, controller) {
    controller.enqueue(String(chunk).toUpperCase());
  },
  flush(controller) {
    controller.enqueue("\n");
  },
});

const out = ReadableStream.from(["a", "b"]).pipeThrough(upper);
```

`new TransformStream(transformer?, writableStrategy?, readableStrategy?)` accepts
`transform(chunk, controller)` and `flush(controller)` (`start` is not called).
`transform.readable` is the output `ReadableStream`, and `transform.writable` is the
input `WritableStream`. `TransformStreamDefaultController` provides `enqueue(chunk)`
and `terminate()`.

## Queuing strategies

- `new CountQueuingStrategy({ highWaterMark })` — `size(chunk)` is always `1`.
- `new ByteLengthQueuingStrategy({ highWaterMark })` — `size(chunk)` returns
  `chunk.byteLength`.

These objects expose the standard `.highWaterMark` and `.size` properties for
interoperability, but the current native stream queues do not resize based on them.

## `CompressionStream` and `DecompressionStream`

- `new CompressionStream(format)` supports `"gzip"`, `"deflate"`, and `"deflate-raw"`.
  `"zstd"` is not supported for compression and throws `TypeError`.
- `new DecompressionStream(format)` supports `"gzip"`, `"deflate"`, `"deflate-raw"`,
  and `"zstd"`.
- Both accept `BufferSource` chunks and cap buffered input and output at `64 MiB`.
  Decompression enforces the output cap incrementally, so compressed bombs fail without
  unbounded allocation; failures reject with `RangeError`.
- `gzip` validates its header and CRC-32/ISIZE trailer, `deflate` validates its zlib
  header and Adler-32 trailer, and `deflate-raw` has no checksum. Invalid or truncated
  compressed input rejects on `close()` with `TypeError: DecompressionStream: invalid
  compressed data`; trailing input after a complete stream rejects `write()` with
  `TypeError: DecompressionStream: trailing data after end of compressed stream`.

## HTTP and `Response` integration

```js
http.serve({ port: 3000 }, () => {
  let i = 0;
  const body = new ReadableStream({
    pull(controller) {
      if (i >= 3) {
        controller.close();
        return;
      }
      controller.enqueue(`event: ${i++}\n`);
    },
  });
  return new Response(body, {
    headers: { "content-type": "text/plain" },
  });
});
```

- Pass a `ReadableStream` to `new Response(stream, init?)` or set it as `body` on a
  plain response object returned from an `http.serve` handler.
- Return `{ status, body: stream }` from a handler to choose the status and stream the
  body. Over **HTTP/2**, a bare `ReadableStream` returned directly from the handler is
  also accepted as a `200` response. Over **HTTP/1.1**, a bare stream is not a response
  and produces an empty `200`; wrap it in `new Response(stream)`.
- A stream can be attached to only one HTTP response at a time. It is locked while
  attached; reusing a live stream produces `500` ("ReadableStream is locked or already
  in use").

### Transport behavior

| Transport | Behavior |
|---|---|
| **HTTP/1.1** | Emits `Transfer-Encoding: chunked` and streams as chunks are enqueued. Defaults `Content-Type` to `text/plain` when no header is supplied. Accepts `string`, `Uint8Array`, and `ArrayBuffer` chunks. A single chunk is capped at `10 MiB`; larger chunks terminate the connection. Binary chunks larger than one write slice (`16352` bytes) have their unsent suffix copied into runtime-owned storage, so mutating or detaching the JS buffer after enqueue does not corrupt later slices. `HEAD`, `204`, and `304` suppress the body; `controller.error()` closes the connection |
| **HTTP/2** | Streams `DATA` frames as chunks are enqueued. `Response(ReadableStream)`, `{ status, body: ReadableStream }`, and a bare returned stream are all supported. `ReadableStream` responses no longer return `501` |
| **Fetch** | `fetch()` buffers the full response body and returns a `Response` whose `.body` is a closed stream |

### `Response` body readers with streams

When `new Response(stream)` is constructed directly from a `ReadableStream`:

- `res.body` returns the original stream.
- `res.text()` synchronously pops only chunks already queued at the moment of the
  call; it does not invoke `pull()` or wait for async enqueues.
- `json()`, `arrayBuffer()`, `bytes()`, `blob()`, `formData()`, and `clone()` look
  only at buffered body bytes, which are empty for a stream-backed response.
- Use `res.body.getReader()` (or stream through `http.serve`) to consume the stream.

For buffered responses created from strings, buffers, `fetch()`, or `Response.file()`,
the normal body readers are re-readable as described in
[Request / Response](/docs/reference/api/request-response).

## Limits

| Area | Cap | When hit |
|---|---|---|
| Live `ReadableStream`s | `1024` | `new ReadableStream()` throws `TypeError: Max ReadableStreams exceeded`; wrapper constructors throw `RangeError: ReadableStream limit exceeded` |
| Live `WritableStream`s | `512` | Throws `RangeError: WritableStream limit exceeded` |
| Queue capacity per readable stream | `8` chunks | `controller.enqueue()` throws `TypeError: Stream queue full or stream not readable` |
| Pending reads per stream | `4` | `reader.read()` throws `TypeError: Max concurrent reads exceeded` |
| Byte-stream buffered target | `64 KiB` | Internal byte-stream buffer window |
| Compression input / output | `64 MiB` | Decompression/output rejects with `RangeError` |
| HTTP/1.1 chunk | `10 MiB` | Connection is closed |
| HTTP/1.1 write slice | `16352` bytes | Larger chunks are split across sequential writes |

## Gotchas

- **`start()` is synchronous and not awaited.** Do not return a Promise from `start`
  expecting the constructor to wait.
- **Async `pull()` is not awaited automatically.** Attach rejection handling or use
  `ReadableStream.from(asyncIterable)`, which wraps iterator promises for you.
- **The core does not call `underlyingSource.cancel`.** `stream.cancel()` and
  `reader.cancel()` close and drain the stream, but cleanup hooks on the source object
  are not invoked.
- **A stream has one consumer.** Locking by a reader or HTTP response prevents a
  second consumer; use `tee()` for two branches.
- **Do not reuse a live response stream.** Each HTTP response must receive its own
  unlocked stream.

## Related

- [Request / Response / Headers](/docs/reference/api/request-response)
- [HTTP Server](/docs/how-to/http-server)
- [`http` API](/docs/reference/api/http)
- [HTTP/2](/docs/how-to/http2)
