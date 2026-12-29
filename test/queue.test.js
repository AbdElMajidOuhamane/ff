import { check, done } from "./lib.mjs";

const dbPath = "/tmp/ff-queue-test-" + process.pid + ".db";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

try {
  // 1. Sync & async consumers, priority, delay, idempotency
  const q = Queue.open(":memory:", {
    pollIntervalMs: 10,
    baseBackoffMs: 20,
    maxBackoffMs: 80,
    defaultMaxRetries: 2,
  });

  const order = [];
  const idem1 = q.enqueue("jobs", { n: 1 }, { priority: 1, idempotencyKey: "k-1" });
  const idem2 = q.enqueue("jobs", { n: 1 }, { priority: 1, idempotencyKey: "k-1" });
  check("idempotencyKey deduplicates", idem1 === idem2);

  q.enqueue("jobs", { n: 2 }, { priority: 10 });
  q.enqueue("jobs", { n: 3 }, { delayMs: 80 });

  const c1 = q.consume("jobs", async (job) => {
    order.push(job.payload.n);
    await sleep(5);
  }, { pollIntervalMs: 10 });

  await sleep(45);
  check("priority ordering before delayed job", order.length === 2 && order[0] === 2 && order[1] === 1);

  await sleep(90);
  check("delayed job runs after delay", order.length === 3 && order[2] === 3);
  c1.stop();

  const st1 = q.stats("jobs");
  check("stats completed", st1.completed === 3 && st1.pending === 0 && st1.dead === 0);
  check("purge completed", q.purge("completed", "jobs") === 3 && q.stats("jobs").total === 0);

  // 2. Retries with exponential backoff -> dead-letter queue -> retryDead
  let failAttempts = 0;
  const failId = q.enqueue("flaky", { msg: "boom" }, { maxRetries: 2 });
  const c2 = q.consume("flaky", (job) => {
    failAttempts++;
    if (failAttempts <= 3) throw new Error("transient-" + job.attempts);
  }, { pollIntervalMs: 10 });

  await sleep(160);
  c2.stop();

  const dead = q.deadLetters("flaky");
  check(
    "exhausted retries move job to dead-letter queue",
    failAttempts === 3 && dead.length === 1 && dead[0].id === failId && dead[0].lastError.includes("transient-3")
  );

  // Retry from dead-letter queue and succeed
  check("retryDead returns true", q.retryDead(failId) === true);
  let recovered = false;
  const c3 = q.consume("flaky", async (job) => {
    if (job.id === failId) recovered = true;
  }, { pollIntervalMs: 10 });
  await sleep(50);
  c3.stop();
  check("retried dead job completes", recovered && q.get(failId).status === "completed");

  // 3. Concurrency > 1 processes async jobs in parallel
  let active = 0;
  let maxActive = 0;
  for (let i = 0; i < 6; i++) q.enqueue("par", { i });
  const c4 = q.consume("par", async () => {
    active++;
    if (active > maxActive) maxActive = active;
    await sleep(30);
    active--;
  }, { concurrency: 3, pollIntervalMs: 10 });
  await sleep(150);
  c4.stop();
  check("concurrency runs multiple jobs in parallel", maxActive >= 2 && q.stats("par").completed === 6);

  q.close();
  let closedThrows = false;
  try { q.enqueue("x", {}); } catch (_) { closedThrows = true; }
  check("closed queue throws", closedThrows);

  // 4. On-disk persistence across close + reopen
  {
    const dq = Queue.open(dbPath, { pollIntervalMs: 10 });
    dq.enqueue("persist", { ok: 42 });
    dq.close();
  }
  {
    const dq = Queue.open(dbPath, { pollIntervalMs: 10 });
    let got = null;
    const dc = dq.consume("persist", (job) => { got = job.payload.ok; }, { pollIntervalMs: 10 });
    await sleep(40);
    dc.stop();
    dq.close();
    check("on-disk queue persists across reopen", got === 42);
  }
} finally {
  try { fs.rm(dbPath); } catch (_) {}
  try { fs.rm(dbPath + "-wal"); } catch (_) {}
  try { fs.rm(dbPath + "-shm"); } catch (_) {}
}

done("queue");
