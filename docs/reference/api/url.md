---
title: URL
description: URL and URLSearchParams — WHATWG parsing, mutation, live searchParams sync, and parse/canParse statics.
order: 12
---

# `URL`

A WHATWG-compliant URL and query string implementation:

```js
const u = new URL("/a/b?x=1#frag", "https://h.example:8443");

u.href;       // "https://h.example:8443/a/b?x=1#frag"
u.origin;     // "https://h.example:8443"
u.protocol;   // "https:"
u.hostname;   // "h.example"
u.port;       // "8443"
u.pathname;   // "/a/b"
u.search;     // "?x=1"
u.hash;       // "#frag"
```

## `new URL(input, base?)`

| | |
|---|---|
| Signature | `(string, string?) → URL` |
| Throws | `TypeError: Invalid URL` (or `URL constructor requires at least 1 argument`) |

With a base, relative inputs resolve against it (IDNA/Punycode hostnames and `file:` URLs are also supported):

```js
new URL("api/users", "https://x.dev/v1/").href;   // "https://x.dev/v1/api/users"
new URL("//cdn.x.dev/a.js", "https://x.dev").href; // "https://cdn.x.dev/a.js"
```

### Properties

| Property | Settable | Description |
|---|---|---|
| `href` | yes | Full URL — setting re-parses everything (throws `TypeError: Invalid URL` on invalid URLs) |
| `origin` | **no** | Scheme + host + port |
| `protocol` | yes | Includes the `:` |
| `host` | yes | Hostname + port |
| `hostname` | yes | Host without port |
| `port` | yes | Empty string if default |
| `pathname` | yes | Path |
| `search` | yes | Includes leading `?` (preserves `#hash`) |
| `hash` | yes | Includes leading `#` |
| `username` | yes | Before `@` |
| `password` | yes | After `@` |
| `searchParams` | **no** (non-writable, non-configurable own property) | Live `URLSearchParams` view — mutations sync back to `url.search` / `url.href`; cannot be deleted or replaced |

Setting a component updates the whole URL:

```js
const u = new URL("https://x.dev/a");
u.port = "8443";
u.href;   // "https://x.dev:8443/a"
```

### Methods

```js
const u = new URL("https://x.dev/a?b=1");
u.toString();   // "https://x.dev/a?b=1"   (same as href)
u.toJSON();     // "https://x.dev/a?b=1"
String(u);      // "https://x.dev/a?b=1"
```

### Statics

```js
URL.parse("not a url");             // null        — never throws
URL.parse("https://x.dev");         // URL instance
URL.parse("/rel", "https://x.dev"); // URL resolved against base
URL.canParse("https://x.dev");      // true
URL.canParse("not a url");          // false
```

| Static | Signature | Behaviour |
|---|---|---|
| `URL.parse(input, base?)` | `(string, string?) → URL \| null` | `null` instead of throwing |
| `URL.canParse(input, base?)` | `(string, string?) → boolean` | Quick validity check |

Prefer `URL.parse` when input is untrusted:

```js
const u = URL.parse(userInput, "https://default.invalid");
if (!u) return new Response("bad url", { status: 400 });
```

## `URLSearchParams`

Reached through `url.searchParams` or constructed from a query string (leading `?` is stripped), an iterable of `[key, value]` pairs (arrays, `Map`, another `URLSearchParams`), or a plain record object:

```js
const sp = new URLSearchParams("?a=1&b=2");
sp.append("a", "10");
sp.set("c", "3");
sp.get("a");          // "1"   (first match)
sp.getAll("a");       // ["1", "10"]
sp.has("b");          // true
sp.delete("b");
sp.toString();        // "a=1&a=10&c=3"  (insertion order preserved; form-urlencoded)
sp.size;              // 3      ← getter property
```

### Methods & properties

| Member | Signature / Type | Notes |
|---|---|---|
| `size` | `number` (getter) | Number of entries (`sp.size`, not a function) |
| `get(name)` | `(string) → string \| null` | First decoded value, or `null` |
| `getAll(name)` | `(string) → string[]` | All decoded values |
| `has(name, value?)` | `(string, string?) → boolean` | Optional `value` restricts match to entries matching both name and value |
| `set(name, value)` | `(string, string) → void` | Replaces first match and removes duplicates in order |
| `append(name, value)` | `(string, string) → void` | Appends a new entry |
| `delete(name, value?)` | `(string, string?) → void` | Removes all entries for `name`, or only entries matching `(name, value)` when `value` is given, preserving order |
| `sort()` | `() → void` | Stable sort by key (UTF-16 code units) |
| `toString()` | `() → string` | `application/x-www-form-urlencoded` serialized string (` ` → `+`, non-unreserved → `%XX`) |
| `entries()` / `keys()` / `values()` | `() → Iterator` | Return live `[object URLSearchParams Iterator]` iterators reflecting mutations during iteration |
| `[Symbol.iterator]` | `() → Iterator` | Alias of `entries()` — `for (const [k, v] of sp)` works |
| `forEach(fn, thisArg?)` | `((value, key, parent) => void, any?)` | |

### Live two-way sync with `URL`

Edits to `url.search` update `url.searchParams`, and edits to `url.searchParams` (`set`, `append`, `delete`, `sort`) sync back to `url.search` and `url.href`:

```js
const u = new URL("https://x.dev/?x=1");
u.search = "y=2";                    // updates searchParams
u.searchParams.get("y");             // "2"

u.searchParams.append("z", "3");     // syncs back to u.search / u.href
u.href;                              // "https://x.dev/?y=2&z=3"
```

## Patterns

### Build a query safely

`URLSearchParams` automatically percent-encodes keys and values on `toString()` (using `application/x-www-form-urlencoded`, where spaces become `+`):

```js
const sp = new URLSearchParams({ q: "café & tea", page: "2" });
const res = await fetch("https://api.example.com/search?" + sp.toString());
// wire query: q=caf%C3%A9+%26+tea&page=2
```

### Parse a request URL

```js
http.serve({ port: 3000 }, (raw) => {
  const u = new URL(raw, "http://localhost");
  if (u.pathname === "/health") return Response.json({ ok: true });
  return Response.json({ path: u.pathname, page: u.searchParams.get("page") });
});
```

## Gotchas

- `URLSearchParams.size`, `Headers.size`, and `FormData.size` are all **getter properties** (`sp.size`, `h.size`, `form.size`), not methods.
- `fetch()` takes a URL *string*, not a `URL` object (`fetch(u)` rejects with `"Invalid URL"` — use `fetch(u.href)`).
- `URL.parse` returns `null`; the **constructor throws**. Pick per context.
- `origin` is read-only; use `href = …` to change the host.

## See also

- [`fetch`](/docs/reference/api/fetch) — passing URLs to `fetch`
- [Request / Response](/docs/reference/api/request-response)
- [Compatibility](/docs/reference/compatibility)
