/* game_module: finds the game executable among the loaded modules and reads its memory, for three features.
 * The image has a different name and address each time, so "check" compares the machine code of every module and returns
 * the address it wants, or 0. When the module list itself cannot be read, *retry is 1 and the next request tries again. */
#pragma once
#include <stdint.h>
#include <windows.h>
#include <tlhelp32.h>

static uintptr_t game_find(uintptr_t (*check)(uintptr_t base, uintptr_t size), int *retry)
{
    *retry = 1;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, GetCurrentProcessId());
    if (snap == INVALID_HANDLE_VALUE)
        return 0;
    MODULEENTRY32W me;
    me.dwSize = sizeof me;
    uintptr_t found = 0;
    BOOL ok = Module32FirstW(snap, &me);
    if (ok)
        *retry = 0;
    for (; ok && !found; ok = Module32NextW(snap, &me))
        found = check((uintptr_t)me.modBaseAddr, me.modBaseSize);
    CloseHandle(snap);
    return found;
}

static int read_mem(uintptr_t addr, void *dst, size_t len)
{
    SIZE_T got = 0;
    return ReadProcessMemory(GetCurrentProcess(), (LPCVOID)addr, dst, len, &got) && got == len;
}
