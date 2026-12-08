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
  path: "/",
  maxAge: 3600,
});
```

## `Cache` (LRU + TTL)

```js
const cache = new Cache({
  maxSize: 500, // max entries before LRU eviction
  ttlMs: 30_000, // optional default TTL in ms
});

cache.set("user:1", { name: "Alice" });
cache.set("temp", 123, 5000); // optional per-entry TTL override (ms)
cache.has("user:1"); // true
cache.get("user:1"); // { name: "Alice" } | undefined
cache.size;          // number of live entries
cache.delete("temp");
cache.clear();
```

## `RateLimiter` (Fixed Window)

```js
const limiter = new RateLimiter({
  maxRequests: 100,
  windowMs: 60_000,
});

const res = limiter.check(clientIp);
// { allowed: true, remaining: 99, resetMs: 60000 }
if (!res.allowed) {
  return Response.json({ error: "Too many requests" }, { status: 429 });
}

limiter.reset(clientIp); // clear a single key
limiter.clear();         // clear all keys
```
