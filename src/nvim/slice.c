#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "klib/kvec.h"
#include "nvim/api/private/helpers.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/buffer_updates.h"
#include "nvim/change.h"
#include "nvim/cursor.h"
#include "nvim/diff.h"
#include "nvim/drawscreen.h"
#include "nvim/errors.h"
#include "nvim/extmark_defs.h"
#include "nvim/fold.h"
#include "nvim/gettext_defs.h"
#include "nvim/globals.h"
#include "nvim/macros_defs.h"
#include "nvim/mark.h"
#include "nvim/mark_defs.h"
#include "nvim/memline.h"
#include "nvim/memline_defs.h"
#include "nvim/memory.h"
#include "nvim/message.h"
#include "nvim/move.h"
#include "nvim/option.h"
#include "nvim/option_vars.h"
#include "nvim/pos_defs.h"
#include "nvim/slice.h"
#include "nvim/types_defs.h"
#include "nvim/undo.h"

typedef kvec_t(handle_T) slice_handle_vec_t;

#include "slice.c.generated.h"

/// Free owned allocations inside a single multibuffer group snapshot.
static void slice_undo_group_snap_free(mbuf_undo_group_snap_T *sn)
{
  if (sn == NULL) {
    return;
  }
  XFREE_CLEAR(sn->id);
  XFREE_CLEAR(sn->path);
  XFREE_CLEAR(sn->filetype);
  kv_destroy(sn->before);
  kv_init(sn->before);
  kv_destroy(sn->after);
  kv_init(sn->after);
}

/// Free owned allocations inside a single multibuffer undo transaction.
void slice_undo_txn_free(mbuf_undo_txn_T *txn)
{
  if (txn == NULL) {
    return;
  }
  for (size_t i = 0; i < kv_size(txn->snaps); i++) {
    slice_undo_group_snap_free(&kv_A(txn->snaps, i));
  }
  kv_destroy(txn->srcs);
  kv_init(txn->srcs);
  kv_destroy(txn->snaps);
  kv_init(txn->snaps);
}

/// Free saved checkpoint group snapshots in an undo journal.
void slice_undo_cp_snaps_clear(mbuf_undo_journal_T *j)
{
  if (j == NULL) {
    return;
  }
  for (size_t i = 0; i < kv_size(j->cp_snaps); i++) {
    slice_undo_group_snap_free(&kv_A(j->cp_snaps, i));
  }
  kv_size(j->cp_snaps) = 0;
}

/// Clear all committed and open transactions in an undo journal (keeping vectors valid).
void slice_undo_journal_clear(mbuf_undo_journal_T *j)
{
  if (j == NULL) {
    return;
  }
  for (size_t i = 0; i < kv_size(j->txns); i++) {
    slice_undo_txn_free(&kv_A(j->txns, i));
  }
  kv_size(j->txns) = 0;
  if (j->has_open_txn) {
    slice_undo_txn_free(&j->open_txn);
    j->has_open_txn = false;
  }
  j->cursor = 0;
  j->next_seq = 1;
  j->save_nr_last = 0;
  j->in_checkpoint = false;
  j->checkpoint_cursor = 0;
  j->checkpoint_next_seq = 1;
  kv_size(j->cp_srcs) = 0;
  slice_undo_cp_snaps_clear(j);
}

/// Allocate and initialize an empty buf_slices_T structure.
buf_slices_T *slice_alloc(void)
{
  buf_slices_T *s = xcalloc(1, sizeof(buf_slices_T));
  kv_init(s->groups);
  kv_init(s->flat);
  kv_init(s->marked_lines);
  kv_init(s->undo_journal.txns);
  kv_init(s->undo_journal.open_txn.srcs);
  kv_init(s->undo_journal.open_txn.snaps);
  kv_init(s->undo_journal.cp_srcs);
  kv_init(s->undo_journal.cp_snaps);
  s->marked_head = 0;
  s->generation = 1;
  s->cache.generation = 0;
  s->syncing_source_edit = false;
  s->slice_op_depth = 0;
  s->undo_save_depth = 0;
  s->suppress_mark_forward = false;
  s->mut_line_pending = false;
  s->last_edit_src_handle = 0;
  s->last_edit_mbuf_lnum = 0;
  s->last_edit_src_lnum = 0;
  s->last_edit_gen = 0;
  s->mut_scratch = NULL;
  s->mut_scratch_cap = 0;
  s->undo_journal.cursor = 0;
  s->undo_journal.has_open_txn = false;
  s->undo_journal.next_seq = 1;
  s->undo_journal.save_nr_last = 0;
  s->undo_journal.in_checkpoint = false;
  s->undo_journal.checkpoint_cursor = 0;
  s->undo_journal.checkpoint_next_seq = 1;
  return s;
}

/// Free owned virtual line allocations in an interval.
void slice_free_interval(buf_interval_T *it)
{
  if (it == NULL) {
    return;
  }
  if (it->virt_lines != NULL) {
    for (size_t i = 0; i < it->virt_count; i++) {
      xfree(it->virt_lines[i]);
    }
    XFREE_CLEAR(it->virt_lines);
  }
  XFREE_CLEAR(it->virt_lens);
  it->virt_count = 0;
}

/// Free all owned allocations in a buffer group (does not detach observers).
void slice_free_group(buf_group_T *g)
{
  if (g == NULL) {
    return;
  }
  XFREE_CLEAR(g->id);
  XFREE_CLEAR(g->path);
  XFREE_CLEAR(g->filetype);
  for (size_t i = 0; i < kv_size(g->intervals); i++) {
    slice_free_interval(&kv_A(g->intervals, i));
  }
  kv_destroy(g->intervals);
  kv_init(g->intervals);
  g->src_buf = NULL;
}

/// Register `mbuf` as an observer of `src_buf` (deduplicated).
void slice_observer_add(buf_T *src_buf, buf_T *mbuf)
{
  if (src_buf == NULL || mbuf == NULL || src_buf == mbuf) {
    return;
  }
  for (size_t i = 0; i < kv_size(src_buf->b_slice_observers); i++) {
    if (kv_A(src_buf->b_slice_observers, i) == mbuf) {
      return;
    }
  }
  kv_push(src_buf->b_slice_observers, mbuf);
}

/// Remove `mbuf` from `src_buf`'s observer list.
void slice_observer_remove(buf_T *src_buf, buf_T *mbuf)
{
  if (src_buf == NULL || mbuf == NULL) {
    return;
  }
  size_t n = kv_size(src_buf->b_slice_observers);
  for (size_t i = 0; i < n; i++) {
    if (kv_A(src_buf->b_slice_observers, i) == mbuf) {
      if (i + 1 < n) {
        kv_A(src_buf->b_slice_observers, i) = kv_A(src_buf->b_slice_observers, n - 1);
      }
      kv_size(src_buf->b_slice_observers) = n - 1;
      return;
    }
  }
}

/// Detach `mbuf` from `src_buf`'s observers only if no group in `mbuf` still references `src_buf`.
void slice_sync_observer(buf_T *mbuf, buf_T *src_buf)
{
  if (mbuf == NULL || src_buf == NULL) {
    return;
  }
  if (mbuf->b_slices != NULL) {
    for (size_t i = 0; i < kv_size(mbuf->b_slices->groups); i++) {
      buf_group_T *g = &kv_A(mbuf->b_slices->groups, i);
      if (!g->is_virtual && g->src_buf == src_buf) {
        return;
      }
    }
  }
  slice_observer_remove(src_buf, mbuf);
}

