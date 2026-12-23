/* Linux memory requests of wtime's machine code on Windows and macOS. */
#include <stddef.h>
#include <stdint.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <sys/mman.h>
#endif

/* The x86-64 code runs on the thread's stack and has no depth check. */
static const char overflow[] = "Trap: call depth exhausted\n";

#ifdef __aarch64__
/* The guest may stop within 128 bytes of its stack's end, and an import
   still saves its registers there. */
#define BELOW 16384
#else
#define BELOW 0
#endif

#ifdef _WIN32
/* Goose regions can be far apart. Match mmap's sparse backing without
   charging Windows for every untouched page between them. */
static struct { uintptr_t base; size_t size; } ranges[64];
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
    for (size_t i = 0; i < sizeof ranges / sizeof *ranges; i++) {
        if (!ranges[i].base || addr - ranges[i].base >= ranges[i].size) continue;
        size_t at = (addr - ranges[i].base) & ~(size_t)65535;
        size_t left = ranges[i].size - at;
        return VirtualAlloc((void *)(ranges[i].base + at), left < 65536 ? left : 65536, MEM_COMMIT, PAGE_READWRITE)
            ? EXCEPTION_CONTINUE_EXECUTION : EXCEPTION_CONTINUE_SEARCH;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
#endif

static int64_t map(size_t size) {
#ifdef _WIN32
    size_t at = 0;
    while (at < sizeof ranges / sizeof *ranges && ranges[at].base) at++;
    if (at == sizeof ranges / sizeof *ranges) return -12;
    void *base = VirtualAlloc(NULL, size, MEM_RESERVE, PAGE_READWRITE);
    if (!base) return -12;
    ranges[at].size = size;
    ranges[at].base = (uintptr_t)base;
#else
    int flags = MAP_ANON | MAP_PRIVATE;
#ifdef MAP_NORESERVE
    flags |= MAP_NORESERVE;
#endif
    uint8_t *base = mmap(NULL, size + BELOW, PROT_READ | PROT_WRITE, flags, -1, 0);
    if (base == MAP_FAILED) return -12;
    base += BELOW;
#endif
    return (int64_t)(uintptr_t)base;
}

static int64_t unmap(uint64_t base, size_t size) {
#ifdef _WIN32
    (void)size;
    for (size_t i = 0; i < sizeof ranges / sizeof *ranges; i++) {
        if (ranges[i].base != base) continue;
        ranges[i].base = 0;
        return VirtualFree((void *)(uintptr_t)base, 0, MEM_RELEASE) ? 0 : -22;
    }
    return -22;
#else
    return munmap((uint8_t *)(uintptr_t)base - BELOW, size + BELOW) == 0 ? 0 : -22;
#endif
}
