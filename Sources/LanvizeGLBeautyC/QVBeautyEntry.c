#include "QVBeautyEntry.h"

// C ABI QuickVO looks up with dlsym. A Swift @_cdecl is exported under a
// mangled name and App Store stripSwiftSymbols then drops it. These two
// symbols are plain C with default visibility, so they stay in the main
// executable's export trie.
//
// qv_beauty_v1_link is the archive anchor: QVBeauty.bindQuickVO() calls it,
// which pulls this member out of the static library. `used` then keeps the
// unreferenced dlsym targets through -dead_strip.
//
// The anchor stays default-visible. Marking it hidden makes `ld -r` turn the
// symbol local, and the Swift object can no longer resolve it.

extern void qv_beauty_v1_process_body(void *buffer,
                                       int32_t rotation,
                                       int32_t flags,
                                       qv_beauty_v1_out onMain,
                                       qv_beauty_v1_out onLocal,
                                       void *ctx);
extern void qv_beauty_v1_detach_body(void *ctx);

__attribute__((visibility("default"), used))
void qv_beauty_v1_process(void *buffer,
                          int32_t rotation,
                          int32_t flags,
                          qv_beauty_v1_out onMain,
                          qv_beauty_v1_out onLocal,
                          void *ctx) {
    qv_beauty_v1_process_body(buffer, rotation, flags, onMain, onLocal, ctx);
}

__attribute__((visibility("default"), used))
void qv_beauty_v1_detach(void *ctx) {
    qv_beauty_v1_detach_body(ctx);
}

void qv_beauty_v1_link(void) {}