/// Attach `mbuf` to every live source buffer currently referenced in `mbuf->b_slices->groups`.
void slice_attach_all_observers(buf_T *mbuf)
{
  if (!buf_is_slice(mbuf)) {
    return;
  }
  for (size_t i = 0; i < kv_size(mbuf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(mbuf->b_slices->groups, i);
    if (!g->is_virtual && g->src_buf != NULL) {
      slice_observer_add(g->src_buf, mbuf);
    }
  }
}

/// Detach `mbuf` from every live source buffer currently referenced in `mbuf->b_slices->groups`.
void slice_detach_all_observers(buf_T *mbuf)
{
  if (!buf_is_slice(mbuf)) {
    return;
  }
  for (size_t i = 0; i < kv_size(mbuf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(mbuf->b_slices->groups, i);
    if (!g->is_virtual && g->src_buf != NULL) {
      slice_observer_remove(g->src_buf, mbuf);
    }
  }
}

/// Clear all groups and slices from `buf` while keeping `buf->b_slices` allocated (`buftype=mbuf`).
void slice_clear_groups(buf_T *buf)
{
  if (buf == NULL || buf->b_slices == NULL) {
    return;
  }
  slice_detach_all_observers(buf);
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    slice_free_group(&kv_A(buf->b_slices->groups, i));
  }
  kv_size(buf->b_slices->groups) = 0;
  kv_size(buf->b_slices->flat) = 0;
  kv_size(buf->b_slices->marked_lines) = 0;
  buf->b_slices->marked_head = 0;
  buf->b_slices->mut_line_pending = false;
  buf->b_slices->last_edit_src_handle = 0;
  buf->b_slices->last_edit_gen = 0;
  slice_undo_journal_clear(&buf->b_slices->undo_journal);
  buf->b_slices->generation++;
  buf->b_slices->cache.generation = 0;
  u_clearline(buf);
  if (buf->b_ml.ml_mfp != NULL) {
    buf->b_ml.ml_line_count = 1;
    buf->b_ml.ml_flags |= ML_EMPTY;
  } else {
    buf->b_ml.ml_line_count = 0;
  }
  buf->b_ml.ml_flags &= ~(ML_LINE_DIRTY | ML_ALLOCATED);
  buf->b_ml.ml_line_lnum = 0;
  buf->b_ml.ml_line_ptr = NULL;
}

/// Clear slices and deallocate slice table completely (called on buffer delete/wipeout).
void slice_clear(buf_T *buf)
{
  if (buf == NULL || buf->b_slices == NULL) {
    return;
  }
  slice_detach_all_observers(buf);
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    slice_free_group(&kv_A(buf->b_slices->groups, i));
  }
  kv_destroy(buf->b_slices->groups);
  kv_destroy(buf->b_slices->flat);
  kv_destroy(buf->b_slices->marked_lines);
  slice_undo_journal_clear(&buf->b_slices->undo_journal);
  kv_destroy(buf->b_slices->undo_journal.txns);
  kv_destroy(buf->b_slices->undo_journal.open_txn.srcs);
  kv_destroy(buf->b_slices->undo_journal.open_txn.snaps);
  kv_destroy(buf->b_slices->undo_journal.cp_srcs);
  kv_destroy(buf->b_slices->undo_journal.cp_snaps);
  XFREE_CLEAR(buf->b_slices->mut_scratch);
  buf->b_slices->mut_scratch_cap = 0;
  XFREE_CLEAR(buf->b_slices);
  if (buf->b_ml.ml_mfp != NULL) {
    buf->b_ml.ml_line_count = 1;
    buf->b_ml.ml_flags |= ML_EMPTY;
  } else {
    buf->b_ml.ml_line_count = 0;
  }
  buf->b_ml.ml_flags &= ~(ML_LINE_DIRTY | ML_ALLOCATED);
  buf->b_ml.ml_line_lnum = 0;
  buf->b_ml.ml_line_ptr = NULL;
}

/// Return detailed modification status for group `g`.
SliceRangeStatus slice_group_modify_status(const buf_group_T *g)
{
  if (g == NULL) {
    return kSliceRangeCrossBoundary;
  }
  if (g->is_virtual) {
    return kSliceRangeVirtual;
  }
  if (g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
    return kSliceRangeUnloaded;
  }
  if (bt_terminal(g->src_buf) || g->src_buf->terminal != NULL) {
    return kSliceRangeTerminal;
  }
  if (!MODIFIABLE(g->src_buf)) {
    return kSliceRangeNotModifiable;
  }
  return kSliceRangeOk;
}

/// Return true if group `g` backs onto a loaded, modifiable, non-terminal live source buffer.
bool slice_can_modify_group(const buf_group_T *g)
{
  return slice_group_modify_status(g) == kSliceRangeOk;
}

/// Emit the standard error message for a failed SliceRangeStatus check.
void slice_emit_range_error(SliceRangeStatus status, const char *cross_msg)
{
  switch (status) {
  case kSliceRangeOk:
    break;
  case kSliceRangeEmpty:
    emsg(_("Cannot modify empty multibuffer"));
    break;
  case kSliceRangeCrossBoundary:
    emsg(cross_msg != NULL ? cross_msg : _("Cannot operate across slice boundaries"));
    break;
  case kSliceRangeVirtual:
    emsg(_("Cannot modify read-only virtual slice"));
    break;
  case kSliceRangeUnloaded:
    emsg(_("Source buffer is not loaded"));
    break;
  case kSliceRangeTerminal:
    emsg(_("Cannot modify terminal slice"));
    break;
  case kSliceRangeNotModifiable:
    emsg(_(e_modifiable));
    break;
  }
}

/// Validate that 1-based inclusive line range [start, end] in `buf` can be modified.
/// When `allow_multi_slice` is false, `start` and `end` must lie in the same slice interval.
/// When `allow_multi_slice` is true, every overlapped interval must be modifiable.
SliceRangeStatus slice_validate_range(const buf_T *buf, linenr_T start, linenr_T end,
                                      bool allow_multi_slice)
{
  if (!buf_is_slice(buf)) {
    return kSliceRangeOk;
  }
  buf_slices_T *s = buf->b_slices;
  size_t n = kv_size(s->flat);
  if (n == 0) {
    return kSliceRangeEmpty;
  }
  if (start < 1 || end < start || end > buf->b_ml.ml_line_count) {
    return kSliceRangeCrossBoundary;
  }

  buf_slice_entry_T *e1 = slice_find_flat(buf, start);
  buf_slice_entry_T *e2 = slice_find_flat(buf, end);
  if (e1 == NULL || e2 == NULL) {
    return kSliceRangeCrossBoundary;
  }
  if (!allow_multi_slice) {
    if (e1 != e2) {
      return kSliceRangeCrossBoundary;
    }
    return slice_group_modify_status(&kv_A(s->groups, e1->group_idx));
  }

  size_t idx1 = (size_t)(e1 - &kv_A(s->flat, 0));
  size_t idx2 = (size_t)(e2 - &kv_A(s->flat, 0));
  for (size_t i = idx1; i <= idx2; i++) {
    const buf_group_T *g = &kv_A(s->groups, kv_A(s->flat, i).group_idx);
    SliceRangeStatus st = slice_group_modify_status(g);
    if (st != kSliceRangeOk) {
      return st;
    }
  }
  return kSliceRangeOk;
}

/// Validate [start, end] on `buf` and emit an error message on failure.
/// Returns true if valid, false if rejected.
bool slice_check_range(const buf_T *buf, linenr_T start, linenr_T end, bool allow_multi_slice,
                       const char *cross_msg)
{
  SliceRangeStatus st = slice_validate_range(buf, start, end, allow_multi_slice);
  if (st != kSliceRangeOk) {
    slice_emit_range_error(st, cross_msg);
    return false;
  }
  return true;
}

/// Get 1-based inclusive line bounds [min_lnum, max_lnum] for textobject/match clamping.
/// For slice buffers, returns the containing slice's [slice_start, slice_end].
void slice_get_bounds(const buf_T *buf, linenr_T lnum, linenr_T *min_lnum, linenr_T *max_lnum)
{
  if (buf_is_slice(buf)) {
    buf_slice_entry_T *e = slice_find_flat(buf, lnum);
    if (e != NULL) {
      *min_lnum = e->slice_start;
      *max_lnum = e->slice_end;
      return;
    }
  }
  *min_lnum = 1;
  *max_lnum = MAX(buf->b_ml.ml_line_count, 1);
}

/// Find the flat slice entry containing 1-based line `lnum` in `buf`.
/// Uses a 1-entry generation-tagged hot cache (O(1)) with O(log S) binary search fallback.
buf_slice_entry_T *slice_find_flat(const buf_T *buf, linenr_T lnum)
{
  if (!buf_is_slice(buf) || lnum < 1) {
    return NULL;
  }
  buf_slices_T *s = buf->b_slices;
  size_t n = kv_size(s->flat);
  if (n == 0) {
    return NULL;
  }

  // O(1) hot cache check
  if (s->cache.generation == s->generation
      && lnum >= s->cache.slice_start
      && lnum <= s->cache.slice_end
      && s->cache.flat_idx < n) {
    return &kv_A(s->flat, s->cache.flat_idx);
  }

  // O(log S) binary search on sorted disjoint flat entries
  size_t lo = 0;
  size_t hi = n;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    buf_slice_entry_T *e = &kv_A(s->flat, mid);
    if (lnum < e->slice_start) {
      hi = mid;
    } else if (lnum > e->slice_end) {
      lo = mid + 1;
    } else {
      s->cache.generation = s->generation;
      s->cache.slice_start = e->slice_start;
      s->cache.slice_end = e->slice_end;
      s->cache.flat_idx = mid;
      return e;
    }
  }
  return NULL;
}

/// Find the group containing 1-based line `lnum` in slice buffer `buf`.
buf_group_T *slice_find_group(const buf_T *buf, linenr_T lnum)
{
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e == NULL) {
    return NULL;
  }
  return &kv_A(buf->b_slices->groups, e->group_idx);
}

