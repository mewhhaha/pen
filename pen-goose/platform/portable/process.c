/* Process entry for a memory64 bundled-host program compiled to machine code
   by wtime. The guest reaches this file only through bridge() in process.S. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#define SYSV __attribute__((sysv_abi))
#else
#include <signal.h>
#include <sys/mman.h>
#include <unistd.h>
#define SYSV
#endif
#include "imports.h"

/* The pinned guest registers at an import. The layout follows image.goose
   on x86-64 and a64_bridge_import on ARM64. */
typedef struct State State;
struct State {
    uint8_t *base;
    uint64_t length;
#ifdef __aarch64__
    uint64_t saved[8];
#else
    uint64_t saved[2];
#endif
    uint64_t (SYSV *reserve)(State *, uint64_t array, uint64_t bytes);
};
typedef union { uint64_t u; uint64_t lanes[2]; } Slot;

extern void goose_init(int, char **);
extern void goose_exit(void);
extern uint8_t wt_import(State *, uint8_t *, size_t, const char *, size_t, Slot *, size_t);
extern void guest_enter(void);

void wt_load(void *dst, const void *src, size_t n) { memcpy(dst, src, n); }
void wt_store(void *dst, const void *src, size_t n) { memcpy(dst, src, n); }
uint64_t wt_length(State *state) { return state->length; }
#ifdef __aarch64__
uint64_t host_stack;
extern uint64_t reserve_enter(State *, uint64_t array, uint64_t bytes);
_Static_assert(offsetof(State, reserve) == 80, "reserve_enter loads this field");
uint64_t wt_reserve(State *state, uint64_t array, uint64_t bytes) { return reserve_enter(state, array, bytes); }
#else
uint64_t wt_reserve(State *state, uint64_t array, uint64_t bytes) { return state->reserve(state, array, bytes); }
#endif
const void *host_address(const void *src) { return src; }

static void quit(int code) {
    goose_exit();
    exit(code);
}

/* The x86-64 code runs on the thread's stack and has no depth check. */
static const char overflow[] = "Trap: call depth exhausted\n";

#ifdef _WIN32
/* Goose regions can be far apart. Match mmap's sparse backing without
   charging Windows for every untouched page between them. */
