---
title: Cookies, Cache & RateLimiter
description: Native HTTP cookie parsing/serialization, LRU+TTL in-memory Cache, and fixed-window RateLimiter.
order: 28
---

# Cookies, Cache & RateLimiter

Fairyfly injects three lightweight primitives for web servers—`cookies`, `Cache`, and `RateLimiter`—with no external dependencies or permission flags.

## `cookies`

```js
const parsed = cookies.parse(headers.get("cookie") || "");
// e.g. { sid: "xyz", theme: "dark" }

const setCookie = cookies.serialize("sid", "xyz", {
  httpOnly: true,
  secure: true,
  sameSite: "strict", // "strict" | "lax" | "none"
  domain: "example.com",
  path: "/",
  maxAge: 3600,
});
```

- Limits: `MAX_COOKIE_HEADER_BYTES = 16 KiB` (`RangeError` when exceeded), `MAX_COOKIES_PER_HEADER = 128`, `MAX_COOKIE_SERIALIZE_BYTES = 8 KiB`.

## `Cache` (LRU + TTL)

```js
const cache = new Cache({
  maxSize: 500,        // default: 1024 (range 1..65536)
  defaultTtlMs: 30_000, // default: 0 (no expiration)
});

cache.set("user:1", { name: "Alice" }); // returns `this` (chainable)
cache.set("temp", 123, 5000);           // optional per-entry TTL override (ms)
cache.has("user:1"); // true
cache.get("user:1"); // { name: "Alice" } | undefined
cache.size;          // stored entry count; expired rows are purged lazily on get()/has()
cache.delete("temp");
cache.clear();
```

## `RateLimiter` (Fixed Window)

```js
const limiter = new RateLimiter({
  maxRequests: 100, // default: 60
  windowMs: 60_000, // default: 60_000
  maxKeys: 16_384,  // default: 16_384 (range 1..65536)
});

const res = limiter.check(clientIp);
// { allowed: true, remaining: 99, resetMs: 60000 }
if (!res.allowed) {
  return Response.json({ error: "Too many requests" }, { status: 429 });
}

limiter.reset(clientIp); // clear a single key
limiter.clear();         // clear all keys
```

When `maxKeys` is saturated with active entries, `RateLimiter` fails closed (`allowed: false`) instead of evicting active rate-limited keys.