/// Find the first live group corresponding to backing buffer `src_buf` in `buf`.
buf_group_T *slice_find_group_by_buf(const buf_T *buf, const buf_T *src_buf)
{
  if (!buf_is_slice(buf) || src_buf == NULL || !slice_has_source(buf, src_buf)) {
    return NULL;
  }
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, i);
    if (!g->is_virtual && g->src_buf == src_buf) {
      return g;
    }
  }
  return NULL;
}

/// Find the first group matching `id` in `buf`.
buf_group_T *slice_find_group_by_id(const buf_T *buf, const char *id)
{
  if (!buf_is_slice(buf) || id == NULL) {
    return NULL;
  }
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, i);
    if (g->id != NULL && strcmp(g->id, id) == 0) {
      return g;
    }
  }
  return NULL;
}

/// Find the interval and group containing 1-based line `lnum` in slice buffer `buf`.
buf_interval_T *slice_find_interval(const buf_T *buf, linenr_T lnum, buf_group_T **group_out)
{
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e == NULL) {
    return NULL;
  }
  buf_group_T *g = &kv_A(buf->b_slices->groups, e->group_idx);
  if (group_out != NULL) {
    *group_out = g;
  }
  return &kv_A(g->intervals, e->interval_idx);
}

/// Translate 1-based line number `lnum` in slice buffer `buf` to source/display line number.
linenr_T slice_get_source_lnum(const buf_T *buf, linenr_T lnum)
{
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e != NULL) {
    return e->src_start + (lnum - e->slice_start);
  }
  return lnum;
}

/// Return true if line numbers should be displayed for 1-based line `lnum` in `buf`.
bool slice_show_lnum(const buf_T *buf, linenr_T lnum)
{
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e == NULL) {
    return true;
  }
  return kv_A(buf->b_slices->groups, e->group_idx).show_lnum;
}

static int compare_intervals(const void *a, const void *b)
{
  const buf_interval_T *ia = (const buf_interval_T *)a;
  const buf_interval_T *ib = (const buf_interval_T *)b;
  if (ia->src_start != ib->src_start) {
    return ia->src_start < ib->src_start ? -1 : 1;
  }
  if (ia->src_end != ib->src_end) {
    return ia->src_end < ib->src_end ? -1 : 1;
  }
  return 0;
}

/// Sort live intervals by `src_start` and merge overlapping/contiguous intervals.
/// Virtual groups preserve caller-defined order and distinct `virt_lines` buffers.
void slice_normalize_intervals(buf_group_T *group)
{
  if (group == NULL || group->is_virtual) {
    return;
  }
  size_t n = kv_size(group->intervals);
  if (n <= 1) {
    return;
  }
  qsort(&kv_A(group->intervals, 0), n, sizeof(buf_interval_T), compare_intervals);

  size_t out_idx = 0;
  for (size_t i = 1; i < n; i++) {
    buf_interval_T *prev = &kv_A(group->intervals, out_idx);
    buf_interval_T curr = kv_A(group->intervals, i);
    if (curr.src_start <= prev->src_end + 1) {
      if (curr.src_end > prev->src_end) {
        prev->src_end = curr.src_end;
      }
    } else {
      out_idx++;
      kv_A(group->intervals, out_idx) = curr;
    }
  }
  kv_size(group->intervals) = out_idx + 1;
}

/// Subtract the 1-based inclusive interval [sub_start, sub_end] from a live group's intervals.
void slice_subtract_interval(buf_group_T *group, linenr_T sub_start, linenr_T sub_end)
{
  if (group == NULL || group->is_virtual || sub_start > sub_end
      || kv_size(group->intervals) == 0) {
    return;
  }
  buf_intervals_vec_t remaining;
  kv_init(remaining);

  for (size_t i = 0; i < kv_size(group->intervals); i++) {
    buf_interval_T it = kv_A(group->intervals, i);
    if (sub_end < it.src_start || sub_start > it.src_end) {
      kv_push(remaining, it);
    } else if (sub_start <= it.src_start && sub_end >= it.src_end) {
      continue;
    } else if (sub_start <= it.src_start && sub_end < it.src_end) {
      it.src_start = sub_end + 1;
      kv_push(remaining, it);
    } else if (sub_start > it.src_start && sub_end >= it.src_end) {
      it.src_end = sub_start - 1;
      kv_push(remaining, it);
    } else {
      buf_interval_T left = it;
      left.src_end = sub_start - 1;
      buf_interval_T right = it;
      right.src_start = sub_end + 1;
      kv_push(remaining, left);
      kv_push(remaining, right);
    }
  }

  kv_destroy(group->intervals);
  group->intervals = remaining;
  slice_normalize_intervals(group);
}

/// Rebuild slice coordinates, flat O(log S) lookup table, and buffer line count.
/// Empty multibuffers keep `buf->b_slices != NULL` and `buftype=mbuf` with 1 empty line.
void slice_reindex(buf_T *buf)
{
  if (!buf_is_slice(buf)) {
    return;
  }
  buf_slices_T *s = buf->b_slices;
  kv_size(s->flat) = 0;

  kvec_t(buf_T *) removed_srcs = KV_INITIAL_VALUE;
  linenr_T cur_line = 1;
  size_t write_group_idx = 0;

  for (size_t gi = 0; gi < kv_size(s->groups); gi++) {
    buf_group_T g = kv_A(s->groups, gi);

    // Drop live groups whose backing buffer is missing or unloaded
    if (!g.is_virtual && (g.src_buf == NULL || g.src_buf->b_ml.ml_mfp == NULL)) {
      if (g.src_buf != NULL) {
        kv_push(removed_srcs, g.src_buf);
      }
      slice_free_group(&g);
      continue;
    }

    size_t write_int_idx = 0;
    linenr_T g_start = cur_line;
    linenr_T g_end = cur_line;

    for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
      buf_interval_T it = kv_A(g.intervals, ii);
      if (g.is_virtual) {
        if (it.virt_count == 0 || it.virt_lines == NULL) {
          slice_free_interval(&it);
          continue;
        }
        linenr_T count = (linenr_T)it.virt_count;
        it.src_end = it.src_start + count - 1;
        it.slice_start = cur_line;
        it.slice_end = cur_line + count - 1;
        g_end = it.slice_end;
        cur_line += count;
        size_t idx = write_int_idx++;
        kv_A(g.intervals, idx) = it;
        buf_slice_entry_T entry = {
          .slice_start = it.slice_start,
          .slice_end = it.slice_end,
          .src_start = it.src_start,
          .src_end = it.src_end,
          .group_idx = write_group_idx,
          .interval_idx = idx,
        };
        kv_push(s->flat, entry);
      } else {
        if (it.src_start < 1) {
          it.src_start = 1;
        }
        if (it.src_end > g.src_buf->b_ml.ml_line_count) {
          it.src_end = g.src_buf->b_ml.ml_line_count;
        }
        if (it.src_end >= it.src_start) {
          linenr_T count = it.src_end - it.src_start + 1;
          it.slice_start = cur_line;
          it.slice_end = cur_line + count - 1;
          g_end = it.slice_end;
          cur_line += count;
          size_t idx = write_int_idx++;
          kv_A(g.intervals, idx) = it;
          buf_slice_entry_T entry = {
            .slice_start = it.slice_start,
            .slice_end = it.slice_end,
            .src_start = it.src_start,
            .src_end = it.src_end,
            .group_idx = write_group_idx,
            .interval_idx = idx,
          };
          kv_push(s->flat, entry);
        }
      }
    }
    kv_size(g.intervals) = write_int_idx;

    if (write_int_idx > 0) {
      g.group_slice_start = g_start;
      g.group_slice_end = g_end;
      kv_A(s->groups, write_group_idx++) = g;
    } else {
      if (!g.is_virtual && g.src_buf != NULL) {
        kv_push(removed_srcs, g.src_buf);
      }
      slice_free_group(&g);
    }
  }
  kv_size(s->groups) = write_group_idx;

  // Sync observer links for any dropped live groups
  for (size_t i = 0; i < kv_size(removed_srcs); i++) {
    slice_sync_observer(buf, kv_A(removed_srcs, i));
  }
  kv_destroy(removed_srcs);

  s->generation++;
  s->cache.generation = 0;

  if (buf->b_ml.ml_mfp == NULL) {
    buf->b_ml.ml_line_count = 0;
  } else if (kv_size(s->flat) == 0) {
    buf->b_ml.ml_line_count = 1;
    buf->b_ml.ml_flags |= ML_EMPTY;
  } else {
    buf->b_ml.ml_line_count = cur_line - 1;
    buf->b_ml.ml_flags &= ~ML_EMPTY;
  }
  buf->b_ml.ml_flags &= ~(ML_LINE_DIRTY | ML_ALLOCATED);
  buf->b_ml.ml_line_lnum = 0;
  buf->b_ml.ml_line_ptr = NULL;

  // Clear any orphaned pre-mbuf undo tree on `buf` itself (real undo lives in
  // source buffers + `undo_journal`) and invalidate `U` line cache since line
  // numbers / slice boundaries may have shifted.
  if (buf->b_u_oldhead != NULL || buf->b_u_newhead != NULL) {
    u_clearallandblockfree(buf);
  }
  u_clearline(buf);

  // Sync mbuf modified flag with live writable source buffers when not mid-ml-op.
  if (s->slice_op_depth == 0) {
    slice_sync_modified(buf);
  }

  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer == buf) {
      wp->w_nrwidth_line_count = 0;
      if (wp->w_topline > buf->b_ml.ml_line_count) {
        wp->w_topline = buf->b_ml.ml_line_count;
        wp->w_topfill = 0;
      }
      if (wp->w_topline < 1) {
        wp->w_topline = 1;
      }
      check_cursor(wp);
      invalidate_botline_win(wp);
    }
  }
}

