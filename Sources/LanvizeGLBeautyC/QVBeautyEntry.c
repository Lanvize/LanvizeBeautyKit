#include "QVBeautyEntry.h"

#include <stdatomic.h>
#include <string.h>

// QuickVO looks these two symbols up with dlsym. They stay plain C exports so
// App Store stripSwiftSymbols does not treat them as Swift symbols. The
// implementation is a function pointer published by Swift; Release WMO may
// make that Swift symbol private, which is fine because this file never
// references it by name.

static _Atomic uintptr_t process_slot;
static _Atomic uintptr_t detach_slot;

_Static_assert(sizeof(qv_beauty_v1_process_fn) == sizeof(uintptr_t),
               "process function pointer must fit in uintptr_t");
_Static_assert(sizeof(qv_beauty_v1_detach_fn) == sizeof(uintptr_t),
               "detach function pointer must fit in uintptr_t");

static uintptr_t qv_bits(const void *fn) {
    uintptr_t bits = 0;
    memcpy(&bits, &fn, sizeof(bits));
    return bits;
}

static void *qv_ptr(uintptr_t bits) {
    void *fn = NULL;
    memcpy(&fn, &bits, sizeof(fn));
    return fn;
}

__attribute__((visibility("default")))
void qv_beauty_v1_set_bodies(qv_beauty_v1_process_fn process,
                             qv_beauty_v1_detach_fn detach) {
    atomic_store_explicit(&process_slot, qv_bits(process), memory_order_release);
    atomic_store_explicit(&detach_slot, qv_bits(detach), memory_order_release);
}

__attribute__((visibility("default"), used))
void qv_beauty_v1_process(void *buffer,
                          int32_t rotation,
                          int32_t flags,
                          qv_beauty_v1_out onMain,
                          qv_beauty_v1_out onLocal,
                          void *ctx) {
    qv_beauty_v1_process_fn fn =
        (qv_beauty_v1_process_fn)qv_ptr(atomic_load_explicit(&process_slot, memory_order_acquire));
    if (fn) {
        fn(buffer, rotation, flags, onMain, onLocal, ctx);
    } else if (onMain) {
        onMain(buffer, rotation, 0, ctx);
    }
}

__attribute__((visibility("default"), used))
void qv_beauty_v1_detach(void *ctx) {
    qv_beauty_v1_detach_fn fn =
        (qv_beauty_v1_detach_fn)qv_ptr(atomic_load_explicit(&detach_slot, memory_order_acquire));
    if (fn) {
        fn(ctx);
    }
}
