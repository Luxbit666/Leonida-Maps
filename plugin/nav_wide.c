/* nav_wide: raises the limit of one PATH::NAVMESH_REQUEST_PATH request from 16 to 32 points.
 * 
 * The engine allows 32 when a flag in the request is set, but the native never sets it. The request waits in one of 8 slots
 * until the engine picks it up later in the same frame, so the script emits this event right after the request:
 *   vise.events.emit("lmaps.nav.wide", { id = request id })
 * 
 * This is the only place where the plugin writes game memory: one bit, only in the request with that id, and only while it is
 * still waiting. The machine code is checked first; on another game version the feature turns itself off. */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <tlhelp32.h>

#include "nav_wide.h"

#define RVA_LIMIT 0x07EB151u /* code that computes the limit */
#define RVA_SLOTS 0x3A8DFEEu /* lea rbp,[rip+disp]: the first request slot */
#define RVA_COPY 0x0EDD412u /* code that copies the flag to the engine's request */

#define SLOT_COUNT 8
#define SLOT_SIZE 0x7D00u
#define OFF_FLAG 0x00DDu
#define FLAG_32 0x02u
#define OFF_ENGINE_ID 0x5C98u /* 0 = not picked up by the engine yet */
#define OFF_ID 0x5C9Cu /* the id that the native returned to the script */

static const unsigned char SIG_LIMIT[] = {0x44, 0x8B, 0x88, 0xDC, 0x00, 0x00, 0x00, 0x41, 0xC1, 0xE9,
                                          0x0E, 0x41, 0x83, 0xE1, 0x10, 0x41, 0x83, 0xC1, 0x10};

static const unsigned char SIG_COPY[] = {0x0F, 0xB6, 0x97, 0xCD, 0x00, 0x00, 0x00, 0x83, 0xE2, 0x02, 0xC1,
                                         0xE2, 0x11, 0x09, 0xD1, 0x89, 0x8E, 0xDC, 0x00, 0x00, 0x00};
static const unsigned char SIG_LEA[] = {0x48, 0x8D, 0x2D};

static struct {
    const vise_host_api_v1 *host;
    vise_handle_t sub;
    uintptr_t slots;
    int disabled;
    int logged_ok, logged_miss;
} n;

static void nlog(const char *fmt, ...)
{
    char buf[256];
    va_list ap;
    va_start(ap, fmt);
    int len = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (len < 0)
        return;
    if ((size_t)len >= sizeof buf)
        len = (int)sizeof buf - 1;
    vise_str_view_t v = {buf, (size_t)len};
    n.host->log(n.host->ctx, VISE_LOG_INFO, v);
}

static int rd(uintptr_t addr, void *dst, size_t len)
{
    SIZE_T got = 0;
    return ReadProcessMemory(GetCurrentProcess(), (LPCVOID)addr, dst, len, &got) && got == len;
}

static int code_is(uintptr_t addr, const unsigned char *sig, size_t len)
{
    unsigned char code[32];
    return len <= sizeof code && rd(addr, code, len) && memcmp(code, sig, len) == 0;
}

/* The game image has a different name and address each time, so every module is checked. */
static uintptr_t find_slots(void)
{
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, GetCurrentProcessId());
    if (snap == INVALID_HANDLE_VALUE)
        return 0;
    MODULEENTRY32W me;
    me.dwSize = sizeof me;
    uintptr_t slots = 0;
    for (BOOL ok = Module32FirstW(snap, &me); ok && !slots; ok = Module32NextW(snap, &me)) {
        uintptr_t base = (uintptr_t)me.modBaseAddr;
        if (me.modBaseSize <= RVA_SLOTS + 32)
            continue;
        if (!code_is(base + RVA_LIMIT, SIG_LIMIT, sizeof SIG_LIMIT) ||
            !code_is(base + RVA_COPY, SIG_COPY, sizeof SIG_COPY) ||
            !code_is(base + RVA_SLOTS, SIG_LEA, sizeof SIG_LEA))
            continue;
        int32_t disp;
        if (!rd(base + RVA_SLOTS + 3, &disp, sizeof disp))
            continue;
        uintptr_t s = base + RVA_SLOTS + 7 + (intptr_t)disp;
        if (s > base && s + SLOT_COUNT * SLOT_SIZE < base + me.modBaseSize)
            slots = s;
    }
    CloseHandle(snap);
    return slots;
}

static void VISE_CALL on_wide(void *user, vise_str_view_t name, vise_str_view_t payload)
{
    (void)user;
    (void)name;
    if (n.disabled)
        return;
    char buf[64];
    size_t len = payload.len < sizeof buf - 1 ? payload.len : sizeof buf - 1;
    memcpy(buf, payload.data, len);
    buf[len] = 0;
    const char *p = strstr(buf, "\"id\"");
    if (!p || !(p = strchr(p, ':')))
        return;
    int32_t id = (int32_t)strtod(p + 1, NULL);
    if (id <= 0)
        return;
    if (!n.slots) {
        n.slots = find_slots();
        if (!n.slots) {
            n.disabled = 1;
            nlog("[LGPS] nav wide: game version not supported, paths stay at 16 waypoints");
            return;
        }
    }
    for (int i = 0; i < SLOT_COUNT; i++) {
        uintptr_t s = n.slots + (uintptr_t)i * SLOT_SIZE;
        uint32_t used, ids[2];
        unsigned char flag;
        if (!rd(s, &used, sizeof used) || !rd(s + OFF_ENGINE_ID, ids, sizeof ids) || !rd(s + OFF_FLAG, &flag, 1))
            continue;
        if (!used || (int32_t)ids[1] != id)
            continue;
        if (ids[0] != 0)
            break;
        flag |= FLAG_32;
        SIZE_T put = 0;
        if (WriteProcessMemory(GetCurrentProcess(), (LPVOID)(s + OFF_FLAG), &flag, 1, &put) && put == 1) {
            if (!n.logged_ok) {
                n.logged_ok = 1;
                nlog("[LGPS] nav wide: request %d set to 32 waypoints (slot %d)", (int)id, i);
            }
            return;
        }
        break;
    }
    if (!n.logged_miss) {
        n.logged_miss = 1;
        nlog("[LGPS] nav wide: request %d not found or already started, it stays at 16 waypoints", (int)id);
    }
}

int nav_wide_init(const vise_host_api_v1 *host)
{
    n.host = host;
    vise_str_view_t ev = {"lmaps.nav.wide", 14};
    if (host->subscribe_event(host->ctx, ev, on_wide, NULL, &n.sub) != VISE_OK) {
        n.host = NULL;
        return 0;
    }
    return 1;
}

void nav_wide_shutdown(const vise_host_api_v1 *host)
{
    if (!n.host)
        return;
    if (host->unsubscribe_event)
        host->unsubscribe_event(host->ctx, n.sub);
    n.host = NULL;
}