/// Return a writable copy of `src` (length `len`, excluding NUL) inside `s->mut_scratch`.
/// Prevents unguarded `ml_get_buf_mut()` callers (e.g. `pbyte`/`~`) from writing into `.rdata`
/// or mutating read-only virtual / nomodifiable lines.
static char *slice_mut_scratch(buf_slices_T *s, const char *src, size_t len)
{
  size_t needed = len + 1;
  if (s->mut_scratch == NULL || s->mut_scratch_cap < needed) {
    size_t new_cap = MAX(needed, (size_t)64);
    s->mut_scratch = xrealloc(s->mut_scratch, new_cap);
    s->mut_scratch_cap = new_cap;
  }
  if (len > 0 && src != NULL) {
    memcpy(s->mut_scratch, src, len);
  }
  s->mut_scratch[len] = NUL;
  return s->mut_scratch;
}

/// Pure read projection (or guarded mutable fetch) for slice buffer `buf`.
/// Never mutates `b_changed` directly and never leaves `ML_LINE_DIRTY | ML_ALLOCATED` set on `buf`.
char *slice_ml_get_buf(buf_T *buf, linenr_T lnum, bool will_change)
{
  lnum = MAX(lnum, 1);
  buf->b_ml.ml_flags &= ~(ML_LINE_DIRTY | ML_ALLOCATED);

  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e != NULL) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, e->group_idx);
    buf_interval_T *it = &kv_A(g->intervals, e->interval_idx);
    size_t offset = (size_t)(lnum - e->slice_start);

    if (g->is_virtual) {
      if (it->virt_lines == NULL || offset >= it->virt_count) {
        char *res = will_change ? slice_mut_scratch(buf->b_slices, "", 0) : "";
        buf->b_ml.ml_line_textlen = 1;
        buf->b_ml.ml_line_lnum = 0;
        buf->b_ml.ml_line_ptr = res;
        return res;
      }
      if (will_change) {
        char *scratch = slice_mut_scratch(buf->b_slices, it->virt_lines[offset],
                                          it->virt_lens[offset]);
        buf->b_ml.ml_line_textlen = (colnr_T)(it->virt_lens[offset] + 1);
        buf->b_ml.ml_line_lnum = 0;
        buf->b_ml.ml_line_ptr = scratch;
        return scratch;
      }
      buf->b_ml.ml_line_textlen = (colnr_T)(it->virt_lens[offset] + 1);
      buf->b_ml.ml_line_lnum = lnum;
      buf->b_ml.ml_line_ptr = it->virt_lines[offset];
      return it->virt_lines[offset];
    }

    if (g->src_buf != NULL && g->src_buf->b_ml.ml_mfp != NULL) {
      linenr_T src_lnum = e->src_start + (linenr_T)offset;
      if (src_lnum >= 1 && src_lnum <= g->src_buf->b_ml.ml_line_count) {
        if (will_change && !slice_can_modify_group(g)) {
          const char *ro_line = ml_get_buf(g->src_buf, src_lnum);
          size_t ro_len = (g->src_buf->b_ml.ml_line_textlen > 0)
                          ? (size_t)(g->src_buf->b_ml.ml_line_textlen - 1) : 0;
          char *scratch = slice_mut_scratch(buf->b_slices, ro_line, ro_len);
          buf->b_ml.ml_line_textlen = (colnr_T)(ro_len + 1);
          buf->b_ml.ml_line_lnum = 0;
          buf->b_ml.ml_line_ptr = scratch;
          return scratch;
        }
        if (will_change) {
          buf->b_slices->mut_line_pending = true;
        }
        char *line = will_change ? ml_get_buf_mut(g->src_buf, src_lnum)
                                 : ml_get_buf(g->src_buf, src_lnum);
        buf->b_ml.ml_line_textlen = g->src_buf->b_ml.ml_line_textlen;
        buf->b_ml.ml_line_lnum = lnum;
        buf->b_ml.ml_line_ptr = line;
        return line;
      }
    }
  }

  char *res = will_change ? slice_mut_scratch(buf->b_slices, "", 0) : "";
  buf->b_ml.ml_line_textlen = 1;
  buf->b_ml.ml_line_lnum = 0;
  buf->b_ml.ml_line_ptr = res;
  return res;
}

static void slice_adjust_marked_insert(buf_slices_T *s, linenr_T ins_lnum)
{
  for (size_t i = s->marked_head; i < kv_size(s->marked_lines); i++) {
    if (kv_A(s->marked_lines, i) >= ins_lnum) {
      kv_A(s->marked_lines, i)++;
    }
  }
}

static void slice_adjust_marked_delete(buf_slices_T *s, linenr_T del_lnum)
{
  size_t w = s->marked_head;
  for (size_t i = s->marked_head; i < kv_size(s->marked_lines); i++) {
    linenr_T m = kv_A(s->marked_lines, i);
    if (m == del_lnum) {
      continue;
    }
    if (m > del_lnum) {
      m--;
    }
    kv_A(s->marked_lines, w++) = m;
  }
  kv_size(s->marked_lines) = w;
}

/// Delegate in-place line replacement for slice buffer `buf`.
int slice_ml_replace_buf_len(buf_T *buf, linenr_T lnum, char *line_arg, size_t len_arg,
                             bool copy, bool noalloc)
{
  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, lnum, &g);
  if (it == NULL || !slice_can_modify_group(g)) {
    if (!copy && !noalloc) {
      xfree(line_arg);
    }
    return FAIL;
  }

  buf_T *src_buf = g->src_buf;
  linenr_T src_lnum = it->src_start + (lnum - it->slice_start);
  if (src_lnum < 1 || src_lnum > src_buf->b_ml.ml_line_count) {
    if (!copy && !noalloc) {
      xfree(line_arg);
    }
    return FAIL;
  }

  bufref_T bufref;
  bufref_T src_bufref;
  set_bufref(&bufref, buf);
  set_bufref(&src_bufref, src_buf);

  ml_flush_line(src_buf, false);
  buf->b_slices->mut_line_pending = false;
  buf->b_slices->slice_op_depth++;
  int res = ml_replace_buf_len(src_buf, src_lnum, line_arg, len_arg, copy, noalloc);
  if (res == OK) {
    ml_flush_line(src_buf, false);
    if (bufref_valid(&bufref) && buf_is_slice(buf)) {
      buf->b_slices->last_edit_src_handle = src_buf->handle;
      buf->b_slices->last_edit_mbuf_lnum = lnum;
      buf->b_slices->last_edit_src_lnum = src_lnum;
      buf->b_slices->last_edit_gen = buf->b_slices->generation;
    }
    changed_lines(src_buf, src_lnum, 0, src_lnum + 1, 0, true);
    if (bufref_valid(&src_bufref)) {
      redraw_buf_later(src_buf, UPD_NOT_VALID);
    }
    if (bufref_valid(&bufref) && bufref_valid(&src_bufref) && buf_is_slice(buf)
        && src_buf->b_ml.ml_mfp != NULL && src_lnum <= src_buf->b_ml.ml_line_count) {
      char *refreshed = ml_get_buf(src_buf, src_lnum);
      buf->b_ml.ml_line_ptr = refreshed;
      buf->b_ml.ml_line_textlen = src_buf->b_ml.ml_line_textlen;
      buf->b_ml.ml_line_lnum = lnum;
      buf->b_ml.ml_flags &= ~(ML_LINE_DIRTY | ML_ALLOCATED);
    }
  }
  if (bufref_valid(&bufref) && buf->b_slices != NULL && buf->b_slices->slice_op_depth > 0) {
    buf->b_slices->slice_op_depth--;
  }
  return res;
}

