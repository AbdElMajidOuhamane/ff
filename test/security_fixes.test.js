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

done();
