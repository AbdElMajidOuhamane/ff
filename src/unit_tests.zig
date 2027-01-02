// `zig build test` collects `test` blocks ONLY from files reached via
// `test { _ = @import(...); }` from this root. Plain const-imports (as in
// src/main.zig) do NOT propagate test discovery — that silently ran zero
// tests. Every file with colocated `test` blocks gets a line here.

test {
    _ = @import("commands/semver.zig");
}

test {
    _ = @import("commands/upgrade.zig");
}

test {
    _ = @import("commands/imprint.zig");
}

test {
    _ = @import("commands/sever.zig");
}

test {
    _ = @import("commands/watch.zig");
}

test {
    _ = @import("net/http_native.zig");
}

test {
    _ = @import("net/http2_server.zig");
}

test {
    _ = @import("net/nghttp2_c.zig");
}

test {
    _ = @import("net/tls_engine.zig");
}

test {
    _ = @import("net/tls_server.zig");
}

test {
    _ = @import("net/tls_client.zig");
}

test {
    _ = @import("net/udp_native.zig");
}

test {
    _ = @import("net/dns_wire.zig");
}

test {
    _ = @import("net/dns_native.zig");
}

test {
    _ = @import("net/ws_native.zig");
}

test {
    _ = @import("net/proxy.zig");
}

test {
    _ = @import("types/headers.zig");
}

test {
    _ = @import("types/response.zig");
}

test {
    _ = @import("types/request.zig");
}
test {
    _ = @import("api/child_process.zig");
}

test {
    _ = @import("util/cli.zig");
}

test {
    _ = @import("security/permissions.zig");
}
test {
    _ = @import("security/safe_open.zig");
}
test {
    _ = @import("modules/resolver.zig");
}

test {
    _ = @import("crypto/bcrypt_pool.zig");
}

test {
    _ = @import("util/limits.zig");
}

test {
    _ = @import("engine/interrupt.zig");
}

test {
    _ = @import("security/sandbox.zig");
}

test {
    _ = @import("api/console.zig");
}

test {
    _ = @import("event/microtasks.zig");
}

test {
    _ = @import("api/fs.zig");
}

test {
    _ = @import("api/cron.zig");
}

test {
    _ = @import("api/url_pattern.zig");
}

test {
    _ = @import("api/metrics.zig");
}

test {
    _ = @import("util/env_file.zig");
}

test {
    _ = @import("types/blob.zig");
}

test {
    _ = @import("types/formdata.zig");
}

test {
    _ = @import("types/pool_slice.zig");
}

test {
    _ = @import("api/url.zig");
}

test {
    _ = @import("api/sql.zig");
}

test {
    _ = @import("util/counting_allocator.zig");
}

test {
    _ = @import("worker/thread_marker.zig");
}

test {
    _ = @import("api/json_native.zig");
    _ = @import("api/toml_native.zig");
    _ = @import("api/csv_native.zig");
    _ = @import("safety_tests.zig");
}

test {
    _ = @import("engine/lazy_api.zig");
    _ = @import("testing/fuzz.zig");
}

test {
    _ = @import("types/writable_stream.zig");
}

test {
    _ = @import("api/compression.zig");
}

test {
    _ = @import("api/router.zig");
}

test {
    _ = @import("api/binary_native.zig");
}

test {
    _ = @import("api/text_utils.zig");
}

test {
    _ = @import("net/resp2.zig");
}

test {
    _ = @import("api/web_events.zig");
}

test {
    _ = @import("api/text_encoding.zig");
}

test {
    _ = @import("api/encoding_tables.zig");
}

test {
    _ = @import("api/whatwg_url.zig");
    _ = @import("util/ts_strip.zig");
    _ = @import("api/jwt.zig");
    _ = @import("api/s3.zig");
    _ = @import("api/schema.zig");
    _ = @import("api/web_store.zig");
    _ = @import("api/logger.zig");
    _ = @import("api/kv_store.zig");
    _ = @import("api/kv.zig");
    _ = @import("api/queue_store.zig");
    _ = @import("api/queue.zig");
    _ = @import("api/embed_bundle.zig");
    _ = @import("api/embed.zig");
    _ = @import("api/pubsub_broker.zig");
    _ = @import("api/pubsub.zig");
    _ = @import("api/resilience.zig");
    _ = @import("api/sandbox_api.zig");
    _ = @import("worker/serialize.zig");
    _ = @import("security/deny.zig");
    _ = @import("net/tls.zig");
    _ = @import("util/counting_allocator.zig");
    _ = @import("api/message_channel.zig");
    _ = @import("api/webcrypto.zig");
}
