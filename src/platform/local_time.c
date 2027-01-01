#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <time.h>

// Use the rendering host's local offset at the specified instant.
int thin_local_minute(int64_t seconds, char out[17]) {
    time_t instant = (time_t)seconds;
    struct tm t;
    if ((int64_t)instant != seconds || !localtime_r(&instant, &t) ||
        t.tm_year < -1899 || t.tm_year > 8099) return 0;
    return snprintf(out, 17, "%04d-%02d-%02d %02d:%02d", t.tm_year + 1900,
                    t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min) == 16;
}
