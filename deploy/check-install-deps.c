/* Installer-only, local compile/link/load probe. No HTTP request is made. */
#include "../src/llm/libcurl_transport.h"
#include <stdio.h>
#ifdef __linux__
#include <openssl/crypto.h>
#include <openssl/ssl.h>
#include <zlib.h>
#endif

int main(void) {
#ifdef __linux__
    if (!OpenSSL_version_num() || !zlibVersion()) return 1;
#endif
    struct thin_curl_pool *pool = NULL;
    if (thin_curl_open(&pool) != THIN_OK) {
        fputs("Cannot initialize libcurl: need 7.84+ with TLS, asynchronous DNS and thread-safe initialization; SSLKEYLOGFILE must be unset or empty.\n", stderr);
        return 1;
    }
    thin_curl_close(pool);
    return 0;
}
