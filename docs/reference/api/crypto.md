---
title: crypto
description: Random values, WebCrypto SubtleCrypto, bcrypt, and Base64 — supported algorithms, key formats, limits, and error behavior.
order: 11
---

# `crypto`

Fairyfly provides a WebCrypto Level 2 `crypto.subtle` implementation, secure random
values, bcrypt password hashing off the event loop, and the standard `btoa` / `atob`
helpers. Everything is available globally with **no permission flag**.

```js
const id = crypto.randomUUID();
const key = await crypto.subtle.generateKey(
  { name: "AES-GCM", length: 256 },
  true,
  ["encrypt", "decrypt"],
);
const iv = crypto.getRandomValues(new Uint8Array(12));
const ciphertext = await crypto.subtle.encrypt(
  { name: "AES-GCM", iv },
  key,
  new TextEncoder().encode("secret"),
);
```

## Global surface

| Global | What it is |
|---|---|
| `crypto` | `Crypto` instance exposing `randomUUID`, `getRandomValues`, `subtle`, and `bcrypt` |
| `Crypto` | Global constructor; instances are created by the runtime |
| `CryptoKey` | Key object returned by `generateKey`, `importKey`, `unwrapKey`, `deriveKey` |
| `SubtleCrypto` | Constructor for `crypto.subtle`; methods are called on the existing instance |
| `btoa`, `atob` | Base64 encode/decode helpers |

`crypto.subtle` is also available inside [`Worker`](/docs/reference/api/worker) threads.
`crypto.bcrypt` is main-thread only.

## Random values and UUIDs

### `crypto.randomUUID()`

| | |
|---|---|
| Signature | `() → string` |
| Returns | RFC 4122 version 4 UUID, lowercase hexadecimal |

```js
crypto.randomUUID(); // "3f8a1c2e-6b4d-4e2a-9c3f-1a2b3c4d5e6f"
```

### `crypto.getRandomValues(typedArray)`

| | |
|---|---|
| Signature | `(ArrayBufferView) → ArrayBufferView` |
| Returns | The **same** array, filled in place |
| Size limit | At most `65536` bytes in the view |

```js
const bytes = new Uint8Array(16);
crypto.getRandomValues(bytes) === bytes; // true
```

The whole view is filled: `new Uint32Array(4)` receives 16 random bytes, not four
one-byte values. Floating-point typed arrays (`Float32Array`, `Float64Array`,
`Float16Array`) throw `TypeError`, and empty views are returned unchanged. Non-views
and views larger than 65,536 bytes throw `TypeError`.

## `crypto.subtle` (WebCrypto)

Every `subtle` method returns a Promise. Failures reject with a `DOMException` whose
`name` is the specification error — for example `DataError`, `InvalidAccessError`,
`NotSupportedError`, `OperationError`, or `SyntaxError`. Wrong argument shapes can
also reject with `TypeError`.

> **CPU-bound operation:** despite returning Promises, `crypto.subtle` performs its
> work synchronously on the event loop. Large RSA key generation, PBKDF2 with many
> iterations, and large AES/RSA operations block timers and I/O until they finish.
> Use `crypto.bcrypt` for password hashing and an FFI library or a [`Worker`](/docs/reference/api/worker)
> when a cryptographic operation must not stall the loop.

### Algorithm support at a glance

`SHA-1` / `SHA-256` / `SHA-384` / `SHA-512` are accepted anywhere a hash is named.
All algorithm names are case-insensitive; the algorithm argument may be a string or an
object such as `{ name: "HMAC", hash: "SHA-256" }`.

| Family | Algorithms | Operations |
|---|---|---|
| Digest | `SHA-1`, `SHA-256`, `SHA-384`, `SHA-512` | `digest` |
| HMAC | `HMAC` | `generateKey`, `importKey`, `exportKey`, `sign`, `verify` |
| AES | `AES-CBC`, `AES-CTR`, `AES-GCM`, `AES-KW` | `generateKey`, `importKey`, `exportKey`, `encrypt`/`decrypt` (not `AES-KW`), `wrapKey`/`unwrapKey` (AES-GCM/CBC/CTR/KW) |
| RSA | `RSA-OAEP`, `RSASSA-PKCS1-v1_5`, `RSA-PSS` | `generateKey`, `importKey`, `exportKey`, `encrypt`/`decrypt` (`RSA-OAEP`), `sign`/`verify` (the two signature schemes), `wrapKey`/`unwrapKey` (`RSA-OAEP`) |
| Elliptic curve | `ECDSA`, `ECDH` on `P-256`, `P-384`, `P-521` | `generateKey`, `importKey`, `exportKey`, `sign`/`verify` (`ECDSA`), `deriveBits`/`deriveKey` (`ECDH`) |
| Edwards / Montgomery | `Ed25519`, `X25519` | `generateKey`, `importKey`, `exportKey`, `sign`/`verify` (`Ed25519`), `deriveBits`/`deriveKey` (`X25519`) |
| Key derivation | `HKDF`, `PBKDF2` | `importKey`, `deriveBits`, `deriveKey` |

