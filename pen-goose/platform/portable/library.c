/* wtime's guest library API for a game compiled to machine code. Its code
   uses the System V convention and Linux memory requests on every target.
   Compiled together with process.S and the image from library.goose. */
#include "memory.h"
#include "entry.h"
#ifdef _WIN32
#define SYSV __attribute__((sysv_abi))
#define API __declspec(dllexport)
#else
#define SYSV
#define API __attribute__((visibility("default")))
#endif

extern uint8_t guest_image[];

/* Called on the guest's private stack, so stay clear of large frames. */
int64_t bridge(uint64_t number, uint64_t *a) {
    switch (number) {
#ifdef __aarch64__
    case 222: return map(a[1]);
    case 215: return unmap(a[0], a[1]);
#else
    case 9: return map(a[1]);
    case 11: return unmap(a[0], a[1]);
    case 10: /* mprotect only opens a stack. An exception needs it committed. */
#ifdef _WIN32
        return VirtualAlloc((void *)a[0], a[1], MEM_COMMIT, PAGE_READWRITE) ? 0 : -12;
#else
        return 0;
#endif
#endif
    }
    return -38;
}

typedef int32_t (*Host)(void *user, void *call, uint32_t import, uint64_t arg, uint64_t bits, uint64_t *result);
static Host host;
static SYSV int32_t host_call(void *user, void *call, uint32_t import, uint64_t arg, uint64_t bits, uint64_t *result) {
    return host(user, call, import, arg, bits, result);
}

#define CALL(result, name, ...) ((SYSV result (*)(__VA_ARGS__))(guest_image + GUEST_##name))

API uint32_t wtime_aot_abi_version(void) { return CALL(uint32_t, wtime_aot_abi_version, void)(); }
API uint32_t wtime_aot_import_count(void) { return CALL(uint32_t, wtime_aot_import_count, void)(); }

/* The worker keeps one callback for all of its instances. */
API void *wtime_aot_new(void *user, Host callback, uint64_t pages, uint8_t *trap) {
#ifdef _WIN32
    static int ready;
    if (!ready) ready = AddVectoredExceptionHandler(1, demand_page) != NULL;
    if (!ready) return NULL;
#endif
    host = callback;
    return CALL(void *, wtime_aot_new, void *, void *, uint64_t, uint8_t *)(
        user, callback ? (void *)host_call : NULL, pages, trap);
}

API void wtime_aot_drop(void *guest) { CALL(void, wtime_aot_drop, void *)(guest); }

API int32_t wtime_aot_call_export(void *guest, const uint8_t *name, int64_t length, uint64_t arg, uint64_t *result, uint8_t *trap) {
    return CALL(int32_t, wtime_aot_call_export, void *, const uint8_t *, int64_t, uint64_t, uint64_t *, uint8_t *)(
        guest, name, length, arg, result, trap);
}

API void wtime_aot_mem_data(void *guest, uint64_t *base, uint64_t *length) {
    CALL(void, wtime_aot_mem_data, void *, uint64_t *, uint64_t *)(guest, base, length);
}

API void wtime_aot_active_mem_data(void *call, uint64_t *base, uint64_t *length) {
    CALL(void, wtime_aot_active_mem_data, void *, uint64_t *, uint64_t *)(call, base, length);
}

API int32_t wtime_aot_get_global(void *guest, const uint8_t *name, int64_t length, uint64_t *value, uint8_t *kind) {
    return CALL(int32_t, wtime_aot_get_global, void *, const uint8_t *, int64_t, uint64_t *, uint8_t *)(guest, name, length, value, kind);
}

API int32_t wtime_aot_active_get_global(void *call, const uint8_t *name, int64_t length, uint64_t *value, uint8_t *kind) {
    return CALL(int32_t, wtime_aot_active_get_global, void *, const uint8_t *, int64_t, uint64_t *, uint8_t *)(call, name, length, value, kind);
}

API int32_t wtime_aot_active_allocate(void *call, uint32_t bytes, uint32_t *result, uint8_t *trap) {
    return CALL(int32_t, wtime_aot_active_allocate, void *, uint32_t, uint32_t *, uint8_t *)(call, bytes, result, trap);
}
