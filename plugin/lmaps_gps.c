/* lmaps_gps: the VISE plugin of Leonida Maps.
 * 
 * This file draws a list of points as a GPS line with PATH::_START_SCRIPTED_GPS_ROUTE. Luau cannot call it, because its
 * arguments contain pointers. The struct layouts come from the game executable, build 1.0.2.1.
 * 
 * Script to plugin, over the event bus:
 *   vise.events.emit("lmaps.gps.start", { slot = 2, colour = 0, flags = 1, points = { "x1,y1,z1,x2,...", ... } })
 * points can also be plain numbers, but an event only holds 512 values. Without points, x, y, z is the destination.
 * settings, sxor, sxor2, pb8, pc and p10 set fields of unknown meaning and are not used by the mod. */
#include <vise.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nav_wide.h"
#include "transit_feed.h"
#include "vehicle_feed.h"

#define H_INIT_PARAMS 0x899A7A8AEDA43CE7ull
#define H_INIT_SETTINGS 0x516368F76EA0F2D6ull
#define H_START 0x4099BB3CF947ADCEull

#define TYPE_SETTINGS 0xEDF94EC93672139Aull
#define TYPE_POINT_OR_ENTITY 0x97EAD593B2EF6F44ull
#define TYPE_POINT_LIST 0x53F3CB590A0410ECull

#define SLOTS 4
#define MAX_POINTS 450 /* the game's limit for one GPS route */

typedef struct {
    uint64_t unread[2];
    uint64_t type_hash;
} type_desc;

/* The game only reads the type hash, at +0x10. */
static const type_desc T_SETTINGS = {{0, 0}, TYPE_SETTINGS};
static const type_desc T_POINT_OR_ENTITY = {{0, 0}, TYPE_POINT_OR_ENTITY};
static const type_desc T_POINT_LIST = {{0, 0}, TYPE_POINT_LIST};

typedef struct {
    _Alignas(16) uint64_t pad;
    const type_desc *header;
    float x, y, z, w; /* read with aligned moves, so it must be on a 16-byte boundary: the object starts after pad */
    uint64_t entity[2];
} point_target;

typedef struct {
    _Alignas(16) uint64_t pad;
    uint64_t unread0;
    uint32_t count;
    uint32_t unread1;
    uint32_t stride;
    uint32_t unread2[5];
    float pts[MAX_POINTS][4]; /* at +0x28 of the object, aligned in the same way */
} point_array;

typedef struct {
    const type_desc *header;
    uint8_t b8;
    uint8_t pad[3];
    uint32_t c;
    uint32_t d10;
    uint32_t pad2;
    point_array *arr_obj;
} point_list_target;

typedef struct {
    const type_desc *header;
    uint8_t body[0x58];
} settings_obj;

typedef struct {
    int pending;
    int use_settings, npts;
    uint32_t colour, flags, sxor, sxor2, pc, p10;
    uint8_t pb8;
    float x, y, z;
    float pts[MAX_POINTS * 3];
} request;

static struct {
    const vise_host_api_v1 *host;
    vise_handle_t tick, sub;
    int has_natives;
    int logged_defaults;

    /* The event callback only stores the request, one per GPS slot; the next tick runs it, because natives need
     * the script thread. */
    request req[SLOTS];
} g;

static char payload_buf[VISE_EVENT_MAX_PAYLOAD_BYTES + 1];

