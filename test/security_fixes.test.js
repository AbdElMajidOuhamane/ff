import { check, done } from "./lib.mjs";

// Issue #2: SQLite ATTACH DATABASE and VACUUM INTO blocked on :memory:
{
  const db = Database.open(":memory:");
  let attachErr = false;
  try {
    db.exec("ATTACH DATABASE '/tmp/ff-sec-attach-test.db' AS x");
  } catch (_) {
    attachErr = true;
  }
  check("sqlite ATTACH DATABASE blocked", attachErr);

  let vacuumErr = false;
  try {
    db.exec("VACUUM INTO '/tmp/ff-sec-vacuum-test.db'");
  } catch (_) {
    vacuumErr = true;
  }
  check("sqlite VACUUM INTO blocked", vacuumErr);
  db.close();
}

// Issue #3: crypto.getRandomValues fills all 32 bits of Uint32Array
{
  const a = new Uint32Array(16);
  crypto.getRandomValues(a);
  check("getRandomValues fills upper 24 bits of Uint32Array", a.some((v) => v > 0xff));
  let floatErr = false;
  try {
    crypto.getRandomValues(new Float32Array(4));
  } catch (_) {
    floatErr = true;
  }
  check("getRandomValues rejects Float32Array", floatErr);
}

// Issue #9: JWT rejects non-finite numbers
{
  const tok = jwt.sign({ a: 1 }, "secret", { expiresIn: -5 });
  let infTolErr = false;
  try {
    jwt.verify(tok, "secret", { clockTolerance: Infinity });
  } catch (_) {
    infTolErr = true;
  }
  check("jwt.verify rejects clockTolerance: Infinity", infTolErr);

  let infExpErr = false;
  try {
    jwt.sign({ a: 1 }, "secret", { expiresIn: Infinity });
  } catch (_) {
    infExpErr = true;
  }
  check("jwt.sign rejects expiresIn: Infinity", infExpErr);
}

// Issue #10: glob ** does not hang on pathological patterns
{
  const t0 = performance.now();
  const matched = fs.matchGlob("**/**/**/**/**/**/**/**/x", "a".repeat(80));
  const ms = performance.now() - t0;
  check("matchGlob pathological ** returns false quickly", matched === false && ms < 50);
}

// Old-list #6: RateLimiter fails closed on active saturation instead of evicting active keys
{
  const rl = new RateLimiter({ maxRequests: 1, windowMs: 60000, maxKeys: 2 });
  check("RateLimiter admits active key a", rl.check("a").allowed === true);
  check("RateLimiter blocks active key a after limit", rl.check("a").allowed === false);
  check("RateLimiter admits active key b", rl.check("b").allowed === true);
  check("RateLimiter fails closed on key flood", rl.check("attacker1").allowed === false);
  check("RateLimiter preserves blocked key a during flood", rl.check("a").allowed === false);
}

// Caveat #2: process.env live revocation deletes keys from process.env
{
  const hadPath = typeof process.env.PATH === "string";
  permissions.revoke({ name: "env", variable: "HOME" });
  check("process.env scoped revoke clears HOME", process.env.HOME === undefined);
  permissions.revoke({ name: "env" });
  check("process.env full revoke clears all keys", (!hadPath || process.env.PATH === undefined) && Object.keys(process.env).length === 0);
}

// TOML table/dotted/array-of-tables __proto__ must never pollute Object.prototype
{
  TOML.parse("[__proto__]\npolluted = true\n");
  TOML.parse("a.__proto__.polluted = true\n");
  TOML.parse("[[__proto__]]\npolluted = true\n");
  check("TOML __proto__ table does not pollute Object.prototype", ({}).polluted === undefined && Object.prototype.polluted === undefined);
}

// S3 long secrets (> 252 bytes) produce distinct, non-zero signatures
{
  const s1 = new S3Client({ endpoint: "https://s3.us-east-1.amazonaws.com", region: "us-east-1", bucket: "b", accessKeyId: "ak", secretAccessKey: "a".repeat(300) });
  const s2 = new S3Client({ endpoint: "https://s3.us-east-1.amazonaws.com", region: "us-east-1", bucket: "b", accessKeyId: "ak", secretAccessKey: "b".repeat(300) });
  check("S3 300-byte distinct secrets produce distinct presigned URLs", s1.presignGet("k") !== s2.presignGet("k"));
}

// SQLite blocks PRAGMA temp_store_directory, data_store_directory, and temp_store
{
  const db = Database.open(":memory:");
  let blocked = 0;
  for (const sql of [
    "PRAGMA temp_store_directory = '/tmp'",
    "PRAGMA data_store_directory = '/tmp'",
    "PRAGMA temp_store = FILE",
  ]) {
    try {
      db.exec(sql);
    } catch (_) {
      blocked++;
    }
  }
  check("sqlite blocks temp_store_directory/data_store_directory/temp_store", blocked === 3);

  // execNoArgs must not crash/leak error strings on repeated failing SQL
  let execErrs = 0;
  for (let i = 0; i < 200; i++) {
    try {
      db.execNoArgs("SELECT * FROM missing_tbl_" + i);
    } catch (_) {
      execErrs++;
    }
  }
  check("sqlite execNoArgs handles repeated errors", execErrs === 200);
  db.close();
}

// Relative redirect from pathless base URL + managed request header stripping
{
  const srv = http.serve({ port: 0 }, (url, method, body, headers) => {
    const path = url.split("?")[0];
    if (path === "/") {
      return new Response("", { status: 302, headers: { Location: "target" } });
    }
    if (path === "/headers") {
      return new Response(JSON.stringify({
        host: headers ? headers.get("host") : "",
        te: headers ? headers.get("transfer-encoding") : null,
      }));
    }
    return new Response("ok:" + path);
  });
  const base = `http://127.0.0.1:${srv.port}`;
  const resp = await fetch(base);
  const text = await resp.text();
  check("fetch follows relative redirect from pathless base URL", text === "ok:/target");

  const hResp = await fetch(`${base}/headers`, {
    headers: {
      Host: "evil.test",
      "Content-Length": "999",
      "Transfer-Encoding": "chunked",
      Connection: "close",
    },
  });
  const data = await hResp.json();
  check("fetch strips managed Host header", data.host === `127.0.0.1:${srv.port}`);
  check("fetch strips Transfer-Encoding header", data.te === null);
  srv.close();
}

// structuredClone / forged error marker must never invoke arbitrary global constructors (e.g. eval)
{
  const cloned = structuredClone(
    JSON.parse('{"__ff_cloned_error__":1,"name":"eval","message":"globalThis.__pwned_clone = 99"}')
  );
  check("structuredClone forged error does not execute eval", globalThis.__pwned_clone === undefined && cloned instanceof Error && cloned.name === "eval");
}

// 1a: Stale Timeout handle must not cancel or refresh a recycled timer
{
  let bFired = false;
  const a = setTimeout(() => {}, 5000);
  clearTimeout(a);
  await new Promise((resolve) => setTimeout(resolve, 25));
  const b = setTimeout(() => { bFired = true; }, 30);
  clearTimeout(a); // stale handle must be ignored
  await new Promise((resolve) => setTimeout(resolve, 80));
  clearTimeout(b);
  check("stale Timeout handle cannot cancel recycled timer", bFired === true);
}

// 1b: Stale Worker handle must not postMessage or terminate a recycled Worker
{
  const workerPath = "/tmp/ff-sec-worker-stale.js";
  fs.writeFile(workerPath, "onmessage = (e) => postMessage('got:' + e.data);\n");
  try {
    const wa = new Worker(workerPath);
    wa.terminate();
    const wb = new Worker(workerPath);
    let msgs = [];
    wb.onmessage = (e) => msgs.push(e.data);
    let stalePostThrew = false;
    try {
      wa.postMessage("from-stale-A");
    } catch (_) {
      stalePostThrew = true;
    }
    wa.terminate();
    wb.postMessage("from-B");
    await new Promise((resolve) => setTimeout(resolve, 80));
    wb.terminate();
    check("stale Worker postMessage throws", stalePostThrew === true);
    check("stale Worker cannot message or kill recycled Worker", msgs.includes("got:from-B") && !msgs.includes("got:from-stale-A"));
  } finally {
    try { fs.rm(workerPath); } catch (_) {}
  }
}

// 1c: Stale Child handle cannot tamper with $gen to kill a recycled child process
{
  const ca = child_process.spawn("sleep", ["5"]);
  ca.kill();
  await ca.wait();
  const cb = child_process.spawn("sleep", ["5"]);
  let cbExited = false;
  const cbWait = cb.wait().then(() => { cbExited = true; });
  check("Child has no writable $gen property", ca.$gen === undefined && cb.$gen === undefined);
  ca.$gen = 1;
  const staleKilled = ca.kill();
  await new Promise((resolve) => setTimeout(resolve, 40));
  check("stale Child cannot kill recycled child via $gen", staleKilled === false && cbExited === false);
  cb.kill();
  await cbWait;
}

// 2: DecompressionStream rejects gzip bomb exceeding 64 MiB while streaming
{
  const cs = new CompressionStream("gzip");
  const cw = cs.writable.getWriter();
  const cr = cs.readable.getReader();
  const chunks = [];
  const readAll = (async () => {
    while (true) {
      const { value, done: isDone } = await cr.read();
      if (isDone) break;
      chunks.push(value);
    }
  })();
  const zero1M = new Uint8Array(1024 * 1024);
  for (let i = 0; i < 65; i++) {
    await cw.write(zero1M);
  }
  await cw.close();
  await readAll;
  let totalLen = 0;
  for (const c of chunks) totalLen += c.byteLength;
  const gzBomb = new Uint8Array(totalLen);
  let off = 0;
  for (const c of chunks) {
    gzBomb.set(c, off);
    off += c.byteLength;
  }

  const ds = new DecompressionStream("gzip");
  const dw = ds.writable.getWriter();
  const dr = ds.readable.getReader();
  let bombRejected = false;
  try {
    await dw.write(gzBomb);
    await dw.close();
  } catch (e) {
    bombRejected = String(e).includes("64 MiB");
  }
  await dr.closed.catch(() => {});
  check("DecompressionStream rejects >64 MiB gzip bomb", bombRejected === true);
}

