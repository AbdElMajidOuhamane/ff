import { check, done } from "./lib.mjs";

const MOCK_SERVER_PY = `
import os, socket, sys, threading

port_file = sys.argv[1]
require_pass = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] != "-" else None

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(64)
port = srv.getsockname()[1]
tmp_file = port_file + ".tmp"
with open(tmp_file, "w") as f:
    f.write(str(port))
os.replace(tmp_file, port_file)

lock = threading.Lock()
kv = {}
ttl_map = {}
hashes = {}
lists = {}
sets = {}

def enc_simple(s):
    return b"+" + s.encode() + b"\\r\\n"

def enc_err(s):
    return b"-" + s.encode() + b"\\r\\n"

def enc_int(n):
    return f":{n}\\r\\n".encode()

def enc_bulk(b):
    if b is None:
        return b"$-1\\r\\n"
    if isinstance(b, str):
        b = b.encode()
    return f"$\{len(b)}\\r\\n".encode() + b + b"\\r\\n"

def enc_arr(items):
    out = [f"*{len(items)}\\r\\n".encode()]
    for x in items:
        if isinstance(x, int):
            out.append(enc_int(x))
        else:
            out.append(enc_bulk(x))
    return b"".join(out)

def parse_cmd(buf):
    if not buf.startswith(b"*"):
        return None
    nl = buf.find(b"\\r\\n")
    if nl == -1:
        return None
    argc = int(buf[1:nl])
    pos = nl + 2
    args = []
    for _ in range(argc):
        if pos >= len(buf) or buf[pos:pos+1] != b"$":
            return None
        nl2 = buf.find(b"\\r\\n", pos)
        if nl2 == -1:
            return None
        blen = int(buf[pos+1:nl2])
        pos = nl2 + 2
        if pos + blen + 2 > len(buf):
            return None
        args.append(buf[pos:pos+blen])
        pos += blen + 2
    return args, pos

def handle_cmd(args, state):
    cmd = args[0].decode("latin1").upper()
    if cmd == "AUTH":
        pw = args[-1].decode("latin1")
        if require_pass is None or pw == require_pass:
            state["authed"] = True
            return enc_simple("OK")
        return enc_err("WRONGPASS invalid password")
    if require_pass is not None and not state["authed"]:
        return enc_err("NOAUTH Authentication required")
    if cmd == "SELECT":
        state["db"] = int(args[1])
        return enc_simple("OK")
    if cmd == "PING":
        return enc_bulk(args[1]) if len(args) > 1 else enc_simple("PONG")
    if cmd == "ECHO":
        return enc_bulk(args[1])
    with lock:
        db = state["db"]
        ns = (db,)
        if cmd == "SET":
            k = (db, args[1])
            v = args[2]
            opts = [a.decode("latin1").upper() for a in args[3:]]
            if "NX" in opts and k in kv:
                return enc_bulk(None)
            if "XX" in opts and k not in kv:
                return enc_bulk(None)
            kv[k] = v
            if "EX" in opts:
                idx = opts.index("EX")
                ttl_map[k] = int(args[3 + idx + 1])
            elif "PX" in opts:
                idx = opts.index("PX")
                ttl_map[k] = max(1, int(args[3 + idx + 1]) // 1000)
            return enc_simple("OK")
        if cmd == "GET":
            return enc_bulk(kv.get((db, args[1])))
        if cmd == "DEL":
            c = 0
            for a in args[1:]:
                k = (db, a)
                if k in kv:
                    del kv[k]
                    c += 1
            return enc_int(c)
        if cmd == "EXISTS":
            c = sum(1 for a in args[1:] if (db, a) in kv)
            return enc_int(c)
        if cmd == "INCR":
            k = (db, args[1])
            n = int(kv.get(k, b"0")) + 1
            kv[k] = str(n).encode()
            return enc_int(n)
        if cmd == "DECR":
            k = (db, args[1])
            n = int(kv.get(k, b"0")) - 1
            kv[k] = str(n).encode()
            return enc_int(n)
        if cmd == "EXPIRE":
            k = (db, args[1])
            if k not in kv:
                return enc_int(0)
            ttl_map[k] = int(args[2])
            return enc_int(1)
        if cmd == "TTL":
            k = (db, args[1])
            if k not in kv:
                return enc_int(-2)
            return enc_int(ttl_map.get(k, -1))
        if cmd == "MGET":
            return enc_arr([kv.get((db, a)) for a in args[1:]])
        if cmd == "MSET":
            for i in range(1, len(args), 2):
                kv[(db, args[i])] = args[i+1]
            return enc_simple("OK")
        if cmd == "HSET":
            h = hashes.setdefault((db, args[1]), {})
            added = 0
            for i in range(2, len(args), 2):
                if args[i] not in h:
                    added += 1
                h[args[i]] = args[i+1]
            return enc_int(added)
        if cmd == "HGET":
            return enc_bulk(hashes.get((db, args[1]), {}).get(args[2]))
        if cmd == "HDEL":
            h = hashes.get((db, args[1]), {})
            c = 0
            for f in args[2:]:
                if f in h:
                    del h[f]
                    c += 1
            return enc_int(c)
        if cmd == "HGETALL":
            h = hashes.get((db, args[1]), {})
            flat = []
            for k, v in h.items():
                flat.append(k)
                flat.append(v)
            return enc_arr(flat)
        if cmd == "LPUSH":
            lst = lists.setdefault((db, args[1]), [])
            for v in args[2:]:
                lst.insert(0, v)
            return enc_int(len(lst))
        if cmd == "RPUSH":
            lst = lists.setdefault((db, args[1]), [])
            for v in args[2:]:
                lst.append(v)
            return enc_int(len(lst))
        if cmd == "LPOP":
            lst = lists.get((db, args[1]), [])
            return enc_bulk(lst.pop(0) if lst else None)
        if cmd == "RPOP":
            lst = lists.get((db, args[1]), [])
            return enc_bulk(lst.pop() if lst else None)
        if cmd == "LRANGE":
            lst = lists.get((db, args[1]), [])
            start = int(args[2])
            stop = int(args[3])
            if stop == -1:
                stop = len(lst) - 1
            return enc_arr(lst[start:stop+1] if lst else [])
        if cmd == "SADD":
            s = sets.setdefault((db, args[1]), set())
            added = 0
            for m in args[2:]:
                if m not in s:
                    s.add(m)
                    added += 1
            return enc_int(added)
        if cmd == "SREM":
            s = sets.get((db, args[1]), set())
            rem = 0
            for m in args[2:]:
                if m in s:
                    s.remove(m)
                    rem += 1
            return enc_int(rem)
        if cmd == "SMEMBERS":
            s = sets.get((db, args[1]), set())
            return enc_arr(sorted(s))
        return enc_err(f"ERR unknown command '{cmd}'")

def serve_conn(conn):
    state = {"authed": require_pass is None, "db": 0}
    buf = b""
    try:
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
            out = []
            while True:
                res = parse_cmd(buf)
                if res is None:
                    break
                args, used = res
                buf = buf[used:]
                out.append(handle_cmd(args, state))
            if out:
                conn.sendall(b"".join(out))
    except Exception:
        pass
    finally:
        conn.close()

while True:
    c, _ = srv.accept()
    threading.Thread(target=serve_conn, args=(c,), daemon=True).start()
`;

