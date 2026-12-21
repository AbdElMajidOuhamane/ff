import { check, done } from "./lib.mjs";

const kvPath = "/tmp/ff-kv-test-" + process.pid + ".kv";
try {
  // 1. In-memory store: string, binary, JSON, and counter round-trips
  const mem = KV.open(":memory:");
  const v1 = mem.set("str", "hello");
  check("set returns version 1", v1 === 1);
  check("get string", mem.get("str") === "hello");
  check("has string", mem.has("str") === true);

  const bin = new Uint8Array([1, 2, 3, 255]);
  mem.set("bin", bin);
  const gotBin = mem.get("bin");
  check(
    "get Uint8Array",
    gotBin instanceof Uint8Array &&
      gotBin.length === 4 &&
      gotBin[0] === 1 &&
      gotBin[3] === 255
  );

  const ab = new ArrayBuffer(3);
  new Uint8Array(ab).set([9, 8, 7]);
  mem.set("ab", ab);
  const gotAb = mem.get("ab");
  check("get ArrayBuffer as Uint8Array", gotAb instanceof Uint8Array && gotAb[0] === 9 && gotAb[2] === 7);

  mem.set("obj", { ok: true, arr: [1, "x", null], n: 42 });
  const gotObj = mem.get("obj");
  check("get json object", gotObj.ok === true && gotObj.arr[1] === "x" && gotObj.n === 42);

  const entry = mem.getEntry("str");
  check("getEntry metadata", entry.key === "str" && entry.value === "hello" && entry.version === 1 && entry.expiresAt === null);

  // 2. incr & type mismatch
  check("incr init", mem.incr("hits") === 1);
  check("incr delta", mem.incr("hits", 5) === 6);
  check("incr negative", mem.incr("hits", -2) === 4);

  let incrMismatch = false;
  try {
    mem.incr("str", 1);
  } catch (_) {
    incrMismatch = true;
  }
  check("incr rejects non-int key", incrMismatch);

  // 3. TTL expiration
  mem.set("ephemeral", "soon", { ttlMs: 30 });
  check("ttl alive immediately", mem.get("ephemeral") === "soon");
  await new Promise((r) => setTimeout(r, 60));
  check("ttl expired", mem.get("ephemeral") === undefined && mem.has("ephemeral") === false);

  // 4. list (prefix, start, end, reverse, limit, keysOnly)
  mem.set("u:3", "c");
  mem.set("u:1", "a");
  mem.set("u:2", "b");
  const listed = mem.list({ prefix: "u:", start: "u:1", end: "u:3", reverse: true, limit: 10 });
  check(
    "list range + reverse",
    listed.length === 2 && listed[0].key === "u:2" && listed[0].value === "b" && listed[1].key === "u:1"
  );
  const keysOnly = mem.list({ prefix: "u:", keysOnly: true, limit: 2 });
  check("list keysOnly", keysOnly.length === 2 && keysOnly[0].key === "u:1" && keysOnly[0].value === undefined);

  // 5. batch CAS check + atomic commit
  const u1Ver = mem.getEntry("u:1").version;
  const badBatch = mem.batch([
    { type: "check", key: "u:1", version: u1Ver + 100 },
    { type: "set", key: "u:1", value: "mutated" },
  ]);
  check("batch CAS failure rolls back", badBatch.ok === false && mem.get("u:1") === "a");

  const okBatch = mem.batch([
    { type: "check", key: "u:1", version: u1Ver },
    { type: "set", key: "u:1", value: "updated" },
    { type: "incr", key: "batch_cnt", delta: 10 },
    { type: "delete", key: "u:3" },
  ]);
  check(
    "batch CAS commit",
    okBatch.ok === true && mem.get("u:1") === "updated" && mem.get("batch_cnt") === 10 && mem.has("u:3") === false
  );

  // 6. delete, stats, compact, clear, close
  check("delete existing", mem.delete("u:2") === true);
  check("delete missing", mem.delete("u:2") === false);
  const st = mem.stats();
  check("stats populated", st.entries > 0 && st.closed === false && st.version > 0);
  mem.clear();
  check("clear empties store", mem.stats().entries === 0);
  mem.close();

  let closedThrows = false;
  try {
    mem.get("x");
  } catch (_) {
    closedThrows = true;
  }
  check("closed store throws", closedThrows);

  // 7. On-disk persistence across close + reopen + compact
  {
    const db = KV.open(kvPath, { sync: "full", maxEntries: 1024 });
    db.set("persist:1", "v1");
    db.set("persist:1", "v2");
    db.set("persist:2", { count: 7 });
    db.incr("persist:cnt", 4);
    const c = db.compact();
    check("disk compact", c.liveEntries === 3 && c.bytesAfter <= c.bytesBefore);
    db.close();
  }
  {
    const db = KV.open(kvPath);
    check("disk reopen string", db.get("persist:1") === "v2");
    check("disk reopen json", db.get("persist:2").count === 7);
    check("disk reopen incr", db.get("persist:cnt") === 4);
    db.close();
  }
} finally {
  try { fs.rm(kvPath); } catch (_) {}
  try { fs.rm(kvPath + ".tmp"); } catch (_) {}
}

done("kv");
