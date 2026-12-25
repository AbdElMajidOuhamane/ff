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

done();