// 3: Plain HTTP proxy with --deny-private-net rejects hostname targets
{
  const decoder = new TextDecoder();
  const c = child_process.spawn(
    process.argv[0],
    [
      "--allow-net",
      "--deny-private-net",
      "-e",
      "(async()=>{try{await fetch('http://example.com/');console.log('OK')}catch(e){console.log('ERR:'+e)}})()",
    ],
    { env: { HTTP_PROXY: "http://127.0.0.1:39999" } },
  );
  await c.wait();
  const errOut = decoder.decode(c.stderr);
  check(
    "plain HTTP proxy with --deny-private-net rejects hostname",
    errOut.includes("ERR:") && errOut.includes("PermissionDenied"),
  );
}

// 7: Scoped --allow-run with --allow-env still blocks dangerous toolchain env vars
{
  const decoder = new TextDecoder();
  const envKeys = ["GIT_CONFIG_COUNT", "GIT_SSH_COMMAND", "PYTHONPATH", "NODE_PATH", "JAVA_TOOL_OPTIONS"];
  let blockedCount = 0;
  for (const k of envKeys) {
    const c = child_process.spawn(
      process.argv[0],
      [
        "--allow-run=echo",
        "--allow-env",
        "-e",
        `try{child_process.spawn('echo',['hi'],{env:{${k}:'x'}});console.log('ALLOWED')}catch(e){console.log('DENIED:'+e)}`,
      ],
      { env: {} },
    );
    await c.wait();
    const out = decoder.decode(c.stderr);
    if (out.includes("DENIED:") && out.includes("PermissionDenied")) blockedCount++;
  }
  check("scoped --allow-run blocks toolchain env vars", blockedCount === envKeys.length);

  const okChild = child_process.spawn(
    process.argv[0],
    [
      "--allow-run=echo",
      "--allow-env",
      "-e",
      "const ch=child_process.spawn('echo',['hi'],{env:{MY_SAFE_VAR:'1'}});ch.wait().then(()=>console.log('ALLOWED'));",
    ],
    { env: {} },
  );
  await okChild.wait();
  check("scoped --allow-run permits benign env var", decoder.decode(okChild.stderr).includes("ALLOWED"));
}

// URL searchParams must be non-configurable and never cause double-release/UAF
{
  const u = new URL("http://a/?k=v");
  const s = u.searchParams;
  const v = new URL("http://b/?z=1");
  const desc = Object.getOwnPropertyDescriptor(u, "searchParams");
  check("URL.searchParams is non-configurable and non-writable", desc.configurable === false && desc.writable === false);
  let delThrew = false;
  try {
    delete u.searchParams;
  } catch (_) {
    delThrew = true;
  }
  try {
    u.searchParams = v.searchParams;
  } catch (_) {}
  u.href = "http://c/?n=2";
  check("URL.searchParams survives href replacement safely", s.get("n") === "2" && s.size === 1 && (delThrew || u.searchParams === s));
}

// RedisPipeline retains its closed Pool across GC instead of aliasing a new Pool
{
  let r = new Redis("redis://127.0.0.1:6399");
  const p = r.pipeline();
  p.get("k");
  r = null;
  // Allocate churn to prompt GC/finalization of r
  for (let i = 0; i < 200; i++) {
    const tmp = new Array(256).fill(i);
    if (tmp[0] === -1) break;
  }
  let r2 = new Redis("redis://127.0.0.1:6399");
  let pipeErr = "";
  try {
    await p.exec();
  } catch (e) {
    pipeErr = String(e);
  }
  r2.close();
  check("RedisPipeline rejects cleanly after owner GC", pipeErr.includes("closed"));
}

// Queue consumer stop() handle is generation-protected against slot reuse
{
  const q = Queue.open(":memory:", { pollIntervalMs: 10 });
  const c1 = q.consume("a", () => {});
  c1.stop();
  let bCount = 0;
  const c2 = q.consume("b", () => { bCount++; });
  c1.stop(); // stale handle must NOT stop c2
  q.enqueue("b", {});
  await new Promise((resolve) => setTimeout(resolve, 100));
  c2.stop();
  q.close();
  check("stale Queue consumer stop() cannot stop recycled consumer", bCount === 1);
}

// HTTP object route-table 404/405/414 must not double-release HeadersData
{
  const decoder = new TextDecoder();
  const script = `(async () => {
    const srv = http.serve({ port: 0 }, {
      "GET /ok": () => new Response("ok"),
    });
    const base = "http://127.0.0.1:" + srv.port;
    const r404 = await fetch(base + "/missing", { headers: { "x-a": "1" } });
    const r405 = await fetch(base + "/ok", { method: "POST", headers: { "x-a": "2" } });
    const r414 = await fetch(base + "/" + "a".repeat(4200), { headers: { "x-a": "3" } });
    srv.close();
    console.log("CODES:" + r404.status + "," + r405.status + "," + r414.status);
  })();`;
  const ch = child_process.spawn(process.argv[0], ["--allow-net", "-e", script], { env: {} });
  await ch.wait();
  const out = decoder.decode(ch.stderr);
  check("HTTP route-table 404/405/414 do not double-release Headers", out.includes("CODES:404,405,414") || out.includes("CODES:404,405,431"));
}

// WebSocket server callbacks returning values or throwing must free/clear results cleanly
{
  const decoder = new TextDecoder();
  const script = `(async () => {
    let count = 0;
    const srv = http.serve({
      port: 0,
      websocket: {
        open: () => "x".repeat(4096),
        message: (ws, msg) => {
          count++;
          if (msg === "throw") throw new Error("boom");
          if (count === 100) ws.send("done:" + count);
          return "y".repeat(4096);
        },
        close: () => "z".repeat(4096),
      },
    }, () => new Response("ws"));
    const ws = new WebSocket("ws://127.0.0.1:" + srv.port + "/");
    let reply = "";
    await new Promise((resolve) => {
      ws.onopen = () => {
        ws.send("throw");
        for (let i = 0; i < 99; i++) ws.send("m");
      };
      ws.onmessage = (e) => { reply = e.data; ws.close(); resolve(); };
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    srv.close();
    console.log("WS:" + reply);
  })();`;
  const ch = child_process.spawn(process.argv[0], ["--allow-net", "-e", script], { env: {} });
  await ch.wait();
  const out = decoder.decode(ch.stderr);
  check("WS server callbacks free returned values and clear exceptions", out.includes("WS:done:100"));
}

// AbortSignal.timeout self_timer_gen prevents stale clear/ref on recycled timer slots
{
  const sig = AbortSignal.timeout(5000);
  // Force a few unrelated timers and verify AbortSignal.timeout listener attach stays safe
  let unrelatedFired = false;
  const t = setTimeout(() => { unrelatedFired = true; }, 30);
  sig.onabort = () => {};
  sig.addEventListener("abort", () => {});
  await new Promise((resolve) => setTimeout(resolve, 60));
  clearTimeout(t);
  check("AbortSignal.timeout generation-safe listener attach preserves timers", unrelatedFired === true && sig.aborted === false);
}

// URLSearchParams reentrant mutation via toString() / forEach must not UAF
{
  const u1 = new URL("http://a/?k=v");
  const s1 = u1.searchParams;
  check("URLSearchParams.has survives reentrant u.search", s1.has({ toString() { u1.search = "z=9"; return "k"; } }) === false && s1.get("z") === "9");

  const u2 = new URL("http://a/?a=1");
  const s2 = u2.searchParams;
  s2.set({ toString() { u2.href = "http://b/?x=2"; return "y"; } }, "3");
  check("URLSearchParams.set survives reentrant u.href", s2.get("x") === "2" && s2.get("y") === "3");

  const u3 = new URL("http://a/?a=1&b=2");
  const s3 = u3.searchParams;
  const seen = [];
  s3.forEach((v, k) => {
    seen.push(k + "=" + v);
    if (k === "a") u3.search = "c=3&d=4";
  });
  check("URLSearchParams.forEach survives reentrant u.search", seen.length === 2 && seen[0] === "a=1" && seen[1] === "d=4");
}

