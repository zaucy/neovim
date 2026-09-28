#pragma once

#include "nvim/buffer_defs.h"  // IWYU pragma: keep
#include "nvim/pos_defs.h"     // IWYU pragma: keep
#include "nvim/types_defs.h"   // IWYU pragma: keep

#include "slice.h.generated.h"

static inline bool buf_is_slice(const buf_T *buf)
{
  return buf != NULL && buf->b_slices != NULL && kv_size(buf->b_slices->groups) > 0;
}

static inline bool slice_has_source(const buf_T *mbuf, const buf_T *src_buf)
{
  if (!buf_is_slice(mbuf) || src_buf == NULL) {
    return false;
  }
  for (size_t i = 0; i < kv_size(mbuf->b_slices->groups); i++) {
    if (kv_A(mbuf->b_slices->groups, i).src_buf == src_buf) {
      return true;
    }
  }
  return false;
}