/// Delegate line append for slice buffer `buf` with explicit boundary anchor semantics.
int slice_ml_append_buf_anchor(buf_T *buf, linenr_T lnum, char *line, colnr_T len, bool newfile,
                               SliceAppendAnchor anchor)
{
  (void)newfile;
  if (!buf_is_slice(buf) || kv_size(buf->b_slices->flat) == 0) {
    return FAIL;
  }

  buf_slice_entry_T *e = NULL;
  bool insert_before = (anchor == kSliceAppendBefore || lnum == 0);
  if (insert_before) {
    e = slice_find_flat(buf, lnum + 1);
  } else {
    e = slice_find_flat(buf, lnum);
  }
  if (e == NULL) {
    return FAIL;
  }

  size_t target_gi = e->group_idx;
  size_t target_ii = e->interval_idx;
  buf_group_T *g = &kv_A(buf->b_slices->groups, target_gi);
  if (!slice_can_modify_group(g)) {
    return FAIL;
  }
  buf_interval_T *it = &kv_A(g->intervals, target_ii);
  buf_T *src_buf = g->src_buf;

  linenr_T src_lnum = insert_before
                      ? (it->src_start + (lnum + 1 - it->slice_start) - 1)
                      : (it->src_start + (lnum - it->slice_start));
  if (src_lnum < 0 || src_lnum > src_buf->b_ml.ml_line_count) {
    return FAIL;
  }

  bufref_T bufref;
  bufref_T src_bufref;
  set_bufref(&bufref, buf);
  set_bufref(&src_bufref, src_buf);

  ml_flush_line(src_buf, false);
  buf->b_slices->mut_line_pending = false;
  buf->b_slices->slice_op_depth++;
  int res = ml_append_buf(src_buf, src_lnum, line, len, false);
  if (res == OK) {
    ml_flush_line(src_buf, false);
    if (bufref_valid(&bufref) && buf_is_slice(buf)) {
      buf_group_T *tg = &kv_A(buf->b_slices->groups, target_gi);
      buf_interval_T *tit = &kv_A(tg->intervals, target_ii);
      tit->src_end++;
      tit->slice_end++;
      for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
        buf_group_T *other_g = &kv_A(buf->b_slices->groups, gi);
        if (!other_g->is_virtual && other_g->src_buf == src_buf) {
          for (size_t ii = 0; ii < kv_size(other_g->intervals); ii++) {
            buf_interval_T *other = &kv_A(other_g->intervals, ii);
            if (other != tit) {
              if (other->src_start > src_lnum) {
                other->src_start++;
                other->src_end++;
              } else if (other->src_end > src_lnum) {
                other->src_end++;
              }
            }
          }
        }
      }
      slice_adjust_marked_insert(buf->b_slices, lnum + 1);
      slice_reindex(buf);
      buf->b_slices->last_edit_src_handle = src_buf->handle;
      buf->b_slices->last_edit_mbuf_lnum = lnum + 1;
      buf->b_slices->last_edit_src_lnum = src_lnum + 1;
      buf->b_slices->last_edit_gen = buf->b_slices->generation;
    }
    changed_lines(src_buf, src_lnum + 1, 0, src_lnum + 1, 1, true);
    if (bufref_valid(&src_bufref)) {
      redraw_buf_later(src_buf, UPD_NOT_VALID);
    }
  }
  if (bufref_valid(&bufref) && buf->b_slices != NULL && buf->b_slices->slice_op_depth > 0) {
    buf->b_slices->slice_op_depth--;
  }
  return res;
}

/// Delegate line append for slice buffer `buf` (default kSliceAppendAfter).
int slice_ml_append_buf(buf_T *buf, linenr_T lnum, char *line, colnr_T len, bool newfile)
{
  return slice_ml_append_buf_anchor(buf, lnum, line, len, newfile, kSliceAppendAfter);
}

/// Delegate line deletion for slice buffer `buf`.
int slice_ml_delete_int(buf_T *buf, linenr_T lnum, int flags)
{
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e == NULL) {
    return FAIL;
  }
  size_t target_gi = e->group_idx;
  size_t target_ii = e->interval_idx;
  buf_group_T *g = &kv_A(buf->b_slices->groups, target_gi);
  if (!slice_can_modify_group(g)) {
    return FAIL;
  }
  buf_interval_T *it = &kv_A(g->intervals, target_ii);
  buf_T *src_buf = g->src_buf;

  linenr_T src_lnum = it->src_start + (lnum - it->slice_start);
  if (src_lnum < 1 || src_lnum > src_buf->b_ml.ml_line_count) {
    return FAIL;
  }

  bufref_T bufref;
  bufref_T src_bufref;
  set_bufref(&bufref, buf);
  set_bufref(&src_bufref, src_buf);

  ml_flush_line(src_buf, false);
  buf->b_slices->mut_line_pending = false;
  buf->b_slices->slice_op_depth++;
  linenr_T prev_line_count = src_buf->b_ml.ml_line_count;
  size_t prev_del_bytes = src_buf->deleted_bytes;
  size_t prev_del_bytes2 = src_buf->deleted_bytes2;
  size_t prev_del_cp = src_buf->deleted_codepoints;
  size_t prev_del_cu = src_buf->deleted_codeunits;
  int res = ml_delete_int(src_buf, src_lnum, flags);
  if (res == OK) {
    ml_flush_line(src_buf, false);
    if (bufref_valid(&bufref)) {
      buf->deleted_bytes += src_buf->deleted_bytes - prev_del_bytes;
      buf->deleted_bytes2 += src_buf->deleted_bytes2 - prev_del_bytes2;
      buf->deleted_codepoints += src_buf->deleted_codepoints - prev_del_cp;
      buf->deleted_codeunits += src_buf->deleted_codeunits - prev_del_cu;
    }
    bool shrank = src_buf->b_ml.ml_line_count < prev_line_count;
    if (shrank && bufref_valid(&bufref) && buf_is_slice(buf)) {
      buf_group_T *tg = &kv_A(buf->b_slices->groups, target_gi);
      buf_interval_T *tit = &kv_A(tg->intervals, target_ii);
      tit->src_end--;
      tit->slice_end--;
      for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
        buf_group_T *other_g = &kv_A(buf->b_slices->groups, gi);
        if (!other_g->is_virtual && other_g->src_buf == src_buf) {
          for (size_t ii = 0; ii < kv_size(other_g->intervals); ii++) {
            buf_interval_T *other = &kv_A(other_g->intervals, ii);
            if (other != tit) {
              if (other->src_start > src_lnum) {
                other->src_start--;
                other->src_end--;
              } else if (other->src_end >= src_lnum) {
                other->src_end--;
              }
            }
          }
        }
      }
      slice_adjust_marked_delete(buf->b_slices, lnum);
      slice_reindex(buf);
    }
    if (bufref_valid(&bufref) && buf_is_slice(buf)) {
      buf->b_slices->last_edit_src_handle = src_buf->handle;
      buf->b_slices->last_edit_mbuf_lnum = lnum;
      buf->b_slices->last_edit_src_lnum = src_lnum;
      buf->b_slices->last_edit_gen = buf->b_slices->generation;
    }
    changed_lines(src_buf, src_lnum, 0, src_lnum + 1, shrank ? -1 : 0, true);
    if (bufref_valid(&src_bufref)) {
      redraw_buf_later(src_buf, UPD_NOT_VALID);
    }
  }
  if (bufref_valid(&bufref) && buf->b_slices != NULL && buf->b_slices->slice_op_depth > 0) {
    buf->b_slices->slice_op_depth--;
  }
  return res;
}

