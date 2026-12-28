#!/usr/bin/env node
// Official WPT WinterTC Test Runner for fairyfly (ff)
// Usage: node test/wpt/runner.mjs [--wpt=/tmp/wpt] [--ff=./zig-out/bin/ff] [suite...]

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const args = process.argv.slice(2);
const wptArg = args.find((a) => a.startsWith("--wpt="));
const ffArg = args.find((a) => a.startsWith("--ff="));
const wptRoot = path.resolve(wptArg ? wptArg.slice("--wpt=".length) : "/tmp/wpt");
const ffBin = path.resolve(ffArg ? ffArg.slice("--ff=".length) : "./zig-out/bin/ff");
const cliSuites = args.filter((a) => !a.startsWith("--"));

const DEFAULT_SUITES = [
  "dom/abort",
  "dom/events",
  "encoding",
  "compression",
  "streams/queuing-strategies",
  "FileAPI/blob",
  "FileAPI/file",
  "url",
  "webidl/ecmascript-binding",
];

const suites = cliSuites.length > 0 ? cliSuites : DEFAULT_SUITES;

if (!fs.existsSync(path.join(wptRoot, "resources", "testharness.js"))) {
  console.error(`WPT testharness.js not found under ${wptRoot}. See test/wpt/README.md`);
  process.exit(2);
}

function collectAnyJs(targetPath) {
  const out = [];
  if (fs.existsSync(targetPath)) {
    const st = fs.statSync(targetPath);
    if (st.isFile()) {
      if (targetPath.endsWith(".any.js")) out.push(targetPath);
      return out;
    }
    for (const ent of fs.readdirSync(targetPath, { withFileTypes: true })) {
      const full = path.join(targetPath, ent.name);
      if (ent.isDirectory()) {
        out.push(...collectAnyJs(full));
      } else if (ent.isFile() && ent.name.endsWith(".any.js")) {
        const head = fs.readFileSync(full, "utf8").slice(0, 1024);
        // Skip tests explicitly restricted to Window-only (DOM/HTMLDocument/iframe)
        const gMatch = /^\/\/\s*META:\s*global=(.+)$/m.exec(head);
        if (gMatch) {
          const globals = gMatch[1].split(",").map((s) => s.trim());
          if (globals.length === 1 && globals[0] === "window") continue;
        }
        out.push(full);
      }
    }
    return out.sort();
  }
  // Support file-prefix suites like "streams/queuing-strategies" matching queuing-strategies.any.js
  const parentDir = path.dirname(targetPath);
  const basePrefix = path.basename(targetPath);
  if (fs.existsSync(parentDir) && fs.statSync(parentDir).isDirectory()) {
    for (const ent of fs.readdirSync(parentDir, { withFileTypes: true })) {
      if (ent.isFile() && ent.name.startsWith(basePrefix) && ent.name.endsWith(".any.js")) {
        out.push(path.join(parentDir, ent.name));
      }
    }
  }
  return out.sort();
}

const harnessPath = path.resolve("test/wpt/harness.js");
const summary = [];
const allFailures = [];

let grandFilesTotal = 0;
let grandFilesPassed = 0;
let grandSubTotal = 0;
let grandSubPassed = 0;

for (const suite of suites) {
  const files = collectAnyJs(path.join(wptRoot, suite));
  let filesPassed = 0;
  let subTotal = 0;
  let subPassed = 0;
  let subFailed = 0;

  for (const f of files) {
    const res = spawnSync(ffBin, ["--allow-all", harnessPath, wptRoot, f], {
      encoding: "utf8",
      timeout: 10000,
      maxBuffer: 8 * 1024 * 1024,
    });
    const combined = `${res.stdout || ""}\n${res.stderr || ""}`;
    const line = combined.split("\n").find((l) => l.includes("__WPT_RESULT__:"));
    let parsed = null;
    if (line) {
      try {
        parsed = JSON.parse(line.slice(line.indexOf("__WPT_RESULT__:") + "__WPT_RESULT__:".length));
      } catch {}
    }
    if (!parsed) {
      subTotal += 1;
      subFailed += 1;
      allFailures.push({
        suite,
        file: path.relative(wptRoot, f),
        reason: res.error ? res.error.message : `crash/exit=${res.status}: ${combined.trim().slice(0, 200)}`,
      });
      continue;
    }

    const t = parsed.total || (parsed.passed + parsed.failed) || 1;
    const p = parsed.passed || 0;
    const fl = parsed.failed || 0;
    subTotal += t;
    subPassed += p;
    subFailed += fl;
    if (parsed.harnessStatus === 0 && fl === 0 && t > 0) {
      filesPassed += 1;
    } else if (parsed.failures && parsed.failures.length > 0) {
      allFailures.push({
        suite,
        file: path.relative(wptRoot, f),
        reason: `${parsed.failures[0].name}: ${parsed.failures[0].message}`,
      });
    }
  }

  grandFilesTotal += files.length;
  grandFilesPassed += filesPassed;
  grandSubTotal += subTotal;
  grandSubPassed += subPassed;

  const pct = subTotal > 0 ? ((subPassed / subTotal) * 100).toFixed(1) : "0.0";
  summary.push({ suite, files: files.length, filesPassed, subTotal, subPassed, subFailed, pct });
  console.log(
    `${suite.padEnd(28)} | files ${String(filesPassed).padStart(2)}/${String(files.length).padEnd(2)} | ` +
      `subtests ${String(subPassed).padStart(4)}/${String(subTotal).padEnd(4)} (${pct}%)`
  );
}

const grandPct = grandSubTotal > 0 ? ((grandSubPassed / grandSubTotal) * 100).toFixed(1) : "0.0";
console.log("-".repeat(78));
console.log(
  `${"TOTAL".padEnd(28)} | files ${String(grandFilesPassed).padStart(2)}/${String(grandFilesTotal).padEnd(2)} | ` +
    `subtests ${String(grandSubPassed).padStart(4)}/${String(grandSubTotal).padEnd(4)} (${grandPct}%)`
);

fs.writeFileSync(
  path.resolve("test/wpt/results.json"),
  JSON.stringify({ wptRoot, ffBin, grandPct, grandSubPassed, grandSubTotal, summary, failures: allFailures }, null, 2)
);
