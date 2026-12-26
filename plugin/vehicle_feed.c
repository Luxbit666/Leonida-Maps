/* vehicle_feed: positions of the loaded vehicles of given models, used to find rental bikes and scooters.
 * It only reads memory. The machine code is checked first; on another game version the feature turns itself off.
 * 
 * Layout: pool +0x00 vehicles, +0x08 size of each (0x100), +0x0C capacity, +0x28 flags (4 bytes each), +0x30 mask.
 * A slot is in use when (flags & mask) == mask. Unused slots may be unmapped or hold old data, so the flags come first.
 * Vehicle: +0x20 model info (+0x60 = 64-bit model hash), +0x30 type, +0x70 packed position: float f[3], int16 s[2],
 * x = f[0] + 32 * s[0], y = f[1] + 32 * s[1], z = f[2].
 * 
 * Request:  vise.events.emit("lmaps.vehicles.request", { id = 7, models = "51FE21298AB08763,8EA8FC103C513F9A" })
 * Reply:    "lmaps.vehicles.list" { id = 7, ok = true, live = 231, vehicles = { ["51FE21298AB08763"] = "x,y,z;..." } }
 *           { id = 7, ok = false, error = "..." }
 * live = vehicles in the pool. Replies are at least REPLY_GAP seconds apart; only the latest request is answered. */
#include <vise.h>

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <tlhelp32.h>

#include "vehicle_feed.h"

#define RVA_LOOKUP 0x03ED1F1u /* code that looks up a vehicle by its handle */
#define STRIDE 0x100u
#define MAX_CAP 1024u
#define SLOT_MASK 0x1FFFFu
#define TYPE_VEHICLE 2
#define MAX_MODELS 16
#define MAX_STR 4000 /* an event string holds at most 4 KB */
#define REPLY_GAP 0.25

/* mov rdx,[rip+disp] / ... / and ecx,0x1FFFF / mov r9,[rdx+0x28] / mov r9d,[r9+rcx*4] / andn r10d,r9d,[rdx+0x30] */
static const unsigned char SIG_HEAD[] = {0x48, 0x8B, 0x15};
static const unsigned char SIG_TAIL[] = {0x44, 0x89, 0xC1, 0x81, 0xE1, 0xFF, 0xFF, 0x01, 0x00, 0x4C, 0x8B, 0x4A,
                                         0x28, 0x45, 0x8B, 0x0C, 0x89, 0xC4, 0x62, 0x30, 0xF2, 0x52, 0x30};

typedef struct {
    uint64_t items;
    uint32_t stride, cap;
    uint32_t unread[6];
    uint64_t flags;
    uint32_t mask, pad;
} pool_head;
_Static_assert(offsetof(pool_head, flags) == 0x28 && offsetof(pool_head, mask) == 0x30, "pool layout");

static struct {
    const vise_host_api_v1 *host;
    vise_handle_t sub;
    uintptr_t cell;
    int disabled;
    double clock, last_reply;
    int pending;
    double req_id;
    int nmodel;
    uint64_t model[MAX_MODELS];
} v = {.last_reply = -REPLY_GAP};

static uint32_t flags[MAX_CAP];
static char list[MAX_MODELS][MAX_STR + 1];
static size_t list_len[MAX_MODELS];
static char out_buf[VISE_EVENT_MAX_PAYLOAD_BYTES];

static void vlog(const char *msg)
{
    vise_str_view_t s = {msg, strlen(msg)};
    v.host->log(v.host->ctx, VISE_LOG_INFO, s);
}

static int rd(uintptr_t addr, void *dst, size_t n)
{
    SIZE_T got = 0;
    return ReadProcessMemory(GetCurrentProcess(), (LPCVOID)addr, dst, n, &got) && got == n;
}

/* The game image has a different name and address each time, so every module is checked. */
static uintptr_t find_cell(void)
{
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, GetCurrentProcessId());
    if (snap == INVALID_HANDLE_VALUE)
        return 0;
    MODULEENTRY32W me;
    me.dwSize = sizeof me;
    uintptr_t cell = 0;
    for (BOOL ok = Module32FirstW(snap, &me); ok && !cell; ok = Module32NextW(snap, &me)) {
        uintptr_t base = (uintptr_t)me.modBaseAddr;
        unsigned char code[7 + sizeof SIG_TAIL];
        if (me.modBaseSize <= RVA_LOOKUP + sizeof code || !rd(base + RVA_LOOKUP, code, sizeof code) ||
            memcmp(code, SIG_HEAD, sizeof SIG_HEAD) != 0 || memcmp(code + 7, SIG_TAIL, sizeof SIG_TAIL) != 0)
            continue;
        int32_t disp;
        memcpy(&disp, code + 3, 4);
        uintptr_t c = base + RVA_LOOKUP + 7 + (intptr_t)disp;
        if (c > base && c + 8 <= base + me.modBaseSize)
            cell = c;
    }
    CloseHandle(snap);
    return cell;
}