The asymmetric and AES primitives require the BoringSSL-enabled build used by the
official binaries. `generateKey` is not defined for `HKDF` or `PBKDF2`; import raw key
material instead.

### `digest(algorithm, data)`

```js
const digest = await crypto.subtle.digest(
  "SHA-256",
  new TextEncoder().encode("abc"),
);
// ArrayBuffer(32): ba7816bf...
```

`data` must be an `ArrayBuffer` or `ArrayBufferView`. The result is a new
`ArrayBuffer` sized to the hash. Streams are not hashed incrementally — concatenate
chunks first.

### Generating, importing, and exporting keys

```js
// Symmetric key
const aesKey = await crypto.subtle.generateKey(
  { name: "AES-GCM", length: 256 },
  true, // extractable
  ["encrypt", "decrypt"],
);

// Asymmetric key pair
const signing = await crypto.subtle.generateKey(
  { name: "ECDSA", namedCurve: "P-256" },
  true,
  ["sign", "verify"],
);

// Import an existing secret
const hmacKey = await crypto.subtle.importKey(
  "raw",
  new TextEncoder().encode("webhook-secret"),
  { name: "HMAC", hash: "SHA-256" },
  false,
  ["sign", "verify"],
);
```

`generateKey(algorithm, extractable, keyUsages)` returns a `CryptoKey` for secret
algorithms and `{ publicKey, privateKey }` for key pairs. The key usage list is
validated against the algorithm and key type.

| Algorithm | Key lengths / parameters | Supported formats |
|---|---|---|
| `HMAC` | Optional `length` in bits, defaulting to the hash block size; custom lengths `1..8192` bits | `raw`, `jwk` |
| `AES-*` | Required `length`: `128`, `192`, or `256` | `raw`, `jwk` |
| `RSA-*` | `modulusLength` `1024..4096`, multiple of 8; `publicExponent` 1–8 bytes (usually `[1, 0, 1]`); required `hash` | `spki` (public), `pkcs8` (private), `jwk` |
| `ECDSA`, `ECDH` | Required `namedCurve`: `P-256`, `P-384`, or `P-521` | `raw` (public point), `spki`, `pkcs8`, `jwk` |
| `Ed25519`, `X25519` | No curve parameter | `raw` (public), `spki`, `pkcs8`, `jwk` |
| `HKDF`, `PBKDF2` | Raw import only; keys are always non-extractable | `raw` |

`importKey(format, keyData, algorithm, extractable, keyUsages)` accepts an
`ArrayBuffer`/view for `raw`, `spki`, and `pkcs8`, and a JWK object for `jwk`.
`exportKey(format, key)` requires `key.extractable === true`; `exportKey("jwk", …)`
returns an object and the binary formats return an `ArrayBuffer`. Symmetric JWKs use
`kty: "oct"`, EC keys use `kty: "EC"`, OKP keys use `kty: "OKP"`, and RSA keys use
`kty: "RSA"`. `HKDF` and `PBKDF2` keys cannot be exported.

A `CryptoKey` exposes `type` (`"secret"`, `"public"`, or `"private"`), `extractable`,
`algorithm`, and `usages`. Public keys generated as part of a pair are always
extractable; their usage list must fit the public half of the algorithm (for example
`verify` for a signing key, or no usages for an ECDH/X25519 public key).

### Encrypting and decrypting

Supported ciphers are `AES-CBC`, `AES-CTR`, `AES-GCM`, and `RSA-OAEP`.

| Algorithm | Parameters | Notes |
|---|---|---|
| `AES-CBC` | `iv` (exactly 16 bytes) | PKCS#7 padding; ciphertext is block-aligned |
| `AES-CTR` | `counter` (exactly 16 bytes), `length` (`1..128` bits) | `length` is the number of low counter bits incremented per block |
| `AES-GCM` | `iv` (required, non-empty), optional `additionalData`, optional `tagLength` | `tagLength` is one of `32`, `64`, `96`, `104`, `112`, `120`, `128` bits; default `128` |
| `RSA-OAEP` | `hash` comes from the key; optional `label` | Ciphertext length equals the RSA modulus size |

