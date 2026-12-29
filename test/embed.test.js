import { check, done } from "./lib.mjs";

// Outside standalone mode, ff.embed is present and returns empty/false.
check("non-standalone has() is false", ff.embed.has("public/index.html") === false);
check("non-standalone list() is empty", Array.isArray(ff.embed.list()) && ff.embed.list().length === 0);
check("non-standalone stat() is null", ff.embed.stat("public/index.html") === null);

const base = "/tmp/ff-embed-test-" + process.pid;
const pubDir = base + "/public";
const jsDir = pubDir + "/js";
const migDir = base + "/migrations";
const appFile = base + "/app.js";
const binFile = base + "/app-standalone";

try {
  fs.mkdir(jsDir, true);
  fs.mkdir(migDir, true);

  fs.writeFile(pubDir + "/index.html", "<!doctype html><h1>Hello Embed</h1>");
  fs.writeFile(jsDir + "/app.js", "export const v = 1;\n");
  fs.writeFile(migDir + "/001.sql", "CREATE TABLE t (id INT);");
  child_process.execSync(
    "printf '\\000\\001\\002\\377' > '" + pubDir + "/bin.dat'"
  );

  const appCode = `
    const results = [];
    function ok(name, cond) {
      results.push({ name, cond: !!cond });
    }
    ok("has index", ff.embed.has("public/index.html") === true);
    ok("has leading slash", ff.embed.has("/public/index.html") === true);
    ok("has dot slash", ff.embed.has("./public/js/app.js") === true);
    ok("read text", ff.embed.read("public/index.html") === "<!doctype html><h1>Hello Embed</h1>");
    ok("read sql", ff.embed.read("migrations/001.sql") === "CREATE TABLE t (id INT);");
    const b = ff.embed.readBytes("public/bin.dat");
    ok("readBytes", b instanceof Uint8Array && b.length === 4 && b[0] === 0 && b[3] === 255);
    const b2 = ff.embed.read("public/bin.dat", "binary");
    ok("read binary encoding", b2 instanceof Uint8Array && b2.length === 4 && b2[2] === 2);
    const st = ff.embed.stat("public/index.html");
    ok("stat", st && st.size === 35 && st.contentType === "text/html; charset=utf-8" && typeof st.crc32 === "number");
    const all = ff.embed.list();
    ok("list all", all.length === 4);
    const pubList = ff.embed.list("public/");
    ok("list prefix", pubList.length === 3);
    let missingThrew = false;
    try { ff.embed.read("public/nope.txt"); } catch (_) { missingThrew = true; }
    ok("missing throws", missingThrew);
    let travThrew = false;
    try { ff.embed.read("../etc/passwd"); } catch (_) { travThrew = true; }
    ok("traversal throws", travThrew);
    console.log("EMBED_RESULTS:" + JSON.stringify(results));
  `;
  fs.writeFile(appFile, appCode);

  const comp = child_process.spawn(process.argv[0], [
    "compile",
    appFile,
    "--standalone",
    "--embed",
    pubDir,
    "--embed=" + migDir,
    "-o",
    binFile,
  ]);
  const cst = await comp.wait();
  const cout = new TextDecoder().decode(comp.stderr) + new TextDecoder().decode(comp.stdout);
  check("standalone compile with --embed succeeds", cst.code === 0 && cout.includes("4 embedded assets"));

  // Delete source asset directories before running the standalone binary.
  fs.rm(pubDir, true);
  fs.rm(migDir, true);
  fs.rm(appFile);

  const run = child_process.spawn(binFile, []);
  const rst = await run.wait();
  const rout = new TextDecoder().decode(run.stderr) + new TextDecoder().decode(run.stdout);
  check("standalone binary exits 0", rst.code === 0);

  const line = rout.split("\n").find((l) => l.startsWith("EMBED_RESULTS:"));
  check("standalone binary printed results", !!line);
  if (line) {
    const parsed = JSON.parse(line.slice("EMBED_RESULTS:".length));
    for (const r of parsed) {
      check("standalone: " + r.name, r.cond);
    }
  }
} finally {
  try { fs.rm(base, true); } catch (_) {}
}

done("embed");
