import { check, done } from "./lib.mjs";

// 1. In-process pubsub: subscribe, once, wildcard, unsubscribe, structured clone
const events = [];
const unsubRoom = pubsub.subscribe("room:*", (data, topic) => {
  events.push({ kind: "sub", topic, data });
});
pubsub.once("room:42", (data, topic) => {
  events.push({ kind: "once", topic, data });
});

const u8 = new Uint8Array([10, 20, 30]);
const d1 = pubsub.publish("room:42", { msg: "hello", bytes: u8 });
check("first publish delivered to 2 subscribers", d1 === 2);

const d2 = pubsub.publish("room:42", { msg: "second" });
check("second publish delivered to 1 subscriber (once auto-removed)", d2 === 1);

// Wait a tick for main-loop drain
await new Promise((r) => setTimeout(r, 15));
check("received 3 events in order", events.length === 3);
check("wildcards preserve concrete topic", events[0].topic === "room:42" && events[0].data.msg === "hello");
check("structured clone preserves Uint8Array", events[0].data.bytes instanceof Uint8Array && events[0].data.bytes[2] === 30);
check("once handler fired once", events[1].kind === "once");
check("second message received", events[2].data.msg === "second");

unsubRoom();
const d3 = pubsub.publish("room:42", { msg: "none" });
check("after unsub delivered to 0", d3 === 0);

// 2. BroadcastChannel in-process: no self-echo, onmessage + addEventListener, close
const bcA = new BroadcastChannel("lobby");
const bcB = new BroadcastChannel("lobby");
check("BroadcastChannel name property", bcA.name === "lobby");

const recvA = [];
const recvB = [];
bcA.onmessage = (ev) => recvA.push(ev.data);
const listenerB = (ev) => recvB.push(ev.data);
bcB.addEventListener("message", listenerB);

bcA.postMessage({ from: "A" });
bcB.postMessage({ from: "B" });

await new Promise((r) => setTimeout(r, 15));
check("bcA did not echo to itself, received from B", recvA.length === 1 && recvA[0].from === "B");
check("bcB did not echo to itself, received from A", recvB.length === 1 && recvB[0].from === "A");

bcB.removeEventListener("message", listenerB);
bcA.postMessage({ from: "A2" });
await new Promise((r) => setTimeout(r, 15));
check("removeEventListener stopped delivery", recvB.length === 1);

bcA.close();
bcB.close();
let closedErr = false;
try {
  bcA.postMessage("nope");
} catch (_) {
  closedErr = true;
}
check("closed BroadcastChannel throws on postMessage", closedErr);

// 3. Cross-Worker PubSub + BroadcastChannel
const workerCode = `
  const bc = new BroadcastChannel("worker-bus");
  bc.onmessage = (ev) => {
    bc.postMessage({ echo: ev.data.ping + ":pong" });
  };
  pubsub.subscribe("jobs:*", (data, topic) => {
    pubsub.publish("results:done", { topic, id: data.id * 2 });
  });
`;
const workerPath = "/tmp/ff-pubsub-worker-" + process.pid + ".js";
fs.writeFile(workerPath, workerCode);

try {
  const mainBc = new BroadcastChannel("worker-bus");
  const gotBc = new Promise((resolve) => {
    mainBc.onmessage = (ev) => resolve(ev.data);
  });
  const gotPubSub = new Promise((resolve) => {
    pubsub.once("results:done", (data) => resolve(data));
  });

  const w = new Worker(workerPath);
  // Give worker a moment to execute top-level subscriptions
  await new Promise((r) => setTimeout(r, 40));

  mainBc.postMessage({ ping: "hello" });
  pubsub.publish("jobs:run", { id: 21 });

  const [bcRes, psRes] = await Promise.all([gotBc, gotPubSub]);
  check("cross-Worker BroadcastChannel round-trip", bcRes.echo === "hello:pong");
  check("cross-Worker pubsub round-trip", psRes.topic === "jobs:run" && psRes.id === 42);

  mainBc.close();
  w.terminate();
} finally {
  fs.rm(workerPath);
}

const st = pubsub.stats();
check("pubsub.stats() reports counters", st.published >= 5 && st.delivered >= 5 && st.dropped === 0);

// 4. Native Zig fast-path round-trip for all primitive, string, binary, and structured types
const fastOut = [];
const unsubFast = pubsub.subscribe("fast", (v) => fastOut.push(v));
pubsub.publish("fast", undefined);
pubsub.publish("fast", null);
pubsub.publish("fast", true);
pubsub.publish("fast", false);
pubsub.publish("fast", -42);
pubsub.publish("fast", 3.14159);
pubsub.publish("fast", "hello-zig");
pubsub.publish("fast", new Uint8Array([1, 2, 3]));
pubsub.publish("fast", { nested: [1, 2] });
await new Promise((r) => setTimeout(r, 15));
unsubFast();
check("fast-path undefined", fastOut[0] === undefined);
check("fast-path null", fastOut[1] === null);
check("fast-path bools", fastOut[2] === true && fastOut[3] === false);
check("fast-path int32", fastOut[4] === -42);
check("fast-path float64", Math.abs(fastOut[5] - 3.14159) < 1e-9);
check("fast-path string", fastOut[6] === "hello-zig");
check("fast-path Uint8Array", fastOut[7] instanceof Uint8Array && fastOut[7][2] === 3);
check("fallback structured", fastOut[8].nested[1] === 2);

done();
