#pragma once

#include "nvim/buffer_defs.h"  // IWYU pragma: keep
#include "nvim/pos_defs.h"     // IWYU pragma: keep
#include "nvim/types_defs.h"   // IWYU pragma: keep

typedef enum {
  kSliceAppendAfter = 0,   ///< Append after lnum (normal `o` / `ml_append`)
  kSliceAppendBefore = 1,  ///< Insert before lnum + 1 (e.g. `O` at slice boundary)
} SliceAppendAnchor;

typedef enum {
  kSliceRangeOk = 0,
  kSliceRangeEmpty = 1,
  kSliceRangeCrossBoundary = 2,
  kSliceRangeVirtual = 3,
  kSliceRangeUnloaded = 4,
  kSliceRangeTerminal = 5,
  kSliceRangeNotModifiable = 6,
} SliceRangeStatus;

#include "slice.h.generated.h"

static inline bool buf_is_slice(const buf_T *buf)
{
  return buf != NULL && buf->b_slices != NULL;
}

static inline bool slice_has_source(const buf_T *mbuf, const buf_T *src_buf)
{
  if (!buf_is_slice(mbuf) || src_buf == NULL) {
    return false;
  }
  for (size_t i = 0; i < kv_size(src_buf->b_slice_observers); i++) {
    if (kv_A(src_buf->b_slice_observers, i) == mbuf) {
      return true;
    }
  }
  return false;
}
