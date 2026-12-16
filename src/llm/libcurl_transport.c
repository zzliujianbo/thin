#include "libcurl_transport.h"
#include <curl/curl.h>
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdlib.h>

#if LIBCURL_VERSION_NUM < 0x075400
#error "Thin requires libcurl >= 7.84 with prerequest and thread-safe global init"
#endif

/* Process lifetime init. Never globally clean up under another active client. */
static pthread_once_t once = PTHREAD_ONCE_INIT;
static int init_status = THIN_UNSUPPORTED;
static unsigned int runtime_version;
static void init_once(void) {
    if(curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return;
    const curl_version_info_data *v = curl_version_info(CURLVERSION_NOW);
    const int needed = CURL_VERSION_SSL | CURL_VERSION_ASYNCHDNS | CURL_VERSION_THREADSAFE;
    if(v && v->version_num >= 0x075400 && (v->features & needed) == needed) {
        runtime_version = v->version_num;
        init_status = THIN_OK;
    }
}
/* Zero selects PROTOCOLS_STR. Use its predecessor if either the build
 * headers or the loaded libcurl are 7.84; never leave protocols unrestricted. */
long thin_curl_legacy_protocol_mask(unsigned int version, int https_only) {
#if LIBCURL_VERSION_NUM >= 0x075500
    if(version >= 0x075500) return 0;
#else
    (void)version;
#endif
    return https_only ? (long)CURLPROTO_HTTPS : (long)(CURLPROTO_HTTP | CURLPROTO_HTTPS);
}
static int logging_keys(void) {
    const char *path = getenv("SSLKEYLOGFILE");
    return path && *path;
}
int thin_curl_open(struct thin_curl_pool **out) {
    if(logging_keys() || pthread_once(&once, init_once)) return THIN_UNSUPPORTED;
    if(init_status != THIN_OK) return init_status;
    CURLM *multi = curl_multi_init();
    if(!multi) return THIN_OOM;
    if(curl_multi_setopt(multi, CURLMOPT_MAXCONNECTS, 1L) != CURLM_OK) {
        curl_multi_cleanup(multi);
        return THIN_FAILED;
    }
    *out = (struct thin_curl_pool *)multi;
    return THIN_OK;
}
void thin_curl_close(struct thin_curl_pool *pool) {
    curl_multi_cleanup((CURLM *)pool);
}

struct run {
    const struct thin_curl_call *call;
    CURL *easy;
    int admitted, replay, reused;
};
/* HTTP/1.x origin admission, not proxy CONNECT. In libcurl's multi state
 * machine CONNECT/TLS setup finishes before MSTATE_DO. Both stale-connection
 * retry paths return through MSTATE_CONNECT -> MSTATE_DO -> prereq before
 * issuing a new origin request. Keep this latch across the ENTIRE easy
 * transfer, including reconnects; even a send failure cannot reopen it. */
static int admit(void *ctx, char *ip, char *local_ip, int port, int local_port) {
    (void)ip; (void)local_ip; (void)port; (void)local_port;
    struct run *r = ctx;
    if(r->admitted) {
        r->replay = 1;
        return CURL_PREREQFUNC_ABORT;
    }
    if(r->call->check(r->call->ctx)) return CURL_PREREQFUNC_ABORT;
    /* A new easy handle per transfer, with redirects disabled. Snapshot here:
     * a reconnect before a blocked replay would change the final count. */
    long connects;
    if(curl_easy_getinfo(r->easy, CURLINFO_NUM_CONNECTS, &connects) == CURLE_OK)
        r->reused = connects == 0;
    r->admitted = 1;
    return CURL_PREREQFUNC_OK;
}
static size_t header_cb(char *buf, size_t size, size_t count, void *ctx) {
    struct run *r = ctx;
    /* libcurl specifies size == 1 for both callbacks. CONNECT response headers
     * are suppressed, including on proxy errors. Never parse one as origin. */
    if(size != 1 || !r->admitted || r->call->header(r->call->ctx, (unsigned char *)buf, count)) return 0;
    return count;
}
static size_t write_cb(char *buf, size_t size, size_t count, void *ctx) {
    struct run *r = ctx;
    if(size != 1 || !r->admitted || r->call->write(r->call->ctx, (unsigned char *)buf, count)) return 0;
    return count;
}
static int append(struct curl_slist **list, const char *line) {
    struct curl_slist *next = curl_slist_append(*list, line);
    if(!next) return 0;
    *list = next;
    return 1;
}
static void free_headers(struct curl_slist *list) {
    for(struct curl_slist *it = list; it; it = it->next) {
        volatile char *s = it->data;
        while(*s) *s++ = 0;
    }
    curl_slist_free_all(list);
}
static int64_t micros(CURL *easy, CURLINFO key) {
    curl_off_t n = 0;
    return curl_easy_getinfo(easy, key, &n) == CURLE_OK && n > 0 ? (int64_t)n : -1;
}
static void collect(CURL *easy, const struct run *r, struct thin_curl_facts *f) {
    long connect_status = 0;
    f->admitted = r->admitted;
    f->reused = r->reused;
    f->dns_us = micros(easy, CURLINFO_NAMELOOKUP_TIME_T);
    f->connect_us = micros(easy, CURLINFO_CONNECT_TIME_T);
    f->tls_us = micros(easy, CURLINFO_APPCONNECT_TIME_T);
    f->first_byte_us = micros(easy, CURLINFO_STARTTRANSFER_TIME_T);
    f->total_us = micros(easy, CURLINFO_TOTAL_TIME_T);
    if(curl_easy_getinfo(easy, CURLINFO_HTTP_CONNECTCODE, &connect_status) == CURLE_OK && connect_status > 0) {
        f->route = 2;
    } else if(r->admitted) {
#if LIBCURL_VERSION_NUM >= 0x080700
        long used = 0;
        if(curl_easy_getinfo(easy, CURLINFO_USED_PROXY, &used) == CURLE_OK) {
            f->route = used ? 2 : 1;
            return;
        }
#endif
        /* Admission proves connection establishment. In these two cases our
         * explicit PROXY/NOPROXY options allow exactly one route. Don't guess
         * when a nonempty bypass list might have matched. */
        if(!*r->call->proxy) f->route = 1;
        else if(!*r->call->no_proxy) f->route = 2;
    }
}
int thin_curl_can_retry(int code, long os_error, int admitted) {
    return !admitted && code == CURLE_COULDNT_CONNECT &&
        (os_error == ECONNREFUSED || os_error == ETIMEDOUT || os_error == ECONNRESET ||
         os_error == ENETDOWN || os_error == ENETUNREACH || os_error == EHOSTUNREACH);
}
static int classify(CURL *easy, CURLcode code, const struct run *r) {
    long os_error = 0, proxy_status = 0;
    if(r->replay) return THIN_REPLAY_BLOCKED;
    if(code == CURLE_OK) return THIN_OK;
    if(code == CURLE_OPERATION_TIMEDOUT) {
        /* The caller rechecks its original total deadline before returning
         * this class and before each backoff/admission. No replay on a timed
         * out send/receive, even if the origin sent no response. */
        int64_t used = micros(easy, CURLINFO_TOTAL_TIME_T);
        return !r->admitted && r->call->timeout_ms > 10000 && used > 0 &&
               used < (int64_t)r->call->timeout_ms * 1000 ? THIN_PRE_TIMEOUT : THIN_TIMEOUT;
    }
    if(code == CURLE_OUT_OF_MEMORY) return THIN_OOM;
    /* An easy handle is new for every attempt, so OS_ERRNO cannot be stale
     * from a previous transfer. No DNS/TLS/407/generic I/O retry permission. */
    if(curl_easy_getinfo(easy, CURLINFO_HTTP_CONNECTCODE, &proxy_status) == CURLE_OK && proxy_status == 0 &&
       curl_easy_getinfo(easy, CURLINFO_OS_ERRNO, &os_error) == CURLE_OK &&
       thin_curl_can_retry((int)code, os_error, r->admitted)) return THIN_PRE_CONNECT;
    return THIN_FAILED;
}
int thin_curl_transfer(struct thin_curl_pool *pool, const struct thin_curl_call *q,
                       struct thin_curl_facts *f) {
    *f = (struct thin_curl_facts){
        .code = -1, .reused = -1, .dns_us = -1, .connect_us = -1,
        .tls_us = -1, .first_byte_us = -1, .total_us = -1
    };
    if(logging_keys()) return THIN_UNSUPPORTED;
    CURLM *multi = (CURLM *)pool;
    CURL *easy = curl_easy_init();
    if(!easy) return THIN_OOM;
    struct curl_slist *headers = NULL;
    struct run r = {.call = q, .easy = easy, .reused = -1};
    int status = THIN_FAILED, added = 0;
    CURLcode code;
#define OPT(key, value) do { code = curl_easy_setopt(easy, key, value); \
    if(code != CURLE_OK) { f->code = (int)code; status = classify(easy, code, &r); goto out; } } while(0)
    OPT(CURLOPT_NOSIGNAL, 1L);
    OPT(CURLOPT_VERBOSE, 0L);
    OPT(CURLOPT_HTTP_CONTENT_DECODING, 0L);
    OPT(CURLOPT_FOLLOWLOCATION, 0L);
    OPT(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    OPT(CURLOPT_HTTPAUTH, (long)CURLAUTH_NONE);
    OPT(CURLOPT_PROXYAUTH, (long)CURLAUTH_NONE);
    OPT(CURLOPT_DISALLOW_USERNAME_IN_URL, 1L);
    /* Fresh easy: no cookie engine, cookie jar, auth source or debug sink. */
    const long legacy_mask = thin_curl_legacy_protocol_mask(runtime_version, q->buffered_https);
#if LIBCURL_VERSION_NUM >= 0x075500
    if(!legacy_mask) {
        OPT(CURLOPT_PROTOCOLS_STR, q->buffered_https ? "https" : "http,https");
    } else
#endif
    {
        /* Deprecated in 7.85 headers, but the only such option on 7.84. */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
        OPT(CURLOPT_PROTOCOLS, legacy_mask);
#pragma GCC diagnostic pop
    }
    OPT(CURLOPT_URL, q->url);
    OPT(CURLOPT_PROXY, q->proxy);
    OPT(CURLOPT_NOPROXY, q->no_proxy);
    OPT(CURLOPT_HEADEROPT, (long)CURLHEADER_SEPARATE);
    OPT(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1L);
    OPT(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    OPT(CURLOPT_SSL_VERIFYPEER, 1L);
    OPT(CURLOPT_SSL_VERIFYHOST, 2L);
    OPT(CURLOPT_PROXY_SSL_VERIFYPEER, 1L);
    OPT(CURLOPT_PROXY_SSL_VERIFYHOST, 2L);
    if(q->ca_bundle) {
        OPT(CURLOPT_CAINFO, q->ca_bundle);
        if(*q->proxy) OPT(CURLOPT_PROXY_CAINFO, q->ca_bundle);
    }
#if LONG_MAX < UINT32_MAX
    const long timeout = (long)(q->timeout_ms > (uint32_t)LONG_MAX ? (uint32_t)LONG_MAX : q->timeout_ms);
#else
    const long timeout = (long)q->timeout_ms;
#endif
    OPT(CURLOPT_TIMEOUT_MS, timeout);
    OPT(CURLOPT_CONNECTTIMEOUT_MS, timeout > 10000L ? 10000L : timeout);
    OPT(CURLOPT_USERAGENT, "thin");
    /* In buffered mode suppress libcurl's default form content-type; a caller
     * header from the list below, if supplied, is sent unchanged. */
    if(!append(&headers, q->buffered_https ? "Content-Type:" : "Content-Type: application/json") ||
       (!q->buffered_https && !append(&headers, "Accept-Encoding: identity")) ||
       !append(&headers, "Expect:")) { status = THIN_OOM; goto out; }
    for(size_t i = 0; i < q->header_count; ++i)
        if(!append(&headers, q->headers[i])) { status = THIN_OOM; goto out; }
    OPT(CURLOPT_HTTPHEADER, headers);
    if(q->body) {
        OPT(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)q->body_len);
        OPT(CURLOPT_POSTFIELDS, (const char *)q->body);
    } else {
        OPT(CURLOPT_HTTPGET, 1L);
    }
    OPT(CURLOPT_PREREQDATA, &r);
    OPT(CURLOPT_PREREQFUNCTION, admit);
    OPT(CURLOPT_HEADERDATA, &r);
    OPT(CURLOPT_HEADERFUNCTION, header_cb);
    OPT(CURLOPT_WRITEDATA, &r);
    OPT(CURLOPT_WRITEFUNCTION, write_cb);
#undef OPT
    if(q->check(q->ctx)) { status = THIN_CALLBACK; goto out; }
    if(curl_multi_add_handle(multi, easy) != CURLM_OK) goto out;
    added = 1;
    for(;;) {
        int running, pending;
        if(q->check(q->ctx)) { status = THIN_CALLBACK; break; }
        if(curl_multi_perform(multi, &running) != CURLM_OK) break;
        CURLMsg *msg = curl_multi_info_read(multi, &pending);
        if(msg) {
            if(msg->easy_handle != easy || msg->msg != CURLMSG_DONE) break;
            f->code = (int)msg->data.result;
            status = classify(easy, msg->data.result, &r);
            break;
        }
        if(!running) break;
        if(q->check(q->ctx)) { status = THIN_CALLBACK; break; }
        /* An asynchronous resolver is mandatory. No unbounded easy_perform,
         * signal or second thread racing this handle to interrupt it. */
        if(curl_multi_poll(multi, NULL, 0, 25, NULL) != CURLM_OK) break;
    }
    collect(easy, &r, f);
out:
    if(added) curl_multi_remove_handle(multi, easy);
    curl_easy_cleanup(easy);
    free_headers(headers);
    return status;
}