static void logf_info(const char *fmt, ...)
{
    char buf[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if ((size_t)n >= sizeof buf)
        n = (int)sizeof buf - 1;
    vise_str_view_t v = {buf, (size_t)n};
    g.host->log(g.host->ctx, VISE_LOG_INFO, v);
}

/* Enough JSON for a table written by Luau: finds "key" and reads the number after the colon. */
static int json_num(const char *s, const char *key, double *out)
{
    char pat[48];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(s, pat);
    if (!p)
        return 0;
    p = strchr(p + strlen(pat), ':');
    if (!p)
        return 0;
    char *end;
    double v = strtod(p + 1, &end);
    if (end == p + 1)
        return 0;
    *out = v;
    return 1;
}

static uint32_t json_u32(const char *s, const char *key, uint32_t dflt)
{
    double v;
    return json_num(s, key, &v) ? (uint32_t)(int64_t)v : dflt;
}

static int json_points(const char *s, float *out, int max_pts)
{
    const char *p = strstr(s, "\"points\"");
    if (!p)
        return 0;
    p = strchr(p, '[');
    if (!p)
        return 0;
    p++;
    int n = 0;
    while (n < max_pts * 3) {
        while (*p == ' ' || *p == ',' || *p == '"' || *p == '\n' || *p == '\r' || *p == '\t')
            p++;
        if (*p == ']' || *p == 0)
            break;
        char *end;
        double v = strtod(p, &end);
        if (end == p)
            break;
        out[n++] = (float)v;
        p = end;
    }
    return n / 3;
}

static void VISE_CALL on_event(void *user, vise_str_view_t name, vise_str_view_t payload)
{
    (void)user;
    (void)name;
    size_t len = payload.len < VISE_EVENT_MAX_PAYLOAD_BYTES ? payload.len : VISE_EVENT_MAX_PAYLOAD_BYTES;
    memcpy(payload_buf, payload.data, len);
    payload_buf[len] = 0;
    const char *s = payload_buf;
    double v = 3;
    json_num(s, "slot", &v);
    /* The game does not check the slot; 4 and up read outside its table and crash. */
    if (!(v >= 0 && v < SLOTS)) {
        logf_info("[LGPS] start ignored: slot %.0f is not 0-%d", v, SLOTS - 1);
        return;
    }
    request *r = &g.req[(int)v];
    r->colour = json_u32(s, "colour", 0);
    r->flags = json_u32(s, "flags", 0);
    r->use_settings = (int)json_u32(s, "settings", 0);
    r->sxor = json_u32(s, "sxor", 0);
    r->sxor2 = json_u32(s, "sxor2", 0);
    r->pb8 = (uint8_t)json_u32(s, "pb8", 0);
    r->pc = json_u32(s, "pc", 0);
    r->p10 = json_u32(s, "p10", 0);
    r->x = json_num(s, "x", &v) ? (float)v : 0.0f;
    r->y = json_num(s, "y", &v) ? (float)v : 0.0f;
    r->z = json_num(s, "z", &v) ? (float)v : 0.0f;
    r->npts = json_points(s, r->pts, MAX_POINTS);
    r->pending = 1;
}

/* Scripts pass structs by reference: the argument points to a cell that holds the struct's address. */
static vise_status_t call_with_struct(uint64_t hash, void *obj)
{
    uint64_t cell = (uint64_t)(uintptr_t)obj;
    vise_native_ctx_v1 c;
    memset(&c, 0, sizeof c);
    c.size = sizeof c;
    c.arg_count = 1;
    c.args[0] = (uint64_t)(uintptr_t)&cell;
    return g.host->invoke_native(g.host->ctx, hash, &c);
}

static void put_u32(unsigned char *base, size_t off, uint32_t v) { memcpy(base + off, &v, 4); }
static void put_ptr(unsigned char *base, size_t off, const void *p) { memcpy(base + off, &p, sizeof p); }
static uint32_t get_u32(const unsigned char *base, size_t off)
{
    uint32_t v;
    memcpy(&v, base + off, 4);
    return v;
}
static uint64_t get_u64(const unsigned char *base, size_t off)
{
    uint64_t v;
    memcpy(&v, base + off, 8);
    return v;
}

static void run_request(int slot, const request *r)
{
    static _Alignas(16) unsigned char params[0x40];
    static settings_obj settings;
    static point_target target;
    static point_list_target plist;
    static point_array parr;

    memset(params, 0, sizeof params);
    vise_status_t st = call_with_struct(H_INIT_PARAMS, params);
    if (st != VISE_OK) {
        logf_info("[LGPS] init params failed: %d", (int)st);
        return;
    }
    put_u32(params, 0x08, (uint32_t)slot);
    if (r->colour)
        put_u32(params, 0x1C, r->colour);
    if (r->flags)
        put_u32(params, 0x20, r->flags);

    uint32_t s8 = 0, s3c = 0;
    if (r->use_settings) {
        memset(&settings, 0, sizeof settings);
        settings.header = &T_SETTINGS;
        st = call_with_struct(H_INIT_SETTINGS, &settings);
        if (st != VISE_OK) {
            logf_info("[LGPS] init settings failed: %d", (int)st);
            return;
        }
        unsigned char *b = (unsigned char *)&settings;
        if (!g.logged_defaults) {
            g.logged_defaults = 1;
            logf_info("[LGPS] settings defaults: +08=%08X +3C=%08X m10=%016llX m18=%08X m20=%016llX m28=%08X "
                      "m30=%016llX m38=%08X",
                      get_u32(b, 0x08), get_u32(b, 0x3C), (unsigned long long)get_u64(b, 0x10), get_u32(b, 0x18),
                      (unsigned long long)get_u64(b, 0x20), get_u32(b, 0x28), (unsigned long long)get_u64(b, 0x30),
                      get_u32(b, 0x38));
        }
        put_u32(b, 0x08, get_u32(b, 0x08) ^ r->sxor);
        put_u32(b, 0x3C, get_u32(b, 0x3C) ^ r->sxor2);
        s8 = get_u32(b, 0x08);
        s3c = get_u32(b, 0x3C);
        put_ptr(params, 0x28, &settings);
    } else {
        put_ptr(params, 0x28, NULL);
    }

    if (r->npts > 0) {
        memset(&parr, 0, sizeof parr);
        parr.count = (uint32_t)r->npts;
        parr.stride = 16;
        for (int i = 0; i < r->npts; i++) {
            parr.pts[i][0] = r->pts[i * 3];
            parr.pts[i][1] = r->pts[i * 3 + 1];
            parr.pts[i][2] = r->pts[i * 3 + 2];
            parr.pts[i][3] = 0.0f;
        }
        memset(&plist, 0, sizeof plist);
        plist.header = &T_POINT_LIST;
        plist.b8 = r->pb8;
        plist.c = r->pc;
        plist.d10 = r->p10;
        plist.arr_obj = (point_array *)(void *)&parr.unread0;
        put_ptr(params, 0x30, &plist);
    } else {
        memset(&target, 0, sizeof target);
        target.header = &T_POINT_OR_ENTITY;
        target.x = r->x;
        target.y = r->y;
        target.z = r->z;
        put_ptr(params, 0x30, &target.header);
    }

    st = call_with_struct(H_START, params);
    logf_info("[LGPS] start slot=%d flags=%u settings=%d s08=%08X s3C=%08X points=%d (pb8=%u pc=%u p10=%u) -> %d",
              slot, r->flags, r->use_settings, s8, s3c, r->npts, r->pb8, r->pc, r->p10, (int)st);
}

static void VISE_CALL on_tick(void *user, double dt)
{
    (void)user;
    transit_tick(dt);
    vehicle_tick(dt);
    for (int i = 0; i < SLOTS; i++) {
        if (g.req[i].pending) {
            g.req[i].pending = 0;
            run_request(i, &g.req[i]);
        }
    }
}

VISE_PLUGIN_ENTRY(const vise_host_api_v1 *host, vise_plugin_info_v1 *info)
{
    if (!vise_host_compatible(host))
        return VISE_ERR_ABI_MISMATCH;
    if (!info || !host->log || !host->register_tick || !host->invoke_native || !host->subscribe_event)
        return VISE_ERR_INVALID_ARG;
    if (g.host)
        return VISE_ERR_ALREADY_REGISTERED;
    g.host = host;

    int32_t present = 0;
    if (host->query_capability) {
        vise_str_view_t cap_n = {"natives", 7}, cap_e = {"events", 6};
        host->query_capability(host->ctx, cap_n, &present);
        g.has_natives = present;
        present = 0;
        host->query_capability(host->ctx, cap_e, &present);
    }
    if (!g.has_natives || !present) {
        logf_info("[LGPS] missing capability: natives=%d events=%d", g.has_natives, (int)present);
        g.host = NULL;
        return VISE_ERR_UNAVAILABLE;
    }

    vise_str_view_t ev = {"lmaps.gps.start", 15};
    vise_status_t st = host->subscribe_event(host->ctx, ev, on_event, NULL, &g.sub);
    if (st == VISE_OK) {
        st = host->register_tick(host->ctx, on_tick, NULL, &g.tick);
        if (st != VISE_OK && host->unsubscribe_event)
            host->unsubscribe_event(host->ctx, g.sub);
    }
    if (st != VISE_OK) {
        g.host = NULL;
        return st;
    }
    int transit = transit_init(host);
    int wide = nav_wide_init(host);
    int vehicles = vehicle_init(host);
    logf_info("[LGPS] ready: listening for lmaps.gps.start%s%s%s", transit ? ", lmaps.transit.request" : "",
              wide ? ", lmaps.nav.wide" : "", vehicles ? ", lmaps.vehicles.request" : "");
    static const char NAME[] = "Leonida Maps GPS", VER[] = "0.5.0", AUTHOR[] = "Luxbit666";
    *info = (vise_plugin_info_v1){sizeof(*info), VISE_ABI_MAJOR, VISE_ABI_MINOR,
                                  {NAME, sizeof NAME - 1}, {VER, sizeof VER - 1}, {AUTHOR, sizeof AUTHOR - 1}};
    return VISE_OK;
}

VISE_PLUGIN_SHUTDOWN(const vise_host_api_v1 *host)
{
    if (!g.host || host != g.host)
        return;
    host->unregister_tick(host->ctx, g.tick);
    if (host->unsubscribe_event)
        host->unsubscribe_event(host->ctx, g.sub);
    transit_shutdown(host);
    nav_wide_shutdown(host);
    vehicle_shutdown(host);
    g.host = NULL;
}
