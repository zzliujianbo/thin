#ifndef THIN_LIBCURL_TRANSPORT_H
#define THIN_LIBCURL_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>

/* All pointers borrowed until return. No CURL variadic or platform long ABI in
 * Zig. The multi handle owns the connection cache; each call uses a new easy. */
struct thin_curl_pool;
struct thin_curl_call {
    const char *url, *proxy, *no_proxy, *ca_bundle;
    const char *const *headers;
    size_t header_count;
    const unsigned char *body; /* NULL = GET; non-NULL (even empty) = POST */
    size_t body_len;
    uint32_t timeout_ms;
    int buffered_https;
    void *ctx;
    int (*check)(void *);
    int (*header)(void *, const unsigned char *, size_t);
    int (*write)(void *, const unsigned char *, size_t);
};
struct thin_curl_facts {
    int code, admitted, route; /* code -1 = no easy code; route 0/1/2 unknown/direct/proxy */
    int reused; /* first admission only; -1 unknown, 0 fresh, 1 reused */
    int64_t dns_us, connect_us, tls_us, first_byte_us, total_us;
};
enum thin_curl_status {
    THIN_OK, THIN_FAILED, THIN_OOM, THIN_TIMEOUT, THIN_PRE_CONNECT,
    THIN_CALLBACK, THIN_REPLAY_BLOCKED, THIN_UNSUPPORTED, THIN_PRE_TIMEOUT
};
int thin_curl_open(struct thin_curl_pool **out);
void thin_curl_close(struct thin_curl_pool *pool);
int thin_curl_transfer(struct thin_curl_pool *pool, const struct thin_curl_call *call,
                       struct thin_curl_facts *facts);
#endif
