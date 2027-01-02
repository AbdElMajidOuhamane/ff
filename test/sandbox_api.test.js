// ff.Sandbox integration tests — stateless OS-process execution sandbox.

const isLinux = process.platform === "linux";
const tmpBase = `/tmp/ff-sbx-test-${process.pid}-${Date.now()}`;
let failed = 0;
let passed = 0;

function assert(cond, msg) {
  if (!cond) throw new Error(msg || "assertion failed");
}

function decode(bytes) {
  return new TextDecoder().decode(bytes || new Uint8Array(0));
}

async function runSelf(args, opts = {}) {
  const proc = child_process.spawn(process.argv[0], args, {
    stdio: "pipe",
    ...opts,
  });
  const status = await proc.wait();
  return {
    code: status.code,
    signal: status.signal,
    stdout: decode(proc.stdout),
    stderr: decode(proc.stderr),
  };
}

async function test(name, fn) {
  try {
    await fn();
    passed++;
    console.log(`  PASS ${name}`);
  } catch (e) {
    failed++;
    console.log(`  FAIL ${name}: ${e && e.message ? e.message : e}`);
  }
}

async function main() {
  fs.mkdir(tmpBase, { recursive: true });
  const allowedFile = `${tmpBase}/allowed.txt`;
  const deniedFile = `${tmpBase}/denied.txt`;
  const scriptFile = `${tmpBase}/plugin.js`;
  const writeFile = `${tmpBase}/written.txt`;
  fs.writeFile(allowedFile, "ALLOWED_DATA");
  fs.writeFile(deniedFile, "SECRET_DATA");
  // Pre-create target file so Linux Landlock can attach a path_beneath rule to its inode.
  fs.writeFile(writeFile, "");
  fs.writeFile(
    scriptFile,
    `
const out = fs.readFile(${JSON.stringify(allowedFile)});
let blocked = false;
try { fs.readFile(${JSON.stringify(deniedFile)}); } catch { blocked = true; }
process.stdout.write(JSON.stringify({ out, blocked }));
`
  );

  // 1. Basic run
  await test("basic run returns stdout/stderr/exitCode", async () => {
    const sbx = new ff.Sandbox();
    assert(sbx.closed === false, "should start open");
    assert(sbx.kernelSandboxed === isLinux, `expected kernelSandboxed=${isLinux}`);
    const r = await sbx.run('process.stdout.write("hello\\n"); console.error("warn");');
    assert(r.exitCode === 0, `expected exitCode 0, got ${r.exitCode}`);
    assert(r.signal === null, `expected signal null, got ${r.signal}`);
    assert(r.timedOut === false, "should not time out");
    assert(r.truncated === false, "should not truncate");
    assert(r.kernelSandboxed === isLinux, "result kernelSandboxed mismatch");
    assert(r.stdout === "hello\n", `unexpected stdout: ${JSON.stringify(r.stdout)}`);
    assert(r.stderr.includes("warn"), `unexpected stderr: ${JSON.stringify(r.stderr)}`);
    await sbx.close();
    assert(sbx.closed === true, "should be closed");
  });

  // 2. Stateless isolation between consecutive runs
  await test("consecutive runs are stateless", async () => {
    const sbx = new ff.Sandbox();
    const r1 = await sbx.run("globalThis.leaked = 123; process.stdout.write(String(globalThis.leaked));");
    const r2 = await sbx.run("process.stdout.write(typeof globalThis.leaked);");
    assert(r1.stdout === "123", `run 1 failed: ${JSON.stringify(r1)}`);
    assert(r2.stdout === "undefined", `state leaked: ${r2.stdout}`);
    await sbx.close();
  });

  // 3. Thrown errors report non-zero exitCode and stderr
  await test("uncaught error sets non-zero exitCode", async () => {
    const sbx = new ff.Sandbox();
    const r = await sbx.run('throw new Error("boom");');
    assert(r.exitCode !== 0 && r.exitCode !== null, `expected non-zero exitCode, got ${r.exitCode}`);
    assert(r.stderr.includes("boom"), `expected boom in stderr, got ${JSON.stringify(r.stderr)}`);
    await sbx.close();
  });

  // 4. Default zero-privilege isolation (even when parent has --allow-all)
  await test("default sandbox denies fs, env, run, ffi, net", async () => {
    const sbx = new ff.Sandbox();
    const r = await sbx.run(`
const results = {};
try { fs.readFile("/etc/hosts"); results.read = "ok"; } catch { results.read = "denied"; }
try { fs.writeFile("${tmpBase}/escape.txt", "x"); results.write = "ok"; } catch { results.write = "denied"; }
results.path = typeof process.env.PATH;
try { child_process.execSync("echo hi"); results.run = "ok"; } catch { results.run = "denied"; }
try { ffi.dlopen("libSystem.B.dylib", {}); results.ffi = "ok"; } catch { results.ffi = "denied"; }
process.stdout.write(JSON.stringify(results));
`);
    assert(r.exitCode === 0, `exitCode=${r.exitCode} stderr=${r.stderr}`);
    const res = JSON.parse(r.stdout);
    assert(res.read === "denied", `read escaped: ${r.stdout}`);
    assert(res.write === "denied", `write escaped: ${r.stdout}`);
    assert(res.path === "undefined", `PATH leaked: ${res.path}`);
    assert(res.run === "denied", `run escaped: ${r.stdout}`);
    assert(res.ffi === "denied", `ffi escaped: ${r.stdout}`);
    await sbx.close();
  });

  // 5. Scoped allowRead/allowWrite
  await test("scoped allowRead and allowWrite work and block siblings", async () => {
    const sbx = new ff.Sandbox({
      allowRead: [allowedFile],
      allowWrite: [writeFile],
    });
    const r = await sbx.run(`
const data = fs.readFile(${JSON.stringify(allowedFile)});
let deniedRead = false;
try { fs.readFile(${JSON.stringify(deniedFile)}); } catch { deniedRead = true; }
fs.writeFile(${JSON.stringify(writeFile)}, data + "_OK");
let deniedWrite = false;
try { fs.writeFile("${tmpBase}/other.txt", "bad"); } catch { deniedWrite = true; }
process.stdout.write(JSON.stringify({ data, deniedRead, deniedWrite }));
`);
    assert(r.exitCode === 0, `exitCode=${r.exitCode} stderr=${r.stderr}`);
    const res = JSON.parse(r.stdout);
    assert(res.data === "ALLOWED_DATA", "allowed read failed");
    assert(res.deniedRead === true, "sibling read should be denied");
    assert(res.deniedWrite === true, "sibling write should be denied");
    assert(fs.readFile(writeFile) === "ALLOWED_DATA_OK", "allowed write did not persist");
    await sbx.close();
  });

  // 6. Scoped allowEnv passes only allowed safe vars; dangerous env keys rejected
  await test("scoped allowEnv passes safe var and blocks dangerous keys", async () => {
    const res = await runSelf(
      [
        "--allow-run",
        "--allow-env=SANDBOX_SAFE_VAR",
        "-e",
        `
const sbx = new ff.Sandbox({ allowEnv: ["SANDBOX_SAFE_VAR"] });
sbx.run('process.stdout.write(JSON.stringify({ safe: process.env.SANDBOX_SAFE_VAR, path: process.env.PATH ?? null }));')
  .then((r) => {
    process.stdout.write(r.stdout);
    return sbx.close();
  });
`,
      ],
      { env: { SANDBOX_SAFE_VAR: "ok123" } }
    );
    assert(res.code === 0, `child failed: ${res.stderr}`);
    const out = JSON.parse(res.stdout);
    assert(out.safe === "ok123", `expected safe=ok123, got ${res.stdout}`);
    assert(out.path === null, `expected PATH scrubbed, got ${res.stdout}`);

    for (const bad of ["PATH", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES", "FF_MAX_HEAP", "NODE_OPTIONS"]) {
      let threw = false;
      try {
        new ff.Sandbox({ allowEnv: [bad] });
      } catch {
        threw = true;
      }
      assert(threw, `expected constructor to reject ${bad}`);
    }
  });

  // 7. Strict privilege attenuation when parent is narrower
  await test("strict attenuation enforced against narrower parent", async () => {
    const res = await runSelf([
      "--allow-run",
      `--allow-read=${tmpBase}`,
      "-e",
      `
let readDenied = false;
try { new ff.Sandbox({ allowRead: ["/etc/hosts"] }); } catch { readDenied = true; }
let netDenied = false;
try { new ff.Sandbox({ allowNet: ["example.com:443"] }); } catch { netDenied = true; }
let writeDenied = false;
try { new ff.Sandbox({ allowWrite: ["${tmpBase}/w.txt"] }); } catch { writeDenied = true; }
process.stdout.write(JSON.stringify({ readDenied, netDenied, writeDenied }));
`,
    ]);
    assert(res.code === 0, `child failed: ${res.stderr}`);
    const out = JSON.parse(res.stdout);
    assert(out.readDenied === true, "unpermitted allowRead should throw");
    assert(out.netDenied === true, "unpermitted allowNet should throw");
    assert(out.writeDenied === true, "unpermitted allowWrite should throw");
  });

  // 8. Timeout enforcement (hard SIGKILL deadline)
  await test("timeoutMs kills infinite loop deterministically", async () => {
    const sbx = new ff.Sandbox({ timeoutMs: 150 });
    const t0 = Date.now();
    const r = await sbx.run("while (true) {}");
    const dt = Date.now() - t0;
    assert(r.timedOut === true, `expected timedOut=true, got ${JSON.stringify(r)}`);
    assert(r.signal === "SIGKILL", `expected SIGKILL, got ${r.signal}`);
    assert(dt < 3000, `timeout took too long: ${dt}ms`);
    await sbx.close();
  });

  // 9. Output truncation
  await test("maxOutputBytes truncates large stdout", async () => {
    const sbx = new ff.Sandbox({ maxOutputBytes: 1024 });
    const r = await sbx.run('process.stdout.write("A".repeat(20000));');
    assert(r.truncated === true, `expected truncated=true, got ${JSON.stringify(r)}`);
    assert(r.stdout.length <= 1024, `stdout exceeded cap: ${r.stdout.length}`);
    await sbx.close();
  });

  // 10. runFile executes allowed script and rejects missing/directory paths
  await test("runFile executes script cleanly with scoped permissions", async () => {
    const sbx = new ff.Sandbox({ allowRead: [allowedFile] });
    const r = await sbx.runFile(scriptFile);
    assert(r.exitCode === 0, `exitCode=${r.exitCode} stderr=${r.stderr}`);
    const out = JSON.parse(r.stdout);
    assert(out.out === "ALLOWED_DATA", "runFile allowed read failed");
    assert(out.blocked === true, "runFile sibling read should be denied");

    let missingRejected = false;
    try { await sbx.runFile(`${tmpBase}/does-not-exist.js`); } catch { missingRejected = true; }
    assert(missingRejected, "missing file should reject");

    let dirRejected = false;
    try { await sbx.runFile(tmpBase); } catch { dirRejected = true; }
    assert(dirRejected, "directory path should reject");

    await sbx.close();
  });

  // 11. Concurrency, close-mid-run, idempotent close, reentrancy safety
  await test("close kills in-flight run and is idempotent", async () => {
    const sbx = new ff.Sandbox({ timeoutMs: 30000 });
    const runPromise = sbx.run("while (true) {}");
    await new Promise((res) => setTimeout(res, 50));

    let overlapRejected = false;
    try { await sbx.run('process.stdout.write("1")'); } catch { overlapRejected = true; }
    assert(overlapRejected, "overlapping run should reject");

    const closePromise = sbx.close();
    assert(sbx.closed === true, "closed getter should turn true immediately");
    await closePromise;
    await sbx.close(); // idempotent

    let runRejected = false;
    try { await runPromise; } catch { runRejected = true; }
    assert(runRejected, "in-flight run should reject on close");

    let afterCloseRejected = false;
    try { await sbx.run('process.stdout.write("1")'); } catch { afterCloseRejected = true; }
    assert(afterCloseRejected, "run after close should reject");
  });

  await test("reentrant toString calling close does not crash", async () => {
    const sbx = new ff.Sandbox();
    let rejected = false;
    try {
      await sbx.run({
        toString() {
          sbx.close();
          return 'process.stdout.write("1")';
        },
      });
    } catch {
      rejected = true;
    }
    assert(rejected, "run should reject after reentrant close");
    await sbx.close();
  });

  await test("multiple sandboxes run in parallel", async () => {
    const list = [new ff.Sandbox(), new ff.Sandbox(), new ff.Sandbox()];
    const results = await Promise.all(
      list.map((s, idx) => s.run(`process.stdout.write(String(${idx * 10}));`))
    );
    assert(results[0].stdout === "0", `sbx 0 wrong: ${JSON.stringify(results[0])}`);
    assert(results[1].stdout === "10", `sbx 1 wrong: ${JSON.stringify(results[1])}`);
    assert(results[2].stdout === "20", `sbx 2 wrong: ${JSON.stringify(results[2])}`);
    await Promise.all(list.map((s) => s.close()));
  });

  // 12. kernelSandbox modes
  await test("kernelSandbox modes behave per platform", async () => {
    if (isLinux) {
      const req = new ff.Sandbox({ kernelSandbox: "required" });
      assert(req.kernelSandboxed === true, "expected kernelSandboxed=true on Linux");
      const r1 = await req.run('process.stdout.write("42")');
      assert(r1.exitCode === 0 && r1.stdout === "42" && r1.kernelSandboxed === true, "required run failed");
      await req.close();

      const off = new ff.Sandbox({ kernelSandbox: "off" });
      assert(off.kernelSandboxed === false, "expected kernelSandboxed=false for off");
      const r2 = await off.run('process.stdout.write("7")');
      assert(r2.exitCode === 0 && r2.stdout === "7" && r2.kernelSandboxed === false, "off run failed");
      await off.close();
    } else {
      let threw = false;
      try {
        new ff.Sandbox({ kernelSandbox: "required" });
      } catch {
        threw = true;
      }
      assert(threw, "kernelSandbox: required must fail closed off Linux");
    }
  });

  // 13. permissions.revoke invalidates subsequent sandbox run
  await test("permissions.revoke blocks subsequent sandbox run", async () => {
    const res = await runSelf([
      "--allow-run",
      `--allow-read=${tmpBase}`,
      "-e",
      `
const sbx = new ff.Sandbox({ allowRead: [${JSON.stringify(allowedFile)}] });
permissions.revoke({ name: "read" });
sbx.run('process.stdout.write("1")').then(
  () => process.stdout.write("ALLOWED"),
  () => process.stdout.write("DENIED")
).finally(() => sbx.close());
`,
    ]);
    assert(res.code === 0, `child failed: ${res.stderr}`);
    assert(res.stdout === "DENIED", `expected DENIED, got ${JSON.stringify(res.stdout)}`);
  });

  // 14. Flag injection & invalid options rejected
  await test("invalid options and flag injection rejected", async () => {
    const badOpts = [
      { timeoutMs: 0 },
      { timeoutMs: 999999 },
      { maxHeapMb: 4 },
      { maxOutputBytes: 99 * 1024 * 1024 },
      { kernelSandbox: "bogus" },
      { allowRead: ["--allow-all"] },
      { allowNet: ["*."] },
    ];
    for (const o of badOpts) {
      let threw = false;
      try { new ff.Sandbox(o); } catch { threw = true; }
      assert(threw, `expected rejection for ${JSON.stringify(o)}`);
    }
  });

  // 15. Nested ff.Sandbox inside a sandbox child is blocked
  await test("nested ff.Sandbox is rejected inside child", async () => {
    const sbx = new ff.Sandbox({ kernelSandbox: "off" });
    const r = await sbx.run(`
try {
  new ff.Sandbox();
  process.stdout.write("NESTED_ALLOWED");
} catch (e) {
  process.stdout.write("NESTED_BLOCKED:" + e.message);
}
`);
    assert(r.exitCode === 0, `exitCode=${r.exitCode} stderr=${r.stderr}`);
    assert(r.stdout.startsWith("NESTED_BLOCKED:"), `nested sandbox escaped: ${r.stdout}`);
    await sbx.close();
  });

  // 16. Comma-containing parent deny path fails closed
  await test("comma-containing deny path fails closed", async () => {
    const res = await runSelf([
      "--allow-run",
      `--allow-read=${tmpBase}`,
      "-e",
      `
permissions.revoke({ name: "read", path: ${JSON.stringify(tmpBase + "/secret,key")} });
const sbx = new ff.Sandbox({ allowRead: [${JSON.stringify(tmpBase)}] });
sbx.run('process.stdout.write("OK")').then(
  () => process.stdout.write("ALLOWED"),
  () => process.stdout.write("FAILED_CLOSED")
).finally(() => sbx.close());
`,
    ]);
    assert(res.code === 0, `child failed: ${res.stderr}`);
    assert(res.stdout === "FAILED_CLOSED", `expected FAILED_CLOSED, got ${JSON.stringify(res.stdout)}`);
  });

  // 17. runFile disables entry_dir module-import carve-out
  await test("runFile cannot import sibling module without allowRead", async () => {
    const impDir = `${tmpBase}/imp`;
    fs.mkdir(impDir, true);
    const secretMod = `${impDir}/secret.js`;
    const entryMod = `${impDir}/entry.js`;
    fs.writeFile(secretMod, "export const secret = 'TOP_SECRET';\n");
    fs.writeFile(
      entryMod,
      `
import("./secret.js").then(
  (m) => process.stdout.write("LEAKED:" + m.secret),
  () => process.stdout.write("BLOCKED")
);
`
    );
    const sbx = new ff.Sandbox({ allowRead: [], kernelSandbox: "off" });
    const r = await sbx.runFile(entryMod);
    assert(r.stdout === "BLOCKED", `expected sibling import BLOCKED, got ${JSON.stringify(r.stdout)} stderr=${r.stderr}`);
    await sbx.close();
  });

  // 18. runFile rejects FIFO without blocking
  await test("runFile rejects FIFO without blocking", async () => {
    const fifoPath = `${tmpBase}/test.fifo`;
    const mk = child_process.spawn("mkfifo", [fifoPath]);
    await mk.wait();
    const sbx = new ff.Sandbox({ allowRead: [fifoPath] });
    const t0 = Date.now();
    let rejected = false;
    try {
      await sbx.runFile(fifoPath);
    } catch {
      rejected = true;
    }
    const dt = Date.now() - t0;
    assert(rejected, "FIFO runFile should reject");
    assert(dt < 2000, `FIFO runFile blocked for ${dt}ms`);
    await sbx.close();
  });

  // 19. -e payload starting with --allow-all is never parsed as a flag
  await test("run('--allow-all') does not grant permissions", async () => {
    const sbx = new ff.Sandbox();
    const r = await sbx.run("--allow-all");
    assert(r.exitCode !== 0, "invalid JS should fail");
    await sbx.close();
  });

  // 20. ff.Sandbox requires --allow-run
  await test("ff.Sandbox denied without --allow-run", async () => {
    const res = await runSelf([
      "-e",
      `
try {
  new ff.Sandbox();
  process.stdout.write("ALLOWED");
} catch (e) {
  process.stdout.write("DENIED:" + (e && e.name ? e.name : e));
}
`,
    ]);
    assert(res.code === 0, `child failed: ${res.stderr}`);
    assert(res.stdout.startsWith("DENIED:"), `expected denial without --allow-run, got ${JSON.stringify(res.stdout)}`);
  });

  // 21. process.exit kills active sandbox child (no orphan left behind)
  await test("process.exit kills active sandbox child", async () => {
    const marker = `FF_SBX_ORPHAN_${process.pid}_${Date.now()}`;
    const res = await runSelf([
      "--allow-run",
      "-e",
      `
const s = new ff.Sandbox({ timeoutMs: 60000 });
s.run(${JSON.stringify(`const ${marker} = 1; while (true) {}`)});
setTimeout(() => process.exit(0), 150);
`,
    ]);
    assert(res.code === 0, `parent failed: ${res.stderr}`);
    await new Promise((r) => setTimeout(r, 150));
    const chk = child_process.spawn("sh", ["-c", `ps ax -o command | grep -F ${marker} | grep -v grep | wc -l`], {
      stdio: "pipe",
    });
    await chk.wait();
    const count = parseInt(decode(chk.stdout).trim(), 10);
    assert(count === 0, `expected 0 orphaned sandbox children, found ${count}`);
  });

  fs.rm(tmpBase, { recursive: true });
  console.log(`\n${passed} passed, ${failed} failed`);
  if (failed > 0) process.exit(1);
}

main().catch((e) => {
  console.error(e);
  try { fs.rm(tmpBase, { recursive: true }); } catch {}
  process.exit(1);
});
