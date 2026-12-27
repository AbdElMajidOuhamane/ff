import { check, done } from "./lib.mjs";

// 1. WritableStream, TransformStream, pipeTo, pipeThrough
const collected = [];
const rs = new ReadableStream({
  start(ctrl) {
    ctrl.enqueue("hello ");
    ctrl.enqueue("world");
    ctrl.close();
  },
});
const tf = new TransformStream({
  transform(chunk, ctrl) {
    ctrl.enqueue(chunk.toUpperCase());
  },
});
const ws = new WritableStream({
  write(chunk) {
    collected.push(chunk);
  },
});
await rs.pipeThrough(tf).pipeTo(ws);
check("pipeThrough + pipeTo", collected.join("") === "HELLO WORLD");

// 2. CompressionStream / DecompressionStream (gzip, deflate, deflate-raw)
for (const fmt of ["gzip", "deflate", "deflate-raw"]) {
  const input = new TextEncoder().encode("fairyfly native compression! ".repeat(20));
  const src = new ReadableStream({
    start(ctrl) {
      ctrl.enqueue(input);
      ctrl.close();
    },
  });
  const decompressed = src
    .pipeThrough(new CompressionStream(fmt))
    .pipeThrough(new DecompressionStream(fmt));
  const reader = decompressed.getReader();
  const parts = [];
  while (true) {
    const { value, done: isDone } = await reader.read();
    if (isDone) break;
    parts.push(value);
  }
  const out = Uint8Array.concat(parts);
  check(`CompressionStream(${fmt}) roundtrip`, new TextDecoder().decode(out) === new TextDecoder().decode(input));
}

// 3. Router & URLPattern
const router = new Router();
router.get("/users/:id", (req) => `user:${req.id}`);
router.get("/users/me", () => "me");
router.get("/files/*path", () => "files");
const m1 = router.match("GET", "/users/me");
check("Router static priority", m1 !== null && m1.handler() === "me");
const m2 = router.match("GET", "/users/123?tab=1");
check("Router param", m2 !== null && m2.params.id === "123");
const m3 = router.match("GET", "/files/a/b/c.txt");
check("Router wildcard", m3 !== null && m3.params.path === "a/b/c.txt");
check("Router method mismatch", router.match("POST", "/users/123") === null);

const pat = new URLPattern({ pathname: "/api/:version/items/:id" });
check("URLPattern.test true", pat.test("https://example.com/api/v2/items/99") === true);
check("URLPattern.test false", pat.test("/other/path") === false);
const ex = pat.exec("/api/v2/items/99", "https://example.com");
check("URLPattern.exec groups", ex !== null && ex.pathname.groups.version === "v2" && ex.pathname.groups.id === "99");

// 4. SIMD Uint8Array bulk ops
const raw = new TextEncoder().encode("Hello Fairyfly SIMD!");
const b64 = raw.toBase64();
const hex = raw.toHex();
check("Uint8Array base64 roundtrip", Uint8Array.fromBase64(b64).toHex() === hex);
check("Uint8Array fromHex", Uint8Array.fromHex(hex).toBase64() === b64);
check("Uint8Array.indexOfBytes", raw.indexOfBytes(new TextEncoder().encode("Fairyfly")) === 6);
check("Uint8Array.indexOfBytes miss", raw.indexOfBytes(new TextEncoder().encode("Missing")) === -1);

// 5. SIMD escapeHtml & fs.glob
check("escapeHtml clean", escapeHtml("hello world 1234567890") === "hello world 1234567890");
check("escapeHtml dirty", escapeHtml(`<a href="x" & 'y'>`) === `&lt;a href=&quot;x&quot; &amp; &#39;y&#39;&gt;`);
check("fs.matchGlob", fs.matchGlob("src/**/*.zig", "src/api/json_native.zig") === true);
const matched = fs.glob("*.test.js", "test");
check("fs.glob finds native_apis.test.js", matched.some((p) => p.endsWith("native_apis.test.js")));

done("native_apis");
