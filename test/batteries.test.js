import { check, done } from "./lib.mjs";

const decoder = new TextDecoder();
function decode(v) {
  return v ? decoder.decode(v) : "";
}

// 1. TypeScript type-stripping (.ts execution, import, and ff compile .ts -> .ffbc)
const tmpDir = "/tmp/ff-batteries-" + process.pid;
fs.mkdir(tmpDir, true);
fs.writeFile(
  tmpDir + "/mod.ts",
  `export interface User { id: number; name: string; }
export function greet(u: User): string {
  return "hi:" + u.name;
}
`
);
fs.writeFile(
  tmpDir + "/app.ts",
  `import { greet, type User } from "./mod.js";
const u: User = { id: 1, name: "fairyfly" };
const msg: string = greet(u) as string;
console.log(msg);
`
);

const tsRun = child_process.spawn(process.argv[0], [tmpDir + "/app.ts", "--allow-all"]);
const tsSt = await tsRun.wait();
const tsOut = decode(tsRun.stdout) + decode(tsRun.stderr);
check("ts direct run + .ts import", tsSt.code === 0 && tsOut.includes("hi:fairyfly"));

const ffbcPath = tmpDir + "/app.ffbc";
const tsCompile = child_process.spawn(process.argv[0], ["compile", tmpDir + "/app.ts", "-o", ffbcPath]);
const compSt = await tsCompile.wait();
check("ts compile to ffbc", compSt.code === 0);

const ffbcRun = child_process.spawn(process.argv[0], [ffbcPath, "--allow-all"]);
const ffbcSt = await ffbcRun.wait();
const ffbcOut = decode(ffbcRun.stdout) + decode(ffbcRun.stderr);
check("compiled ffbc executes", ffbcSt.code === 0 && ffbcOut.includes("hi:fairyfly"));

fs.rm(tmpDir, true);

// 2. Native JWT
const token = jwt.sign(
  { sub: "u_1", role: "admin" },
  "super-secret",
  { alg: "HS256", expiresIn: 60, issuer: "ff", audience: "api" }
);
const verified = jwt.verify(token, "super-secret", { issuer: "ff", audience: "api" });
check("jwt sign + verify HS256", verified.sub === "u_1" && verified.role === "admin");

let jwtRejected = false;
try {
  jwt.verify(token, "wrong-secret");
} catch (_) {
  jwtRejected = true;
}
check("jwt rejects wrong secret", jwtRejected);

const token512 = jwt.sign({ a: 1 }, "k512", { alg: "HS512" });
check("jwt HS512", jwt.verify(token512, "k512").a === 1);

const decoded = jwt.decode(token);
check("jwt decode", decoded.header.alg === "HS256" && decoded.payload.sub === "u_1");

// 3. Native S3 / R2 SigV4 client
const s3 = new S3Client({
  endpoint: "https://s3.us-east-1.amazonaws.com",
  region: "us-east-1",
  bucket: "my-bucket",
  accessKeyId: "AKIAIOSFODNN7EXAMPLE",
  secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
});
const signed = s3.signHeaders("GET", "/hello.txt", "");
check(
  "S3Client signHeaders",
  typeof signed.authorization === "string" &&
    signed.authorization.startsWith("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/") &&
    typeof signed["x-amz-date"] === "string" &&
    signed["x-amz-content-sha256"] === "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
);
const presigned = s3.presign("GET", "hello.txt", 300, { amzDate: "20261206T000000Z" });
check(
  "S3Client presign",
  presigned.includes("X-Amz-Algorithm=AWS4-HMAC-SHA256") &&
    presigned.includes("X-Amz-Expires=300") &&
    presigned.includes("X-Amz-Signature=")
);

// 4. Native Schema validator
const UserSchema = new Schema({
  type: "object",
  additionalProperties: false,
  properties: {
    id: { type: "string", format: "uuid" },
    email: { type: "string", format: "email" },
    age: { type: "integer", min: 18, max: 120 },
    role: { type: "string", enum: ["admin", "user"] },
    tags: { type: "array", items: { type: "string" }, minItems: 1 },
    bio: { type: "string", optional: true, nullable: true },
  },
});
const goodUser = {
  id: "550e8400-e29b-41d4-a716-446655440000",
  email: "dev@fairyfly.dev",
  age: 28,
  role: "admin",
  tags: ["zig"],
};
const spOk = UserSchema.safeParse(goodUser);
check("Schema safeParse ok", spOk.ok === true && spOk.data.email === "dev@fairyfly.dev");

const spBad = UserSchema.safeParse({
  id: "bad-uuid",
  email: "bad",
  age: 10,
  role: "guest",
  tags: [],
  extra: 1,
});
check("Schema safeParse errors", spBad.ok === false && spBad.errors.length >= 5);

let schemaThrew = false;
try {
  UserSchema.parse({ id: "bad" });
} catch (_) {
  schemaThrew = true;
}
check("Schema.parse throws on invalid", schemaThrew);

const vRes = validate({ type: "string", format: "url" }, "https://fairyfly.dev");
check("validate() helper", vRes.ok === true);

// 5. Cookies, Cache, RateLimiter
const parsedCookies = cookies.parse('sid=xyz; theme="dark"; empty=');
check("cookies.parse", parsedCookies.sid === "xyz" && parsedCookies.theme === "dark");
const setCookie = cookies.serialize("sid", "xyz", {
  httpOnly: true,
  secure: true,
  sameSite: "strict",
  path: "/",
  maxAge: 3600,
});
check(
  "cookies.serialize",
  setCookie === "sid=xyz; Max-Age=3600; Path=/; HttpOnly; Secure; SameSite=Strict"
);

const cache = new Cache({ maxSize: 2 });
cache.set("k1", { v: 1 });
cache.set("k2", { v: 2 });
cache.get("k1"); // refresh k1 so k2 is LRU
cache.set("k3", { v: 3 });
check("Cache LRU eviction", cache.has("k1") && !cache.has("k2") && cache.get("k3").v === 3 && cache.size === 2);

const rl = new RateLimiter({ maxRequests: 2, windowMs: 10000 });
const rl1 = rl.check("127.0.0.1");
const rl2 = rl.check("127.0.0.1");
const rl3 = rl.check("127.0.0.1");
check("RateLimiter fixed window", rl1.allowed && rl1.remaining === 1 && rl2.allowed && rl2.remaining === 0 && !rl3.allowed);

// 6. Structured JSON Logger
const appLog = new Logger({ level: "warn", bindings: { service: "api" } });
const childLog = appLog.child({ reqId: "r-42" });
childLog.setLevel("silent");
childLog.error("silenced");
check("Logger child + levels", appLog.getLevel() === "warn" && childLog.getLevel() === "silent");

done();
