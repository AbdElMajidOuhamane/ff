// Minimal WPT testharness.js runner for fairyfly (ff)
// Usage: ff --allow-all test/wpt/harness.js <wptRoot> <testFile>

const argv = process.argv;
const hIdx = argv.findIndex((a) => a.endsWith("harness.js"));
const posArgs = argv.slice(hIdx + 1).filter((a) => !a.startsWith("--"));
const wptRoot = posArgs[0];
const testFile = posArgs[1];

if (!wptRoot || !testFile) {
  console.error("Usage: ff --allow-all test/wpt/harness.js <wptRoot> <testFile>");
  process.exit(2);
}

const relPath = testFile.startsWith(wptRoot)
  ? testFile.slice(wptRoot.length).replace(/^\/+/, "")
  : testFile;

globalThis.self = globalThis;
globalThis.location = new URL("http://localhost:8000/" + relPath);
if (!globalThis.GLOBAL) {
  globalThis.GLOBAL = {
    isWindow() { return false; },
    isWorker() { return true; },
    isShadowRealm() { return false; },
  };
}

function dirname(p) {
  const idx = p.lastIndexOf("/");
  return idx === -1 ? "." : p.slice(0, idx);
}

function normalizePath(p) {
  const parts = [];
  for (const seg of p.split("/")) {
    if (!seg || seg === ".") continue;
    if (seg === "..") {
      if (parts.length > 0 && parts[parts.length - 1] !== "..") parts.pop();
    } else {
      parts.push(seg);
    }
  }
  return (p.startsWith("/") ? "/" : "") + parts.join("/");
}

function resolveWptPath(ref, baseDir) {
  const clean = ref.split("?")[0].split("#")[0];
  if (clean.startsWith("http://localhost:8000/")) {
    return normalizePath(wptRoot + "/" + clean.slice("http://localhost:8000/".length));
  }
  if (clean.startsWith("/")) {
    return normalizePath(wptRoot + clean);
  }
  return normalizePath(baseDir + "/" + clean);
}

function loadScript(filePath) {
  const code = fs.readFile(filePath);
  (0, eval)(code + "\n//# sourceURL=" + filePath);
}

let reported = false;
function emitResult(payload, exitCode) {
  if (reported) return;
  reported = true;
  console.log("__WPT_RESULT__:" + JSON.stringify(payload));
  process.exit(exitCode);
}

setTimeout(() => {
  emitResult(
    {
      harnessStatus: 2,
      timeout: true,
      total: 0,
      passed: 0,
      failed: 1,
      failures: [{ name: "harness", message: "Test timed out after 8000ms" }],
    },
    2
  );
}, 8000);

try {
  loadScript(wptRoot + "/resources/testharness.js");
  setup({ explicit_timeout: true });

  add_completion_callback((tests, harnessStatus) => {
    const statusNum = harnessStatus && typeof harnessStatus.status === "number" ? harnessStatus.status : 0;
    let passed = 0;
    let failed = 0;
    const failures = [];
    for (const t of tests) {
      if (t.status === 0) {
        passed += 1;
      } else {
        failed += 1;
        if (failures.length < 10) {
          failures.push({
            name: t.name || "(unnamed)",
            message: t.message || `status=${t.status}`,
          });
        }
      }
    }
    const ok = statusNum === 0 && failed === 0;
    emitResult(
      {
        harnessStatus: statusNum,
        total: tests.length,
        passed,
        failed,
        failures,
      },
      ok ? 0 : 1
    );
  });

  const testSrc = fs.readFile(testFile);
  const testDir = dirname(testFile);

  const origFetch = globalThis.fetch;
  globalThis.fetch = async function wptFetch(input, init) {
    const urlStr = typeof input === "string" ? input : input && input.url ? input.url : String(input);
    if ((!urlStr.startsWith("http://") && !urlStr.startsWith("https://")) || urlStr.startsWith("http://localhost:8000/")) {
      const localPath = resolveWptPath(urlStr, testDir);
      if (fs.exists(localPath)) {
        const body = fs.readFile(localPath);
        return new Response(body, { status: 200, headers: { "content-type": "application/json" } });
      }
      return new Response("Not Found", { status: 404 });
    }
    return origFetch(input, init);
  };

  const parts = [];
  const loaded = new Set();
  for (const line of testSrc.split("\n")) {
    const m = /^\/\/\s*META:\s*script=(.+)$/.exec(line.trim());
    if (!m) continue;
    const depPath = resolveWptPath(m[1].trim(), testDir);
    if (!loaded.has(depPath) && fs.exists(depPath)) {
      loaded.add(depPath);
      parts.push(fs.readFile(depPath) + "\n//# sourceURL=" + depPath);
    }
  }
  parts.push(testSrc + "\n//# sourceURL=" + testFile);
  (0, eval)(parts.join("\n;\n"));
  if (typeof done === "function") {
    // Only call done() for synchronous tests that did not declare async_test/promise_test?
    // testharness.js auto-completes once loaded unless explicit_done is set.
  }
} catch (err) {
  emitResult(
    {
      harnessStatus: 1,
      total: 0,
      passed: 0,
      failed: 1,
      failures: [
        {
          name: "eval",
          message: err && err.message ? `${err.name || "Error"}: ${err.message}` : String(err),
        },
      ],
    },
    1
  );
}
