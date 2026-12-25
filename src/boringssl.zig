const ffcfg = @import("ffcfg");

pub const bssl = if (ffcfg.boringssl) @import("boringssl_c") else struct {};

pub const shim = if (ffcfg.boringssl) struct {
    pub extern fn ff_bio_set_retry_read(b: ?*bssl.BIO) void;
    pub extern fn ff_bio_set_retry_write(b: ?*bssl.BIO) void;
    pub extern fn ff_bio_clear_retry_flags(b: ?*bssl.BIO) void;
    pub extern fn ff_ssl_ctx_set_mode(ctx: ?*bssl.SSL_CTX, mode: u32) u32;
    pub extern fn ff_ssl_set_tlsext_host_name(ssl: ?*bssl.SSL, name: [*:0]const u8) c_int;
    pub extern fn ff_ssl_ctx_set_min_proto_version(ctx: ?*bssl.SSL_CTX, version: u16) c_int;
    pub extern fn ff_ssl_ctx_set_max_proto_version(ctx: ?*bssl.SSL_CTX, version: u16) c_int;
    pub extern fn ff_err_get_reason(err: u32) c_int;
    pub extern fn ff_err_get_lib(err: u32) c_int;
} else struct {};
