/* plugin_util: small functions that every file of the plugin uses: one log line, and enough JSON for a table written by Luau.
 * json_num and json_str look for "key" and read the value after the colon; json_hex reads hex numbers from such a string. */
#pragma once
#include <vise.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static inline void log_line(const vise_host_api_v1 *host, const char *fmt, ...)
{
    char buf[256]; /* a line in vise.log holds at most 256 bytes */
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if ((size_t)n >= sizeof buf)
        n = (int)sizeof buf - 1;
    vise_str_view_t v = {buf, (size_t)n};
    host->log(host->ctx, VISE_LOG_INFO, v);
}

static inline const char *json_value(const char *s, const char *key)
{
    char pat[48];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(s, pat);
    p = p ? strchr(p + strlen(pat), ':') : NULL;
    return p ? p + 1 : NULL;
}

static inline int json_num(const char *s, const char *key, double *out)
{
    const char *p = json_value(s, key);
    char *end;
    double v = p ? strtod(p, &end) : 0;
    if (!p || end == p)
        return 0;
    *out = v;
    return 1;
}

static inline const char *json_str(const char *s, const char *key)
{
    const char *p = json_value(s, key);
    p = p ? strchr(p, '"') : NULL;
    return p ? p + 1 : NULL;
}

static inline int json_hex(const char *p, uint64_t *out, int max)
{
    int n = 0;
    while (*p && *p != '"' && n < max) {
        char *end;
        uint64_t v = strtoull(p, &end, 16);
        if (end == p)
            break;
        out[n++] = v;
        p = end;
        while (*p == ',' || *p == ' ')
            p++;
    }
    return n;
}
