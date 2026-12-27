// Comprehensive tests for the 6 new v0.6.0 features:
// 1. WebSocket server controls: ws.close(code, reason), ws.readyState, ws.data, ws.id
// 2. HTTP/2 ReadableStream responses & fetch redirect: "manual" / "error" / "follow"
// 3. URLPattern (WinterTC standard)
// 4. SQLite db.prepare() / stmt.finalize() & named parameters ($id, :id, @id, bare)
// 5. TLS IP-literal SAN verification & tcp.connect TLS upgrade / sock.startTls()
// 6. Built-in ff.metrics() & ff.metrics.prometheus()

let passed = 0;
let failed = 0;

function check(name, cond, extra) {
  if (cond) {
    passed++;
  } else {
    failed++;
    console.log("FAIL:", name, extra !== undefined ? String(extra) : "");
  }
}

async function runTests() {
  // ── 1. WebSocket Server Controls ──────────────────────────────
  {
    const seen = [];
    let closedState = -1;
    let closeData = null;
    let badCodeThrew = false;
    let badReasonThrew = false;
    let srvRef = null;
    const wsServer = http.serve({
      port: 0,
      websocket: {
        open(ws) {
          ws.data = { tag: "session", count: 0 };
          seen.push({ ev: "open", id: ws.id, rs: ws.readyState, data: ws.data.tag });
          try { ws.close(1006); } catch { badCodeThrew = true; }
          try { ws.close(4001, "x".repeat(124)); } catch { badReasonThrew = true; }
          srvRef = ws;
        },
        message(ws, msg) {
          ws.data.count++;
          seen.push({ ev: "msg", id: ws.id, count: ws.data.count, msg });
          if (msg === "close-me") {
            ws.close(4001, "bye-now");
            seen.push({ ev: "after-close-call", rs: ws.readyState });
          } else {
            ws.send("echo:" + msg);
          }
        },
        close(ws) {
          closedState = ws.readyState;
          closeData = ws.data;
        },
      },
    }, () => new Response("ok"));

    const client = new WebSocket("ws://127.0.0.1:" + wsServer.port + "/ws");
    const clientEvents = [];
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("ws timeout")), 3000);
      client.onopen = () => client.send("hello");
      client.onmessage = (e) => {
        clientEvents.push(e.data);
        if (e.data === "echo:hello") client.send("close-me");
      };
      client.onclose = (e) => {
        clearTimeout(timer);
        clientEvents.push({ closed: true, code: e.code, reason: e.reason });
        resolve();
      };
      client.onerror = (e) => {
        clearTimeout(timer);
        reject(new Error("ws error: " + e));
      };
    });
    await new Promise((r) => setTimeout(r, 40));
    await wsServer.close();

    check("WS server ws.id > 0", seen.length > 0 && seen[0].id > 0);
    check("WS server ws.readyState OPEN on open", seen[0].rs === 1);
    check("WS server ws.data persisted open->msg", seen[0].data === "session" && seen[1].count === 1);
    check("WS server ws.close invalid code throws", badCodeThrew);
    check("WS server ws.close >123B reason throws", badReasonThrew);
    const closingEv = seen.find((e) => e.ev === "after-close-call");
    check("WS server ws.readyState CLOSING after ws.close()", closingEv && closingEv.rs === 2);
    check("WS server ws.readyState CLOSED on close", closedState === 3);
    check("WS server ws.data persisted to close", closeData && closeData.count === 2);
    check("WS server stale ws.readyState is CLOSED", srvRef && srvRef.readyState === 3);
    const closeFrame = clientEvents.find((e) => e && e.closed);
    check("WS client received code 4001", closeFrame && closeFrame.code === 4001, closeFrame && closeFrame.code);
  }

  // ── 2. fetch redirect: "manual" / "error" / "follow" ─────────
  {
    const redirSrv = http.serve({ port: 0 }, (url) => {
      if (url === "/start") {
        return new Response("", { status: 302, headers: { Location: "/dest" } });
      }
      if (url === "/dest") {
        return new Response("arrived", { status: 200 });
      }
      return new Response("not found", { status: 404 });
    });
    const base = "http://127.0.0.1:" + redirSrv.port;

    const rFollow = await fetch(base + "/start");
    check("fetch default redirect follows", rFollow.status === 200 && rFollow.redirected === true && (await rFollow.text()) === "arrived");

    const rManual = await fetch(base + "/start", { redirect: "manual" });
    check("fetch redirect manual returns 302", rManual.status === 302 && rManual.redirected === false);
    check("fetch redirect manual preserves Location", rManual.headers.get("location") === "/dest");

    let redirErrRejected = false;
    try {
      await fetch(base + "/start", { redirect: "error" });
    } catch {
      redirErrRejected = true;
    }
    check("fetch redirect error rejects", redirErrRejected);

    let invalidRedirThrew = false;
    try {
      await fetch(base + "/start", { redirect: "bogus" });
    } catch {
      invalidRedirThrew = true;
    }
    check("fetch invalid redirect throws", invalidRedirThrew);

    await redirSrv.close();
  }

  // ── 2b. HTTP/2 ReadableStream responses (via curl --http2) ───
  {
    const TLS_CERT = "test/fixtures/tls/cert.pem";
    const TLS_KEY = "test/fixtures/tls/key.pem";
    const h2Srv = http.serve({
      port: 0,
      tls: { cert: TLS_CERT, key: TLS_KEY },
    }, (url) => {
      if (url === "/stream-resp") {
        const s = new ReadableStream({
          start(ctrl) {
            ctrl.enqueue("alpha-");
            setTimeout(() => {
              ctrl.enqueue("beta-");
              ctrl.enqueue(new TextEncoder().encode("gamma"));
              ctrl.close();
            }, 15);
          },
        });
        return new Response(s, { status: 200, headers: { "x-stream": "h2" } });
      }
      if (url === "/stream-direct") {
        return new ReadableStream({
          start(ctrl) {
            ctrl.enqueue("direct-ok");
            ctrl.close();
          },
        });
      }
      if (url === "/stream-obj") {
        return {
          status: 201,
          body: new ReadableStream({
            start(ctrl) {
              ctrl.enqueue("obj-ok");
              ctrl.close();
            },
          }),
        };
      }
      return new Response("tls-ip-ok");
    });

    // IP-literal TLS fetch verification (IPv4 SAN 127.0.0.1 in fixture cert)
    const rIp = await fetch("https://127.0.0.1:" + h2Srv.port + "/");
    check("fetch https://127.0.0.1 IP-literal SAN succeeds", rIp.status === 200 && (await rIp.text()) === "tls-ip-ok");

    // HTTP/2 streaming via curl if supported
    try {
      const c1 = await child_process.exec(`curl --http2 -k -s -w "\n%{http_code}" https://127.0.0.1:${h2Srv.port}/stream-resp`);
      if (c1.code === 0) {
        check("H2 Response(ReadableStream) streams async chunks", c1.stdout.includes("alpha-beta-gamma") && c1.stdout.trim().endsWith("200"), c1.stdout);
      }
      const c2 = await child_process.exec(`curl --http2 -k -s -w "\n%{http_code}" https://127.0.0.1:${h2Srv.port}/stream-direct`);
      if (c2.code === 0) {
        check("H2 direct ReadableStream response", c2.stdout.includes("direct-ok") && c2.stdout.trim().endsWith("200"), c2.stdout);
      }
      const c3 = await child_process.exec(`curl --http2 -k -s -w "\n%{http_code}" https://127.0.0.1:${h2Srv.port}/stream-obj`);
      if (c3.code === 0) {
        check("H2 { status, body: ReadableStream } response", c3.stdout.includes("obj-ok") && c3.stdout.trim().endsWith("201"), c3.stdout);
      }
    } catch {}

    // ── 5. tcp.connect TLS upgrade & sock.startTls() ───────────
    const caPem = fs.readFile(TLS_CERT);
    const enc = new TextEncoder();
    const dec = new TextDecoder();

    // Direct TLS connect with IP literal + custom CA
    const tlsSock = await tcp.connect("127.0.0.1", h2Srv.port, {
      tls: true,
      ca: caPem,
    });
    await tlsSock.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    let rawResp = "";
    while (true) {
      const chunk = await tlsSock.read();
      if (chunk === null) break;
      rawResp += dec.decode(chunk);
    }
    tlsSock.close();
    check("tcp.connect TLS with IP literal + custom CA", rawResp.includes("200 OK") && rawResp.includes("tls-ip-ok"), rawResp.slice(0, 80));

    // Direct TLS connect verifying DNS SAN ("localhost")
    const dnsTls = await tcp.connect("127.0.0.1", h2Srv.port, {
      tls: true,
      serverName: "localhost",
      ca: caPem,
    });
    await dnsTls.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    let dnsResp = "";
    while (true) {
      const chunk = await dnsTls.read();
      if (chunk === null) break;
      dnsResp += dec.decode(chunk);
    }
    dnsTls.close();
    check("tcp.connect TLS with DNS SAN localhost", dnsResp.includes("200 OK") && dnsResp.includes("tls-ip-ok"));

    // Plain TCP -> sock.startTls() upgrade
    const plainSock = await tcp.connect("127.0.0.1", h2Srv.port);
    await plainSock.startTls({ serverName: "127.0.0.1", ca: caPem });
    await plainSock.write(enc.encode("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"));
    let upgResp = "";
    while (true) {
      const chunk = await plainSock.read();
      if (chunk === null) break;
      upgResp += dec.decode(chunk);
    }
    plainSock.close();
    check("socket.startTls() upgrade succeeds", upgResp.includes("200 OK") && upgResp.includes("tls-ip-ok"));

    // Wrong serverName must fail closed
    let mismatchRejected = false;
    try {
      const bad = await tcp.connect("127.0.0.1", h2Srv.port, {
        tls: true,
        serverName: "wrong.invalid",
        ca: caPem,
      });
      bad.close();
    } catch {
      mismatchRejected = true;
    }
    check("tcp.connect TLS rejects wrong serverName", mismatchRejected);

    await h2Srv.close();

    // Direct TLS connect with DNS resolution ("localhost") trying ::1 then 127.0.0.1
    {
      let lhOk = false;
      let lhErr = "";
      for (const bindHost of ["::1", "127.0.0.1"]) {
        try {
          const lhSrv = http.serve({
            port: 0,
            hostname: bindHost,
            tls: { cert: TLS_CERT, key: TLS_KEY },
          }, () => new Response("lh-ok"));
          try {
            const lhTls = await tcp.connect("localhost", lhSrv.port, {
              tls: true,
              ca: caPem,
            });
            await lhTls.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
            let lhResp = "";
            while (true) {
              const chunk = await lhTls.read();
              if (chunk === null) break;
              lhResp += dec.decode(chunk);
            }
            lhTls.close();
            if (lhResp.includes("200 OK") && lhResp.includes("lh-ok")) {
              lhOk = true;
            }
          } catch (e) {
            lhErr = String(e);
          } finally {
            await lhSrv.close();
          }
          if (lhOk) break;
        } catch (e) {
          lhErr = String(e);
        }
      }
      check("tcp.connect TLS resolves DNS localhost", lhOk, lhErr);
    }

    // IPv6 literal without IP:::1 SAN in fixture cert must fail closed (when IPv6 loopback is available)
    try {
      const v6Srv = http.serve({
        port: 0,
        hostname: "::1",
        tls: { cert: TLS_CERT, key: TLS_KEY },
      }, () => new Response("v6-ok"));
      let v6SanRejected = false;
      try {
        await fetch("https://[::1]:" + v6Srv.port + "/");
      } catch {
        v6SanRejected = true;
      }
      await v6Srv.close();
      check("fetch https://[::1] fails closed without ::1 SAN", v6SanRejected);
    } catch {}
  }

  // ── 3. URLPattern (WinterTC standard) ────────────────────────
  {
    const p1 = new URLPattern("https://example.com/books/:id(\\d+)/*");
    check("URLPattern hasRegExpGroups true", p1.hasRegExpGroups === true);
    check("URLPattern protocol getter", p1.protocol === "https");
    check("URLPattern hostname getter", p1.hostname === "example.com");
    check("URLPattern test match", p1.test("https://example.com/books/42/ch1") === true);
    check("URLPattern test regex mismatch", p1.test("https://example.com/books/abc/ch1") === false);
    const m1 = p1.exec("https://example.com/books/42/ch/1");
    check("URLPattern exec groups", m1 && m1.pathname.groups.id === "42" && m1.pathname.groups["0"] === "ch/1");

    const p2 = new URLPattern("/users/:userId/posts/:postId?", "https://api.example.com");
    check("URLPattern baseURL optional absent", (() => {
      const r = p2.exec("https://api.example.com/users/7/posts");
      return r && r.pathname.groups.userId === "7" && r.pathname.groups.postId === undefined;
    })());
    check("URLPattern baseURL optional present", (() => {
      const r = p2.exec("https://api.example.com/users/7/posts/99");
      return r && r.pathname.groups.userId === "7" && r.pathname.groups.postId === "99";
    })());

    const p3 = new URLPattern({
      protocol: "https",
      hostname: ":sub.example.com",
      pathname: "/files/*",
    });
    const m3 = p3.exec("HTTPS://CDN.EXAMPLE.COM/files/app.js");
    check("URLPattern init object + case-insensitive host", m3 && m3.hostname.groups.sub === "cdn");

    check("URLPattern invalid target returns false", p1.test("not a valid url") === false);
    let noNewThrew = false;
    try { URLPattern("https://example.com"); } catch { noNewThrew = true; }
    check("URLPattern requires new", noNewThrew);
  }

  // ── 4. SQLite db.prepare() / stmt.finalize() & Named Params ──
  {
    const db = Database.open(":memory:");
    db.execNoArgs("CREATE TABLE items(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, score INT)");

    const ins = db.prepare("INSERT INTO items(name, score) VALUES($name, :score)");
    const r1 = ins.run({ name: "alpha", score: 10 });
    const r2 = ins.run({ "$name": "beta", ":score": 20 });
    check("stmt.run returns changes & lastInsertRowid", r1.changes === 1 && r1.lastInsertRowid === 1 && r2.lastInsertRowid === 2);

    const sel = db.prepare("SELECT id, name, score FROM items WHERE id = @id");
    check("stmt.columns()", JSON.stringify(sel.columns()) === '["id","name","score"]');
    const row1 = sel.get({ "@id": 1 });
    check("stmt.get with @id", row1 && row1.name === "alpha" && row1.score === 10);
    const row2 = sel.get({ id: 2 });
    check("stmt.get with bare {id}", row2 && row2.name === "beta" && row2.score === 20);
    check("stmt.get missing returns null", sel.get({ id: 999 }) === null);

    const allStmt = db.prepare("SELECT id, name FROM items WHERE score >= $min ORDER BY id");
    const rows = allStmt.all({ min: 10 });
    check("stmt.all with named param", rows.length === 2 && rows[0].name === "alpha" && rows[1].name === "beta");

    // Named params also work on db.row / db.rows / db.exec
    const dRow = db.row("SELECT name FROM items WHERE id = :id", { id: 2 });
    check("db.row named param", dRow && dRow.name === "beta");
    db.exec("UPDATE items SET score = $s WHERE id = :id", { s: 42, id: 1 });
    check("db.exec named param", db.row("SELECT score FROM items WHERE id = 1").score === 42);

    // Reentrant stmt.finalize() inside parameter getter must not UAF/crash
    let reentThrew = false;
    try {
      sel.get({
        get id() {
          sel.finalize();
          return 1;
        },
      });
    } catch {
      reentThrew = true;
    }
    check("reentrant stmt.finalize() fails safely", reentThrew);

    // Idempotent finalize + post-finalize rejection
    sel.finalize();
    let postFinThrew = false;
    try { sel.get({ id: 1 }); } catch { postFinThrew = true; }
    check("stmt.get after finalize throws", postFinThrew);

    ins.finalize();
    allStmt.finalize();
    db.close();

    // Regression: Statement must fail closed after db.close() even if a new DB reuses freed *Db memory.
    {
      const a = Database.open(":memory:");
      a.execNoArgs("CREATE TABLE t(x); INSERT INTO t VALUES(42)");
      const st = a.prepare("SELECT x FROM t");
      a.close();
      const b = Database.open(":memory:");
      let closedGetThrew = false;
      let closedColThrew = false;
      try { st.get(); } catch (e) { closedGetThrew = String(e).includes("closed"); }
      try { st.columns(); } catch (e) { closedColThrew = String(e).includes("closed"); }
      st.finalize();
      b.close();
      check("SQLite stmt.get after db.close() throws closed", closedGetThrew);
      check("SQLite stmt.columns after db.close() throws closed", closedColThrew);
    }
  }

  // ── 7. Security / Reliability Regressions ────────────────────
  {
    // URLPattern.test/exec must throw a real RangeError on oversized inputs (never [uninitialized]).
    const patLong = new URLPattern({ pathname: "/*" });
    let testErrOk = false;
    let execErrOk = false;
    try { patLong.test("/" + "a".repeat(5000)); } catch (e) {
      testErrOk = e instanceof Error && typeof e.message === "string" && !String(e).includes("uninitialized");
    }
    try { patLong.exec("/" + "a".repeat(5000)); } catch (e) {
      execErrOk = e instanceof Error && typeof e.message === "string" && !String(e).includes("uninitialized");
    }
    check("URLPattern.test oversized throws real Error", testErrOk);
    check("URLPattern.exec oversized throws real Error", execErrOk);

    // WebSocket ws.close(4000, "\uD800A") must emit valid UTF-8 (EF BF BD 41, never ED A0 80 41).
    const wsUtf8Srv = http.serve({
      port: 0,
      websocket: {
        open(ws) { ws.close(4000, "\uD800A"); },
      },
    }, () => new Response("ok"));
    const rawWs = await tcp.connect("127.0.0.1", wsUtf8Srv.port);
    await rawWs.write(
      "GET / HTTP/1.1\r\n" +
      "Host: 127.0.0.1\r\n" +
      "Upgrade: websocket\r\n" +
      "Connection: Upgrade\r\n" +
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
      "Sec-WebSocket-Version: 13\r\n\r\n"
    );
    const rxBytes = [];
    for (let i = 0; i < 6; i++) {
      const ch = await rawWs.read();
      if (ch === null) break;
      for (let j = 0; j < ch.length; j++) rxBytes.push(ch[j]);
      // Stop once we have HTTP headers + close frame (0x88 ...)
      let hdrEnd = -1;
      for (let k = 0; k + 3 < rxBytes.length; k++) {
        if (rxBytes[k] === 13 && rxBytes[k + 1] === 10 && rxBytes[k + 2] === 13 && rxBytes[k + 3] === 10) {
          hdrEnd = k + 4;
          break;
        }
      }
      if (hdrEnd >= 0 && rxBytes.length >= hdrEnd + 8) break;
    }
    rawWs.close();
    await wsUtf8Srv.close();
    let hdrEnd = -1;
    for (let k = 0; k + 3 < rxBytes.length; k++) {
      if (rxBytes[k] === 13 && rxBytes[k + 1] === 10 && rxBytes[k + 2] === 13 && rxBytes[k + 3] === 10) {
        hdrEnd = k + 4;
        break;
      }
    }
    const frame = hdrEnd >= 0 ? rxBytes.slice(hdrEnd) : [];
    const hasFffdA = frame.length >= 8 && frame[0] === 0x88 && frame[1] === 0x06 &&
      frame[2] === 0x0F && frame[3] === 0xA0 &&
      frame[4] === 0xEF && frame[5] === 0xBF && frame[6] === 0xBD && frame[7] === 0x41;
    check("WS close sanitizes lone surrogate to valid UTF-8", hasFffdA, JSON.stringify(frame));

    // HTTP/1.1 ReadableStream locking: stream is locked and cannot be reused by a second response.
    let h1Shared;
    let h1LockedDuring = false;
    let h1ReaderThrew = false;
    const h1LockSrv = http.serve({ port: 0 }, (url) => {
      if (!h1Shared) {
        h1Shared = new ReadableStream({
          start(c) { c.enqueue("part1-"); },
          pull(c) {
            setTimeout(() => { c.enqueue("part2"); c.close(); }, 60);
          },
        });
      }
      if (url === "/first") return new Response(h1Shared);
      return new Response(h1Shared);
    });
    const h1FirstP = fetch("http://127.0.0.1:" + h1LockSrv.port + "/first");
    await new Promise((r) => setTimeout(r, 15));
    h1LockedDuring = h1Shared && h1Shared.locked === true;
    try { h1Shared.getReader(); } catch { h1ReaderThrew = true; }
    const h1Second = await fetch("http://127.0.0.1:" + h1LockSrv.port + "/second");
    const h1First = await h1FirstP;
    const h1FirstBody = await h1First.text();
    await h1LockSrv.close();
    check("HTTP/1.1 stream is locked while attached", h1LockedDuring && h1ReaderThrew);
    check("HTTP/1.1 rejects second response reusing live stream", h1Second.status === 500 && h1FirstBody === "part1-part2", `${h1Second.status}:${h1FirstBody}`);

    // HTTP/2 ReadableStream reentrant pull() calling srv.close() must not crash.
    const TLS_CERT = "test/fixtures/tls/cert.pem";
    const TLS_KEY = "test/fixtures/tls/key.pem";
    let h2CloseCalled = false;
    const h2ReentSrv = http.serve({
      port: 0,
      tls: { cert: TLS_CERT, key: TLS_KEY },
    }, () => {
      const s = new ReadableStream({
        start(c) { c.enqueue("one-"); },
        pull(c) {
          if (!h2CloseCalled) {
            h2CloseCalled = true;
            h2ReentSrv.close();
          }
          c.enqueue("two");
          c.close();
        },
      });
      return new Response(s);
    });
    try {
      const reentRes = await child_process.exec(`curl --http2 -k -s --max-time 3 -w "\n%{http_code}" https://127.0.0.1:${h2ReentSrv.port}/`);
      if (reentRes.code === 0) {
        check("H2 reentrant pull() srv.close() does not crash", reentRes.stdout.includes("one-two") && reentRes.stdout.trim().endsWith("200"), reentRes.stdout);
      }
    } catch {}
    await h2ReentSrv.close();

    // tcp.connect CA file path canonical check+open works when permitted and denies without --allow-read.
    const caSrv = http.serve({
      port: 0,
      tls: { cert: TLS_CERT, key: TLS_KEY },
    }, () => new Response("ca-ok"));
    const caSock = await tcp.connect("127.0.0.1", caSrv.port, {
      tls: true,
      ca: TLS_CERT,
    });
    await caSock.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    const caChunk = await caSock.read();
    caSock.close();
    const caText = caChunk ? new TextDecoder().decode(caChunk) : "";
    check("tcp.connect ca file path works with --allow-read", caText.includes("200 OK"));
    const deniedChild = await child_process.exec(
      `${process.argv[0]} --allow-net=127.0.0.1:${caSrv.port} -e 'tcp.connect("127.0.0.1", ${caSrv.port}, { tls: true, ca: "${TLS_CERT}" })'`
    );
    check("tcp.connect ca file path denied without --allow-read", deniedChild.code !== 0);
    await caSrv.close();
  }

  // ── 6. Built-in ff.metrics() ─────────────────────────────────
  {
    const m = ff.metrics();
    check("ff.metrics() returns structured object",
      typeof m.uptimeMs === "number" &&
      m.memory.heapUsed > 0 &&
      m.memory.rssBytes > 0 &&
      typeof m.http.totalRequests === "number" &&
      m.http.totalRequests >= 1 &&
      typeof m.eventLoop.ticks === "number" &&
      m.process.pid > 0
    );
    const prom1 = ff.metrics("prometheus");
    const prom2 = ff.metrics.prometheus();
    check("ff.metrics('prometheus') emits exposition text",
      prom1.includes("# TYPE ff_http_requests_total counter") &&
      prom1.includes("ff_memory_heap_used_bytes ") &&
      prom2.includes("# TYPE ff_event_loop_ticks_total counter")
    );
    // Coexistence with ff.cron and ff.embed
    check("ff.metrics coexists with ff.cron and ff.embed",
      typeof ff.cron === "function" && typeof ff.embed === "object"
    );
  }

  console.log(`v06_features: ${passed} passed, ${failed} failed`);
  if (failed > 0) process.exit(1);
}

runTests().catch((err) => {
  console.log("FAIL: uncaught", err && err.stack ? err.stack : err);
  process.exit(1);
});
