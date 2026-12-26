/* transit_feed: live positions of all public transport vehicles, read from the engine's transit manager.
 * It only reads memory. The machine code is checked first; on another game version the feature turns itself off.
 * 
 * Layout: manager +0x2D0 = number of groups, +0x2D8 = groups. A group is 0x190 bytes: 16 control bytes and 16 slots of
 * 24 bytes (+0 line hash, +0xC vehicle count, +0x10 vehicle records). A record is 0x1C0 bytes: +0xF0 x, y, z, +0x17C speed
 * in m/s, +0x194 (low 16 bits) the segment being driven.
 * 
 * Request:  vise.events.emit("lmaps.transit.request", { id = 7, routes = "9060820D,F05EC57F" })   ("all" = every line)
 * Reply:    "lmaps.transit.vehicles" { id = 7, ok = true, t = 123.4, routes = { ["9060820D"] = "seg,x,y,z,speed;..." } }
 *           { id = 7, ok = false, error = "..." }
 * Replies are at least REPLY_GAP seconds apart; only the latest request is answered. */
#include <vise.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <tlhelp32.h>

#include "transit_feed.h"

#define RVA_LOOKUP 0x07B7000u /* function that looks up a line's vehicles */
#define REC_SIZE 0x1C0u
#define MAX_REQ_ROUTES 32
#define MAX_VEH 64
#define REPLY_GAP 0.25

/* push rsi / sub rsp,0x20 / mov r8,[rip+disp] / mov eax,[r8+0x2D0]; disp leads to the manager. */
static const unsigned char SIG_HEAD[] = {0x56, 0x48, 0x83, 0xEC, 0x20, 0x4C, 0x8B, 0x05};
static const unsigned char SIG_TAIL[] = {0x41, 0x8B, 0x80, 0xD0, 0x02, 0x00, 0x00};

static struct {
    const vise_host_api_v1 *host;
    vise_handle_t sub;
    uintptr_t g_cell;
    int disabled;
    double clock, last_reply;
    int pending;
    double req_id;
    int all;
    int nreq;
    uint32_t req[MAX_REQ_ROUTES];
} t;

static char req_buf[1024];
static char out_buf[VISE_EVENT_MAX_PAYLOAD_BYTES];

static void tlog(const char *fmt, ...)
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
    t.host->log(t.host->ctx, VISE_LOG_INFO, v);
}

static int rd(uintptr_t addr, void *dst, size_t n)
{
    SIZE_T got = 0;
    return ReadProcessMemory(GetCurrentProcess(), (LPCVOID)addr, dst, n, &got) && got == n;
}

/* The game image has a different name and address each time, so every module is checked. */
static uintptr_t find_g_cell(void)
{
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, GetCurrentProcessId());
    if (snap == INVALID_HANDLE_VALUE)
        return 0;
    MODULEENTRY32W me;
    me.dwSize = sizeof me;
    uintptr_t cell = 0;
    for (BOOL ok = Module32FirstW(snap, &me); ok && !cell; ok = Module32NextW(snap, &me)) {
        if (me.modBaseSize <= RVA_LOOKUP + 32)
            continue;
        uintptr_t f = (uintptr_t)me.modBaseAddr + RVA_LOOKUP;
        unsigned char code[19];
        if (!rd(f, code, sizeof code) || memcmp(code, SIG_HEAD, sizeof SIG_HEAD) != 0 ||
            memcmp(code + 12, SIG_TAIL, sizeof SIG_TAIL) != 0)
            continue;
        int32_t disp;
        memcpy(&disp, code + 8, 4);
        uintptr_t c = f + 12 + (intptr_t)disp;
        if (c > (uintptr_t)me.modBaseAddr && c < (uintptr_t)me.modBaseAddr + me.modBaseSize)
            cell = c;
    }
    CloseHandle(snap);
    return cell;
}

static void VISE_CALL on_request(void *user, vise_str_view_t name, vise_str_view_t payload)
{
    (void)user;
    (void)name;
    size_t len = payload.len < sizeof req_buf - 1 ? payload.len : sizeof req_buf - 1;
    memcpy(req_buf, payload.data, len);
    req_buf[len] = 0;
    t.req_id = 0;
    const char *p = strstr(req_buf, "\"id\"");
    if (p && (p = strchr(p, ':')))
        t.req_id = strtod(p + 1, NULL);
    t.all = 1;
    t.nreq = 0;
    p = strstr(req_buf, "\"routes\"");
    if (p && (p = strchr(p, ':')) && (p = strchr(p, '"'))) {
        p++;
        if (strncmp(p, "all", 3) != 0) {
            t.all = 0;
            while (*p && *p != '"' && t.nreq < MAX_REQ_ROUTES) {
                char *end;
                unsigned long v = strtoul(p, &end, 16);
                if (end == p)
                    break;
                t.req[t.nreq++] = (uint32_t)v;
                p = end;
                while (*p == ',' || *p == ' ')
                    p++;
            }
        }
    }
    t.pending = 1;
}

static int wanted(uint32_t key)
{
    if (t.all)
        return 1;
    for (int i = 0; i < t.nreq; i++)
        if (t.req[i] == key)
            return 1;
    return 0;
}

