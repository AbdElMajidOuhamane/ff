import { check, done } from "./lib.mjs";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ── CircuitBreaker ───────────────────────────────────────────────────
{
  const cb = new CircuitBreaker({
    failureThreshold: 2,
    successThreshold: 2,
    resetTimeoutMs: 40,
    halfOpenMaxCalls: 1,
  });

  check("cb starts closed", cb.state === "closed");
  check("cb exec succeeds", (await cb.exec(async () => 42)) === 42);

  let errCount = 0;
  for (let i = 0; i < 2; i++) {
    try {
      await cb.exec(async () => {
        throw new Error("boom");
      });
    } catch (_) {
      errCount++;
    }
  }
  check("cb trips open after threshold", errCount === 2 && cb.state === "open");

  let openErr = null;
  try {
    await cb.exec(async () => 1);
  } catch (e) {
    openErr = e;
  }
  check("cb rejects while open with CIRCUIT_OPEN", openErr && openErr.code === "CIRCUIT_OPEN");

  await sleep(55);
  check("cb transitions to half-open after timeout", cb.state === "half-open");
  check("cb half-open allows 1 probe", cb.canExecute() === true);
  check("cb half-open caps concurrent probes", cb.canExecute() === false);
  cb.recordFailure();
  check("cb half-open failure trips back to open", cb.state === "open");

  await sleep(55);
  check("cb recovery step 1", (await cb.exec(async () => "a")) === "a");
  check("cb still half-open after 1 success", cb.state === "half-open");
  check("cb recovery step 2", (await cb.exec(async () => "b")) === "b");
  check("cb closes after successThreshold", cb.state === "closed");

  const stats = cb.stats();
  check("cb stats tracks totals", stats.totalFailures === 3 && stats.totalRejected >= 2);

  cb.recordFailure();
  cb.reset();
  check("cb reset restores closed", cb.state === "closed" && cb.stats().failures === 0);

  let badOpts = 0;
  try { new CircuitBreaker({ failureThreshold: 0 }); } catch (_) { badOpts++; }
  try { new CircuitBreaker({ successThreshold: 0 }); } catch (_) { badOpts++; }
  try { new CircuitBreaker({ resetTimeoutMs: 0 }); } catch (_) { badOpts++; }
  try { new CircuitBreaker({ halfOpenMaxCalls: 0 }); } catch (_) { badOpts++; }
  check("cb rejects invalid thresholds", badOpts === 4);
}