static void VISE_CALL on_request(void *user, vise_str_view_t name, vise_str_view_t payload)
{
    (void)user;
    (void)name;
    char buf[512];
    size_t len = payload.len < sizeof buf - 1 ? payload.len : sizeof buf - 1;
    memcpy(buf, payload.data, len);
    buf[len] = 0;
    v.req_id = 0;
    v.nmodel = 0;
    const char *p = strstr(buf, "\"id\"");
    if (p && (p = strchr(p, ':')))
        v.req_id = strtod(p + 1, NULL);
    p = strstr(buf, "\"models\"");
    if (p && (p = strchr(p, ':')) && (p = strchr(p, '"'))) {
        p++;
        while (*p && *p != '"' && v.nmodel < MAX_MODELS) {
            char *end;
            uint64_t m = strtoull(p, &end, 16);
            if (end == p)
                break;
            v.model[v.nmodel++] = m;
            p = end;
            while (*p == ',' || *p == ' ')
                p++;
        }
    }
    v.pending = 1;
}

static void emit(size_t n)
{
    vise_str_view_t name = {"lmaps.vehicles.list", 19};
    vise_str_view_t pl = {out_buf, n};
    v.host->emit_event(v.host->ctx, name, pl, 0);
}

static void reply_error(const char *msg)
{
    emit((size_t)snprintf(out_buf, sizeof out_buf, "{\"id\":%.0f,\"ok\":false,\"error\":\"%s\"}", v.req_id, msg));
}

static void reply(void)
{
    uintptr_t pool = 0;
    pool_head h;
    if (!rd(v.cell, &pool, 8) || !pool || !rd(pool, &h, sizeof h) || !h.items || !h.flags) {
        reply_error("vehicle pool not ready");
        return;
    }
    if (h.stride != STRIDE || h.mask != SLOT_MASK || h.cap == 0 || h.cap > MAX_CAP) {
        reply_error("vehicle pool layout differs");
        return;
    }
    if (!rd(h.flags, flags, h.cap * sizeof flags[0])) {
        reply_error("vehicle pool not readable");
        return;
    }
    int live = 0, truncated = 0;
    memset(list_len, 0, sizeof list_len);
    for (uint32_t i = 0; i < h.cap; i++) {
        unsigned char e[STRIDE];
        if ((flags[i] & SLOT_MASK) != SLOT_MASK || !rd(h.items + (uint64_t)i * STRIDE, e, sizeof e) ||
            e[0x30] != TYPE_VEHICLE)
            continue;
        live++;
        uint64_t info, model;
        memcpy(&info, e + 0x20, 8);
        if (!info || !rd(info + 0x60, &model, 8))
            continue;
        for (int k = 0; k < v.nmodel; k++) {
            if (v.model[k] != model)
                continue;
            float f[3];
            int16_t s[2];
            memcpy(f, e + 0x70, sizeof f);
            memcpy(s, e + 0x7C, sizeof s);
            float x = f[0] + 32.0f * s[0], y = f[1] + 32.0f * s[1];
            if (!(x > -20000.f && x < 20000.f && y > -20000.f && y < 20000.f && f[2] > -1000.f && f[2] < 5000.f))
                break;
            size_t room = sizeof list[k] - list_len[k];
            int n = snprintf(list[k] + list_len[k], room, "%s%.1f,%.1f,%.1f", list_len[k] ? ";" : "", x, y, f[2]);
            if (n < 0 || (size_t)n >= room)
                truncated = 1;
            else
                list_len[k] += (size_t)n;
            break;
        }
    }
    size_t pos = (size_t)snprintf(out_buf, sizeof out_buf, "{\"id\":%.0f,\"ok\":true,\"live\":%d,%s\"vehicles\":{",
                                  v.req_id, live, truncated ? "\"truncated\":true," : "");
    for (int k = 0; k < v.nmodel; k++) {
        int n = snprintf(out_buf + pos, sizeof out_buf - pos, "%s\"%016llX\":\"%.*s\"", k ? "," : "",
                         (unsigned long long)v.model[k], (int)list_len[k], list[k]);
        if (n < 0 || pos + (size_t)n + 3 > sizeof out_buf) {
            reply_error("reply too long");
            return;
        }
        pos += (size_t)n;
    }
    memcpy(out_buf + pos, "}}", 2);
    emit(pos + 2);
}

void vehicle_tick(double dt)
{
    v.clock += dt;
    if (!v.host || !v.pending || v.clock - v.last_reply < REPLY_GAP)
        return;
    v.pending = 0;
    v.last_reply = v.clock;
    if (!v.cell && !v.disabled) {
        v.cell = find_cell();
        v.disabled = !v.cell;
        vlog(v.cell ? "[LGPS] vehicle feed ready" : "[LGPS] vehicle feed off: game code differs (version not supported)");
    }
    if (v.disabled)
        reply_error("game version not supported");
    else
        reply();
}

int vehicle_init(const vise_host_api_v1 *host)
{
    vise_str_view_t ev = {"lmaps.vehicles.request", 22};
    if (!host->emit_event || host->subscribe_event(host->ctx, ev, on_request, NULL, &v.sub) != VISE_OK)
        return 0;
    v.host = host;
    return 1;
}

void vehicle_shutdown(const vise_host_api_v1 *host)
{
    if (v.host && host->unsubscribe_event)
        host->unsubscribe_event(host->ctx, v.sub);
    v.host = NULL;
}