static void emit(const char *json, size_t n)
{
    vise_str_view_t name = {"lmaps.transit.vehicles", 22};
    vise_str_view_t pl = {json, n};
    t.host->emit_event(t.host->ctx, name, pl, 0);
}

static void reply_error(const char *msg)
{
    int n = snprintf(out_buf, sizeof out_buf, "{\"id\":%.0f,\"ok\":false,\"error\":\"%s\"}", t.req_id, msg);
    emit(out_buf, (size_t)n);
}

/* Appends one line's vehicles to out_buf. Returns the new length, or -1 when it does not fit. */
static int append_route(size_t pos, uint32_t key, uint32_t cnt, uintptr_t arr, int first)
{
    size_t cap = sizeof out_buf - 64;
    int n = snprintf(out_buf + pos, cap - pos, "%s\"%08X\":\"", first ? "" : ",", key);
    if (n < 0 || pos + (size_t)n >= cap)
        return -1;
    pos += (size_t)n;
    size_t str_start = pos;
    for (uint32_t i = 0; i < cnt && i < MAX_VEH; i++) {
        unsigned char rec[REC_SIZE];
        if (!rd(arr + (uintptr_t)i * REC_SIZE, rec, sizeof rec))
            break;
        float x, y, z, spd;
        uint32_t idx;
        memcpy(&x, rec + 0xF0, 4);
        memcpy(&y, rec + 0xF4, 4);
        memcpy(&z, rec + 0xF8, 4);
        memcpy(&spd, rec + 0x17C, 4);
        memcpy(&idx, rec + 0x194, 4);
        if (!(x > -20000.f && x < 20000.f && y > -20000.f && y < 20000.f))
            continue;
        n = snprintf(out_buf + pos, cap - pos, "%s%u,%.1f,%.1f,%.1f,%.1f", pos == str_start ? "" : ";",
                     idx & 0xFFFFu, x, y, z, spd);
        if (n < 0 || pos + (size_t)n >= cap || pos + (size_t)n - str_start > 4000)
            return -1;
        pos += (size_t)n;
    }
    if (pos + 1 >= cap)
        return -1;
    out_buf[pos++] = '"';
    return (int)pos;
}

static void reply(void)
{
    uintptr_t G = 0;
    uint32_t nb = 0;
    uintptr_t groups = 0;
    if (!rd(t.g_cell, &G, 8) || !G || !rd(G + 0x2D0, &nb, 4) || !rd(G + 0x2D8, &groups, 8) || !groups || nb == 0 ||
        nb > 4096) {
        reply_error("transit table not ready");
        return;
    }
    int n = snprintf(out_buf, sizeof out_buf, "{\"id\":%.0f,\"ok\":true,\"t\":%.2f,\"routes\":{", t.req_id, t.clock);
    size_t pos = (size_t)n;
    int first = 1, truncated = 0;
    for (uint32_t gi = 0; gi < nb && !truncated; gi++) {
        unsigned char grp[0x190];
        if (!rd(groups + (uintptr_t)gi * 0x190, grp, sizeof grp))
            continue;
        for (int s = 0; s < 16; s++) {
            /* The top bit of the control byte marks an empty slot. */
            if (grp[s] & 0x80)
                continue;
            const unsigned char *slot = grp + 16 + s * 24;
            uint32_t key, cnt;
            uint64_t arr;
            memcpy(&key, slot, 4);
            memcpy(&cnt, slot + 12, 4);
            memcpy(&arr, slot + 16, 8);
            if (!wanted(key) || !arr)
                continue;
            int np = append_route(pos, key, cnt, (uintptr_t)arr, first);
            if (np < 0) {
                truncated = 1;
                break;
            }
            pos = (size_t)np;
            first = 0;
        }
    }
    n = snprintf(out_buf + pos, sizeof out_buf - pos, "}%s}", truncated ? ",\"truncated\":true" : "");
    emit(out_buf, pos + (size_t)n);
}

void transit_tick(double dt)
{
    t.clock += dt;
    if (!t.host || !t.pending || t.clock - t.last_reply < REPLY_GAP)
        return;
    t.pending = 0;
    t.last_reply = t.clock;
    if (t.disabled) {
        reply_error("game version not supported");
        return;
    }
    if (!t.g_cell) {
        t.g_cell = find_g_cell();
        if (!t.g_cell) {
            t.disabled = 1;
            tlog("[LGPS] transit feed off: game code differs (version not supported)");
            reply_error("game version not supported");
            return;
        }
        tlog("[LGPS] transit feed ready");
    }
    reply();
}

int transit_init(const vise_host_api_v1 *host)
{
    t.host = host;
    if (!host->emit_event || !host->subscribe_event) {
        t.host = NULL;
        return 0;
    }
    vise_str_view_t ev = {"lmaps.transit.request", 21};
    if (host->subscribe_event(host->ctx, ev, on_request, NULL, &t.sub) != VISE_OK) {
        t.host = NULL;
        return 0;
    }
    return 1;
}

void transit_shutdown(const vise_host_api_v1 *host)
{
    if (t.host && host->unsubscribe_event)
        host->unsubscribe_event(host->ctx, t.sub);
    t.host = NULL;
}
