import { check, done } from "./lib.mjs";

// 1. DOMException
const exDefault = new DOMException();
check("DOMException defaults", exDefault.name === "Error" && exDefault.message === "" && exDefault.code === 0);
check("DOMException instanceof", exDefault instanceof DOMException && exDefault instanceof Error);

const exAbort = new DOMException("operation aborted", "AbortError");
check("DOMException AbortError", exAbort.name === "AbortError" && exAbort.message === "operation aborted" && exAbort.code === 20);
check("DOMException TimeoutError", new DOMException("timed out", "TimeoutError").code === 23);
check("DOMException NotFoundError", new DOMException("missing", "NotFoundError").code === 8);
check("DOMException static constant", DOMException.ABORT_ERR === 20 && exAbort.ABORT_ERR === 20);

// 2. Event & CustomEvent
const ev = new Event("ping", { bubbles: true, cancelable: true, composed: true });
check("Event props", ev.type === "ping" && ev.bubbles === true && ev.cancelable === true && ev.composed === true);
check("Event initial state", ev.defaultPrevented === false && ev.target === null && ev.isTrusted === false);
ev.preventDefault();
check("Event preventDefault cancelable", ev.defaultPrevented === true);

const evNonCancel = new Event("nope");
evNonCancel.preventDefault();
check("Event preventDefault non-cancelable", evNonCancel.defaultPrevented === false);

const ce = new CustomEvent("data", { detail: { id: 7 }, cancelable: true });
check("CustomEvent instanceof Event", ce instanceof CustomEvent && ce instanceof Event);
check("CustomEvent detail", ce.detail && ce.detail.id === 7);

// 3. EventTarget
const et = new EventTarget();
const order = [];
const h1 = (e) => {
  order.push("h1:" + e.detail);
  check("EventTarget target/currentTarget", e.target === et && e.currentTarget === et);
  e.preventDefault();
};
const h2 = {
  handleEvent(e) {
    order.push("h2");
    e.stopImmediatePropagation();
  },
};
const h3 = () => order.push("h3");

et.addEventListener("tick", h1, { once: true });
et.addEventListener("tick", h1, { once: true }); // deduplicated
et.addEventListener("tick", h2);
et.addEventListener("tick", h3);

const dispatched = et.dispatchEvent(new CustomEvent("tick", { cancelable: true, detail: "ok" }));
check("dispatchEvent false when prevented", dispatched === false);
check("dispatchEvent stopImmediate + once", order.join(",") === "h1:ok,h2");

et.removeEventListener("tick", h2);
const dispatched2 = et.dispatchEvent(new Event("tick"));
check("dispatchEvent after remove + once", dispatched2 === true && order.join(",") === "h1:ok,h2,h3");

// 4. File extending Blob + FormData
const f = new File(["hello ", "world"], "greet.txt", {
  type: "text/plain; charset=utf-8",
  lastModified: 1700000000000,
});
check("File instanceof Blob & File", f instanceof File && f instanceof Blob);
check("File metadata", f.name === "greet.txt" && f.lastModified === 1700000000000 && f.size === 11 && f.type === "text/plain; charset=utf-8");
check("File text()", (await f.text()) === "hello world");
const ab = await f.arrayBuffer();
check("File arrayBuffer()", ab.byteLength === 11);
const sub = f.slice(0, 5, "text/plain");
check("File slice()", (await sub.text()) === "hello");

const fd = new FormData();
fd.append("upload", f);
const fdEntry = fd.get("upload");
check("FormData preserves File bytes", (await fdEntry.text()) === "hello world");

// 5. TextEncoderStream
const tes = new TextEncoderStream();
check("TextEncoderStream encoding", tes.encoding === "utf-8");
const teWriter = tes.writable.getWriter();
const teReader = tes.readable.getReader();
teWriter.write("hi ");
teWriter.write("😀");
teWriter.close();

const encodedChunks = [];
while (true) {
  const { done: d, value } = await teReader.read();
  if (d) break;
  encodedChunks.push(...value);
}
check("TextEncoderStream output", encodedChunks.length === 7 && encodedChunks[0] === 104 && encodedChunks[3] === 0xf0);

// 6. TextDecoderStream (split multi-byte UTF-8 + fatal/lossy)
const tds = new TextDecoderStream();
check("TextDecoderStream encoding", tds.encoding === "utf-8" && tds.fatal === false);
const tdWriter = tds.writable.getWriter();
const tdReader = tds.readable.getReader();
tdWriter.write(new Uint8Array([0xef, 0xbb, 0xbf, 0x61])); // BOM + 'a'
tdWriter.write(new Uint8Array([0xf0, 0x9f])); // first 2 bytes of 😀
tdWriter.write(new Uint8Array([0x98, 0x80])); // last 2 bytes of 😀
tdWriter.close();