static struct { uintptr_t base; size_t size; } ranges[8];
static size_t range_count;
static LONG CALLBACK demand_page(EXCEPTION_POINTERS *fault) {
    const EXCEPTION_RECORD *r = fault->ExceptionRecord;
    if (r->ExceptionCode == EXCEPTION_STACK_OVERFLOW) {
        DWORD written;
        WriteFile(GetStdHandle(STD_ERROR_HANDLE), overflow, sizeof overflow - 1, &written, NULL);
        TerminateProcess(GetCurrentProcess(), 1);
    }
    if (r->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || r->NumberParameters < 2 ||
        r->ExceptionInformation[0] > 1) return EXCEPTION_CONTINUE_SEARCH;
    uintptr_t addr = r->ExceptionInformation[1];
    for (size_t i = 0; i < range_count; i++) {
        if (addr - ranges[i].base >= ranges[i].size) continue;
        size_t at = (addr - ranges[i].base) & ~(size_t)65535;
        size_t left = ranges[i].size - at;
        return VirtualAlloc((void *)(ranges[i].base + at), left < 65536 ? left : 65536, MEM_COMMIT, PAGE_READWRITE)
            ? EXCEPTION_CONTINUE_EXECUTION : EXCEPTION_CONTINUE_SEARCH;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
#elif !defined(__aarch64__)
static uintptr_t stack_top;
static void stack_fault(int number, siginfo_t *info, void *context) {
    (void)context;
    if (stack_top - (uintptr_t)info->si_addr < 65u << 20) {
        ssize_t written = write(2, overflow, sizeof overflow - 1);
        (void)written;
        _exit(1);
    }
    signal(number, SIG_DFL); /* The fault repeats with the usual report. */
}

static void watch_stack(void) {
    static char alternate[65536];
    stack_t stack = {.ss_sp = alternate, .ss_size = sizeof alternate};
    struct sigaction action = {.sa_sigaction = stack_fault, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    stack_top = (uintptr_t)__builtin_frame_address(0);
    sigemptyset(&action.sa_mask);
    if (sigaltstack(&stack, NULL) == 0) {
        sigaction(SIGSEGV, &action, NULL);
        sigaction(SIGBUS, &action, NULL);
    }
}
#endif

static int64_t map(size_t size) {
#ifdef _WIN32
    if (range_count == sizeof ranges / sizeof *ranges) return -12;
    void *base = VirtualAlloc(NULL, size, MEM_RESERVE, PAGE_READWRITE);
    if (!base) return -12;
    ranges[range_count].base = (uintptr_t)base;
    ranges[range_count++].size = size;
#else
    int flags = MAP_ANON | MAP_PRIVATE;
#ifdef MAP_NORESERVE
    flags |= MAP_NORESERVE;
#endif
    size_t below = 0;
#ifdef __aarch64__
    /* The guest may stop within 128 bytes of its stack's end, and an import
       still saves its registers there. */
    below = 16384;
#endif
    uint8_t *base = mmap(NULL, size + below, PROT_READ | PROT_WRITE, flags, -1, 0);
    if (base == MAP_FAILED) return -12;
    base += below;
#endif
    return (int64_t)(uintptr_t)base;
}

static uint64_t call_import(uint32_t index, const uint64_t *args, State *state) {
    if (index >= sizeof imports / sizeof *imports) quit(1);
    Slot slots[5] = {0};
    size_t count = imports[index].count;
    for (size_t i = 0; i < count; i++) {
#ifdef __aarch64__
        uint64_t v = args[i];
#else
        uint64_t v = args[count - 1 - i];
#endif
        slots[i].u = imports[index].narrow >> i & 1 ? (uint32_t)v : v;
    }
    uint8_t trap = wt_import(state, state->base, state->length, imports[index].name, imports[index].length, slots, count);
    if (trap) {
        fprintf(stderr, "wtime process trap %u\n", trap);
        quit(1);
    }
    return imports[index].result == 1 ? (uint32_t)slots[0].u : slots[0].u;
}

/* Requests use the Linux numbers of the guest architecture. The bounds
   checks in the machine code confine it to the current memory length, so
   the whole reservation can stay mapped and mprotect has nothing to do. */
int64_t bridge(uint64_t number, uint64_t *a) {
    if (number >= 0x1000) return (int64_t)call_import((uint32_t)(number - 0x1000), (const uint64_t *)a[0], (State *)a[1]);
    switch (number) {
#ifdef __aarch64__
    case 222: return map(a[1]);
    case 226: case 233: case 113: return 0;
    case 93: case 94: quit((int)a[0]);
    case 64:
#else
    case 9: return map(a[1]);
    case 10: case 13: case 28: case 228: return 0;
    case 60: case 231: quit((int)a[0]);
    case 1:
#endif
        fflush(stdout);
        return a[0] == 2 ? (int64_t)fwrite((const void *)a[1], 1, a[2], stderr) : -9;
    }
    return -38;
}

int main(int argc, char **argv) {
#ifdef _WIN32
    _setmode(0, _O_BINARY);
    _setmode(1, _O_BINARY);
    /* Generated frames reach 8 KiB. A wide guard catches each of them and
       leaves the handler room to report it. */
    ULONG guard = 65536;
    if (!SetThreadStackGuarantee(&guard) || !AddVectoredExceptionHandler(1, demand_page)) return 1;
#endif
    goose_init(argc, argv);
#if !defined(_WIN32) && !defined(__aarch64__)
    watch_stack();
#endif
    guest_enter();
    return 1;
}
