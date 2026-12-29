import { check, done } from "./lib.mjs";

check(
  "uuid format",
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(
    crypto.randomUUID(),
  ),
);

const arr = new Uint8Array(8);
crypto.getRandomValues(arr);
check(
  "getRandomValues fills",
  arr.some((x) => x !== 0),
);

let cap_threw = false;
try {
  crypto.getRandomValues(new Uint8Array(65537));
} catch {
  cap_threw = true;
}
check("getRandomValues 65536 cap", cap_threw);

check("btoa", btoa("hello") === "aGVsbG8=");
check("atob", atob("aGVsbG8=") === "hello");

let atob_threw = false;
try {
  atob("!!!not base64!!!");
} catch {
  atob_threw = true;
}
check("atob invalid", atob_threw);

// NOTE: no async/await here — the vendored quickjs (2024-01-13) has known
// GC/coroutine UAFs (upstream quickjs-ng #1569, #1570). .then chains are
// safe; coroutine-based test bodies return after the vendor upgrade.
crypto.subtle
  .digest("SHA-256", new TextEncoder().encode("abc"))
  .then(async (h) => {
    let s = "";
    for (const x of new Uint8Array(h)) s += x.toString(16).padStart(2, "0");
    check(
      "sha256 abc",
      s === "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    );

    // Object algorithm descriptor for digest
    const hObj = await crypto.subtle.digest(
      { name: "SHA-256" },
      new TextEncoder().encode("abc"),
    );
    check("digest { name: SHA-256 }", hObj.byteLength === 32);

    // RFC 4231 Test Case 2: key = "Jefe", data = "what do ya want for nothing?"
    const enc = new TextEncoder();
    const key = await crypto.subtle.importKey(
      "raw",
      enc.encode("Jefe"),
      { name: "HMAC", hash: { name: "SHA-256" } },
      true,
      ["sign", "verify"],
    );
    check("CryptoKey properties", key.type === "secret" && key.extractable === true && key.algorithm.name === "HMAC" && key.algorithm.hash.name === "SHA-256");

    const data = enc.encode("what do ya want for nothing?");
    const sig = await crypto.subtle.sign("HMAC", key, data);
    let sigHex = "";
    for (const b of new Uint8Array(sig)) sigHex += b.toString(16).padStart(2, "0");
    check(
      "HMAC-SHA256 RFC 4231 vector",
      sigHex === "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
    );

    const valid = await crypto.subtle.verify({ name: "HMAC" }, key, sig, data);
    check("HMAC-SHA256 verify valid", valid === true);

    const invalid = await crypto.subtle.verify("HMAC", key, sig, enc.encode("tampered"));
    check("HMAC-SHA256 verify tampered", invalid === false);

    const raw = await crypto.subtle.exportKey("raw", key);
    check("HMAC exportKey raw", new TextDecoder().decode(raw) === "Jefe");

    // Non-extractable key must reject exportKey
    const lockedKey = await crypto.subtle.importKey(
      "raw",
      enc.encode("secret"),
      { name: "HMAC", hash: "SHA-512" },
      false,
      ["sign"],
    );
    let exportRejected = false;
    try {
      await crypto.subtle.exportKey("raw", lockedKey);
    } catch {
      exportRejected = true;
    }
    check("non-extractable key rejects exportKey", exportRejected);

    let verifyRejected = false;
    try {
      const sig512 = await crypto.subtle.sign("HMAC", lockedKey, data);
      check("HMAC-SHA512 length 64", sig512.byteLength === 64);
      await crypto.subtle.verify("HMAC", lockedKey, sig512, data);
    } catch {
      verifyRejected = true;
    }
    check("sign-only key rejects verify", verifyRejected);

    // ── WebCrypto Level 2: AES-GCM, AES-CBC, AES-CTR, AES-KW ──
    const msg = enc.encode("hello webcrypto level 2!");
    const gcmKey = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, true, ["encrypt", "decrypt", "wrapKey", "unwrapKey"]);
    const gcmIv = crypto.getRandomValues(new Uint8Array(12));
    const gcmAad = enc.encode("hdr");
    const gcmCt = await crypto.subtle.encrypt({ name: "AES-GCM", iv: gcmIv, additionalData: gcmAad }, gcmKey, msg);
    const gcmPt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: gcmIv, additionalData: gcmAad }, gcmKey, gcmCt);
    check("AES-GCM round-trip", new TextDecoder().decode(gcmPt) === "hello webcrypto level 2!");
    let gcmFail = false;
    try {
      const bad = new Uint8Array(gcmCt.slice(0));
      bad[0] ^= 0xff;
      await crypto.subtle.decrypt({ name: "AES-GCM", iv: gcmIv, additionalData: gcmAad }, gcmKey, bad);
    } catch (e) { gcmFail = e.name === "OperationError"; }
    check("AES-GCM tamper throws OperationError", gcmFail);

    const cbcKey = await crypto.subtle.generateKey({ name: "AES-CBC", length: 128 }, true, ["encrypt", "decrypt"]);
    const cbcIv = crypto.getRandomValues(new Uint8Array(16));
    const cbcCt = await crypto.subtle.encrypt({ name: "AES-CBC", iv: cbcIv }, cbcKey, msg);
    const cbcPt = await crypto.subtle.decrypt({ name: "AES-CBC", iv: cbcIv }, cbcKey, cbcCt);
    check("AES-CBC round-trip", new TextDecoder().decode(cbcPt) === "hello webcrypto level 2!");

    const ctrKey = await crypto.subtle.generateKey({ name: "AES-CTR", length: 192 }, true, ["encrypt", "decrypt"]);
    const ctr = crypto.getRandomValues(new Uint8Array(16));
    const ctrCt = await crypto.subtle.encrypt({ name: "AES-CTR", counter: ctr, length: 64 }, ctrKey, msg);
    const ctrPt = await crypto.subtle.decrypt({ name: "AES-CTR", counter: ctr, length: 64 }, ctrKey, ctrCt);
    check("AES-CTR round-trip", new TextDecoder().decode(ctrPt) === "hello webcrypto level 2!");

    // AES-KW wrapKey / unwrapKey (raw + jwk)
    const kwKey = await crypto.subtle.generateKey({ name: "AES-KW", length: 256 }, true, ["wrapKey", "unwrapKey"]);
    const wrappedRaw = await crypto.subtle.wrapKey("raw", gcmKey, kwKey, "AES-KW");
    const unwrappedRaw = await crypto.subtle.unwrapKey("raw", wrappedRaw, kwKey, "AES-KW", { name: "AES-GCM", length: 256 }, true, ["encrypt", "decrypt"]);
    const unwrappedPt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: gcmIv, additionalData: gcmAad }, unwrappedRaw, gcmCt);
    check("AES-KW wrap/unwrap raw", new TextDecoder().decode(unwrappedPt) === "hello webcrypto level 2!");

    const wrappedJwk = await crypto.subtle.wrapKey("jwk", cbcKey, gcmKey, { name: "AES-GCM", iv: gcmIv });
    const unwrappedJwk = await crypto.subtle.unwrapKey("jwk", wrappedJwk, gcmKey, { name: "AES-GCM", iv: gcmIv }, { name: "AES-CBC", length: 128 }, true, ["encrypt", "decrypt"]);
    check("AES-GCM wrap/unwrap jwk", (await crypto.subtle.exportKey("jwk", unwrappedJwk)).kty === "oct");

    // ── ECDSA (P-256) + SPKI / PKCS8 / JWK ──
    const ecdsa = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
    const ecSig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, ecdsa.privateKey, msg);
    check("ECDSA P-256 P1363 sig len 64", ecSig.byteLength === 64);
    check("ECDSA P-256 verify valid", await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecdsa.publicKey, ecSig, msg));
    check("ECDSA P-256 verify tampered", !(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecdsa.publicKey, ecSig, enc.encode("no"))));
    const ecSpki = await crypto.subtle.exportKey("spki", ecdsa.publicKey);
    const ecPkcs8 = await crypto.subtle.exportKey("pkcs8", ecdsa.privateKey);
    const ecPub2 = await crypto.subtle.importKey("spki", ecSpki, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]);
    const ecPriv2 = await crypto.subtle.importKey("pkcs8", ecPkcs8, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
    check("ECDSA SPKI/PKCS8 round-trip", await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecPub2, await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, ecPriv2, msg), msg));
    const ecJwk = await crypto.subtle.exportKey("jwk", ecdsa.privateKey);
    check("ECDSA JWK export", ecJwk.kty === "EC" && ecJwk.crv === "P-256" && !!ecJwk.d);
    const ecFromJwk = await crypto.subtle.importKey("jwk", ecJwk, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
    check("ECDSA JWK re-import", await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecPub2, await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, ecFromJwk, msg), msg));

    // ── ECDH (P-384) ──
    const ea = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-384" }, true, ["deriveBits", "deriveKey"]);
    const eb = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-384" }, true, ["deriveBits", "deriveKey"]);
    const sA = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: eb.publicKey }, ea.privateKey, 256));
    const sB = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: ea.publicKey }, eb.privateKey, 256));
    check("ECDH P-384 shared secret matches", sA.length === 32 && sA.every((v, i) => v === sB[i]));

    // ── Ed25519 + X25519 ──
    const ed = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
    const edSig = await crypto.subtle.sign("Ed25519", ed.privateKey, msg);
    check("Ed25519 sig len 64 & verify", edSig.byteLength === 64 && await crypto.subtle.verify("Ed25519", ed.publicKey, edSig, msg));
    const edRaw = await crypto.subtle.exportKey("raw", ed.publicKey);
    const edPub2 = await crypto.subtle.importKey("raw", edRaw, "Ed25519", true, ["verify"]);
    check("Ed25519 raw export/import", await crypto.subtle.verify("Ed25519", edPub2, edSig, msg));

    const xa = await crypto.subtle.generateKey("X25519", true, ["deriveBits"]);
    const xb = await crypto.subtle.generateKey("X25519", true, ["deriveBits"]);
    const xA = new Uint8Array(await crypto.subtle.deriveBits({ name: "X25519", public: xb.publicKey }, xa.privateKey, 256));
    const xB = new Uint8Array(await crypto.subtle.deriveBits({ name: "X25519", public: xa.publicKey }, xb.privateKey, 256));
    check("X25519 shared secret matches", xA.length === 32 && xA.every((v, i) => v === xB[i]));

    // ── HKDF + PBKDF2 ──
    const hkdfKey = await crypto.subtle.importKey("raw", enc.encode("ikm"), "HKDF", false, ["deriveBits", "deriveKey"]);
    const hkdfDerived = await crypto.subtle.deriveKey(
      { name: "HKDF", hash: "SHA-256", salt: enc.encode("salt"), info: enc.encode("info") },
      hkdfKey,
      { name: "AES-GCM", length: 256 },
      true,
      ["encrypt", "decrypt"],
    );
    check("HKDF deriveKey AES-GCM", hkdfDerived.algorithm.length === 256 && hkdfDerived instanceof CryptoKey);

    const pbkdf2Key = await crypto.subtle.importKey("raw", enc.encode("password"), "PBKDF2", false, ["deriveBits"]);
    const pbBits = await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: enc.encode("salt"), iterations: 1000 }, pbkdf2Key, 256);
    check("PBKDF2 deriveBits 256", pbBits.byteLength === 32);

    // ── RSA-OAEP, RSASSA-PKCS1-v1_5, RSA-PSS (1024-bit for fast test) ──
    const rsaOaep = await crypto.subtle.generateKey(
      { name: "RSA-OAEP", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
      true,
      ["encrypt", "decrypt"],
    );
    const oaepCt = await crypto.subtle.encrypt({ name: "RSA-OAEP" }, rsaOaep.publicKey, msg);
    const oaepPt = await crypto.subtle.decrypt({ name: "RSA-OAEP" }, rsaOaep.privateKey, oaepCt);
    check("RSA-OAEP round-trip", new TextDecoder().decode(oaepPt) === "hello webcrypto level 2!");

    const rsaPkcs = await crypto.subtle.generateKey(
      { name: "RSASSA-PKCS1-v1_5", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
      true,
      ["sign", "verify"],
    );
    const pkcsSig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", rsaPkcs.privateKey, msg);
    check("RSASSA-PKCS1-v1_5 verify", await crypto.subtle.verify("RSASSA-PKCS1-v1_5", rsaPkcs.publicKey, pkcsSig, msg));

    const rsaPss = await crypto.subtle.generateKey(
      { name: "RSA-PSS", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
      true,
      ["sign", "verify"],
    );
    const pssSig = await crypto.subtle.sign({ name: "RSA-PSS", saltLength: 32 }, rsaPss.privateKey, msg);
    check("RSA-PSS verify", await crypto.subtle.verify({ name: "RSA-PSS", saltLength: 32 }, rsaPss.publicKey, pssSig, msg));

    // ── DOMException error name checks ──
    let notSupp = false;
    try { await crypto.subtle.digest("MD5", msg); } catch (e) { notSupp = e.name === "NotSupportedError"; }
    check("digest MD5 rejects NotSupportedError", notSupp);

    done("crypto");
  })
  .catch((e) => {
    console.log("crypto error:", e);
    check("sha256 abc", false);
    done("crypto");
  });
