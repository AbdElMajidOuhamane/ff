import { check, done } from "./lib.mjs";

// Mock DNS server over udp.socket() + tcp.listen() on 127.0.0.1 to test
// dns.resolve(host, "TXT" | "MX" | "CNAME" | "SRV" | "A" | "AAAA" | "NS" | "PTR"),
// UDP TC=1 -> TCP fallback, error RCODEs, timeout, and argument validation.

function writeU16(buf, off, val) {
  buf[off] = (val >> 8) & 0xff;
  buf[off + 1] = val & 0xff;
}

function writeU32(buf, off, val) {
  buf[off] = (val >>> 24) & 0xff;
  buf[off + 1] = (val >>> 16) & 0xff;
  buf[off + 2] = (val >>> 8) & 0xff;
  buf[off + 3] = val & 0xff;
}

function encodeName(name) {
  const parts = name.split(".").filter(Boolean);
  const bytes = [];
  for (const p of parts) {
    const enc = new TextEncoder().encode(p);
    bytes.push(enc.length, ...enc);
  }
  bytes.push(0);
  return new Uint8Array(bytes);
}

function readQNameEnd(pkt, off) {
  while (off < pkt.length) {
    const len = pkt[off];
    if (len === 0) return off + 1;
    if ((len & 0xc0) === 0xc0) return off + 2;
    off += 1 + len;
  }
  return pkt.length;
}

function buildDnsResponse(req, opts = {}) {
  const id = (req[0] << 8) | req[1];
  const qEnd = readQNameEnd(req, 12);
  const qtype = (req[qEnd] << 8) | req[qEnd + 1];
  const question = req.slice(12, qEnd + 4);

  const rcode = opts.rcode ?? 0;
  const tc = opts.truncated ? 0x0200 : 0;
  const flags = 0x8180 | tc | (rcode & 0x0f);

  const answers = [];
  if (rcode === 0 && !opts.truncated) {
    const te = new TextEncoder();
    let rdata = null;
    if (qtype === 1) {
      // A
      rdata = new Uint8Array([93, 184, 216, 34]);
    } else if (qtype === 28) {
      // AAAA (2001:db8::1)
      rdata = new Uint8Array([
        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
      ]);
    } else if (qtype === 5) {
      // CNAME
      rdata = encodeName("target.example.com");
    } else if (qtype === 2) {
      // NS
      rdata = encodeName("ns1.example.com");
    } else if (qtype === 12) {
      // PTR
      rdata = encodeName("host.example.com");
    } else if (qtype === 15) {
      // MX: prio=10, mail.example.com
      const ex = encodeName("mail.example.com");
      rdata = new Uint8Array(2 + ex.length);
      writeU16(rdata, 0, 10);
      rdata.set(ex, 2);
    } else if (qtype === 33) {
      // SRV: prio=5, weight=20, port=5432, db.internal.example
      const tgt = encodeName("db.internal.example");
      rdata = new Uint8Array(6 + tgt.length);
      writeU16(rdata, 0, 5);
      writeU16(rdata, 2, 20);
      writeU16(rdata, 4, 5432);
      rdata.set(tgt, 6);
    } else if (qtype === 16) {
      // TXT: two chunks ("v=spf1 ", "include:example.com ~all")
      const c1 = te.encode("v=spf1 ");
      const c2 = te.encode("include:example.com ~all");
      rdata = new Uint8Array(2 + c1.length + c2.length);
      rdata[0] = c1.length;
      rdata.set(c1, 1);
      rdata[1 + c1.length] = c2.length;
      rdata.set(c2, 2 + c1.length);
    }
    if (rdata) {
      const rr = new Uint8Array(2 + 2 + 2 + 4 + 2 + rdata.length);
      writeU16(rr, 0, 0xc00c); // pointer to question QNAME
      writeU16(rr, 2, qtype);
      writeU16(rr, 4, 1); // IN
      writeU32(rr, 6, 60);
      writeU16(rr, 10, rdata.length);
      rr.set(rdata, 12);
      answers.push(rr);
    }
  }

  const ansLen = answers.reduce((a, b) => a + b.length, 0);
  const out = new Uint8Array(12 + question.length + ansLen);
  writeU16(out, 0, id);
  writeU16(out, 2, flags);
  writeU16(out, 4, 1);
  writeU16(out, 6, answers.length);
  out.set(question, 12);
  let p = 12 + question.length;
  for (const a of answers) {
    out.set(a, p);
    p += a.length;
  }
  return out;
}