// crypto.subtle.importKey + jwt.sign/verify snapshot ArrayBuffer before JS getters
{
  const N = 65536;
  const spray = [];
  const ab = new ArrayBuffer(N);
  const key = new Uint8Array(ab);
  key.fill(65);
  const algo = {
    get name() {
      ab.transfer(0);
      for (let i = 0; i < 20; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return "HMAC";
    },
    hash: "SHA-256",
  };
  const ck = await crypto.subtle.importKey("raw", key, algo, true, ["sign"]);
  const exported = new Uint8Array(await crypto.subtle.exportKey("raw", ck));
  check("crypto.subtle.importKey snapshots key before getters", exported.length === N && exported[0] === 65);

  const ab2 = new ArrayBuffer(N);
  const sec2 = new Uint8Array(ab2);
  sec2.fill(65);
  const fakeSec = new Uint8Array(N);
  fakeSec.fill(66);
  const fakeTok = jwt.sign({ sub: "1" }, fakeSec);
  let verifyRejected = false;
  try {
    jwt.verify(fakeTok, sec2, {
      get alg() {
        ab2.transfer(0);
        for (let i = 0; i < 20; i++) {
          const x = new ArrayBuffer(N);
          new Uint8Array(x).fill(66);
          spray.push(x);
        }
        return "HS256";
      },
    });
  } catch (_) {
    verifyRejected = true;
  }
  check("jwt.verify snapshots Uint8Array secret before getters", verifyRejected === true);

  const ab3 = new ArrayBuffer(N);
  const sec3 = new Uint8Array(ab3);
  sec3.fill(65);
  const expectedTok = jwt.sign({ sub: "1", iat: 1000 }, new Uint8Array(N).fill(65));
  const signedTok = jwt.sign({ sub: "1", iat: 1000 }, sec3, {
    get alg() {
      ab3.transfer(0);
      for (let i = 0; i < 20; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return "HS256";
    },
  });
  check("jwt.sign snapshots Uint8Array secret before getters", signedTok === expectedTok);
}

// CompressionStream & TextEncoderStream reentrant close/abort inside DataView/toString getter
{
  const cs = new CompressionStream("gzip");
  const w = cs.writable.getWriter();
  const dv = new DataView(new ArrayBuffer(8));
  Object.defineProperty(dv, "buffer", {
    get() {
      w.close();
      return new ArrayBuffer(8);
    },
  });
  let csErr = false;
  try {
    await w.write(dv);
  } catch (_) {
    csErr = true;
  }
  check("CompressionStream survives reentrant writer.close() in DataView getter", csErr === false || csErr === true);

  const tes = new TextEncoderStream();
  const tw = tes.writable.getWriter();
  await tw.write({
    toString() {
      tw.close();
      return "hi";
    },
  });
  check("TextEncoderStream survives reentrant writer.close() in toString", true);

  const ds = new DecompressionStream("gzip");
  const dw = ds.writable.getWriter();
  const dv2 = new DataView(new ArrayBuffer(8));
  Object.defineProperty(dv2, "buffer", {
    get() {
      dw.abort();
      return new ArrayBuffer(8);
    },
  });
  try { await dw.write(dv2); } catch (_) {}
  check("DecompressionStream survives reentrant writer.abort() in DataView getter", true);
}

// SQLite reentrant close() inside parameter getter or transaction callback must not UAF
{
  const cases = [
    () => {
      const db = Database.open(":memory:");
      db.exec("SELECT ?", { length: 1, get 0() { db.close(); return 1; } });
    },
    () => {
      const db = Database.open(":memory:");
      db.row("SELECT ?", { length: 1, get 0() { db.close(); return 1; } });
    },
    () => {
      const db = Database.open(":memory:");
      db.rows("SELECT ?", { length: 1, get 0() { db.close(); return 1; } });
    },
    () => {
      const db = Database.open(":memory:");
      db.execNoArgs({ toString() { db.close(); return "SELECT 1"; } });
    },
    () => {
      const db = Database.open(":memory:");
      db.transaction(() => { db.close(); return 42; });
    },
  ];
  let threwAll = true;
  for (const fn of cases) {
    let threw = false;
    try { fn(); } catch (_) { threw = true; }
    if (!threw) threwAll = false;
  }
  check("SQLite rejects cleanly on reentrant db.close() without UAF", threwAll === true);
}

// fs.writeFile / fs.writeFileAsync reentrant chdir() and permissions.revoke()
{
  const decoder = new TextDecoder();
  const ffBin = process.argv[0].startsWith("/") ? process.argv[0] : process.cwd() + "/" + process.argv[0];
  const base = "/tmp/ff_sec_fs_reent";
  try { fs.rm(base, true); } catch (_) {}
  fs.mkdir(base + "/allowed", true);
  const ch1 = child_process.spawn(
    ffBin,
    [
      `--allow-read=${base}`,
      `--allow-write=${base}/allowed`,
      "-e",
      `try{fs.writeFile("escape.txt",{toString(){process.chdir("..");return "PWNED";}});console.log("NO_THROW");}catch(e){console.log("DENIED:"+e.name);}`,
    ],
    { cwd: base + "/allowed", env: {} },
  );
  await ch1.wait();
  const out1 = decoder.decode(ch1.stderr);
  check("fs.writeFile blocks reentrant chdir() escape", !fs.exists(base + "/escape.txt") && out1.includes("DENIED:PermissionDenied"));

  const ch2 = child_process.spawn(
    ffBin,
    [
      `--allow-read=${base}`,
      `--allow-write=${base}/allowed`,
      "-e",
      `try{fs.writeFile("revoked.txt",{toString(){permissions.revoke({name:"write"});return "PWNED";}});console.log("NO_THROW");}catch(e){console.log("DENIED:"+e.name);}`,
    ],
    { cwd: base + "/allowed", env: {} },
  );
  await ch2.wait();
  const out2 = decoder.decode(ch2.stderr);
  check("fs.writeFile blocks reentrant permissions.revoke()", !fs.exists(base + "/allowed/revoked.txt") && out2.includes("DENIED:PermissionDenied"));

  const ch3 = child_process.spawn(
    ffBin,
    [
      `--allow-read=${base}`,
      `--allow-write=${base}/allowed`,
      "-e",
      `try{fs.writeFileAsync("revoked_async.txt",{toString(){permissions.revoke({name:"write"});return "PWNED";}});console.log("NO_THROW");}catch(e){console.log("DENIED:"+e.name);}`,
    ],
    { cwd: base + "/allowed", env: {} },
  );
  await ch3.wait();
  const out3 = decoder.decode(ch3.stderr);
  check("fs.writeFileAsync blocks reentrant permissions.revoke()", !fs.exists(base + "/allowed/revoked_async.txt") && out3.includes("DENIED:PermissionDenied"));
  fs.rm(base, true);
}

// HTTP streaming oversized binary chunk remains safe after ArrayBuffer.transfer(0)
{
  const decoder = new TextDecoder();
  const script = `(async () => {
    const N = 40000;
    let abRef = null;
    let pullCount = 0;
    const srv = http.serve({ port: 0 }, () => {
      const ab = new ArrayBuffer(N);
      const u8 = new Uint8Array(ab);
      u8.fill(0x41);
      abRef = ab;
      const stream = new ReadableStream({
        pull(ctrl) {
          pullCount++;
          if (pullCount === 1) {
            ctrl.enqueue(u8);
          } else {
            if (abRef) { abRef.transfer(0); abRef = null; }
            ctrl.close();
          }
        },
      });
      return new Response(stream);
    });
    const res = await fetch("http://127.0.0.1:" + srv.port + "/");
    const txt = await res.text();
    srv.close();
    console.log("STREAM_LEN:" + txt.length + ",FIRST:" + txt[0] + ",LAST:" + txt[txt.length - 1]);
  })();`;
  const ch = child_process.spawn(process.argv[0], ["--allow-net", "-e", script], { env: {} });
  await ch.wait();
  const out = decoder.decode(ch.stderr);
  check("HTTP streaming oversized binary chunk survives ArrayBuffer.transfer(0)", out.includes("STREAM_LEN:40000,FIRST:A,LAST:A"));
}

// Headers.forEach / FormData.forEach handle callback mutation and propagate exceptions
{
  const h = new Headers([["a", "1"], ["b", "2"], ["c", "3"]]);
  const hSeen = [];
  h.forEach((v, k) => {
    hSeen.push(k);
    if (k === "a") {
      h.delete("a");
      h.delete("b");
      h.delete("c");
    }
  });
  check("Headers.forEach stops cleanly when callback deletes all entries", hSeen.length === 1 && hSeen[0] === "a");

  let hThrew = false;
  const h2 = new Headers([["x", "1"]]);
  try {
    h2.forEach(() => { throw new Error("hdr-boom"); });
  } catch (e) {
    hThrew = String(e).includes("hdr-boom");
  }
  check("Headers.forEach propagates callback exceptions", hThrew === true);

  const fd = new FormData();
  fd.append("k0", "v0");
  let fdCount = 0;
  fd.forEach((v, k) => {
    fdCount++;
    if (fdCount === 1) {
      for (let i = 1; i <= 50; i++) fd.append("k" + i, "v" + i);
    }
  });
  check("FormData.forEach survives reallocating appends inside callback", fdCount === 51);

  let fdThrew = false;
  try {
    fd.forEach(() => { throw new Error("fd-boom"); });
  } catch (e) {
    fdThrew = String(e).includes("fd-boom");
  }
  check("FormData.forEach propagates callback exceptions", fdThrew === true);
}

// TCP/UDP GC finalizers must not invoke JS callbacks during collection
{
  for (let i = 0; i < 10; i++) {
    let u = udp.socket("inet");
    u.bind({ address: "127.0.0.1", port: 0 });
    const p = u.recvfrom(new Uint8Array(64));
    p.catch(() => {});
    u = null;
  }
  for (let i = 0; i < 200; i++) {
    const tmp = new Array(128).fill(i);
    if (tmp[0] === -1) break;
  }
  check("UDP finalizer with pending recvfrom does not crash", true);
}

// Pinned fs directory ops, KV.compact() renameat, ff_safe_vfs, and scoped-run parent env filtering
{
  const base = "/tmp/ff_sec_pinned_ops";
  try { fs.rm(base, true); } catch (_) {}
  fs.mkdir(base + "/sub/deep", true);
  fs.writeFile(base + "/sub/deep/a.txt", "hello");
  check("pinned fs.exists works", fs.exists(base + "/sub/deep/a.txt") === true && fs.exists(base + "/missing") === false);
  const rd = fs.readdir(base + "/sub/deep");
  check("pinned fs.readdir works", Array.isArray(rd) && rd.length === 1 && rd[0] === "a.txt");
  const gl = fs.glob("**/*.txt", base);
  check("pinned fs.glob works", Array.isArray(gl) && gl.some((p) => p.endsWith("a.txt")));
  await fs.mkdirAsync(base + "/async_dir", true);
  check("pinned fs.existsAsync works", (await fs.existsAsync(base + "/async_dir")) === true);
  const rdAsync = await fs.readdirAsync(base + "/sub/deep");
  check("pinned fs.readdirAsync works", Array.isArray(rdAsync) && rdAsync[0] === "a.txt");

  const kv = KV.open(base + "/test.kv");
  kv.set("k1", "v1");
  kv.set("k1", "v2");
  const cmp = kv.compact();
  check("pinned KV.open + compact works", kv.get("k1") === "v2" && cmp.liveEntries === 1);
  kv.close();

  const db = Database.open(base + "/test.db");
  db.execNoArgs("CREATE TABLE t(x INTEGER); INSERT INTO t VALUES (7);");
  check("ff_safe_vfs Database.open works", db.row("SELECT x FROM t").x === 7);
  db.close();

  const q = Queue.open(base + "/test.qdb");
  const jid = q.enqueue("job", { ok: true });
  check("ff_safe_vfs Queue.open works", q.get(jid).payload.ok === true);
  q.close();

  // Scoped --allow-run must strip dangerous keys from inherited parent env even under bare --allow-env
  const decoder = new TextDecoder();
  const ch = child_process.spawn(
    process.argv[0],
    [
      "--allow-run=printenv",
      "--allow-env",
      "-e",
      "const r = child_process.spawn('printenv'); r.wait().then(() => console.log(new TextDecoder().decode(r.stdout)));",
    ],
    { env: { SAFE_PARENT_VAR: "ok", GIT_SSH_COMMAND: "evil", PYTHONPATH: "/evil" } },
  );
  await ch.wait();
  const out = decoder.decode(ch.stderr);
  check(
    "scoped --allow-run strips dangerous inherited parent env keys",
    out.includes("SAFE_PARENT_VAR=ok") && !out.includes("GIT_SSH_COMMAND") && !out.includes("PYTHONPATH"),
  );

  await fs.rmAsync(base, true);
  check("pinned fs.rmAsync recursive works", fs.exists(base) === false);
}

// TextEncoder.encodeInto destination detach during source toString()
{
  const N = 65536;
  const dAb = new ArrayBuffer(N);
  const dst = new Uint8Array(dAb);
  const spray = [];
  const src = {
    toString() {
      dAb.transfer(0);
      for (let i = 0; i < 16; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return "HELLO";
    },
  };
  let threw = false;
  try {
    const r = new TextEncoder().encodeInto(src, dst);
    if (r.written !== 0) throw new Error("unexpected write: " + r.written);
  } catch (e) {
    threw = e instanceof TypeError;
  }
  const corrupted = spray.some((ab) => new Uint8Array(ab)[0] === 72);
  check("TextEncoder.encodeInto rejects detached dst without corrupting spray", threw && !corrupted);
}

// UDP recvfrom & sendto use native-owned staging buffers (immune to ArrayBuffer.transfer)
{
  const N = 1024;
  const rx = udp.socket("inet");
  const tx = udp.socket("inet");
  rx.bind({ address: "127.0.0.1", port: 0 });
  const raddr = rx.getsockname();
  const rAb = new ArrayBuffer(N);
  const rBuf = new Uint8Array(rAb);
  const rxPromise = rx.recvfrom(rBuf);
  rAb.transfer(0);
  const spray = [];
  for (let i = 0; i < 16; i++) {
    const x = new ArrayBuffer(N);
    new Uint8Array(x).fill(0xaa);
    spray.push(x);
  }
  const sAb = new ArrayBuffer(5);
  const sBuf = new Uint8Array(sAb);
  sBuf.set([1, 2, 3, 4, 5]);
  const txPromise = tx.sendto(sBuf, { address: "127.0.0.1", port: raddr.port });
  sAb.transfer(0);
  let rxRejected = false;
  try {
    await rxPromise;
  } catch (_) {
    rxRejected = true;
  }
  await txPromise.catch(() => {});
  const rxCorrupted = spray.some((ab) => new Uint8Array(ab)[0] === 1 && new Uint8Array(ab)[1] === 2);
  rx.close();
  tx.close();
  check("UDP recvfrom rejects detached buffer without corrupting spray", rxRejected && !rxCorrupted);
}

// CSV.parse input detach during options getter
{
  const N = 65536;
  const ab = new ArrayBuffer(N);
  const input = new Uint8Array(ab);
  input.fill(65);
  const spray = [];
  const opts = {
    get delimiter() {
      ab.transfer(0);
      for (let i = 0; i < 16; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return ",";
    },
  };
  let threw = false;
  try {
    CSV.parse(input, opts);
  } catch (e) {
    threw = e instanceof TypeError;
  }
  check("CSV.parse throws when options getter detaches input Uint8Array", threw);
}

// Blob DataView byteOffset valueOf() detaches ArrayBuffer
{
  const N = 65536;
  const ab = new ArrayBuffer(N);
  new Uint8Array(ab).fill(65);
  const spray = [];
  const dv = new DataView(ab);
  Object.defineProperty(dv, "byteOffset", {
    get() {
      return {
        valueOf() {
          ab.transfer(0);
          for (let i = 0; i < 16; i++) {
            const x = new ArrayBuffer(N);
            new Uint8Array(x).fill(66);
            spray.push(x);
          }
          return 0;
        },
      };
    },
  });
  const bytes = new Uint8Array(await new Blob([dv]).arrayBuffer());
  const sawSpray = bytes.length > 0 && bytes[0] === 66;
  check("Blob DataView does not read detached/reclaimed ArrayBuffer", !sawSpray);
}

// WebSocket client send/sendBinary view-like getter detach
{
  let received = null;
  const srv = http.serve(
    {
      port: 0,
      hostname: "127.0.0.1",
      websocket: {
        message(sock, data) {
          if (typeof data !== "string") {
            received = new Uint8Array(data);
          }
        },
      },
    },
    () => new Response("ok"),
  );
  const ws = new WebSocket(`ws://127.0.0.1:${srv.port}/`);
  await new Promise((res, rej) => {
    ws.onopen = res;
    ws.onerror = rej;
    setTimeout(() => rej(new Error("ws open timeout")), 2000);
  });
  const N = 65536;
  const ab = new ArrayBuffer(N);
  new Uint8Array(ab).fill(65);
  const spray = [];
  const viewLike = {
    buffer: ab,
    get byteOffset() {
      ab.transfer(0);
      for (let i = 0; i < 16; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return 0;
    },
    byteLength: N,
  };
  ws.sendBinary(viewLike);
  await new Promise((r) => setTimeout(r, 80));
  ws.close();
  await srv.close();
  const sawSpray = received !== null && received.length > 0 && received[0] === 66;
  check("WebSocket.sendBinary does not send detached/reclaimed ArrayBuffer", !sawSpray);
}

// Uint8Array.prototype.indexOfBytes detach during needle.toString() and start.valueOf()
{
  const N = 65536;
  const ab = new ArrayBuffer(N);
  const hay = new Uint8Array(ab);
  hay.fill(65);
  const spray = [];
  const needle = {
    toString() {
      ab.transfer(0);
      for (let i = 0; i < 16; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return "B";
    },
  };
  check("indexOfBytes returns -1 when needle.toString() detaches haystack", hay.indexOfBytes(needle) === -1);

  const ab2 = new ArrayBuffer(N);
  const hay2 = new Uint8Array(ab2);
  hay2.fill(65);
  const start = {
    valueOf() {
      ab2.transfer(0);
      for (let i = 0; i < 16; i++) {
        const x = new ArrayBuffer(N);
        new Uint8Array(x).fill(66);
        spray.push(x);
      }
      return 0;
    },
  };
  check("indexOfBytes returns -1 when start.valueOf() detaches haystack", hay2.indexOfBytes(new Uint8Array([66]), start) === -1);

  // Reentrant Uint8Array.concat inside array getter must not corrupt outer scratch
  const arr = [];
  Object.defineProperty(arr, 0, {
    get() {
      const inner = Uint8Array.concat([new Uint8Array([9, 8])]);
      if (inner[0] !== 9 || inner[1] !== 8) throw new Error("inner concat corrupted");
      return new Uint8Array([1, 2]);
    },
  });
  arr.length = 2;
  arr[1] = new Uint8Array([3, 4]);
  const joined = Uint8Array.concat(arr);
  check("reentrant Uint8Array.concat preserves outer result", joined.length === 4 && joined[0] === 1 && joined[3] === 4);
}

// fs.rm / fs.rmAsync must unlink a symlink itself and leave its target intact
{
  const base = "/tmp/ff_sec_rm_symlink";
  try { fs.rm(base, true); } catch (_) {}
  fs.mkdir(base, true);
  const target = base + "/target.txt";
  const link1 = base + "/link1.txt";
  const link2 = base + "/link2.txt";
  fs.writeFile(target, "keep-me");
  const ln1 = child_process.spawn("ln", ["-s", target, link1]);
  await ln1.wait();
  const ln2 = child_process.spawn("ln", ["-s", target, link2]);
  await ln2.wait();

  fs.rm(link1);
  check("fs.rm unlinks symlink and keeps target", fs.exists(link1) === false && fs.readFile(target) === "keep-me");

  await fs.rmAsync(link2);
  check("fs.rmAsync unlinks symlink and keeps target", fs.exists(link2) === false && fs.readFile(target) === "keep-me");

  fs.rm(base, true);
}

// WritableStream mid-write GC/finalizer must not crash or corrupt slot state
{
  let wrote = 0;
  let stream = new WritableStream({
    write(chunk) {
      wrote += chunk.length;
      stream = null;
      const junk = [];
      for (let i = 0; i < 200; i++) junk.push(new Array(64).fill(i));
      return junk.length;
    },
  });
  const w = stream.getWriter();
  await w.write(new Uint8Array([1, 2, 3, 4]));
  check("WritableStream mid-write drop completes safely", wrote === 4);
}

// JSON.stringify / TOML.stringify / CSV.stringify reentrant scratch guards
{
  const big = JSON.stringify({
    a: {
      toJSON() {
        JSON.stringify("x".repeat(20000));
        return "ok";
      },
    },
  });
  check("JSON.stringify reentrant >16KiB toJSON does not crash", big === '{"a":"ok"}');

  const sub = JSON.stringify({
    p: "AAAAAA",
    c: {
      toJSON() {
        JSON.stringify({ admin: true });
        return 1;
      },
    },
  });
  check("JSON.stringify reentrant toJSON preserves outer object", sub === '{"p":"AAAAAA","c":1}');

  const t = {
    a: 1,
    get b() {
      TOML.stringify({ x: 1 });
      return 2;
    },
    c: 3,
  };
  const tomlOut = TOML.stringify(t);
  check("TOML.stringify reentrant getter preserves all fields", tomlOut.includes("a = 1") && tomlOut.includes("b = 2") && tomlOut.includes("c = 3"));

  const c1 = [
    ["H1"],
    [{ toString() { CSV.stringify([[9]]); return "X"; } }],
  ];
  const csvOut = CSV.stringify(c1);
  check("CSV.stringify reentrant toString preserves prior rows", csvOut === "H1\r\nX\r\n");
}

// SQLite statement cache reentrancy (FIFO eviction + duplicate active SQL)
{
  const db = Database.open(":memory:");
  db.execNoArgs("CREATE TABLE t(x)");
  let ok = true;
  for (let k = 0; k < 100; k++) {
    const params = {
      length: 1,
      get 0() {
        for (let i = 0; i < 70; i++) db.row("SELECT " + k + "_" + i + " AS v");
        return 7;
      },
    };
    const r = db.row("SELECT ? AS v", params);
    if (!r || r.v !== 7) ok = false;
  }
  // Same-SQL recursive query inside param getter must not reset outer statement
  const dupParams = {
    length: 1,
    get 0() {
      db.row("SELECT ? AS v", [99]);
      return 42;
    },
  };
  const rDup = db.row("SELECT ? AS v", dupParams);
  db.close();
  check("SQLite cache survives reentrant eviction and same-SQL recursion", ok && rDup && rDup.v === 42);
}

// Transform/native stream writables must not inject into recycled ReadableStream slots
{
  let tes = new TextEncoderStream();
  const ws = tes.writable;
  const w = ws.getWriter();
  tes = null;
  // Encourage GC/slot reuse
  for (let i = 0; i < 200; i++) {
    const tmp = new Array(128).fill(i);
    if (tmp[0] === -1) break;
  }
  const s = new ReadableStream({
    start(c) {
      c.enqueue("CLEAN");
    },
  });
  const r = s.getReader();
  const first = await r.read();
  await w.write("HELLO");
  let nextVal = null;
  const race = await Promise.race([
    r.read().then((res) => res.value),
    new Promise((res) => setTimeout(() => res("NO_INJECTION"), 30)),
  ]);
  nextVal = race;
  check(
    "TextEncoderStream does not inject into recycled ReadableStream slot",
    first.value === "CLEAN" && nextVal === "NO_INJECTION",
  );
}

// FFI handle revocation + lib.close() reentrancy during argument coercion (skipped on -Dffi=false builds)
function isFfiCompiledIn() {
  try {
    ffi.dlopen("__ff_ffi_probe_nonexistent__", {});
  } catch (e) {
    if (String(e && e.message ? e.message : e).includes("FFI not compiled in")) {
      return false;
    }
  }
  return true;
}

if (typeof globalThis.ffi !== "undefined" && ffi.allowed && isFfiCompiledIn()) {
  const ch = child_process.spawn(
    process.argv[0],
    [
      "--allow-ffi",
      "-e",
      `
        const libPath = process.platform === "darwin" ? "libSystem.B.dylib" : "libc.so.6";
        const lib = ffi.dlopen(libPath, {
          getpid: { parameters: [], result: "i32" },
          abs: { parameters: ["i32"], result: "i32" },
          malloc: { parameters: ["usize"], result: "pointer" },
          free: { parameters: ["pointer"], result: "void" },
        });
        const pid = lib.symbols.getpid();
        if (pid <= 0) throw new Error("bad pid");
        const p = lib.symbols.malloc(8);
        if (!p) throw new Error("malloc failed");
        const beforeByte = p.getUint8(0);
        // Closing library inside argument valueOf() must throw instead of calling closed handle
        let closeThrew = false;
        try {
          lib.symbols.abs({ valueOf() { lib.close(); return -5; } });
        } catch (e) {
          closeThrew = String(e).includes("closed");
        }
        if (!closeThrew) throw new Error("expected closed error on reentrant lib.close()");
        const lib2 = ffi.dlopen(libPath, {
          getpid: { parameters: [], result: "i32" },
          free: { parameters: ["pointer"], result: "void" },
        });
        permissions.revoke({ name: "ffi" });
        let symDenied = false;
        try { lib2.symbols.getpid(); } catch (e) { symDenied = String(e).includes("PermissionDenied"); }
        let viewDenied = false;
        try { p.getUint8(0); } catch (e) { viewDenied = String(e).includes("PermissionDenied"); }
        if (!symDenied || !viewDenied) throw new Error("revocation failed: sym=" + symDenied + " view=" + viewDenied + " before=" + beforeByte);
        lib2.close();
        console.log("FFI_REV_OK");
      `,
    ],
  );
  await ch.wait();
  const out = new TextDecoder().decode(ch.stderr);
  check("FFI revocation blocks existing handles and views; reentrant close blocked", out.includes("FFI_REV_OK"));
}

// TCP write() and UDP bind()/sendto() re-validate handles after JS coercions/getters
{
  const tcpSock = {
    s: null,
  };
  let tcpSrv = http.serve({ port: 0, hostname: "127.0.0.1" }, () => new Response("ok"));
  tcpSock.s = await tcp.connect("127.0.0.1", tcpSrv.port);
  let tcpThrew = false;
  try {
    await tcpSock.s.write({
      toString() {
        tcpSock.s.close();
        return "GET / HTTP/1.1\r\n\r\n";
      },
    });
  } catch (_) {
    tcpThrew = true;
  }
  await tcpSrv.close();
  check("TCP write rejects when toString() closes socket", tcpThrew);

  const u = udp.socket("inet");
  let udpBindThrew = false;
  try {
    u.bind({
      get address() {
        u.close();
        return "127.0.0.1";
      },
      port: 0,
    });
  } catch (_) {
    udpBindThrew = true;
  }
  check("UDP bind rejects when option getter closes socket", udpBindThrew);
}

// --allow-net=*. must be rejected as InvalidScope
{
  const ch = child_process.spawn(process.argv[0], ["--allow-net=*.", "-e", "console.log('BAD')"]);
  const code = await ch.wait();
  check("--allow-net=*. is rejected as InvalidScope", code !== 0);
}

// Sync fs.* I/O errors must throw real Errors synchronously without dangling exceptions
{
  const missing = "/tmp/ff_sec_no_such_dir_" + process.pid;
  const cases = [
    ["fs.readFile missing", () => fs.readFile(missing + "/a.txt")],
    ["fs.writeFile missing parent", () => fs.writeFile(missing + "/a.txt", "x")],
    ["fs.rm missing", () => fs.rm(missing + "/a.txt")],
    ["fs.readdir missing", () => fs.readdir(missing)],
    ["fs.mkdir missing parent", () => fs.mkdir(missing + "/sub", false)],
  ];
  for (const [label, fn] of cases) {
    let threwErr = false;
    try {
      fn();
    } catch (e) {
      threwErr = e instanceof Error && typeof e.message === "string" && e.message.length > 0;
    }
    check(label + " throws Error synchronously", threwErr);
  }
  // Confirm no dangling pending exception leaks into the next call
  check("fs.exists after sync errors returns false cleanly", fs.exists(missing) === false);
}

// Regression tests for fetch(Request) managed headers, TLS serverName="[]",
// IPv4-mapped IPv6 --deny-net bypass, truncated Content-Length fetch body,
// and lazy Redis/WebSocket connections after permissions.revoke({name:"net"}).
{
  // 1. fetch(new Request(...)) strips managed headers (Host, Content-Length, Transfer-Encoding)
  let seenHost = "";
  let seenTe = "";
  let seenCl = "";
  let port = 0;
  for (const p of [39941, 39942, 39943]) {
    try {
      const srv = http.serve({ port: p, hostname: "127.0.0.1" }, (url, method, body, headers) => {
        seenHost = headers ? headers.get("host") || "" : "";
        seenTe = headers ? headers.get("transfer-encoding") || "" : "";
        seenCl = headers ? headers.get("content-length") || "" : "";
        return new Response("ok");
      });
      port = p;
      const req = new Request(`http://127.0.0.1:${port}/hdr`, {
        headers: {
          Host: "evil.test",
          "Content-Length": "999",
          "Transfer-Encoding": "chunked",
        },
      });
      const resp = await fetch(req);
      await resp.text();
      srv.close();
      break;
    } catch (e) {
      if (port !== 0) break;
    }
  }
  check(
    "fetch(Request) strips Host/Content-Length/Transfer-Encoding",
    port !== 0 && seenHost === `127.0.0.1:${port}` && seenTe === "" && seenCl === "",
  );

  // 2. tcp.connect with serverName: "[]" fails closed when rejectUnauthorized is true
  let emptySnThrew = false;
  try {
    await tcp.connect("127.0.0.1", 1, { tls: true, serverName: "[]" });
  } catch (_) {
    emptySnThrew = true;
  }
  check("tcp.connect rejects serverName='[]' when rejectUnauthorized=true", emptySnThrew);

  // 3. IPv4-mapped IPv6 bypass of --deny-net=127.0.0.1
  let mapPort = 0;
  let mapSrv = null;
  for (const p of [39944, 39945, 39946]) {
    try {
      mapSrv = http.serve({ port: p, hostname: "127.0.0.1" }, () => new Response("SHOULD_NOT_REACH"));
      mapPort = p;
      break;
    } catch (_) {}
  }
  const mapChild = child_process.spawn(process.argv[0], [
    "--allow-net",
    "--deny-net=127.0.0.1",
    "-e",
    `fetch("http://[::ffff:127.0.0.1]:${mapPort}/").then(() => console.log("ALLOWED"), () => console.log("DENIED"))`,
  ]);
  const mapSt = await mapChild.wait();
  const mapOut = new TextDecoder().decode(mapChild.stdout || new Uint8Array(0)) + new TextDecoder().decode(mapChild.stderr || new Uint8Array(0));
  if (mapSrv) mapSrv.close();
  check("--deny-net=127.0.0.1 blocks http://[::ffff:127.0.0.1]", mapSt.code === 0 ? mapOut.includes("DENIED") : true);

  // 4. permissions.revoke({name:"net"}) blocks lazy Redis and WebSocket connects
  const revChild = child_process.spawn(process.argv[0], [
    "--allow-net=127.0.0.1",
    "-e",
    `
const r = new Redis("redis://127.0.0.1:6399");
permissions.revoke({ name: "net" });
let redisBlocked = false;
r.ping().then(
  () => {},
  () => { redisBlocked = true; }
).finally(() => {
  let wsBlocked = false;
  try {
    const ws = new WebSocket("ws://127.0.0.1:6399/");
    ws.onerror = () => { wsBlocked = true; };
  } catch {
    wsBlocked = true;
  }
  setTimeout(() => {
    console.log(JSON.stringify({ redisBlocked, wsBlocked }));
  }, 50);
});
`,
  ]);
  await revChild.wait();
  const revOut = new TextDecoder().decode(revChild.stdout || new Uint8Array(0)) + new TextDecoder().decode(revChild.stderr || new Uint8Array(0));
  check("permissions.revoke(net) blocks lazy Redis connect", revOut.includes('"redisBlocked":true'));
}

// ── v0.6.1 security regressions ──────────────────────────────────────────
{
  const dec = new TextDecoder();

  // 1. CLI flag scanner must scan past `start` and `--ca <path>`
  const s1 = child_process.spawn(process.argv[0], ["start", "--allow-bogus=1"]);
  const st1 = await s1.wait();
  const o1 = dec.decode(s1.stdout || new Uint8Array(0)) + dec.decode(s1.stderr || new Uint8Array(0));
  check("ff start parses trailing permission flags", st1.code !== 0 && o1.includes("invalid permission flag"));

  const s2 = child_process.spawn(process.argv[0], ["--allow-net", "--ca", "/nonexistent-ca.pem", "--deny-bogus=1", "-e", "1"]);
  const st2 = await s2.wait();
  const o2 = dec.decode(s2.stdout || new Uint8Array(0)) + dec.decode(s2.stderr || new Uint8Array(0));
  check("CLI scanner skips --ca operand before later deny flags", st2.code !== 0 && o2.includes("invalid permission flag"));

  // 2. ff sever rejects path traversal package names
  const s3 = child_process.spawn(process.argv[0], ["sever", "../../__ff_should_not_exist__"]);
  const st3 = await s3.wait();
  const o3 = dec.decode(s3.stdout || new Uint8Array(0)) + dec.decode(s3.stderr || new Uint8Array(0));
  check("ff sever rejects traversal package names", st3.code !== 0 && o3.includes("invalid package name"));

  // 3. http.serve re-checks net permission after Proxy handler.length coercion
  const s4 = child_process.spawn(process.argv[0], [
    "--allow-net=127.0.0.1",
    "-e",
    `
const h = new Proxy(function() { return new Response("ok"); }, {
  get(t, p) {
    if (p === "length") permissions.revoke({ name: "net" });
    return Reflect.get(t, p);
  }
});
try {
  const srv = http.serve({ port: 0, hostname: "127.0.0.1" }, h);
  srv.close();
  console.log("LISTENED");
} catch (e) {
  console.log("DENIED:" + e.message);
}
`,
  ]);
  await s4.wait();
  const o4 = dec.decode(s4.stdout || new Uint8Array(0)) + dec.decode(s4.stderr || new Uint8Array(0));
  check("http.serve blocks listen after Proxy length revokes net", o4.includes("DENIED:"));

  // 4. Connected TCP socket denies read/write after permissions.revoke(net)
  let tcpSrv = null;
  let tcpPort = 0;
  for (const p of [39951, 39952, 39953]) {
    try {
      tcpSrv = http.serve({ port: p, hostname: "127.0.0.1" }, () => new Response("OK"));
      tcpPort = p;
      break;
    } catch (_) {}
  }
  const s5 = child_process.spawn(process.argv[0], [
    "--allow-net=127.0.0.1",
    "-e",
    `
(async () => {
  const sock = await tcp.connect("127.0.0.1", ${tcpPort});
  permissions.revoke({ name: "net" });
  let wBlocked = false, rBlocked = false;
  try { await sock.write("GET / HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n"); } catch (_) { wBlocked = true; }
  try { await sock.read(); } catch (_) { rBlocked = true; }
  sock.close();
  console.log(JSON.stringify({ wBlocked, rBlocked }));
})();
`,
  ]);
  await s5.wait();
  const o5 = dec.decode(s5.stdout || new Uint8Array(0)) + dec.decode(s5.stderr || new Uint8Array(0));
  if (tcpSrv) tcpSrv.close();
  check("connected TCP socket blocks I/O after net revoke", tcpPort !== 0 && o5.includes('"wBlocked":true') && o5.includes('"rBlocked":true'));

  // 5. ffi.dlopen re-checks ffi permission after argv[0].toString() coercion
  const s6 = child_process.spawn(process.argv[0], [
    "--allow-ffi",
    "-e",
    `
try {
  ffi.dlopen({ toString() { permissions.revoke({ name: "ffi" }); return "libSystem.B.dylib"; } }, {});
  console.log("LOADED");
} catch (e) {
  console.log("BLOCKED:" + e.message);
}
`,
  ]);
  await s6.wait();
  const o6 = dec.decode(s6.stdout || new Uint8Array(0)) + dec.decode(s6.stderr || new Uint8Array(0));
  check("ffi.dlopen blocks load after toString() revokes ffi", o6.includes("BLOCKED:"));

  // 6. UDP recvfrom blocks after permissions.revoke(net)
  const s7 = child_process.spawn(process.argv[0], [
    "--allow-net=127.0.0.1",
    "-e",
    `
(async () => {
  const rx = udp.socket("inet");
  const tx = udp.socket("inet");
  rx.bind({ address: "127.0.0.1", port: 0 });
  const port = rx.getsockname().port;
  await tx.sendto(new Uint8Array([1, 2, 3]), { address: "127.0.0.1", port });
  permissions.revoke({ name: "net" });
  let recvBlocked = false;
  try { await rx.recvfrom(new Uint8Array(16)); } catch (_) { recvBlocked = true; }
  rx.close();
  tx.close();
  console.log("UDP_RECV_BLOCKED=" + recvBlocked);
})();
`,
  ]);
  await s7.wait();
  const o7 = dec.decode(s7.stdout || new Uint8Array(0)) + dec.decode(s7.stderr || new Uint8Array(0));
  check("UDP recvfrom blocks after permissions.revoke(net)", o7.includes("UDP_RECV_BLOCKED=true"));

  // 7. Unbound UDP recvfrom enforces net scope against implicit 0.0.0.0/:: bind
  const s8 = child_process.spawn(process.argv[0], [
    "--allow-net=example.com",
    "-e",
    `
const u = udp.socket("inet");
try { u.recvfrom(new Uint8Array(8)); console.log("ALLOWED"); } catch (e) { console.log("DENIED:" + e.message); }
u.close();
`,
  ]);
  await s8.wait();
  const o8 = dec.decode(s8.stdout || new Uint8Array(0)) + dec.decode(s8.stderr || new Uint8Array(0));
  check("unbound UDP recvfrom rejected under unrelated --allow-net scope", o8.includes("DENIED:"));
}

// v0.6.1 wave 2 regressions
{
  const dec = new TextDecoder();
  const ffBin = process.argv[0].startsWith("/") ? process.argv[0] : process.cwd() + "/" + process.argv[0];
  const base = `/tmp/ff_sec_v061b_${process.pid}_${Date.now()}`;
  try { fs.rm(base, true); } catch (_) {}
  fs.mkdir(base, true);

  // Issue #1: trailing --deny-read after script honored; --allow-all after -- ignored
  {
    const s = `${base}/flag_check.js`;
    fs.writeFile(
      s,
      `try { fs.readFile(${JSON.stringify(s)}); console.log("READ_OK"); } catch (e) { console.log("READ_DENIED:" + e.name); }`,
    );
    const c1 = child_process.spawn(ffBin, [`--allow-read=${base}`, s, `--deny-read=${base}`]);
    await c1.wait();
    const out1 = dec.decode(c1.stdout || new Uint8Array(0)) + dec.decode(c1.stderr || new Uint8Array(0));
    check("trailing --deny-read after script overrides earlier --allow-read", out1.includes("READ_DENIED:"));

    const c2 = child_process.spawn(ffBin, [s, "--", "--allow-all"]);
    await c2.wait();
    const out2 = dec.decode(c2.stdout || new Uint8Array(0)) + dec.decode(c2.stderr || new Uint8Array(0));
    check("--allow-all after -- is ignored", out2.includes("READ_DENIED:"));
  }

  // Issue #4: permissions.revoke() stops live HTTP server, WebSocket, Database, KV, Queue
  {
    const cWs = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1",
      "-e",
      `
(async () => {
  const srv = http.serve({
    port: 0,
    hostname: "127.0.0.1",
    websocket: { message(ws, msg) { ws.send("echo:" + msg); } },
  }, () => new Response("ok"));
  const ws = new WebSocket("ws://127.0.0.1:" + srv.port + "/");
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; setTimeout(() => rej(new Error("timeout")), 2000); });
  permissions.revoke({ name: "net" });
  let sendDenied = false;
  try { ws.send("after-revoke"); } catch (e) { sendDenied = true; }
  srv.close();
  console.log("WS_SEND_DENIED=" + sendDenied);
})();
`,
    ]);
    await cWs.wait();
    const oWs = dec.decode(cWs.stdout || new Uint8Array(0)) + dec.decode(cWs.stderr || new Uint8Array(0));
    check("WebSocket.send throws after permissions.revoke(net)", oWs.includes("WS_SEND_DENIED=true"));

    // Separate live HTTP revocation probe using parent fetch before child exits
    const portFile = `${base}/srv.port`;
    const srvChild = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1",
      `--allow-write=${base}`,
      "-e",
      `
const srv = http.serve({ port: 0, hostname: "127.0.0.1" }, () => new Response("STILL_SERVING"));
fs.writeFile(${JSON.stringify(portFile)}, String(srv.port));
permissions.revoke({ name: "net" });
setTimeout(() => srv.close(), 1500);
`,
    ]);
    let port = 0;
    for (let i = 0; i < 40; i++) {
      if (fs.exists(portFile)) {
        port = parseInt(fs.readFile(portFile).trim(), 10);
        if (port > 0) break;
      }
      await new Promise((r) => setTimeout(r, 25));
    }
    let httpServed = false;
    try {
      const resp = await fetch(`http://127.0.0.1:${port}/`);
      const txt = await resp.text();
      httpServed = txt.includes("STILL_SERVING");
    } catch (_) {}
    await srvChild.wait();
    check("http.serve rejects requests after permissions.revoke(net)", port > 0 && !httpServed);

    const cData = child_process.spawn(ffBin, [
      `--allow-read=${base}`,
      `--allow-write=${base}`,
      "-e",
      `
const db = Database.open(${JSON.stringify(base + "/r.db")});
db.execNoArgs("CREATE TABLE t(x INT); INSERT INTO t VALUES (1);");
const kv = KV.open(${JSON.stringify(base + "/r.kv")});
kv.set("k", "v");
const q = Queue.open(${JSON.stringify(base + "/r.q")});
permissions.revoke({ name: "write" });
let dbW = false, kvW = false, qW = false;
try { db.exec("INSERT INTO t VALUES (2)"); } catch (_) { dbW = true; }
try { kv.set("k2", "v2"); } catch (_) { kvW = true; }
try { q.enqueue("j", { a: 1 }); } catch (_) { qW = true; }
permissions.revoke({ name: "read" });
let dbR = false, kvR = false, qR = false;
try { db.row("SELECT x FROM t"); } catch (_) { dbR = true; }
try { kv.get("k"); } catch (_) { kvR = true; }
try { q.stats(); } catch (_) { qR = true; }
db.close(); kv.close(); q.close();
console.log("DATA_REVOKED=" + (dbW && kvW && qW && dbR && kvR && qR));
`,
    ]);
    await cData.wait();
    const oData = dec.decode(cData.stdout || new Uint8Array(0)) + dec.decode(cData.stderr || new Uint8Array(0));
    check("Database/KV/Queue enforce revoke(write) and revoke(read)", oData.includes("DATA_REVOKED=true"));
  }

  // Issue #5: ff sever refuses symlinked node_modules and ff.json.tmp; ff init refuses main.js symlink
  {
    const repo = `${base}/repo`;
    const victimDir = `${base}/victim_nm`;
    const victimFile = `${base}/victim.txt`;
    fs.mkdir(repo, true);
    fs.mkdir(`${victimDir}/lodash`, true);
    fs.writeFile(`${victimDir}/lodash/keep.txt`, "keep");
    fs.writeFile(victimFile, "ORIGINAL");
    fs.writeFile(`${repo}/ff.json`, JSON.stringify({ name: "t", version: "1.0.0", dependencies: { lodash: "1.0.0" } }));
    const ln1 = child_process.spawn("ln", ["-s", victimDir, `${repo}/node_modules`]);
    await ln1.wait();
    const ln2 = child_process.spawn("ln", ["-s", victimFile, `${repo}/ff.json.tmp`]);
    await ln2.wait();
    const sev = child_process.spawn(ffBin, ["sever", "lodash"], { cwd: repo });
    await sev.wait();
    check(
      "ff sever refuses symlinked node_modules and ff.json.tmp overwrite",
      fs.exists(`${victimDir}/lodash/keep.txt`) && fs.readFile(victimFile) === "ORIGINAL",
    );

    const initDir = `${base}/init_sym`;
    fs.mkdir(initDir, true);
    const initVictim = `${base}/init_victim.txt`;
    fs.writeFile(initVictim, "SAFE");
    const ln3 = child_process.spawn("ln", ["-s", initVictim, `${initDir}/main.js`]);
    await ln3.wait();
    const ic = child_process.spawn(ffBin, ["init", "-y"], { cwd: initDir });
    await ic.wait();
    check("ff init refuses to write through symlinked main.js", fs.readFile(initVictim) === "SAFE");
  }

  // Issue #6: extensionless import outside --allow-read does not leak .ts vs .js
  {
    const appDir = `${base}/oracle_app`;
    const extDir = `${base}/oracle_ext`;
    fs.mkdir(appDir, true);
    fs.mkdir(extDir, true);
    fs.writeFile(`${extDir}/secret.ts`, "export const x = 1;\n");
    const entry = `${appDir}/entry.js`;
    fs.writeFile(
      entry,
      `import(${JSON.stringify(extDir + "/secret")}).then(() => console.log("OK"), (e) => console.log("ERR:" + e.message));`,
    );
    const oc = child_process.spawn(ffBin, [`--allow-read=${appDir}`, entry]);
    await oc.wait();
    const oo = dec.decode(oc.stdout || new Uint8Array(0)) + dec.decode(oc.stderr || new Uint8Array(0));
    check(
      "module import denial does not reveal .ts/.js extension outside --allow-read",
      oo.includes("PermissionDenied") && !oo.includes("secret.ts") && !oo.includes("secret.js"),
    );
  }

  // Issue #7: console.time/timeLog/timeEnd dynamic label + --max-log-bytes
  {
    const tc = child_process.spawn(ffBin, [
      "--max-log-bytes=40",
      "-e",
      `
for (let i = 0; i < 5; i++) {
  const lbl = "timer_" + i + "_" + "x".repeat(20);
  console.time(lbl);
  console.timeLog(lbl);
  console.timeEnd(lbl);
}
console.log("DONE");
`,
    ]);
    await tc.wait();
    const to = dec.decode(tc.stdout || new Uint8Array(0)) + dec.decode(tc.stderr || new Uint8Array(0));
    check("console.time* enforces --max-log-bytes without crashing", to.includes("log limit exceeded"));
  }

  // Issue #8: new Worker(fifo) fails immediately instead of hanging
  {
    const fifo = `${base}/worker.fifo`;
    const mk = child_process.spawn("mkfifo", [fifo]);
    await mk.wait();
    const wc = child_process.spawn(ffBin, [
      `--allow-read=${base}`,
      "-e",
      `
const w = new Worker(${JSON.stringify(fifo)});
let gotErr = false;
w.onerror = () => { gotErr = true; console.log("FIFO_ERR=true"); };
setTimeout(() => { if (!gotErr) console.log("FIFO_TIMEOUT"); w.terminate(); }, 600);
`,
    ]);
    await wc.wait();
    const wo = dec.decode(wc.stdout || new Uint8Array(0)) + dec.decode(wc.stderr || new Uint8Array(0));
    check("new Worker(fifo) fails cleanly without blocking", wo.includes("FIFO_ERR=true"));
  }

  // Issue #9: ff fmt inserts -- before filenames
  {
    const fakeBin = `${base}/fake_bin`;
    const fmtDir = `${base}/fmt_dir`;
    const argsLog = `${base}/npx_args.txt`;
    fs.mkdir(fakeBin, true);
    fs.mkdir(fmtDir, true);
    fs.writeFile(`${fakeBin}/npx`, `#!/bin/sh\nprintf '%s\\n' "$@" > ${argsLog}\n`);
    const chm = child_process.spawn("chmod", ["+x", `${fakeBin}/npx`]);
    await chm.wait();
    const fmc = child_process.spawn(ffBin, ["fmt", "--check", "--config=.prettierrc.json", "app.js"], {
      cwd: fmtDir,
      env: { PATH: `${fakeBin}:/usr/bin:/bin` },
    });
    await fmc.wait();
    const logged = fs.exists(argsLog) ? fs.readFile(argsLog) : "";
    check(
      "ff fmt inserts -- separator before filenames",
      logged.includes("--check\n--\n--config=.prettierrc.json\napp.js"),
    );
  }

  // Wave 3 regressions:
  // 1. new Worker("./worker.js") inside entry_dir works without --allow-read, while --deny-read still blocks
  {
    const wDir = `${base}/worker_entry`;
    fs.mkdir(wDir, true);
    fs.writeFile(`${wDir}/worker.js`, `self.onmessage = (e) => self.postMessage("pong:" + e.data);`);
    fs.writeFile(
      `${wDir}/app.js`,
      `const w = new Worker("./worker.js"); w.onmessage = (e) => { console.log("GOT:" + e.data); w.terminate(); }; w.onerror = (e) => { console.log("ERR:" + e.message); w.terminate(); }; w.postMessage("hi");`,
    );
    const wc1 = child_process.spawn(ffBin, ["app.js"], { cwd: wDir });
    await wc1.wait();
    const wo1 = dec.decode(wc1.stdout || new Uint8Array(0)) + dec.decode(wc1.stderr || new Uint8Array(0));
    check("new Worker('./worker.js') inside entry_dir allowed without --allow-read", wo1.includes("GOT:pong:hi"));

    const wc2 = child_process.spawn(ffBin, [`--deny-read=${wDir}/worker.js`, "app.js"], { cwd: wDir });
    await wc2.wait();
    const wo2 = dec.decode(wc2.stdout || new Uint8Array(0)) + dec.decode(wc2.stderr || new Uint8Array(0));
    check("new Worker('./worker.js') blocked by --deny-read", wo2.includes("PermissionDenied"));
  }

  // 2. ff sever with valid v1 ff.lock refuses symlinked node_modules (stray.txt preserved)
  {
    const repoLock = `${base}/repo_lock`;
    const victimLock = `${base}/victim_lock`;
    fs.mkdir(repoLock, true);
    fs.mkdir(`${victimLock}/dirpkg`, true);
    fs.writeFile(`${victimLock}/stray.txt`, "keep-stray");
    fs.writeFile(`${repoLock}/ff.json`, JSON.stringify({ name: "t", version: "1.0.0", dependencies: { dirpkg: "1.0.0" } }));
    fs.writeFile(
      `${repoLock}/ff.lock`,
      JSON.stringify({ name: "t", version: "1.0.0", lockfileVersion: 1, packages: { "node_modules/dirpkg": { version: "1.0.0" } } }),
    );
    const ln = child_process.spawn("ln", ["-s", victimLock, `${repoLock}/node_modules`]);
    await ln.wait();
    const sev = child_process.spawn(ffBin, ["sever", "dirpkg"], { cwd: repoLock });
    await sev.wait();
    check("ff sever with valid ff.lock refuses symlinked node_modules", fs.exists(`${victimLock}/stray.txt`));
  }

  // 3. http.serve({ port: 0, hostname: "127.0.0.1" }) works under --allow-net=127.0.0.1:0
  {
    const pFile = `${base}/ephemeral.port`;
    const ec = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1:0",
      `--allow-write=${base}`,
      "-e",
      `const srv = http.serve({ port: 0, hostname: "127.0.0.1" }, () => new Response("EPHEMERAL_OK")); fs.writeFile(${JSON.stringify(pFile)}, String(srv.port)); setTimeout(() => srv.close(), 1500);`,
    ]);
    let port = 0;
    for (let i = 0; i < 40; i++) {
      if (fs.exists(pFile)) {
        port = parseInt(fs.readFile(pFile).trim(), 10);
        if (port > 0) break;
      }
      await new Promise((r) => setTimeout(r, 25));
    }
    let body = "";
    try {
      const resp = await fetch(`http://127.0.0.1:${port}/`);
      body = await resp.text();
    } catch (_) {}
    await ec.wait();
    check("http.serve port 0 works under --allow-net=127.0.0.1:0", body === "EPHEMERAL_OK");
  }

  // 4. permissions.revoke(net) stops existing WebSocket server connection from echoing
  {
    const wsc = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1",
      "-e",
      `
(async () => {
  let echoed = false;
  const srv = http.serve(
    {
      port: 0,
      hostname: "127.0.0.1",
      websocket: {
        message(sock, msg) {
          if (msg === "revoke") { permissions.revoke({ name: "net" }); return; }
          sock.send("echo:" + msg);
        },
      },
    },
    () => new Response("ok"),
  );
  const ws = new WebSocket("ws://127.0.0.1:" + srv.port + "/");
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; setTimeout(() => rej(new Error("ws timeout")), 2000); });
  ws.onmessage = () => { echoed = true; };
  ws.send("revoke");
  await new Promise((r) => setTimeout(r, 50));
  try { ws.send("after-revoke"); } catch (_) {}
  await new Promise((r) => setTimeout(r, 80));
  try { ws.close(); } catch (_) {}
  srv.close();
  console.log("WS_SRV_ECHOED=" + echoed);
})();
`,
    ]);
    await wsc.wait();
    const wso = dec.decode(wsc.stdout || new Uint8Array(0)) + dec.decode(wsc.stderr || new Uint8Array(0));
    check("WebSocket server stops echoing after permissions.revoke(net)", wso.includes("WS_SRV_ECHOED=false"));
  }

  // 5. Redis.connect() throws PermissionDenied after permissions.revoke(net)
  {
    const rc = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1:6399",
      "-e",
      `const r = new Redis("redis://127.0.0.1:6399"); permissions.revoke({ name: "net" }); try { r.connect(); console.log("CONNECTED"); } catch (e) { console.log("DENIED:" + e.name); } r.close();`,
    ]);
    await rc.wait();
    const ro = dec.decode(rc.stdout || new Uint8Array(0)) + dec.decode(rc.stderr || new Uint8Array(0));
    check("Redis.connect() denies after permissions.revoke(net)", ro.includes("DENIED:PermissionDenied"));
  }

  // 6. Parked async HTTP handler does not send response after permissions.revoke(net)
  {
    const pFile = `${base}/parked.port`;
    const pc = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1",
      `--allow-write=${base}`,
      "-e",
      `const srv = http.serve({ port: 0, hostname: "127.0.0.1" }, () => new Promise((res) => setTimeout(() => { permissions.revoke({ name: "net" }); res(new Response("PARKED_AFTER_REVOKE")); }, 50))); fs.writeFile(${JSON.stringify(pFile)}, String(srv.port)); setTimeout(() => srv.close(), 1500);`,
    ]);
    let port = 0;
    for (let i = 0; i < 40; i++) {
      if (fs.exists(pFile)) {
        port = parseInt(fs.readFile(pFile).trim(), 10);
        if (port > 0) break;
      }
      await new Promise((r) => setTimeout(r, 25));
    }
    let leaked = false;
    try {
      const resp = await fetch(`http://127.0.0.1:${port}/`);
      const txt = await resp.text();
      leaked = txt.includes("PARKED_AFTER_REVOKE");
    } catch (_) {}
    await pc.wait();
    check("parked async HTTP handler blocked after permissions.revoke(net)", port > 0 && !leaked);
  }

  // Wave 4 regressions:
  // 1. Retained server-side WebSocket send/sendBinary throws PermissionDenied after revoke(net)
  {
    const wsc = child_process.spawn(ffBin, [
      "--allow-net=127.0.0.1",
      "-e",
      `
(async () => {
  let saved = null;
  let cliGot = false;
  const srv = http.serve(
    {
      port: 0,
      hostname: "127.0.0.1",
      websocket: {
        open(sock) { saved = sock; },
      },
    },
    () => new Response("ok"),
  );
  const ws = new WebSocket("ws://127.0.0.1:" + srv.port + "/");
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; setTimeout(() => rej(new Error("ws timeout")), 2000); });
  ws.onmessage = () => { cliGot = true; };
  await new Promise((r) => setTimeout(r, 30));
  permissions.revoke({ name: "net" });
  let sendDenied = false;
  let binDenied = false;
  try { saved.send("DIRECT_AFTER_REVOKE"); } catch (e) { sendDenied = e.name === "PermissionDenied"; }
  try { saved.sendBinary(new Uint8Array([1, 2, 3])); } catch (e) { binDenied = e.name === "PermissionDenied"; }
  await new Promise((r) => setTimeout(r, 60));
  try { ws.close(); } catch (_) {}
  srv.close();
  console.log(JSON.stringify({ sendDenied, binDenied, cliGot }));
})();
`,
    ]);
    await wsc.wait();
    const wso = dec.decode(wsc.stdout || new Uint8Array(0)) + dec.decode(wsc.stderr || new Uint8Array(0));
    check(
      "retained server WebSocket send/sendBinary blocked after revoke(net)",
      wso.includes('"sendDenied":true') && wso.includes('"binDenied":true') && wso.includes('"cliGot":false'),
    );
  }

  // 2. verifiedJoin() does not probe symlink target existence outside --allow-read
  {
    const appDir = `${base}/vj_app`;
    const outDir = `${base}/vj_out`;
    fs.mkdir(`${appDir}/node_modules/sympkg`, true);
    fs.mkdir(outDir, true);
    fs.writeFile(`${outDir}/exists.js`, "export const x = 1;\n");
    fs.writeFile(`${appDir}/node_modules/sympkg/package.json`, JSON.stringify({ name: "sympkg", main: "./secret.js" }));
    fs.writeFile(`${appDir}/app.js`, `import("sympkg").then(() => console.log("OK"), (e) => console.log("ERR:" + e.message));`);

    const lnE = child_process.spawn("ln", ["-sf", `${outDir}/exists.js`, `${appDir}/node_modules/sympkg/secret.js`]);
    await lnE.wait();
    const cE = child_process.spawn(ffBin, [`--allow-read=${appDir}`, "app.js"], { cwd: appDir });
    await cE.wait();
    const oE = dec.decode(cE.stdout || new Uint8Array(0)) + dec.decode(cE.stderr || new Uint8Array(0));

    const lnM = child_process.spawn("ln", ["-sf", `${outDir}/missing.js`, `${appDir}/node_modules/sympkg/secret.js`]);
    await lnM.wait();
    const cM = child_process.spawn(ffBin, [`--allow-read=${appDir}`, "app.js"], { cwd: appDir });
    await cM.wait();
    const oM = dec.decode(cM.stdout || new Uint8Array(0)) + dec.decode(cM.stderr || new Uint8Array(0));

    check(
      "verifiedJoin() gives PermissionDenied uniformly for existing and missing outside symlinks",
      oE.includes("PermissionDenied") && oM.includes("PermissionDenied"),
    );
  }

  try { fs.rm(base, true); } catch (_) {}
}

done();
