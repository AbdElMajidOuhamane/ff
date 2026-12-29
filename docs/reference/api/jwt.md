---
title: JWT
description: Native HMAC JWT signing, verification, and decoding (HS256, HS384, HS512).
order: 25
---

# JWT (`jwt`)

The global `jwt` object provides constant-time HMAC JSON Web Token signing, verification, and decoding with no external dependencies and no extra permission flags. `jwt.sign` caps its output at `64 KiB` and throws `RangeError` beyond it; `verify` rejects oversized input as a malformed token (`TypeError: Invalid JWT format`), and `decode` returns `null`.

## `jwt.sign(payload, secret, options?)`

Signs a JSON payload and returns a compact `<header>.<payload>.<signature>` string. `secret` may be a `string` or `Uint8Array`. Automatically sets `iat` (Unix seconds) unless already present.

```js
const token = jwt.sign(
  { sub: "user_123", role: "admin" },
  process.env.JWT_SECRET,
  {
    alg: "HS256",       // "HS256" (default) | "HS384" | "HS512"
    expiresIn: 86400,   // number (seconds); duration strings are not supported
    notBefore: 0,       // optional nbf offset (number, seconds)
    issuer: "ff-api",
    audience: "web",
    subject: "user_123",
    jwtid: "tok-1",
  }
);
```

## `jwt.verify(token, secret, options?)`

Verifies the signature (`string` or `Uint8Array` secret), `exp` / `nbf` timestamps (with optional finite `clockTolerance` in seconds), and optional `alg`, `issuer`, `audience`, and `subject` claims. Non-finite numbers (`NaN`, `±Infinity`) for `expiresIn`, `notBefore`, or `clockTolerance` throw errors. Throws an `Error` if invalid or expired; returns the decoded payload object on success.

```js
try {
  const claims = jwt.verify(token, process.env.JWT_SECRET, {
    alg: "HS256",
    issuer: "ff-api",
    audience: "web",
    subject: "user_123",
    clockTolerance: 5,
  });
  console.log(claims.sub, claims.role);
} catch (err) {
  console.error("Invalid token:", err.message);
}
```

## `jwt.decode(token)`

Decodes a JWT without verifying its signature, returning `{ header, payload, signature }`, or `null` on missing/malformed tokens (never throws).

```js
const decoded = jwt.decode(token);
if (decoded) {
  console.log(decoded.header, decoded.payload);
}
```
