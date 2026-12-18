#ifndef QV_BEAUTY_ENTRY_H
#define QV_BEAUTY_ENTRY_H

#include <stdint.h>

typedef void (*qv_beauty_v1_out)(void *buffer, int32_t rotation, int32_t flags, void *ctx);

// dlsym targets. Default visibility is applied on the definitions.
void qv_beauty_v1_process(void *buffer,
                          int32_t rotation,
                          int32_t flags,
                          qv_beauty_v1_out onMain,
                          qv_beauty_v1_out onLocal,
                          void *ctx);
void qv_beauty_v1_detach(void *ctx);

// Called from QVBeauty.bindQuickVO() to pull this object out of the static archive.
void qv_beauty_v1_link(void);

#endif
