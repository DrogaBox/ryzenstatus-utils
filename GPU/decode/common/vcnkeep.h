//
//  vcnkeep.h - bookkeeping for pictures held across a sleep rebuild.
//  Pure pointer moves with no driver calls: av1_rebuild / vp9_rebuild
//  use it, and tests/keeptest.c checks the restore-on-OOM path.
//
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

// Copies count pointers into a new heap array for deferred release after
// the old accelerator closes. count == 0 -> NULL, *oom = false.
// Allocation failure with count > 0 -> NULL, *oom = true (caller must
// restore ownership and must not schedule drop_later yet).
static inline void** vcn_keep_alloc(void* const* src, int count, bool* oom) {
  if (oom) *oom = false;
  if (count <= 0) return NULL;
  void** keep = (void**)malloc((size_t)count * sizeof(*keep));
  if (!keep) {
    if (oom) *oom = true;
    return NULL;
  }
  memcpy(keep, src, (size_t)count * sizeof(*keep));
  return keep;
}

// Puts saved slot/hidden pointers back after a failed keep alloc.
static inline void vcn_keep_restore(void** slots, int nSlots, void** hidden,
                                    void* const* savedSlots,
                                    void* savedHidden) {
  if (slots && savedSlots) {
    for (int i = 0; i < nSlots; i++) slots[i] = savedSlots[i];
  }
  if (hidden) *hidden = savedHidden;
}

#ifdef __cplusplus
}
#endif