/// Propagate in-place `ml_get_buf_mut()` mutations (e.g. `pbyte`/`pchar_cursor` for `r`/`~`/`gu`)
/// from `mbuf` to every backing `src_buf` overlapped by 1-based [lnum, lnume).
void slice_on_mbuf_mut_changed(buf_T *mbuf, linenr_T lnum, colnr_T col, linenr_T lnume)
{
  if (!buf_is_slice(mbuf) || !mbuf->b_slices->mut_line_pending) {
    return;
  }
  mbuf->b_slices->mut_line_pending = false;

  linenr_T end_inc = (lnume > lnum) ? (lnume - 1) : lnum;
  if (lnum < 1 || end_inc < lnum || kv_size(mbuf->b_slices->flat) == 0) {
    return;
  }
  end_inc = MIN(end_inc, mbuf->b_ml.ml_line_count);
  buf_slice_entry_T *e1 = slice_find_flat(mbuf, lnum);
  buf_slice_entry_T *e2 = slice_find_flat(mbuf, end_inc);
  if (e1 == NULL || e2 == NULL) {
    return;
  }

  bufref_T mbuf_ref;
  set_bufref(&mbuf_ref, mbuf);
  size_t idx1 = (size_t)(e1 - &kv_A(mbuf->b_slices->flat, 0));
  size_t idx2 = (size_t)(e2 - &kv_A(mbuf->b_slices->flat, 0));

  typedef struct {
    handle_T src_handle;
    linenr_T src_start;
    linenr_T src_end;
  } mut_target_T;
  kvec_t(mut_target_T) targets = KV_INITIAL_VALUE;

  for (size_t i = idx1; i <= idx2; i++) {
    buf_slice_entry_T e = kv_A(mbuf->b_slices->flat, i);
    buf_group_T *g = &kv_A(mbuf->b_slices->groups, e.group_idx);
    if (!slice_can_modify_group(g)) {
      continue;
    }
    linenr_T ov_s = MAX(lnum, e.slice_start);
    linenr_T ov_e = MIN(end_inc, e.slice_end);
    mut_target_T t = {
      .src_handle = g->src_buf->handle,
      .src_start = e.src_start + (ov_s - e.slice_start),
      .src_end = e.src_start + (ov_e - e.slice_start),
    };
    kv_push(targets, t);
  }

  mbuf->b_slices->slice_op_depth++;
  for (size_t i = 0; i < kv_size(targets); i++) {
    mut_target_T t = kv_A(targets, i);
    buf_T *src_buf = handle_get_buffer(t.src_handle);
    if (src_buf == NULL || src_buf->b_ml.ml_mfp == NULL) {
      continue;
    }
    ml_flush_line(src_buf, false);
    changed_lines(src_buf, t.src_start, col, t.src_end + 1, 0, true);
    src_buf = handle_get_buffer(t.src_handle);
    if (src_buf != NULL) {
      redraw_buf_later(src_buf, UPD_NOT_VALID);
    }
  }
  kv_destroy(targets);

  if (bufref_valid(&mbuf_ref) && mbuf->b_slices != NULL && mbuf->b_slices->slice_op_depth > 0) {
    mbuf->b_slices->slice_op_depth--;
  }
}

/// Compute byte size of `count` lines starting at offset 0 of flat entry `e` (including EOL bytes).
static int64_t slice_entry_bytes(const buf_T *buf, const buf_slice_entry_T *e, linenr_T count,
                                 int ffdos)
{
  if (count <= 0) {
    return 0;
  }
  const buf_group_T *g = &kv_A(buf->b_slices->groups, e->group_idx);
  const buf_interval_T *it = &kv_A(g->intervals, e->interval_idx);

  if (g->is_virtual) {
    int64_t total = 0;
    size_t limit = MIN((size_t)count, it->virt_count);
    for (size_t i = 0; i < limit; i++) {
      total += (int64_t)it->virt_lens[i] + 1 + ffdos;
    }
    return total;
  }

  buf_T *src_buf = g->src_buf;
  if (src_buf == NULL || src_buf->b_ml.ml_mfp == NULL) {
    return (int64_t)count * (1 + ffdos);
  }

  int off_start = ml_find_line_or_offset(src_buf, e->src_start, NULL, true);
  int off_end = ml_find_line_or_offset(src_buf, e->src_start + count, NULL, true);
  if (off_start >= 0 && off_end >= off_start) {
    int64_t total = (int64_t)(off_end - off_start);
    // ml_find_line_or_offset omits trailing EOL on EOF when noeol is active; restore separator EOL.
    if (e->src_start + count > src_buf->b_ml.ml_line_count
        && (!src_buf->b_p_fixeol || src_buf->b_p_bin) && !src_buf->b_p_eol) {
      total += 1;
    }
    if (ffdos) {
      total += count;
    }
    return total;
  }

  // Fallback when source buffer has no chunk table yet (e.g. empty 1-line buffer)
  int64_t total = 0;
  for (linenr_T i = 0; i < count; i++) {
    linenr_T sl = e->src_start + i;
    colnr_T len = (sl >= 1 && sl <= src_buf->b_ml.ml_line_count)
                  ? ml_get_buf_len(src_buf, sl) : 0;
    total += (int64_t)len + 1 + ffdos;
  }
  return total;
}

/// Slice-aware implementation of `ml_find_line_or_offset()`.
int slice_ml_find_line_or_offset(buf_T *buf, linenr_T lnum, int *offp, bool no_ff)
{
  if (!buf_is_slice(buf) || lnum < 0) {
    return -1;
  }

  int ffdos = !no_ff && (get_fileformat(buf) == EOL_DOS);
  buf_slices_T *s = buf->b_slices;
  size_t n = kv_size(s->flat);

  // Empty multibuffer behaves like a 1-line empty buffer
  if (n == 0) {
    if (lnum > 0) {
      if (lnum == 1) {
        return 0;
      }
      if (lnum == 2) {
        if ((!buf->b_p_fixeol || buf->b_p_bin) && !buf->b_p_eol) {
          return 0;
        }
        return 1 + ffdos;
      }
      return -1;
    }
    if (offp == NULL) {
      return -1;
    }
    if (*offp <= 0) {
      *offp = 0;
      return 1;
    }
    return -1;
  }

  if (lnum > 0) {
    if (lnum > buf->b_ml.ml_line_count + 1) {
      return -1;
    }
    int64_t size = 0;
    for (size_t i = 0; i < n; i++) {
      buf_slice_entry_T *e = &kv_A(s->flat, i);
      if (lnum <= e->slice_start) {
        break;
      }
      linenr_T count = (lnum <= e->slice_end)
                       ? (lnum - e->slice_start)
                       : (e->slice_end - e->slice_start + 1);
      size += slice_entry_bytes(buf, e, count, ffdos);
      if (lnum <= e->slice_end) {
        break;
      }
    }
    if ((!buf->b_p_fixeol || buf->b_p_bin) && !buf->b_p_eol
        && lnum > buf->b_ml.ml_line_count) {
      size -= ffdos + 1;
    }
    if (size < 0 || size > INT_MAX) {
      return -1;
    }
    return (int)size;
  }

  // lnum == 0: find 1-based line containing byte offset *offp
  if (offp == NULL) {
    return -1;
  }
  int64_t offset = *offp;
  if (offset <= 0) {
    *offp = 0;
    return 1;
  }

  int64_t size = 0;
  for (size_t i = 0; i < n; i++) {
    buf_slice_entry_T *e = &kv_A(s->flat, i);
    linenr_T count = e->slice_end - e->slice_start + 1;
    int64_t entry_len = slice_entry_bytes(buf, e, count, ffdos);
    if (size + entry_len <= offset) {
      size += entry_len;
      continue;
    }

    const buf_group_T *g = &kv_A(s->groups, e->group_idx);
    const buf_interval_T *it = &kv_A(g->intervals, e->interval_idx);
    if (!g->is_virtual && !ffdos && g->src_buf != NULL && g->src_buf->b_ml.ml_mfp != NULL) {
      int src_base = ml_find_line_or_offset(g->src_buf, e->src_start, NULL, true);
      if (src_base >= 0) {
        int64_t target = (int64_t)src_base + (offset - size);
        if (target <= INT_MAX) {
          int sub_off = (int)target;
          linenr_T src_l = ml_find_line_or_offset(g->src_buf, 0, &sub_off, true);
          if (src_l >= e->src_start && src_l <= e->src_end) {
            *offp = sub_off;
            return (int)(e->slice_start + (src_l - e->src_start));
          }
        }
      }
    }

    // Per-line scan within matching slice (virtual slices, DOS ff, or fallback)
    for (linenr_T k = 0; k < count; k++) {
      int64_t line_bytes = 1 + ffdos;
      if (g->is_virtual) {
        if ((size_t)k < it->virt_count) {
          line_bytes += (int64_t)it->virt_lens[k];
        }
      } else if (g->src_buf != NULL && g->src_buf->b_ml.ml_mfp != NULL) {
        linenr_T sl = e->src_start + k;
        if (sl >= 1 && sl <= g->src_buf->b_ml.ml_line_count) {
          line_bytes += (int64_t)ml_get_buf_len(g->src_buf, sl);
        }
      }
      if (size + line_bytes > offset) {
        *offp = (int)(offset - size);
        return (int)(e->slice_start + k);
      }
      size += line_bytes;
    }
  }

  return -1;
}