let mockCounter = 0;
async function startMockServer(pass = "-") {
  mockCounter += 1;
  const portFile = `/tmp/ff-redis-test-${process.pid}-${mockCounter}.port`;
  try { fs.rm(portFile); } catch {}
  const proc = child_process.spawn("python3", ["-c", MOCK_SERVER_PY, portFile, pass]);
  let port = 0;
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (fs.exists(portFile)) {
      const txt = fs.readFile(portFile).trim();
      if (txt) {
        port = Number(txt);
        break;
      }
    }
    await new Promise((r) => setTimeout(r, 10));
  }
  try { fs.rm(portFile); } catch {}
  if (!port) throw new Error("mock redis server failed to start");
  return { proc, port };
}

// 1. Invalid URL & permission check
let invalidUrlThrew = false;
try {
  new Redis("http://127.0.0.1:6379");
} catch {
  invalidUrlThrew = true;
}
check("invalid URL throws", invalidUrlThrew);

const deniedProc = child_process.spawn(process.argv[0] || "./zig-out/bin/ff", [
  "-e",
  "try { new Redis('redis://127.0.0.1:6379'); console.log('ALLOW'); } catch (e) { console.log('DENY:' + e.name); }",
]);
await deniedProc.wait();
const dec = new TextDecoder();
const deniedOut = dec.decode(deniedProc.stdout) + dec.decode(deniedProc.stderr);
check("permission denied without --allow-net", deniedOut.includes("DENY:PermissionDenied"));