// ── retry() ──────────────────────────────────────────────────────────
{
  const ok = await retry(async () => "immediate", { retries: 2, baseDelayMs: 1 });
  check("retry immediate success", ok === "immediate");

  let calls = 0;
  const hooks = [];
  const val = await retry(
    async (attempt) => {
      calls++;
      if (attempt < 2) throw new Error(`fail-${attempt}`);
      return "recovered";
    },
    {
      retries: 3,
      baseDelayMs: 2,
      maxDelayMs: 10,
      jitter: false,
      onRetry: (err, attempt, delayMs) => hooks.push({ msg: err.message, attempt, delayMs }),
    }
  );
  check("retry recovers on attempt 2", val === "recovered" && calls === 3);
  check("retry onRetry hooks fired", hooks.length === 2 && hooks[0].delayMs === 2 && hooks[1].delayMs === 4);

  let finalErr = null;
  let total = 0;
  try {
    await retry(
      async () => {
        total++;
        throw new Error("always");
      },
      { retries: 2, baseDelayMs: 1, maxDelayMs: 2, jitter: false }
    );
  } catch (e) {
    finalErr = e;
  }
  check("retry exhausts and throws last error", total === 3 && finalErr && finalErr.message === "always");

  let srCalls = 0;
  try {
    await retry(
      async () => {
        srCalls++;
        const e = new Error("fatal");
        e.fatal = true;
        throw e;
      },
      {
        retries: 5,
        baseDelayMs: 1,
        shouldRetry: (err) => !err.fatal,
      }
    );
  } catch (_) {}
  check("retry shouldRetry short-circuits", srCalls === 1);

  // AbortSignal pre-aborted
  const ac1 = new AbortController();
  ac1.abort(new Error("cancelled-early"));
  let abortErr1 = null;
  try {
    await retry(async () => 1, { retries: 3, signal: ac1.signal });
  } catch (e) {
    abortErr1 = e;
  }
  check("retry honors pre-aborted signal", abortErr1 && abortErr1.message === "cancelled-early");

  // AbortSignal mid-backoff
  const ac2 = new AbortController();
  setTimeout(() => ac2.abort(new Error("cancelled-mid")), 15);
  let abortErr2 = null;
  const t0 = Date.now();
  try {
    await retry(
      async () => {
        throw new Error("transient");
      },
      { retries: 3, baseDelayMs: 500, maxDelayMs: 500, jitter: false, signal: ac2.signal }
    );
  } catch (e) {
    abortErr2 = e;
  }
  check("retry aborts during backoff sleep", abortErr2 && abortErr2.message === "cancelled-mid" && Date.now() - t0 < 250);

  // Combined retry + CircuitBreaker
  const cb = new CircuitBreaker({ failureThreshold: 1, resetTimeoutMs: 500 });
  let comboCalls = 0;
  try {
    await retry(
      async () => {
        comboCalls++;
        return cb.exec(async () => {
          throw new Error("downstream-down");
        });
      },
      {
        retries: 4,
        baseDelayMs: 1,
        shouldRetry: (e) => e.code !== "CIRCUIT_OPEN",
      }
    );
  } catch (_) {}
  check("retry + CircuitBreaker stops once circuit opens", comboCalls === 2);

  let badRetry = 0;
  try { await retry(async () => 1, { retries: -1 }); } catch (_) { badRetry++; }
  try { await retry(async () => 1, { retries: 101 }); } catch (_) { badRetry++; }
  check("retry validates retries bounds", badRetry === 2);
}

// ── S3 presignGet / presignPut ───────────────────────────────────────
{
  const s3 = new S3Client({
    endpoint: "https://r2.example.com",
    region: "auto",
    bucket: "uploads",
    accessKeyId: "AKID",
    secretAccessKey: "SECRET",
    sessionToken: "STOK/1",
  });

  const getDefault = s3.presignGet("docs/report.pdf");
  check("s3 presignGet default 3600s", getDefault.includes("/uploads/docs/report.pdf?") && getDefault.includes("X-Amz-Expires=3600") && getDefault.includes("X-Amz-Security-Token=STOK%2F1"));

  const getNum = s3.presignGet("my folder/hello world.txt", 300);
  check("s3 presignGet percent-encodes key", getNum.includes("/uploads/my%20folder/hello%20world.txt?") && getNum.includes("X-Amz-Expires=300"));

  const getOpts = s3.presignGet("a.bin", {
    expiresIn: 600,
    contentDisposition: 'attachment; filename="a.bin"',
    cacheControl: "max-age=60",
  });
  check("s3 presignGet includes response headers", getOpts.includes("response-cache-control=max-age%3D60") && getOpts.includes("response-content-disposition=attachment"));

  const putUrl = s3.presignPut("video/clip.mp4", { expiresIn: 900, contentType: "video/mp4" });
  check("s3 presignPut signs content-type", putUrl.includes("X-Amz-SignedHeaders=content-type%3Bhost") && putUrl.includes("X-Amz-Expires=900"));

  const s3Vh = new S3Client({
    endpoint: "https://s3.us-east-1.amazonaws.com",
    region: "us-east-1",
    bucket: "my-bkt",
    accessKeyId: "AK",
    secretAccessKey: "SK",
    forcePathStyle: false,
  });
  const vhUrl = s3Vh.presignGet("img/pic.png", 120);
  check("s3 virtual-hosted presignGet", vhUrl.startsWith("https://my-bkt.s3.us-east-1.amazonaws.com/img/pic.png?"));

  let s3Errs = 0;
  try { s3.presignGet("k", 0); } catch (_) { s3Errs++; }
  try { s3.presignPut("k", { expiresIn: 604801 }); } catch (_) { s3Errs++; }
  check("s3 presign rejects out-of-range expiresIn", s3Errs === 2);
}

done();