async function main() {
  // Start UDP mock DNS server
  const udpSock = udp.socket("inet");
  udpSock.bind({ address: "127.0.0.1", port: 0 });
  const udpAddr = udpSock.getsockname();
  const udpServer = `127.0.0.1:${udpAddr.port}`;

  // Start TCP mock DNS server via python3 on 127.0.0.1:0 (for force-TCP and TC=1 fallback)
  const portFile = `/tmp/ff-dns-tcp-${process.pid}.port`;
  try { fs.rm(portFile); } catch {}
  const tcpPy = `
import socket, struct, sys
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(8)
open(sys.argv[1], "w").write(str(srv.getsockname()[1]))
while True:
    c, _ = srv.accept()
    try:
        hdr = c.recv(2)
        if len(hdr) == 2:
            need = struct.unpack("!H", hdr)[0]
            req = b""
            while len(req) < need:
                chunk = c.recv(need - len(req))
                if not chunk: break
                req += chunk
            if len(req) == need:
                qid = req[:2]
                i = 12
                while i < len(req) and req[i] != 0:
                    i += 1 + req[i]
                q_end = i + 1
                qtype = struct.unpack("!H", req[q_end:q_end+2])[0]
                question = req[12:q_end+4]
                if qtype == 15:
                    ex = b"\\x04mail\\x07example\\x03com\\x00"
                    rdata = struct.pack("!H", 10) + ex
                else:
                    c1 = b"v=spf1 "
                    c2 = b"include:example.com ~all"
                    rdata = bytes([len(c1)]) + c1 + bytes([len(c2)]) + c2
                rr = b"\\xc0\\x0c" + struct.pack("!HHIH", qtype, 1, 60, len(rdata)) + rdata
                resp = qid + b"\\x81\\x80\\x00\\x01\\x00\\x01\\x00\\x00\\x00\\x00" + question + rr
                c.sendall(struct.pack("!H", len(resp)) + resp)
    finally:
        c.close()
`;
  const tcpProc = child_process.spawn("python3", ["-c", tcpPy, portFile]);
  let tcpPort = 0;
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (fs.exists(portFile)) {
      const t = fs.readFile(portFile).trim();
      if (t) { tcpPort = Number(t); break; }
    }
    await new Promise((r) => setTimeout(r, 10));
  }
  try { fs.rm(portFile); } catch {}
  if (!tcpPort) throw new Error("mock TCP DNS server failed to start");
  const tcpServer = `127.0.0.1:${tcpPort}`;

  let udpRunning = true;
  const udpLoop = (async () => {
    const buf = new Uint8Array(2048);
    while (udpRunning) {
      let req, from;
      try {
        [req, from] = await udpSock.recvfrom(buf);
      } catch {
        break;
      }
      const qEnd = readQNameEnd(req, 12);
      const qtype = (req[qEnd] << 8) | req[qEnd + 1];
      // Check first label for special test triggers
      const firstLbl = new TextDecoder().decode(req.slice(13, 13 + req[12]));
      let resp;
      if (firstLbl === "nx") {
        resp = buildDnsResponse(req, { rcode: 3 });
      } else if (firstLbl === "servfail") {
        resp = buildDnsResponse(req, { rcode: 2 });
      } else if (firstLbl === "blackhole") {
        // Intentionally drop to test timeout
        continue;
      } else if (firstLbl === "stray") {
        // Send a spoofed/stray packet with mismatched TXID first, then real reply.
        const stray = buildDnsResponse(req, { qtype });
        stray[0] ^= 0xff;
        stray[1] ^= 0xff;
        await udpSock.sendto(stray, { address: from.address, port: from.port });
        resp = buildDnsResponse(req, { qtype });
      } else {
        resp = buildDnsResponse(req, { qtype });
      }
      await udpSock.sendto(resp, { address: from.address, port: from.port });
    }
  })();

  // 1. TXT (including multi-chunk)
  const txt = await dns.resolve("verify.example.com", "TXT", { server: udpServer });
  check("TXT returns array of chunk arrays", Array.isArray(txt) && txt.length === 1 && txt[0][0] === "v=spf1 " && txt[0][1] === "include:example.com ~all");

  // 2. MX
  const mx = await dns.resolve("example.com", "MX", { server: udpServer });
  check("MX returns exchange + priority", mx.length === 1 && mx[0].exchange === "mail.example.com" && mx[0].priority === 10);

  // 3. CNAME
  const cname = await dns.resolve("app.example.com", "CNAME", { server: udpServer });
  check("CNAME returns target array", cname.length === 1 && cname[0] === "target.example.com");

  // 4. SRV
  const srv = await dns.resolve("_pg._tcp.example.com", "SRV", { server: udpServer });
  check("SRV returns priority/weight/port/name", srv.length === 1 && srv[0].priority === 5 && srv[0].weight === 20 && srv[0].port === 5432 && srv[0].name === "db.internal.example");

  // 5. A, AAAA, NS, PTR + convenience methods
  const a = await dns.resolve4("example.com", { server: udpServer });
  check("resolve4 returns IPv4", a.length === 1 && a[0] === "93.184.216.34");
  const aaaa = await dns.resolve6("example.com", { server: udpServer });
  check("resolve6 returns IPv6", aaaa.length === 1 && aaaa[0] === "2001:db8::1");
  const ns = await dns.resolveNs("example.com", { server: udpServer });
  check("resolveNs returns NS", ns.length === 1 && ns[0] === "ns1.example.com");
  const ptr = await dns.resolvePtr("34.216.184.93.in-addr.arpa", { server: udpServer });
  check("resolvePtr returns PTR", ptr.length === 1 && ptr[0] === "host.example.com");
  const txt2 = await dns.resolveTxt("verify.example.com", { server: udpServer });
  check("resolveTxt alias works", txt2[0].join("") === "v=spf1 include:example.com ~all");
  const mx2 = await dns.resolveMx("example.com", { server: udpServer });
  check("resolveMx alias works", mx2[0].exchange === "mail.example.com");
  const cname2 = await dns.resolveCname("app.example.com", { server: udpServer });
  check("resolveCname alias works", cname2[0] === "target.example.com");
  const srv2 = await dns.resolveSrv("_pg._tcp.example.com", { server: udpServer });
  check("resolveSrv alias works", srv2[0].port === 5432);

  // 6. TCP mode directly
  const tcpRes = await dns.resolve("example.com", "TXT", { server: tcpServer, tcp: true });
  check("TCP DNS query works", tcpRes.length === 1 && tcpRes[0][0] === "v=spf1 ");

  // 7. UDP TC=1 -> automatic TCP fallback on same port (UDP + TCP share port!)
  const sharedPort = tcpPort;
  const dualUdp = udp.socket("inet");
  dualUdp.bind({ address: "127.0.0.1", port: sharedPort });
  const dualBuf = new Uint8Array(2048);
  const dualServe = (async () => {
    const [req, from] = await dualUdp.recvfrom(dualBuf);
    const trunc = buildDnsResponse(req, { truncated: true });
    await dualUdp.sendto(trunc, { address: from.address, port: from.port });
  })();
  const fallbackRes = await dns.resolve("tc.example.com", "MX", { server: `127.0.0.1:${sharedPort}` });
  await dualServe;
  dualUdp.close();
  check("UDP TC=1 falls back to TCP automatically", fallbackRes.length === 1 && fallbackRes[0].exchange === "mail.example.com");

  // 8. Error RCODEs & timeout
  let nxCode = "";
  try {
    await dns.resolve("nx.example.com", "A", { server: udpServer });
  } catch (e) {
    nxCode = e.code;
  }
  check("NXDOMAIN rejects with ENOTFOUND", nxCode === "ENOTFOUND");

  let sfCode = "";
  try {
    await dns.resolve("servfail.example.com", "A", { server: udpServer });
  } catch (e) {
    sfCode = e.code;
  }
  check("SERVFAIL rejects with ESERVFAIL", sfCode === "ESERVFAIL");

  let toCode = "";
  try {
    await dns.resolve("blackhole.example.com", "A", { server: udpServer, timeoutMs: 80 });
  } catch (e) {
    toCode = e.code;
  }
  check("timeout rejects with ETIMEOUT", toCode === "ETIMEOUT");

  // 9. Stray UDP packet with wrong TXID is ignored and real answer resolves
  const strayRes = await dns.resolve("stray.example.com", "A", { server: udpServer });
  check("stray TXID packet ignored in favor of real reply", strayRes.length === 1 && strayRes[0] === "93.184.216.34");

  // 10. Argument validation
  let badType = false;
  try {
    await dns.resolve("example.com", "BOGUS");
  } catch (e) {
    badType = e instanceof TypeError;
  }
  check("unsupported rrtype throws TypeError", badType);

  udpRunning = false;
  udpSock.close();
  try { tcpProc.kill(); } catch {}
  await udpLoop;
}

await main();
done("dns");