/// Mark 1-based `lnum` in `buf->b_slices->marked_lines` (sorted, deduplicated) for :global/:vglobal.
void slice_ml_setmarked(buf_T *buf, linenr_T lnum)
{
  if (!buf_is_slice(buf) || lnum < 1 || lnum > buf->b_ml.ml_line_count) {
    return;
  }
  buf_slices_T *s = buf->b_slices;
  size_t n = kv_size(s->marked_lines);

  // Fast path: ascending insertion (common case in :global)
  if (n == s->marked_head) {
    kv_size(s->marked_lines) = 0;
    s->marked_head = 0;
    kv_push(s->marked_lines, lnum);
    return;
  }
  linenr_T last = kv_A(s->marked_lines, n - 1);
  if (lnum > last) {
    kv_push(s->marked_lines, lnum);
    return;
  }
  if (lnum == last) {
    return;
  }

  // Binary search for sorted insertion
  size_t lo = s->marked_head;
  size_t hi = n;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    linenr_T v = kv_A(s->marked_lines, mid);
    if (v == lnum) {
      return;
    }
    if (v < lnum) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  kv_push(s->marked_lines, 0);
  memmove(&kv_A(s->marked_lines, lo + 1), &kv_A(s->marked_lines, lo),
          (n - lo) * sizeof(linenr_T));
  kv_A(s->marked_lines, lo) = lnum;
}

/// Pop and return the lowest marked 1-based line in `buf`, or 0 if none remain.
linenr_T slice_ml_firstmarked(buf_T *buf)
{
  if (!buf_is_slice(buf)) {
    return 0;
  }
  buf_slices_T *s = buf->b_slices;
  while (s->marked_head < kv_size(s->marked_lines)) {
    linenr_T lnum = kv_A(s->marked_lines, s->marked_head++);
    if (s->marked_head == kv_size(s->marked_lines)) {
      kv_size(s->marked_lines) = 0;
      s->marked_head = 0;
    }
    if (lnum >= 1 && lnum <= buf->b_ml.ml_line_count) {
      return lnum;
    }
  }
  return 0;
}

/// Clear all marked lines for `:global` / `:vglobal`.
void slice_ml_clearmarked(buf_T *buf)
{
  if (!buf_is_slice(buf)) {
    return;
  }
  kv_size(buf->b_slices->marked_lines) = 0;
  buf->b_slices->marked_head = 0;
}

/// Adjust live slice interval [it->src_start, it->src_end] for a source buffer splice
/// replacing 1-based half-open [lnum, lnume) with [lnum, lnume + xtra).
static void slice_adjust_interval(buf_interval_T *it, linenr_T lnum, linenr_T lnume, linenr_T xtra)
{
  linenr_T r1 = lnum;
  linenr_T r2 = lnume;
  linenr_T num_deleted = (r2 > r1) ? (r2 - r1) : 0;
  linenr_T num_added = num_deleted + xtra;
  if (num_added < 0) {
    num_added = 0;
  }
  linenr_T r2_new = r1 + num_added;

  // Convert inclusive [src_start, src_end] to half-open [a, b)
  linenr_T a = it->src_start;
  linenr_T b = it->src_end + 1;

  if (num_deleted == 0) {
    // Pure insertion of `num_added` lines before line `r1`
    if (r1 <= a) {
      a += num_added;
      b += num_added;
    } else if (r1 < b) {
      b += num_added;
    }
  } else {
    if (r1 >= b) {
      // Entirely below interval
    } else if (r2 <= a) {
      // Entirely above interval
      a += xtra;
      b += xtra;
    } else if (a < r1 && r2 < b) {
      // Strictly inside interval
      b += xtra;
    } else if (r1 <= a && r2 >= b) {
      // Edit completely covers interval
      if (num_added == 0) {
        b = a;
      } else if (r1 == a && r2 == b) {
        a = r1;
        b = r2_new;
      } else {
        linenr_T new_a = MAX(r1, MIN(a, r2_new));
        linenr_T new_b = MAX(r1, MIN(b + (r2 == b ? xtra : 0), r2_new));
        a = new_a;
        b = new_b;
      }
    } else if (r1 <= a && r2 > a && r2 < b) {
      // Overlaps start of interval
      a = MIN(a, r2_new);
      b += xtra;
    } else {
      // Overlaps end of interval (r1 > a && r1 < b && r2 >= b)
      if (num_added == 0) {
        b = r1;
      } else if (r2 == b) {
        b = r2_new;
      } else {
        b = MIN(b, r2_new);
      }
    }
  }

  if (a < 1) {
    a = 1;
  }
  it->src_start = a;
  it->src_end = b - 1;
}

/// Snapshot observer buffer handles of `src_buf` so iteration is safe across callbacks/wipes.
static void slice_snapshot_observers(const buf_T *src_buf, slice_handle_vec_t *out)
{
  size_t n = kv_size(src_buf->b_slice_observers);
  if (n == 0) {
    return;
  }
  for (size_t i = 0; i < n; i++) {
    buf_T *obs = kv_A(src_buf->b_slice_observers, i);
    if (obs != NULL) {
      kv_push(*out, obs->handle);
    }
  }
}

/// Called when `src_buf` is unloaded (`buf_freeall`) or freed (`free_buffer`).
/// Detaches and prunes all groups referencing `src_buf` across observing multibuffers.
void slice_on_source_unload(buf_T *src_buf)
{
  if (src_buf == NULL || kv_size(src_buf->b_slice_observers) == 0) {
    return;
  }

  slice_handle_vec_t obs_handles = KV_INITIAL_VALUE;
  slice_snapshot_observers(src_buf, &obs_handles);
  kv_size(src_buf->b_slice_observers) = 0;

  for (size_t oi = 0; oi < kv_size(obs_handles); oi++) {
    buf_T *mbuf = handle_get_buffer(kv_A(obs_handles, oi));
    if (mbuf == NULL || !buf_is_slice(mbuf) || mbuf == src_buf) {
      continue;
    }

    linenr_T old_line_count = mbuf->b_ml.ml_line_count;
    bool removed_any = false;
    buf_slices_T *s = mbuf->b_slices;
    size_t w = 0;
    for (size_t gi = 0; gi < kv_size(s->groups); gi++) {
      buf_group_T g = kv_A(s->groups, gi);
      if (!g.is_virtual && g.src_buf == src_buf) {
        slice_free_group(&g);
        removed_any = true;
      } else {
        kv_A(s->groups, w++) = g;
      }
    }
    kv_size(s->groups) = w;

    if (!removed_any) {
      continue;
    }

    slice_reindex(mbuf);
    FOR_ALL_TAB_WINDOWS(tp, wp) {
      if (wp->w_buffer == mbuf) {
        foldUpdateAll(wp);
        if (wp == curwin && Visual.active) {
          check_visual_pos();
        }
      }
    }
    diff_invalidate(mbuf);
    buf_inc_changedtick(mbuf);
    if (!exiting && buf_updates_active(mbuf)) {
      buf_updates_send_changes(mbuf, 1, mbuf->b_ml.ml_line_count, old_line_count);
    }
    mbuf = handle_get_buffer(kv_A(obs_handles, oi));
    if (mbuf != NULL) {
      redraw_buf_later(mbuf, UPD_NOT_VALID);
    }
  }

  kv_destroy(obs_handles);
}