let decoded = "";
while (true) {
  const { done: d, value } = await tdReader.read();
  if (d) break;
  decoded += value;
}
check("TextDecoderStream split emoji + BOM", decoded === "a😀");

// Lossy trailing incomplete byte on close
const tdsLossy = new TextDecoderStream();
const lw = tdsLossy.writable.getWriter();
const lr = tdsLossy.readable.getReader();
lw.write(new Uint8Array([0x61, 0xf0, 0x9f]));
lw.close();
let lossyOut = "";
while (true) {
  const { done: d, value } = await lr.read();
  if (d) break;
  lossyOut += value;
}
check("TextDecoderStream lossy flush", lossyOut === "a\uFFFD");

// Fatal rejects invalid UTF-8
const tdsFatal = new TextDecoderStream("utf-8", { fatal: true });
const fw = tdsFatal.writable.getWriter();
let fatalRejected = false;
try {
  await fw.write(new Uint8Array([0xff]));
} catch {
  fatalRejected = true;
}
check("TextDecoderStream fatal throws", fatalRejected);

// 7. TextEncoder.encodeInto
const enc = new TextEncoder();
const dst4 = new Uint8Array(4);
const ei1 = enc.encodeInto("a😀", dst4);
check("encodeInto no split", ei1.read === 1 && ei1.written === 1 && dst4[0] === 97);
const dst5 = new Uint8Array(5);
const ei2 = enc.encodeInto("a😀", dst5);
check("encodeInto emoji", ei2.read === 3 && ei2.written === 5);

// 8. Blob.stream() & File.stream() + for-await-of
let blobStreamText = "";
for await (const ch of f.stream()) {
  blobStreamText += new TextDecoder().decode(ch);
}
check("File.stream() + asyncIterator", blobStreamText === "hello world");

// 9. ReadableStream.tee()
const teeSrc = new ReadableStream({
  start(c) {
    c.enqueue("one");
    c.enqueue("two");
    c.close();
  },
});
const [b1, b2] = teeSrc.tee();
let t1Out = "", t2Out = "";
for await (const c of b1) t1Out += c;
for await (const c of b2) t2Out += c;
check("ReadableStream.tee()", t1Out === "onetwo" && t2Out === "onetwo");

// 10. CountQueuingStrategy & ByteLengthQueuingStrategy
const cqs = new CountQueuingStrategy({ highWaterMark: 4 });
const blqs = new ByteLengthQueuingStrategy({ highWaterMark: 1024 });
check("CountQueuingStrategy", cqs.highWaterMark === 4 && cqs.size("abc") === 1);
check("ByteLengthQueuingStrategy", blqs.highWaterMark === 1024 && blqs.size(new Uint8Array(12)) === 12);

// 11. AbortSignal.any() & EventTarget { signal }
const ac1 = new AbortController();
const ac2 = new AbortController();
const anySig = AbortSignal.any([ac1.signal, ac2.signal]);
check("AbortSignal.any initial", anySig.aborted === false);
ac2.abort("boom");
check("AbortSignal.any live abort", anySig.aborted === true && anySig.reason === "boom");
const anyPre = AbortSignal.any([ac1.signal, AbortSignal.abort("pre")]);
check("AbortSignal.any pre-aborted", anyPre.aborted === true && anyPre.reason === "pre");

const etSig = new EventTarget();
const acEv = new AbortController();
let sigHits = 0;
etSig.addEventListener("ping", () => { sigHits += 1; }, { signal: acEv.signal });
etSig.dispatchEvent(new Event("ping"));
acEv.abort();
etSig.dispatchEvent(new Event("ping"));
etSig.addEventListener("ping", () => { sigHits += 100; }, { signal: acEv.signal });
etSig.dispatchEvent(new Event("ping"));
check("EventTarget { signal } removes & skips aborted", sigHits === 1);

// 12. Headers.getSetCookie()
const hdr = new Headers();
hdr.append("Set-Cookie", "a=1; Path=/");
hdr.append("Set-Cookie", "b=2; HttpOnly");
const cookies = hdr.getSetCookie();
check("Headers.getSetCookie()", cookies.length === 2 && cookies[0] === "a=1; Path=/" && cookies[1] === "b=2; HttpOnly");
check("Headers.getSetCookie() empty", new Headers().getSetCookie().length === 0);

// 13. navigator.userAgent, performance.timeOrigin, reportError
check("navigator.userAgent", typeof navigator.userAgent === "string" && navigator.userAgent.startsWith("fairyfly/"));
check("performance.timeOrigin", typeof performance.timeOrigin === "number" && performance.timeOrigin > 0);
reportError(new Error("non-fatal reportError test"));
check("reportError did not throw", true);

done();