// 2. Full E2E against mock RESP2 server
const srv1 = await startMockServer("-");
const client = new Redis(`redis://127.0.0.1:${srv1.port}`);

try {
  check("ping", (await client.ping()) === "PONG");
  check("ping msg", (await client.ping("hello")) === "hello");

  check("set basic", (await client.set("k1", "v1")) === "OK");
  check("get basic", (await client.get("k1")) === "v1");
  check("get missing", (await client.get("missing")) === null);

  check("set nx existing", (await client.set("k1", "v2", { nx: true })) === null);
  check("set xx existing", (await client.set("k1", "v2", { xx: true, ex: 30 })) === "OK");
  check("ttl", (await client.ttl("k1")) === 30);
  check("expire", (await client.expire("k1", 60)) === 1);
  check("ttl updated", (await client.ttl("k1")) === 60);

  check("exists", (await client.exists("k1", "missing")) === 1);
  check("del", (await client.del("k1", "missing")) === 1);
  check("get after del", (await client.get("k1")) === null);

  check("incr", (await client.incr("cnt")) === 1);
  check("incr 2", (await client.incr("cnt")) === 2);
  check("decr", (await client.decr("cnt")) === 1);

  check("mset", (await client.mset("a", "1", "b", "2")) === "OK");
  const mgetRes = await client.mget("a", "b", "none");
  check("mget", mgetRes.length === 3 && mgetRes[0] === "1" && mgetRes[1] === "2" && mgetRes[2] === null);

  check("hset", (await client.hset("h1", "f1", "x", "f2", "y")) === 2);
  check("hget", (await client.hget("h1", "f1")) === "x");
  const hall = await client.hgetall("h1");
  check("hgetall", hall.f1 === "x" && hall.f2 === "y");
  check("hdel", (await client.hdel("h1", "f1")) === 1);

  check("rpush", (await client.rpush("l1", "b", "c")) === 2);
  check("lpush", (await client.lpush("l1", "a")) === 3);
  const lrangeRes = await client.lrange("l1", 0, -1);
  check("lrange", lrangeRes.join(",") === "a,b,c");
  check("lpop", (await client.lpop("l1")) === "a");
  check("rpop", (await client.rpop("l1")) === "c");

  check("sadd", (await client.sadd("s1", "m2", "m1")) === 2);
  const smem = await client.smembers("s1");
  check("smembers", smem.join(",") === "m1,m2");
  check("srem", (await client.srem("s1", "m1")) === 1);

  // Generic send + binary Uint8Array
  const binEcho = await client.send("ECHO", new Uint8Array([65, 66, 67]));
  check("send binary", binEcho === "ABC");

  // Explicit pipeline() including mixed success + -ERR
  const pipeRes = await client
    .pipeline()
    .set("p1", "one")
    .get("p1")
    .send("NOPE")
    .incr("p_cnt")
    .exec();
  check(
    "pipeline exec",
    pipeRes.length === 4 &&
      pipeRes[0] === "OK" &&
      pipeRes[1] === "one" &&
      pipeRes[2] instanceof Error &&
      pipeRes[3] === 1
  );

  // Auto-pipelining: 50 concurrent commands
  const batch = await Promise.all(
    Array.from({ length: 50 }, (_, i) => client.set(`auto:${i}`, String(i)))
  );
  check("auto-pipeline 50", batch.length === 50 && batch.every((r) => r === "OK"));

  // Server -ERR rejection
  let serverErr = false;
  try {
    await client.send("BADCMD");
  } catch (e) {
    serverErr = e instanceof Error && e.message.includes("unknown command");
  }
  check("server -ERR rejects", serverErr);

  // Close rejects subsequent commands
  client.close();
  let closedErr = false;
  try {
    await client.ping();
  } catch {
    closedErr = true;
  }
  check("command after close throws", closedErr);
} finally {
  client.close();
  srv1.proc.kill();
  await srv1.proc.wait();
}

// 3. AUTH + SELECT handshake test
const srv2 = await startMockServer("s3cr3t");
const authClient = new Redis(`redis://:s3cr3t@127.0.0.1:${srv2.port}/3`);
try {
  check("auth + select ping", (await authClient.ping()) === "PONG");
  check("auth + select set", (await authClient.set("kdb3", "ok")) === "OK");
  check("auth + select get", (await authClient.get("kdb3")) === "ok");
} finally {
  authClient.close();
  srv2.proc.kill();
  await srv2.proc.wait();
}

done();