/// Called when lines are added, removed, or modified in `src_buf`.
/// Updates only observing multibuffers (O(0) when unobserved), normalizes intervals,
/// clamps windows, invalidates folds/diff, and emits buffer updates.
void slice_on_source_lines_changed(buf_T *src_buf, linenr_T lnum, linenr_T lnume, linenr_T xtra)
{
  if (src_buf == NULL || kv_size(src_buf->b_slice_observers) == 0) {
    return;
  }

  slice_handle_vec_t obs_handles = KV_INITIAL_VALUE;
  slice_snapshot_observers(src_buf, &obs_handles);

  for (size_t oi = 0; oi < kv_size(obs_handles); oi++) {
    handle_T h = kv_A(obs_handles, oi);
    buf_T *sbuf = handle_get_buffer(h);
    if (sbuf == NULL || sbuf == src_buf || !buf_is_slice(sbuf)) {
      continue;
    }
    buf_slices_T *s = sbuf->b_slices;
    if (s->slice_op_depth > 0 || s->syncing_source_edit) {
      continue;
    }
    s->syncing_source_edit = true;

    linenr_T old_line_count = sbuf->b_ml.ml_line_count;

    if (xtra != 0) {
      linenr_T first_affected = MAXLNUM;
      for (size_t gi = 0; gi < kv_size(s->groups); gi++) {
        buf_group_T *g = &kv_A(s->groups, gi);
        if (!g->is_virtual && g->src_buf == src_buf) {
          for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
            buf_interval_T *it = &kv_A(g->intervals, ii);
            if (it->slice_start < first_affected && it->src_end >= lnum) {
              first_affected = it->slice_start;
            }
            slice_adjust_interval(it, lnum, lnume, xtra);
          }
          slice_normalize_intervals(g);
        }
      }
      slice_reindex(sbuf);
      linenr_T new_line_count = sbuf->b_ml.ml_line_count;
      linenr_T delta = new_line_count - old_line_count;

      if (first_affected != MAXLNUM && delta != 0) {
        if (delta > 0) {
          mark_adjust_buf(sbuf, first_affected, MAXLNUM, delta, 0, false,
                          kMarkAdjustNormal, kExtmarkNOOP);
        } else {
          mark_adjust_buf(sbuf, first_affected, first_affected - delta - 1, MAXLNUM, delta, false,
                          kMarkAdjustNormal, kExtmarkNOOP);
        }
      }

      FOR_ALL_TAB_WINDOWS(tp, wp) {
        if (wp->w_buffer == sbuf) {
          if (first_affected != MAXLNUM && delta != 0) {
            if (delta > 0) {
              foldMarkAdjust(wp, first_affected, MAXLNUM, delta, 0);
            } else {
              foldMarkAdjust(wp, first_affected, first_affected - delta - 1, MAXLNUM, delta);
            }
          }
          foldUpdateAll(wp);
          if (wp == curwin && Visual.active) {
            check_visual_pos();
          }
        }
      }
      diff_invalidate(sbuf);
      buf_inc_changedtick(sbuf);
      if (buf_updates_active(sbuf)) {
        buf_updates_send_changes(sbuf, 1, new_line_count, old_line_count);
      }
    } else {
      // Same-line-count modification: find overlapping slice range in mbuf coordinates
      linenr_T mb_first = MAXLNUM;
      linenr_T mb_last = 0;
      linenr_T src_end_inc = (lnume > lnum) ? (lnume - 1) : lnum;
      for (size_t gi = 0; gi < kv_size(s->groups); gi++) {
        buf_group_T *g = &kv_A(s->groups, gi);
        if (!g->is_virtual && g->src_buf == src_buf) {
          for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
            buf_interval_T *it = &kv_A(g->intervals, ii);
            if (it->src_end >= lnum && it->src_start <= src_end_inc) {
              linenr_T ov_s = MAX(lnum, it->src_start);
              linenr_T ov_e = MIN(src_end_inc, it->src_end);
              linenr_T ms = it->slice_start + (ov_s - it->src_start);
              linenr_T me = it->slice_start + (ov_e - it->src_start);
              if (ms < mb_first) {
                mb_first = ms;
              }
              if (me > mb_last) {
                mb_last = me;
              }
            }
          }
        }
      }
      if (mb_first <= mb_last) {
        diff_invalidate(sbuf);
        buf_inc_changedtick(sbuf);
        if (buf_updates_active(sbuf)) {
          linenr_T count = mb_last - mb_first + 1;
          buf_updates_send_changes(sbuf, mb_first, count, count);
        }
      }
    }

    sbuf = handle_get_buffer(h);
    if (sbuf != NULL) {
      if (sbuf->b_slices != NULL) {
        sbuf->b_slices->syncing_source_edit = false;
      }
      redraw_buf_later(sbuf, UPD_NOT_VALID);
    }
  }

  kv_destroy(obs_handles);
}

/// Check if any writable live source buffer in `mbuf` is currently modified.
bool slice_any_source_dirty(const buf_T *mbuf)
{
  if (!buf_is_slice(mbuf)) {
    return false;
  }
  for (size_t i = 0; i < kv_size(mbuf->b_slices->groups); i++) {
    const buf_group_T *g = &kv_A(mbuf->b_slices->groups, i);
    if (!g->is_virtual && g->src_buf != NULL && g->src_buf != mbuf
        && g->src_buf->b_ml.ml_mfp != NULL
        && !bt_dontwrite(g->src_buf)
        && bufIsChanged(g->src_buf)) {
      return true;
    }
  }
  return false;
}

/// Synchronize `mbuf->b_changed` with its backing writable source buffers via
/// `changed_internal()` / `unchanged()` so `BufModifiedSet` fires cleanly.
void slice_sync_modified(buf_T *mbuf)
{
  if (!buf_is_slice(mbuf) || mbuf->b_slices->syncing_source_edit) {
    return;
  }
  bool should_be_dirty = slice_any_source_dirty(mbuf);
  bufref_T mbuf_ref;
  set_bufref(&mbuf_ref, mbuf);
  mbuf->b_slices->syncing_source_edit = true;
  if (should_be_dirty && !mbuf->b_changed) {
    changed_internal(mbuf);
  } else if (!should_be_dirty && mbuf->b_changed) {
    unchanged(mbuf, false, false);
  }
  if (bufref_valid(&mbuf_ref) && mbuf->b_slices != NULL) {
    mbuf->b_slices->syncing_source_edit = false;
  }
}

/// Called when buffer `src_buf` becomes modified (`changed_internal`).
/// Propagates modified status to observing multibuffers.
void slice_on_source_changed(buf_T *src_buf)
{
  if (src_buf == NULL) {
    return;
  }

  if (buf_is_slice(src_buf)) {
    slice_sync_modified(src_buf);
    return;
  }

  if (bt_dontwrite(src_buf) || kv_size(src_buf->b_slice_observers) == 0) {
    return;
  }

  slice_handle_vec_t obs_handles = KV_INITIAL_VALUE;
  slice_snapshot_observers(src_buf, &obs_handles);

  for (size_t oi = 0; oi < kv_size(obs_handles); oi++) {
    handle_T h = kv_A(obs_handles, oi);
    buf_T *sbuf = handle_get_buffer(h);
    if (sbuf == NULL || sbuf == src_buf || !buf_is_slice(sbuf)) {
      continue;
    }
    slice_sync_modified(sbuf);
    sbuf = handle_get_buffer(h);
    if (sbuf != NULL) {
      redraw_buf_later(sbuf, UPD_NOT_VALID);
    }
  }

  kv_destroy(obs_handles);
}

/// Called when buffer `src_buf` becomes clean (`unchanged`).
/// Propagates clean status to observing multibuffers if all their source buffers are clean.
void slice_on_source_unchanged(buf_T *src_buf)
{
  if (src_buf == NULL || kv_size(src_buf->b_slice_observers) == 0) {
    return;
  }

  slice_handle_vec_t obs_handles = KV_INITIAL_VALUE;
  slice_snapshot_observers(src_buf, &obs_handles);

  for (size_t oi = 0; oi < kv_size(obs_handles); oi++) {
    handle_T h = kv_A(obs_handles, oi);
    buf_T *sbuf = handle_get_buffer(h);
    if (sbuf == NULL || sbuf == src_buf || !buf_is_slice(sbuf)) {
      continue;
    }
    slice_sync_modified(sbuf);
    sbuf = handle_get_buffer(h);
    if (sbuf != NULL) {
      redraw_buf_later(sbuf, UPD_NOT_VALID);
    }
  }

  kv_destroy(obs_handles);
}

/// Maps a 0-indexed row in slice buffer `buf` to its live source buffer and 0-indexed row.
/// Returns false for virtual slices or unmapped rows.
bool slice_get_source_row(const buf_T *buf, int row, buf_T **src_buf_out, int *src_row_out)
{
  if (!buf_is_slice(buf) || row < 0) {
    return false;
  }
  linenr_T lnum = (linenr_T)(row + 1);
  buf_slice_entry_T *e = slice_find_flat(buf, lnum);
  if (e == NULL) {
    return false;
  }
  buf_group_T *g = &kv_A(buf->b_slices->groups, e->group_idx);
  if (g->is_virtual || g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
    return false;
  }
  if (src_buf_out != NULL) {
    *src_buf_out = g->src_buf;
  }
  if (src_row_out != NULL) {
    *src_row_out = (int)(e->src_start + (lnum - e->slice_start) - 1);
  }
  return true;
}

/// Maps a 0-indexed row in `src_buf` to its first matching 0-indexed row in slice buffer `buf`.
/// Uses O(log I) binary search within each live group referencing `src_buf`.
int slice_src_row_to_mbuf_row(const buf_T *buf, const buf_T *src_buf, int src_row)
{
  if (!buf_is_slice(buf) || src_buf == NULL || src_row < 0 || !slice_has_source(buf, src_buf)) {
    return -1;
  }
  linenr_T src_lnum = (linenr_T)(src_row + 1);
  for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, gi);
    if (g->is_virtual || g->src_buf != src_buf) {
      continue;
    }
    size_t lo = 0;
    size_t hi = kv_size(g->intervals);
    while (lo < hi) {
      size_t mid = lo + (hi - lo) / 2;
      buf_interval_T *it = &kv_A(g->intervals, mid);
      if (src_lnum < it->src_start) {
        hi = mid;
      } else if (src_lnum > it->src_end) {
        lo = mid + 1;
      } else {
        return (int)(it->slice_start + (src_lnum - it->src_start) - 1);
      }
    }
  }
  return -1;
}