```js
const iv = crypto.getRandomValues(new Uint8Array(12));
const aad = new TextEncoder().encode("header");
const encrypted = await crypto.subtle.encrypt(
  { name: "AES-GCM", iv, additionalData: aad },
  aesKey,
  plaintext,
);
const decrypted = await crypto.subtle.decrypt(
  { name: "AES-GCM", iv, additionalData: aad },
  aesKey,
  encrypted,
);
```

AES-GCM decrypt verifies the authentication tag; tampered ciphertext, wrong AAD, or a
wrong key rejects with `OperationError`. AES-CBC is unauthenticated — use AES-GCM when
you need integrity.

### Signing and verifying

| Algorithm | Key / parameters | Signature format |
|---|---|---|
| `HMAC` | Secret key; hash is fixed by the key (`"HMAC"` or `{ name: "HMAC" }` is accepted) | Raw MAC bytes (20/32/48/64 bytes) |
| `RSASSA-PKCS1-v1_5` | Private key signs, public key verifies; hash from the key | RSA signature bytes |
| `RSA-PSS` | Same key split as above; optional `saltLength` (default is the hash length) | RSA signature bytes |
| `ECDSA` | Private key signs, public key verifies; `hash` is supplied to `sign`/`verify` | Fixed-width IEEE P1363 `r || s` (64 bytes for P-256, 96 for P-384, 132 for P-521) |
| `Ed25519` | Private key signs, public key verifies | 64 bytes |

```js
const signature = await crypto.subtle.sign(
  { name: "ECDSA", hash: "SHA-256" },
  signing.privateKey,
  message,
);
const valid = await crypto.subtle.verify(
  { name: "ECDSA", hash: "SHA-256" },
  signing.publicKey,
  signature,
  message,
);
```

`verify` resolves to `false` for a well-formed but incorrect signature (including
tampered data) and rejects only for invalid arguments, key/algorithm mismatches, or
unsupported operations. HMAC verification uses a constant-time comparison.

### Deriving keys and bits

`HKDF` and `PBKDF2` take raw input key material and derive bytes or a new symmetric
key. `ECDH` and `X25519` derive a shared secret from a private key and the peer's
public key.

```js
// PBKDF2: password -> AES-GCM key
const base = await crypto.subtle.importKey(
  "raw",
  new TextEncoder().encode("password"),
  "PBKDF2",
  false,
  ["deriveKey"],
);
const derived = await crypto.subtle.deriveKey(
  { name: "PBKDF2", hash: "SHA-256", salt, iterations: 210_000 },
  base,
  { name: "AES-GCM", length: 256 },
  false,
  ["encrypt", "decrypt"],
);

// ECDH: two parties derive the same secret
const sharedA = await crypto.subtle.deriveBits(
  { name: "ECDH", public: partyB.publicKey },
  partyA.privateKey,
  256,
);
```

| Base key | Derivation parameters | `deriveKey` output |
|---|---|---|
| `HKDF` | `hash`, `salt`, `info` | AES-* or HMAC key |
| `PBKDF2` | `hash`, `salt`, `iterations` (`1..10,000,000`) | AES-* or HMAC key |
| `ECDH` / `X25519` | `public` peer `CryptoKey` | Uses the derived bytes as requested |

`deriveBits(algorithm, baseKey, length)` requires `length` to be a non-negative
multiple of 8 and at most 65,536 bits. ECDH output cannot exceed the curve's shared
secret size; X25519 output is limited to 32 bytes. `deriveKey` only produces AES-CBC,
AES-CTR, AES-GCM, AES-KW, or HMAC keys.

### Wrapping and unwrapping keys

`wrapKey` exports a key and encrypts it with a wrapping key; `unwrapKey` decrypts and
imports the result. The wrapping key must have `wrapKey`/`unwrapKey` usage and its
algorithm must support encryption or key wrapping.

```js
const wrapping = await crypto.subtle.generateKey(
  { name: "AES-KW", length: 256 },
  false,
  ["wrapKey", "unwrapKey"],
);
const wrapped = await crypto.subtle.wrapKey("raw", aesKey, wrapping, "AES-KW");
const unwrapped = await crypto.subtle.unwrapKey(
  "raw",
  wrapped,
  wrapping,
  "AES-KW",
  { name: "AES-GCM", length: 256 },
  false,
  ["encrypt", "decrypt"],
);
```

