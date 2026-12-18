#ifndef QV_BEAUTY_ENTRY_H
#define QV_BEAUTY_ENTRY_H

#include <stdint.h>

typedef void (*qv_beauty_v1_out)(void *_Nonnull buffer,
                                  int32_t rotation,
                                  int32_t flags,
                                  void *_Nullable ctx);

typedef void (*qv_beauty_v1_process_fn)(void *_Nonnull buffer,
                                         int32_t rotation,
                                         int32_t flags,
                                         qv_beauty_v1_out _Nonnull onMain,
                                         qv_beauty_v1_out _Nonnull onLocal,
                                         void *_Nullable ctx);

typedef void (*qv_beauty_v1_detach_fn)(void *_Nullable ctx);

// dlsym targets. Definitions carry default visibility and `used`.
void qv_beauty_v1_process(void *_Nonnull buffer,
                          int32_t rotation,
                          int32_t flags,
                          qv_beauty_v1_out _Nonnull onMain,
                          qv_beauty_v1_out _Nonnull onLocal,
                          void *_Nullable ctx);
void qv_beauty_v1_detach(void *_Nullable ctx);

// Swift calls this from QVBeauty.bindQuickVO(). It both publishes the
// implementation and pulls this object into the link. Must stay default
// visibility: hiding it makes ld -r turn the symbol local.
void qv_beauty_v1_set_bodies(qv_beauty_v1_process_fn _Nonnull process,
                             qv_beauty_v1_detach_fn _Nonnull detach);

#endif
