---
title: Redis
description: Native RESP2 Redis client with auto-pipelining, explicit pipelines, hashes, lists, sets, and TTL support.
order: 24
---

# Redis

Fairyfly ships a native async RESP2 Redis client via the global `Redis` class (and `redis` namespace), gated by `--allow-net`.

## Connecting

```js
const client = new Redis("redis://127.0.0.1:6379");
// With password / db:
// const client = new Redis("redis://:secret@127.0.0.1:6379/0");

const pong = await client.ping(); // "PONG"
```

## Strings & TTL

```js
await client.set("session:1", "alice", { ex: 300 }); // 300s TTL
await client.set("lock:job", "1", { nx: true, ex: 10 });
const val = await client.get("session:1"); // "alice" | null
const ttl = await client.ttl("session:1"); // seconds remaining
await client.expire("session:1", 600);
await client.exists("session:1", "missing"); // 1
await client.del("session:1");

await client.incr("views"); // 1
await client.decr("views"); // 0
await client.mset("a", "1", "b", "2");
const vals = await client.mget("a", "b", "none"); // ["1", "2", null]
```

## Hashes, Lists & Sets

```js
// Hashes
await client.hset("user:1", "name", "Alice", "role", "admin");
await client.hget("user:1", "name"); // "Alice"
await client.hgetall("user:1"); // { name: "Alice", role: "admin" }
await client.hdel("user:1", "role");

// Lists
await client.rpush("queue", "b", "c");
await client.lpush("queue", "a");
await client.lrange("queue", 0, -1); // ["a", "b", "c"]
await client.ltrim("queue", 0, 99);
await client.lpop("queue"); // "a"
await client.rpop("queue"); // "c"

// Sets
await client.sadd("tags", "zig", "js");
await client.smembers("tags");
await client.srem("tags", "js");
```

## Generic `send()` & Pipelining

`client.send(cmd, ...args)` sends any RESP2 command (strings or `Uint8Array`). Concurrent `await Promise.all([...])` calls are automatically pipelined over the socket, or you can batch explicitly with `client.pipeline()`:

```js
const echo = await client.send("ECHO", new Uint8Array([65, 66, 67])); // "ABC"

const results = await client
  .pipeline()
  .set("k", "v")
  .get("k")
  .incr("counter")
  .exec();
```

If a pipelined command returns a Redis `-ERR`, its slot in the returned array is an `Error` instance rather than throwing for the whole batch.
