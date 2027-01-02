---
title: Eggs (Stateful Actors)
description: Run isolated stateful actors powered by Fairyfly — per-entity OS processes, private SQLite, scale-to-zero hibernation, and multi-node S3 sync.
order: 17
---

# Eggs (Stateful Actors)

[**`eggs`**](https://eggs.fairyfly.dev) is an open-source (**MPL-2.0**) single-binary Zig + `libxev` stateful actor daemon built specifically for the Fairyfly (`ff`) runtime.

Because Fairyfly boots in milliseconds with tight memory overhead and deny-by-default permissions, `eggs` gives every active entity ID — a user workspace, chat room, workflow, or AI agent — its own sandboxed `ff` OS process and private SQLite database (`egg.db`). When an entity goes idle, its process checkpoints SQLite, closes the database, and exits cleanly down to **0 MiB RAM**, waking automatically on the next request or scheduled alarm.

## Install

Install the standalone binary (with Fairyfly `ff` and bootstrappers embedded automatically, no telemetry):

```sh
curl -fsSL https://eggs.fairyfly.dev/install.sh | sh
```

Verify your install and check for updates later:

```sh
eggs --version   # e.g. eggs 0.1.0 (linux-x86_64) +embedded-ff
eggs upgrade     # SHA-256 verified atomic replacement
```

Standalone builds embed `ff`, `egg_boot.js`, and `egg_pool_worker.js` (materialized automatically to `<data_dir>/.runtime/`). Slim builds use an existing Fairyfly binary (`ff >= 0.6.0`) found on `PATH` or passed with `--ff-bin`.

## Quick example

Create a small stateful module (`counter.js`). Every Egg ID opens its own SQLite database via Fairyfly's `Database` handle, exposed as `ctx.db` in WAL mode (`synchronous = NORMAL`):

```js
let ready = false;

function ensureSchema(db) {
  if (ready) return;
  db.execNoArgs("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, val INTEGER NOT NULL)");
  db.execNoArgs("INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0)");
  ready = true;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const path = req.url.split("?")[0];

    if (req.method === "POST" && path === "/inc") {
      ctx.db.execNoArgs("UPDATE kv SET val = val + 1 WHERE key = 'count'");
    }

    const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
    return Response.json({ id: ctx.id, count: row.val });
  },
};
```

Start the daemon with a 5-second idle timeout:

```sh
eggs --entry ./counter.js --port 8787 --idle-ms 5000
```

Send requests to separate IDs, hibernate one, and wake it back up:

```sh
# Hatch alpha and beta in separate ff processes with separate egg.db files
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":1}
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc   # {"id":"alpha","count":2}
curl -s -X POST http://127.0.0.1:8787/eggs/beta/inc    # {"id":"beta","count":1}

# Manually hibernate alpha (or wait 5 s for automatic idle hibernation)
curl -s -X POST http://127.0.0.1:8787/_eggs/hibernate/alpha
sleep 0.2

# Next request re-hatches a fresh process against the same egg.db
curl -s http://127.0.0.1:8787/eggs/alpha/count         # {"id":"alpha","count":2}
```

Path routes strip the `/eggs/<id>` prefix (or `/apps/<app>/eggs/<id>` for named apps); header routing via `X-Egg-Id` keeps the original target unchanged.

## Module contract

An Egg is a standard Fairyfly ESM module with one required handler and three optional hooks:

| Export | Signature | Role |
|---|---|---|
| `fetch` | `async (req, ctx) => Response` | **Required.** Handles HTTP requests routed to this Egg |
| `websocket` | object or `(ctx) => handlers` | Raw bidirectional WebSocket tunnel; optional `--ws-hibernate-ms` parks idle WebSockets/SSE so the Egg can sleep |
| `onAlarm` | `async (ctx) => void` | Runs when a one-shot durable alarm scheduled with `ctx.setAlarm(delayMs)` (or the control API) fires; cancels with `ctx.cancelAlarm()` or `DELETE /_eggs/alarm/<id>` |
| `onHibernate` | `async (ctx) => void` | Runs once before `PRAGMA wal_checkpoint(TRUNCATE)` and `db.close()` on clean hibernation |

Never call `ctx.db.close()` inside your module — the bootstrapper owns the SQLite handle for the lifetime of the process and closes it during clean hibernation.

## How `eggs` leverages Fairyfly's isolation

In default process mode, every warm Egg is launched as a child `ff` process under strict deny-by-default flags and resource caps:

- **Filesystem:** `--allow-read=<egg_dir>,<entry_dir>,<boot_dir>` and `--allow-write=<egg_dir>`. Eggs cannot read another Egg's directory or write outside their own.
- **Network:** `--allow-net=127.0.0.1:<port>[,<extra>]` (plus optional `--deny-net` and `--deny-private-net`). Each Egg listens only on its assigned loopback port.
- **Environment:** `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN` (host environment variables are never forwarded).
- **Resource caps:** `--max-heap`, `--max-stack`, `--cpu-budget`, `--wall-timeout`, `--max-log-bytes`, and `--max-connections`, plus `FF_WATCH_PARENT` orphan cleanup.
- **OS sandbox:** Linux Landlock + seccomp-bpf (`--simple-sandbox`) enabled by default.
- **Internal route isolation:** client requests normalizing to `/__eggs` or `/__eggs/*` are blocked with `404`, `X-Eggs-Internal-Token` is stripped from client forwards, and internal loopback calls authenticate with a per-process constant-time token.
- **Alternative density modes:** optional `--zygote-pool` keeps pre-warmed standby processes for faster cold hatches, and `--isolation=pool` multiplexes Eggs into shared workers when lower memory density matters more than per-actor process isolation.

This is **OS process-level isolation** on the host (not a virtual machine). See [Permissions](/docs/explanation/permissions) for the underlying Fairyfly security model.

## Multi-node sync & operations

When both `--s3-endpoint` and `--s3-bucket` are set, `eggs` coordinates across nodes using any S3-compatible object storage:

- **TTL-renewed CAS leases:** `lease.json` with a 60 s TTL (renewed every 20 s via `If-Match`), fencing on expiry or CAS loss so at most one node runs an Egg at a time.
- **Async S3 worker pool:** 4 background threads (`S3WorkerPool`) keep cold-hatch sync, lease renewals, backups, hibernation pushes, and remote alarm scans off the main event loop.
- **Snapshots & WAL deltas:** full `egg.db` snapshots (`snapshot.json` + `manifest.json`) on clean hibernation (capped at 32 MiB) plus incremental WAL delta backups (`wal/<base_epoch>/<seq>.wal`) when `--backup-ms` is set.
- **Cluster-wide alarms:** `alarm.json` acts as the single durable source of truth across nodes, discovered via periodic `ListObjectsV2` scans (`--alarm-scan-ms`).
- **Routing & migration:** transparent keep-alive peer forwarding (`PeerPool`), region affinity (`--region`, `--region-peer`, `X-Egg-Region`), peer allowlisting (`--allow-peer`), and live migration (`POST /_eggs/migrate/<id>`).
- **Operations built in:** rolling `eggs deploy`, `eggs upgrade`, Prometheus metrics (`/_eggs/metrics`), structured JSONL or pretty TTY logs (`--log-format`), and a multi-stage Docker image (`--security-opt seccomp=seccomp-iouring.json` for `io_uring`, or the `epoll` build variant).

## When to use `ff` directly vs `eggs`

| Use `ff` directly when… | Use `eggs` when… |
|---|---|
| You are building stateless HTTP/HTTPS APIs, microservices, or CLI tools | Each entity (user, room, workspace, workflow, AI agent) owns private isolated state |
| You share a central database (Postgres, Redis, or one SQLite DB) | You want a separate OS process and private `egg.db` per entity ID |
| You want to ship a single standalone app with `ff compile --standalone` | You want automatic cold-hatch, scale-to-zero hibernation, durable alarms, and S3-backed multi-node failover |

## Learn more

- [Eggs Documentation](https://eggs.fairyfly.dev)
- [Eggs Quickstart](https://eggs.fairyfly.dev/getting-started/quickstart)
- [Eggs GitHub Repository](https://github.com/AbdElMajidOuhamane/eggs)
- [Permissions](/docs/explanation/permissions) — Fairyfly's deny-by-default sandbox model
- [SQLite API](/docs/reference/api/sqlite) — the `Database` interface exposed as `ctx.db`
- [Deploy](/docs/how-to/deploy) — running standalone `ff` services directly
