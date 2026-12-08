---
title: JWT
description: Native HMAC JWT signing, verification, and decoding (HS256, HS384, HS512).
order: 25
---

# JWT (`jwt`)

The global `jwt` object provides constant-time HMAC JSON Web Token signing, verification, and decoding with no external dependencies and no extra permission flags.

## `jwt.sign(payload, secret, options?)`

Signs a JSON payload and returns a compact `<header>.<payload>.<signature>` string. Automatically sets `iat` (Unix seconds) unless already present.

```js
const token = jwt.sign(
  { sub: "user_123", role: "admin" },
  process.env.JWT_SECRET,
  {
    alg: "HS256",       // "HS256" (default) | "HS384" | "HS512"
    expiresIn: "24h",   // number (seconds) or "30s" | "15m" | "24h" | "7d"
    issuer: "ff-api",
    audience: "web",
  }
);
```

## `jwt.verify(token, secret, options?)`

Verifies the signature, `exp` / `nbf` timestamps, and optional `issuer` / `audience` claims. Throws an `Error` if invalid or expired; returns the decoded payload object on success.

```js
try {
  const claims = jwt.verify(token, process.env.JWT_SECRET, {
    issuer: "ff-api",
    audience: "web",
  });
  console.log(claims.sub, claims.role);
} catch (err) {
  console.error("Invalid token:", err.message);
}
```

## `jwt.decode(token)`

Decodes a JWT without verifying its signature, returning `{ header, payload, signature }`.

```js
const { header, payload } = jwt.decode(token);
```
