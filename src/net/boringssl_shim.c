#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdint.h>

void ff_bio_set_retry_read(BIO *b) {
    BIO_set_retry_read(b);
}

void ff_bio_set_retry_write(BIO *b) {
    BIO_set_retry_write(b);
}

void ff_bio_clear_retry_flags(BIO *b) {
    BIO_clear_retry_flags(b);
}

uint32_t ff_ssl_ctx_set_mode(SSL_CTX *ctx, uint32_t mode) {
    return SSL_CTX_set_mode(ctx, mode);
}

int ff_ssl_set_tlsext_host_name(SSL *ssl, const char *name) {
    return SSL_set_tlsext_host_name(ssl, name);
}

int ff_ssl_ctx_set_min_proto_version(SSL_CTX *ctx, uint16_t version) {
    return SSL_CTX_set_min_proto_version(ctx, version);
}

int ff_ssl_ctx_set_max_proto_version(SSL_CTX *ctx, uint16_t version) {
    return SSL_CTX_set_max_proto_version(ctx, version);
}

int ff_err_get_reason(uint32_t err) {
    return ERR_GET_REASON(err);
}

int ff_err_get_lib(uint32_t err) {
    return ERR_GET_LIB(err);
}