`AES-KW` requires input in 8-byte multiples (minimum 16 bytes). Other wrapping
algorithms apply their normal encryption path to the exported key bytes. Wrapped
bytes are returned as an `ArrayBuffer`; `unwrapKey` performs the same import and
usage validation as `importKey`.

### Key usage matrix

| Algorithm | Secret / private key usages | Public key usages |
|---|---|---|
| `HMAC`, `AES-CBC`, `AES-CTR`, `AES-GCM` | `sign`, `verify` (HMAC); `encrypt`, `decrypt`, `wrapKey`, `unwrapKey` (AES) | — |
| `AES-KW` | `wrapKey`, `unwrapKey` | — |
| `RSA-OAEP` | `decrypt`, `unwrapKey` | `encrypt`, `wrapKey` |
| `RSASSA-PKCS1-v1_5`, `RSA-PSS`, `ECDSA`, `Ed25519` | `sign` | `verify` |
| `ECDH`, `X25519` | `deriveKey`, `deriveBits` | none |
| `HKDF`, `PBKDF2` | `deriveKey`, `deriveBits` | — |

Using a key without the required usage, or passing an algorithm that does not match
the key, rejects with `InvalidAccessError`. Invalid usage arrays reject with
`SyntaxError` or `TypeError`.

## `crypto.bcrypt`

Native promise-based bcrypt runs on a dedicated background thread pool, so hashing
does not stutter HTTP traffic, timers, or other event-loop work.

| Method | Signature | Description |
|---|---|---|
| `crypto.bcrypt.hash(password, options?)` | `(string, ({ cost?: number } \| number)?) → Promise<string>` | Produces `$2b$` modular-crypt output. `cost` defaults to `12` and accepts integers `4..14` |
| `crypto.bcrypt.verify(password, hash)` | `(string, string) → Promise<boolean>` | Verifies `$2b$`, `$2a$`, or `$2y$` hashes |

```js
const hash = await crypto.bcrypt.hash("correct-horse-battery-staple", { cost: 12 });
const ok = await crypto.bcrypt.verify("correct-horse-battery-staple", hash);
```

Constraints:

- Passwords are limited to **72 bytes**; longer input is rejected by `hash` and
  resolves to `false` in `verify`.
- The worker pool has 16 queue slots. When all are occupied, calls reject with
  `Error: crypto.bcrypt: queue full`.
- `crypto.bcrypt` throws inside workers; there are no synchronous variants.
- Missing or non-string arguments throw a `TypeError` synchronously, before a
  Promise is returned. Invalid options and queue exhaustion reject the returned
  Promise.

## `btoa` / `atob`

| Function | Signature | Behavior |
|---|---|---|
| `btoa(str)` | `(string) → string` | Encodes Latin-1 code points as Base64 |
| `atob(str)` | `(string) → string` | Decodes Base64 using the WHATWG forgiving-base64 algorithm |

```js
btoa("hello"); // "aGVsbG8="
atob("aGVsbG8="); // "hello"
atob("aGVs bG8="); // whitespace is ignored
```

Following the web standard, `btoa` rejects strings containing code points above
`U+00FF` with a `DOMException` named `InvalidCharacterError`. It does **not** encode
UTF-8 automatically — encode text with `TextEncoder` first if you need bytes:

```js
const bytes = new TextEncoder().encode("😀");
btoa(String.fromCharCode(...bytes)); // "8J+YgA=="
```

`atob` strips ASCII whitespace and optional trailing `=` padding, and throws
`InvalidCharacterError` for invalid characters or lengths.

## Limitations

- No streaming or incremental hash/MAC API. `crypto.subtle.digest` and HMAC operate
  on one `BufferSource`.
- No `crypto.createHash`, `createHmac`, `randomBytes`, or `timingSafeEqual` Node
  compatibility APIs. Use `subtle.digest`, `subtle.sign`, `getRandomValues`, and
  `subtle.verify`.
- `subtle` operations are not offloaded from the main event loop (see the warning
  above). The maximum accepted `BufferSource` is 64 MiB, and `deriveBits` is capped
  at 65,536 bits.
- PBKDF2 iterations are capped at 10,000,000; prefer `crypto.bcrypt` or a native
  library for high-cost password hashing.
- No `crypto.subtle.deriveKey` output for arbitrary key types; only AES and HMAC
  targets are supported.

## See also

- [Text encoding](/docs/reference/api/text-encoding)
- [`Web Crypto` in Workers](/docs/reference/api/worker)
- [FFI](/docs/reference/api/ffi) — native crypto libraries when a primitive is missing
- [Compatibility](/docs/reference/compatibility)
