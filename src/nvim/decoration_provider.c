#include <assert.h>
#include <lauxlib.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "klib/kvec.h"
#include "nvim/api/extmark.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/decoration.h"
#include "nvim/decoration_defs.h"
#include "nvim/decoration_provider.h"
#include "nvim/drawscreen.h"
#include "nvim/globals.h"
#include "nvim/highlight.h"
#include "nvim/log.h"
#include "nvim/lua/executor.h"
#include "nvim/message.h"
#include "nvim/move.h"
#include "nvim/pos_defs.h"
#include "nvim/slice.h"

typedef enum {
  kSliceSegDisabled = 0,
  kSliceSegActive = 1,
  kSliceSegPendingWin = 2,
} SliceSegStateEnum;

typedef struct {
  bufref_T src_ref;
  int full_mbuf_start;  ///< 0-indexed inclusive mbuf start of full slice interval
  int full_mbuf_end;    ///< 0-indexed inclusive mbuf end of full slice interval
  int full_src_start;   ///< 0-indexed inclusive src start of full slice interval
  int full_src_end;     ///< 0-indexed inclusive src end of full slice interval
  int vis_src_start;    ///< 0-indexed inclusive visible src start in window
  int vis_src_end;      ///< 0-indexed inclusive visible src end in window
} SliceWinSeg;

typedef struct {
  SliceSegStateEnum state;
  int skip_row;
  int skip_col;
} SliceTargetState;

typedef struct {
  NS ns_id;
  SliceTargetState mbuf_state;
  kvec_t(SliceTargetState) seg_states;
} SliceProviderWinState;

#include "decoration_provider.c.generated.h"

static kvec_t(DecorProvider) decor_providers = KV_INITIAL_VALUE;

static win_T *slice_win_wp = NULL;
static kvec_t(SliceWinSeg) slice_win_segs = KV_INITIAL_VALUE;
static kvec_t(SliceProviderWinState) slice_win_providers = KV_INITIAL_VALUE;

static void slice_set_provider_seg(buf_T *src_buf, int mbuf_start, int mbuf_end, int src_start,
                                   int src_end)
{
  decor_state.provider_src_buf = src_buf;
  decor_state.provider_seg_start = mbuf_start;
  decor_state.provider_seg_end = mbuf_end;
  decor_state.provider_seg_src_start = src_start;
  decor_state.provider_seg_src_end = src_end;
}

static void slice_clear_provider_seg(void)
{
  decor_state.provider_src_buf = NULL;
}

static void slice_win_state_reset(win_T *wp)
{
  for (size_t i = 0; i < kv_size(slice_win_providers); i++) {
    kv_destroy(kv_A(slice_win_providers, i).seg_states);
  }
  kv_size(slice_win_providers) = 0;
  kv_size(slice_win_segs) = 0;
  slice_win_wp = wp;
}

static void slice_win_collect_segs(buf_T *mbuf, linenr_T topline, linenr_T botline)
{
  if (!buf_is_slice(mbuf) || topline > botline) {
    return;
  }
  buf_slices_T *s = mbuf->b_slices;
  size_t n = kv_size(s->flat);
  if (n == 0) {
    return;
  }

  // Binary search for first flat entry with slice_end >= topline.
  size_t lo = 0;
  size_t hi = n;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (kv_A(s->flat, mid).slice_end < topline) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }

  for (size_t idx = lo; idx < n; idx++) {
    const buf_slice_entry_T *e = &kv_A(s->flat, idx);
    if (e->slice_start > botline) {
      break;
    }
    const buf_group_T *g = &kv_A(s->groups, e->group_idx);
    if (g->is_virtual || g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
      continue;
    }
    linenr_T vis_mbuf_start = MAX(e->slice_start, topline);
    linenr_T vis_mbuf_end = MIN(e->slice_end, botline);
    if (vis_mbuf_start > vis_mbuf_end) {
      continue;
    }
    SliceWinSeg seg = {
      .full_mbuf_start = (int)(e->slice_start - 1),
      .full_mbuf_end = (int)(e->slice_end - 1),
      .full_src_start = (int)(e->src_start - 1),
      .full_src_end = (int)(e->src_end - 1),
      .vis_src_start = (int)(e->src_start - 1 + (vis_mbuf_start - e->slice_start)),
      .vis_src_end = (int)(e->src_start - 1 + (vis_mbuf_end - e->slice_start)),
    };
    set_bufref(&seg.src_ref, g->src_buf);
    kv_push(slice_win_segs, seg);
  }
}

static int slice_win_find_or_add_seg(buf_T *mbuf, int mbuf_row)
{
  if (!buf_is_slice(mbuf) || mbuf_row < 0) {
    return -1;
  }
  buf_slice_entry_T *e = slice_find_flat(mbuf, (linenr_T)(mbuf_row + 1));
  if (e == NULL) {
    return -1;
  }
  const buf_group_T *g = &kv_A(mbuf->b_slices->groups, e->group_idx);
  if (g->is_virtual || g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
    return -1;
  }

  int full_start = (int)(e->slice_start - 1);
  int full_end = (int)(e->slice_end - 1);
  for (size_t i = 0; i < kv_size(slice_win_segs); i++) {
    SliceWinSeg *seg = &kv_A(slice_win_segs, i);
    if (seg->full_mbuf_start == full_start && seg->full_mbuf_end == full_end
        && seg->src_ref.br_buf == g->src_buf) {
      return (int)i;
    }
  }

  // Drawn line fell outside initial w_botline estimate: append dynamically.
  SliceWinSeg seg = {
    .full_mbuf_start = full_start,
    .full_mbuf_end = full_end,
    .full_src_start = (int)(e->src_start - 1),
    .full_src_end = (int)(e->src_end - 1),
    .vis_src_start = (int)(e->src_start - 1),
    .vis_src_end = (int)(e->src_end - 1),
  };
  set_bufref(&seg.src_ref, g->src_buf);
  int new_idx = (int)kv_size(slice_win_segs);
  kv_push(slice_win_segs, seg);

  for (size_t pi = 0; pi < kv_size(slice_win_providers); pi++) {
    SliceProviderWinState *ps = &kv_A(slice_win_providers, pi);
    DecorProvider *dp = get_decor_provider(ps->ns_id, false);
    SliceTargetState st = {
      .state = (dp != NULL && dp->redraw_win != LUA_NOREF) ? kSliceSegPendingWin : kSliceSegActive,
      .skip_row = 0,
      .skip_col = 0,
    };
    kv_push(ps->seg_states, st);
  }
  return new_idx;
}

static ptrdiff_t slice_win_find_provider_state(NS ns_id)
{
  for (size_t i = 0; i < kv_size(slice_win_providers); i++) {
    if (kv_A(slice_win_providers, i).ns_id == ns_id) {
      return (ptrdiff_t)i;
    }
  }
  return -1;
}

static void decor_provider_error(DecorProvider *provider, const char *name, const char *msg)
{
  const char *ns = describe_ns(provider->ns_id, "(UNKNOWN PLUGIN)");
  ELOG("Error in decoration provider \"%s\" (ns=%s):\n%s", name, ns, msg);
  msg_schedule_semsg_multiline("Decoration provider \"%s\" (ns=%s):\n%s", name, ns, msg);
}

// Note we pass in a provider index as this function may cause decor_providers to be
// reallocated so we need to be careful with DecorProvider pointers
static bool decor_provider_invoke(int provider_idx, const char *name, LuaRef ref, Array args,
                                  bool default_true, Array *res, bool *errored)
{
  Error err = ERROR_INIT;
  if (errored != NULL) {
    *errored = false;
  }

  textlock++;
  Object ret = nlua_call_ref(ref, name, args, res ? kRetMulti : kRetNilBool, NULL, &err);
  textlock--;

  // We get the provider here via an index in case the above call to nlua_call_ref causes
  // decor_providers to be reallocated.
  DecorProvider *provider = &kv_A(decor_providers, provider_idx);
  if (!ERROR_SET(&err)) {
    provider->error_count = 0;
    if (res) {
      assert(ret.type == kObjectTypeArray);
      *res = ret.data.array;
      return true;
    } else {
      if (api_object_to_bool(ret, "provider %s retval", default_true, &err)) {
        return true;
      }
    }
  }

  if (ERROR_SET(&err)) {
    if (errored != NULL) {
      *errored = true;
    }
    if (provider->error_count < CB_MAX_ERROR) {
      decor_provider_error(provider, name, err.msg);
      provider->error_count++;

      if (provider->error_count >= CB_MAX_ERROR) {
        provider->state = kDecorProviderDisabled;
      }
    }
  }

  api_clear_error(&err);
  api_free_object(ret);  // TODO(bfredl): wants to be on an arena
  return false;
}

void decor_providers_invoke_spell(win_T *wp, int start_row, int start_col, int end_row, int end_col)
{
  buf_T *mbuf = wp->w_buffer;
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state != kDecorProviderDisabled && p->spell_nav != LUA_NOREF) {
      MAXSIZE_TEMP_ARRAY(args, 6);
      ADD_C(args, INTEGER_OBJ(wp->handle));
      ADD_C(args, INTEGER_OBJ(mbuf->handle));
      ADD_C(args, INTEGER_OBJ(start_row));
      ADD_C(args, INTEGER_OBJ(start_col));
      ADD_C(args, INTEGER_OBJ(end_row));
      ADD_C(args, INTEGER_OBJ(end_col));
      slice_clear_provider_seg();
      decor_provider_invoke((int)i, "spell", p->spell_nav, args, true, NULL, NULL);
    }
  }

  if (!buf_is_slice(mbuf) || kv_size(decor_providers) == 0) {
    return;
  }

  kvec_t(SliceWinSeg) segs = KV_INITIAL_VALUE;
  buf_slices_T *s = mbuf->b_slices;
  linenr_T l1 = (linenr_T)(MAX(start_row, 0) + 1);
  linenr_T l2 = (linenr_T)(MAX(end_row, 0) + 1);
  for (size_t idx = 0; idx < kv_size(s->flat); idx++) {
    const buf_slice_entry_T *e = &kv_A(s->flat, idx);
    if (e->slice_end < l1) {
      continue;
    }
    if (e->slice_start > l2) {
      break;
    }
    const buf_group_T *g = &kv_A(s->groups, e->group_idx);
    if (g->is_virtual || g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
      continue;
    }
    SliceWinSeg seg = {
      .full_mbuf_start = (int)(e->slice_start - 1),
      .full_mbuf_end = (int)(e->slice_end - 1),
      .full_src_start = (int)(e->src_start - 1),
      .full_src_end = (int)(e->src_end - 1),
    };
    set_bufref(&seg.src_ref, g->src_buf);
    kv_push(segs, seg);
  }

  for (size_t si = 0; si < kv_size(segs); si++) {
    SliceWinSeg seg = kv_A(segs, si);
    if (!bufref_valid(&seg.src_ref)) {
      continue;
    }
    int mb_s = MAX(start_row, seg.full_mbuf_start);
    int mb_e = MIN(end_row, seg.full_mbuf_end);
    int s_col = (start_row < seg.full_mbuf_start) ? 0 : start_col;
    int e_col = (end_row > seg.full_mbuf_end) ? MAXCOL : end_col;
    int s_r = seg.full_src_start + (mb_s - seg.full_mbuf_start);
    int e_r = seg.full_src_start + (mb_e - seg.full_mbuf_start);

    for (size_t i = 0; i < kv_size(decor_providers); i++) {
      DecorProvider *p = &kv_A(decor_providers, i);
      if (p->state != kDecorProviderDisabled && p->spell_nav != LUA_NOREF) {
        if (!bufref_valid(&seg.src_ref)) {
          break;
        }
        MAXSIZE_TEMP_ARRAY(args, 6);
        ADD_C(args, INTEGER_OBJ(wp->handle));
        ADD_C(args, INTEGER_OBJ(seg.src_ref.br_buf->handle));
        ADD_C(args, INTEGER_OBJ(s_r));
        ADD_C(args, INTEGER_OBJ(s_col));
        ADD_C(args, INTEGER_OBJ(e_r));
        ADD_C(args, INTEGER_OBJ(e_col));
        slice_set_provider_seg(seg.src_ref.br_buf, seg.full_mbuf_start, seg.full_mbuf_end,
                               seg.full_src_start, seg.full_src_end);
        decor_provider_invoke((int)i, "spell", p->spell_nav, args, true, NULL, NULL);
        slice_clear_provider_seg();
      }
    }
  }
  kv_destroy(segs);
}

static void invoke_conceal_for_buf(win_T *wp, buf_T *target_buf, int c_row, bool lines)
{
  bufref_T target_ref;
  set_bufref(&target_ref, target_buf);
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    LuaRef const ref = lines ? p->conceal_line : p->conceal;
    if (p->state != kDecorProviderDisabled && ref != LUA_NOREF) {
      if (!bufref_valid(&target_ref)) {
        break;
      }
      MAXSIZE_TEMP_ARRAY(args, 3);
      ADD_C(args, INTEGER_OBJ(wp->handle));
      ADD_C(args, INTEGER_OBJ(target_buf->handle));
      ADD_C(args, INTEGER_OBJ(c_row));
      decor_provider_invoke((int)i, lines ? "conceal_line" : "conceal", ref, args, true, NULL,
                            NULL);
    }
  }
}

/// Invokes the `_on_conceal_line` (if `lines`) or `_on_conceal` callback for buffer row `row`, so a
/// provider can add the row's conceal to the marktree, where both drawing and geometry read it.
///
/// `_on_conceal` is a no-op unless 'conceallevel' is set and the buffer has such a provider (see
/// nvim__buf_set_conceal_provider()). Under 'nowrap', which does not reflow conceal, it only
/// refreshes rows with conceal marks (an edit may have moved them). Providers cache their per-row
/// work, so repeated calls are cheap.
void decor_providers_invoke_conceal(win_T *wp, int row, bool lines)
{
  buf_T *buf = wp->w_buffer;
  bool do_self = lines
                 || (row >= 0 && wp->w_p_cole >= 1 && buf->b_conceal_providers > 0
                     && (wp->w_p_wrap || decor_row_has_conceal(wp, row)));

  buf_T *sb = NULL;
  int sr = -1;
  bool do_src = false;
  if (buf_is_slice(buf) && slice_get_source_row(buf, row, &sb, &sr) && sb != NULL && sr >= 0) {
    do_src = lines
             || (wp->w_p_cole >= 1 && sb->b_conceal_providers > 0
                 && (wp->w_p_wrap || decor_row_has_conceal(wp, row)));
  }

  if (!do_self && !do_src) {
    return;
  }

  bufref_T sb_ref;
  if (do_src) {
    set_bufref(&sb_ref, sb);
  }

  // While drawing, `win_line()` may still use marks the provider deletes (see decor_free()). This
  // can run inside `on_line` callbacks, so restore the flag instead of resetting it.
  bool const running = decor_state.running_decor_provider;
  decor_state.running_decor_provider = running || updating_screen;
  if (do_self) {
    invoke_conceal_for_buf(wp, buf, row, lines);
  }
  if (do_src && bufref_valid(&sb_ref)) {
    invoke_conceal_for_buf(wp, sb, sr, lines);
  }
  decor_state.running_decor_provider = running;
}

/// For each provider invoke the 'start' callback
///
/// @param[out] providers Decoration providers
/// @param[out] err       Provider err
void decor_providers_start(void)
{
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state != kDecorProviderDisabled && p->redraw_start != LUA_NOREF) {
      MAXSIZE_TEMP_ARRAY(args, 2);
      ADD_C(args, INTEGER_OBJ((int)display_tick));
      bool active = decor_provider_invoke((int)i, "start", p->redraw_start, args, true, NULL, NULL);
      if (kv_A(decor_providers, i).state != kDecorProviderDisabled) {
        kv_A(decor_providers, i).state = active
                                         ? kDecorProviderActive : kDecorProviderRedrawDisabled;
      }
    } else if (p->state != kDecorProviderDisabled) {
      kv_A(decor_providers, i).state = kDecorProviderActive;
    }
  }
}

static bool slice_ensure_seg_win_active(win_T *wp, size_t provider_idx, size_t ps_idx,
                                        size_t seg_idx)
{
  SliceTargetState *st = &kv_A(kv_A(slice_win_providers, ps_idx).seg_states, seg_idx);
  if (st->state == kSliceSegActive) {
    return true;
  }
  if (st->state == kSliceSegDisabled) {
    return false;
  }

  // kSliceSegPendingWin: run deferred on_win for this slice segment right before its lines draw.
  DecorProvider *p = &kv_A(decor_providers, provider_idx);
  if (p->state != kDecorProviderActive) {
    st->state = kSliceSegDisabled;
    return false;
  }
  if (p->redraw_win == LUA_NOREF) {
    st->state = kSliceSegActive;
    return true;
  }

  SliceWinSeg seg = kv_A(slice_win_segs, seg_idx);
  if (!bufref_valid(&seg.src_ref)) {
    st->state = kSliceSegDisabled;
    return false;
  }

  MAXSIZE_TEMP_ARRAY(sb_args, 4);
  ADD_C(sb_args, WINDOW_OBJ(wp->handle));
  ADD_C(sb_args, BUFFER_OBJ(seg.src_ref.br_buf->handle));
  ADD_C(sb_args, INTEGER_OBJ(seg.vis_src_start));
  ADD_C(sb_args, INTEGER_OBJ(seg.vis_src_end));

  slice_set_provider_seg(seg.src_ref.br_buf, seg.full_mbuf_start, seg.full_mbuf_end,
                         seg.full_src_start, seg.full_src_end);
  bool errored = false;
  bool ok = decor_provider_invoke((int)provider_idx, "win", p->redraw_win, sb_args, true, NULL,
                                  &errored);
  slice_clear_provider_seg();

  p = &kv_A(decor_providers, provider_idx);
  st = &kv_A(kv_A(slice_win_providers, ps_idx).seg_states, seg_idx);
  if (errored) {
    if (p->state != kDecorProviderDisabled) {
      p->state = kDecorProviderWinDisabled;
    }
    st->state = kSliceSegDisabled;
    return false;
  }
  st->skip_row = 0;
  st->skip_col = 0;
  st->state = ok ? kSliceSegActive : kSliceSegDisabled;
  return ok;
}

/// For each provider run 'win'. If result is not false, then collect the
/// 'on_line' callback to call inside win_line
///
/// @param      wp             Window
/// @param      providers      Decoration providers
/// @param[out] line_providers Enabled line providers to invoke in win_line
/// @param[out] err            Provider error
void decor_providers_invoke_win(win_T *wp)
{
  // this might change in the future
  // then we would need decor_state.running_decor_provider just like "on_line" below
  assert(decor_state.current_end == 0
         && decor_state.future_begin == (int)kv_size(decor_state.ranges_i));

  bool is_slice = buf_is_slice(wp->w_buffer);
  slice_win_state_reset(is_slice ? wp : NULL);

  if (kv_size(decor_providers) == 0) {
    return;
  }

  validate_botline_win(wp);
  linenr_T botline = MIN(wp->w_botline, wp->w_buffer->b_ml.ml_line_count);
  if (is_slice) {
    slice_win_collect_segs(wp->w_buffer, wp->w_topline, botline);
  }

  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state == kDecorProviderWinDisabled) {
      p->state = kDecorProviderActive;
    }

    p->win_skip_row = 0;
    p->win_skip_col = 0;

    if (p->state != kDecorProviderActive) {
      continue;
    }

    if (!is_slice) {
      if (p->redraw_win != LUA_NOREF) {
        MAXSIZE_TEMP_ARRAY(args, 4);
        ADD_C(args, WINDOW_OBJ(wp->handle));
        ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
        // TODO(bfredl): we are not using this, but should be first drawn line?
        ADD_C(args, INTEGER_OBJ(wp->w_topline - 1));
        ADD_C(args, INTEGER_OBJ(botline - 1));
        // TODO(bfredl): could skip a call if retval was interpreted like range?
        if (!decor_provider_invoke((int)i, "win", p->redraw_win, args, true, NULL, NULL)
            && kv_A(decor_providers, i).state != kDecorProviderDisabled) {
          kv_A(decor_providers, i).state = kDecorProviderWinDisabled;
        }
      }
      continue;
    }

    SliceProviderWinState ps = {
      .ns_id = p->ns_id,
      .mbuf_state = { .state = kSliceSegActive, .skip_row = 0, .skip_col = 0 },
      .seg_states = KV_INITIAL_VALUE,
    };
    size_t n_segs = kv_size(slice_win_segs);
    for (size_t si = 0; si < n_segs; si++) {
      kv_push(ps.seg_states, ((SliceTargetState){
        .state = (p->redraw_win == LUA_NOREF) ? kSliceSegActive : kSliceSegDisabled,
        .skip_row = 0,
        .skip_col = 0,
      }));
    }

    if (p->redraw_win != LUA_NOREF) {
      bool has_per_line_cb = (p->redraw_line != LUA_NOREF || p->redraw_range != LUA_NOREF);
      bool any_active = false;
      bool errored = false;

      // 1. Invoke on_win for the multibuffer itself (e.g. viewport chrome / search overlays).
      MAXSIZE_TEMP_ARRAY(args, 4);
      ADD_C(args, WINDOW_OBJ(wp->handle));
      ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
      ADD_C(args, INTEGER_OBJ(wp->w_topline - 1));
      ADD_C(args, INTEGER_OBJ(botline - 1));
      slice_clear_provider_seg();
      bool mbuf_ok = decor_provider_invoke((int)i, "win", p->redraw_win, args, true, NULL,
                                           &errored);
      p = &kv_A(decor_providers, i);
      if (errored) {
        if (p->state != kDecorProviderDisabled) {
          p->state = kDecorProviderWinDisabled;
        }
        kv_destroy(ps.seg_states);
        continue;
      }
      ps.mbuf_state.state = mbuf_ok ? kSliceSegActive : kSliceSegDisabled;
      if (mbuf_ok) {
        any_active = true;
      }

      // 2. Invoke on_win per visible live slice segment (never spanning hidden gaps!).
      for (size_t si = 0; si < n_segs; si++) {
        p = &kv_A(decor_providers, i);
        if (p->state != kDecorProviderActive || p->redraw_win == LUA_NOREF) {
          break;
        }
        SliceWinSeg seg = kv_A(slice_win_segs, si);
        if (!bufref_valid(&seg.src_ref)) {
          kv_A(ps.seg_states, si).state = kSliceSegDisabled;
          continue;
        }

        // For providers with on_line/on_range (e.g. TSHighlighter), defer on_win for 2nd+
        // visible segments of the same source buffer until win_line enters that segment so
        // earlier segments' per-window iterator states are not overwritten before drawing.
        bool defer_seg = false;
        if (has_per_line_cb) {
          for (size_t sj = 0; sj < si; sj++) {
            if (kv_A(slice_win_segs, sj).src_ref.br_buf == seg.src_ref.br_buf) {
              defer_seg = true;
              break;
            }
          }
        }
        if (defer_seg) {
          kv_A(ps.seg_states, si).state = kSliceSegPendingWin;
          any_active = true;
          continue;
        }

        MAXSIZE_TEMP_ARRAY(sb_args, 4);
        ADD_C(sb_args, WINDOW_OBJ(wp->handle));
        ADD_C(sb_args, BUFFER_OBJ(seg.src_ref.br_buf->handle));
        ADD_C(sb_args, INTEGER_OBJ(seg.vis_src_start));
        ADD_C(sb_args, INTEGER_OBJ(seg.vis_src_end));

        slice_set_provider_seg(seg.src_ref.br_buf, seg.full_mbuf_start, seg.full_mbuf_end,
                               seg.full_src_start, seg.full_src_end);
        bool seg_ok = decor_provider_invoke((int)i, "win", p->redraw_win, sb_args, true, NULL,
                                            &errored);
        slice_clear_provider_seg();

        p = &kv_A(decor_providers, i);
        if (errored) {
          if (p->state != kDecorProviderDisabled) {
            p->state = kDecorProviderWinDisabled;
          }
          any_active = false;
          break;
        }
        kv_A(ps.seg_states, si).state = seg_ok ? kSliceSegActive : kSliceSegDisabled;
        if (seg_ok) {
          any_active = true;
        }
      }

      p = &kv_A(decor_providers, i);
      if (!any_active) {
        if (p->state == kDecorProviderActive) {
          p->state = kDecorProviderWinDisabled;
        }
        kv_destroy(ps.seg_states);
        continue;
      }
    }

    kv_push(slice_win_providers, ps);
  }
}

/// For each provider invoke the 'line' callback for a given window row.
///
/// @param      wp        Window
/// @param      providers Decoration providers
/// @param      row       Row to invoke line callback for
/// @param[out] has_decor Set when at least one provider invokes a line callback
/// @param[out] err       Provider error
void decor_providers_invoke_line(win_T *wp, int row)
{
  decor_state.running_decor_provider = true;
  bool is_slice = buf_is_slice(wp->w_buffer);
  int seg_idx = (is_slice && slice_win_wp == wp)
                ? slice_win_find_or_add_seg(wp->w_buffer, row) : -1;

  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state != kDecorProviderActive || p->redraw_line == LUA_NOREF) {
      continue;
    }

    if (!is_slice) {
      MAXSIZE_TEMP_ARRAY(args, 3);
      ADD_C(args, WINDOW_OBJ(wp->handle));
      ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
      ADD_C(args, INTEGER_OBJ(row));
      if (!decor_provider_invoke((int)i, "line", p->redraw_line, args, true, NULL, NULL)
          && kv_A(decor_providers, i).state != kDecorProviderDisabled) {
        // return 'false' or error: skip rest of this window
        kv_A(decor_providers, i).state = kDecorProviderWinDisabled;
      }
      hl_check_ns();
      continue;
    }

    ptrdiff_t ps_idx = slice_win_find_provider_state(p->ns_id);
    if (ps_idx < 0) {
      continue;
    }

    // 1. Multibuffer-targeted on_line
    if (kv_A(slice_win_providers, (size_t)ps_idx).mbuf_state.state == kSliceSegActive) {
      MAXSIZE_TEMP_ARRAY(args, 3);
      ADD_C(args, WINDOW_OBJ(wp->handle));
      ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
      ADD_C(args, INTEGER_OBJ(row));
      slice_clear_provider_seg();
      bool errored = false;
      bool ok = decor_provider_invoke((int)i, "line", p->redraw_line, args, true, NULL, &errored);
      p = &kv_A(decor_providers, i);
      if (errored) {
        if (p->state != kDecorProviderDisabled) {
          p->state = kDecorProviderWinDisabled;
        }
      } else if (!ok) {
        kv_A(slice_win_providers, (size_t)ps_idx).mbuf_state.state = kSliceSegDisabled;
      }
      hl_check_ns();
    }

    // 2. Source-buffer-targeted on_line
    p = &kv_A(decor_providers, i);
    if (seg_idx >= 0 && p->state == kDecorProviderActive && p->redraw_line != LUA_NOREF) {
      if (slice_ensure_seg_win_active(wp, i, (size_t)ps_idx, (size_t)seg_idx)) {
        p = &kv_A(decor_providers, i);
        SliceWinSeg seg = kv_A(slice_win_segs, (size_t)seg_idx);
        if (p->state == kDecorProviderActive && p->redraw_line != LUA_NOREF
            && bufref_valid(&seg.src_ref)) {
          int sr = seg.full_src_start + (row - seg.full_mbuf_start);
          MAXSIZE_TEMP_ARRAY(args, 3);
          ADD_C(args, WINDOW_OBJ(wp->handle));
          ADD_C(args, BUFFER_OBJ(seg.src_ref.br_buf->handle));
          ADD_C(args, INTEGER_OBJ(sr));
          slice_set_provider_seg(seg.src_ref.br_buf, seg.full_mbuf_start, seg.full_mbuf_end,
                                 seg.full_src_start, seg.full_src_end);
          bool errored = false;
          bool ok = decor_provider_invoke((int)i, "line", p->redraw_line, args, true, NULL,
                                          &errored);
          slice_clear_provider_seg();
          p = &kv_A(decor_providers, i);
          if (errored) {
            if (p->state != kDecorProviderDisabled) {
              p->state = kDecorProviderWinDisabled;
            }
          } else if (!ok) {
            kv_A(kv_A(slice_win_providers, (size_t)ps_idx).seg_states, (size_t)seg_idx).state
              = kSliceSegDisabled;
          }
          hl_check_ns();
        }
      }
    }
  }
  decor_state.running_decor_provider = false;
}

static void apply_range_result(Array res, SliceTargetState *st)
{
  if (res.size >= 1) {
    Object first = res.items[0];
    if (first.type == kObjectTypeBoolean) {
      if (first.data.boolean == false) {
        st->state = kSliceSegDisabled;
      }
    } else if (first.type == kObjectTypeInteger) {
      Integer row = first.data.integer;
      Integer col = 0;
      if (res.size >= 2) {
        Object second = res.items[1];
        if (second.type == kObjectTypeInteger) {
          col = second.data.integer;
        }
      }
      st->skip_row = (int)row;
      st->skip_col = (int)col;
    }
  }
}

void decor_providers_invoke_range(win_T *wp, int start_row, int start_col, int end_row, int end_col)
{
  decor_state.running_decor_provider = true;
  bool is_slice = buf_is_slice(wp->w_buffer);
  int seg_idx = (is_slice && slice_win_wp == wp)
                ? slice_win_find_or_add_seg(wp->w_buffer, start_row) : -1;

  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state != kDecorProviderActive || p->redraw_range == LUA_NOREF) {
      continue;
    }

    if (!is_slice) {
      if (p->win_skip_row > end_row || (p->win_skip_row == end_row && p->win_skip_col >= end_col)) {
        continue;
      }

      MAXSIZE_TEMP_ARRAY(args, 6);
      ADD_C(args, WINDOW_OBJ(wp->handle));
      ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
      ADD_C(args, INTEGER_OBJ(start_row));
      ADD_C(args, INTEGER_OBJ(start_col));
      ADD_C(args, INTEGER_OBJ(end_row));
      ADD_C(args, INTEGER_OBJ(end_col));
      Array res = ARRAY_DICT_INIT;
      bool status = decor_provider_invoke((int)i, "range", p->redraw_range, args, true, &res, NULL);
      p = &kv_A(decor_providers, i);  // lua call might have reallocated decor_providers

      if (!status) {
        // error: skip rest of this window
        if (p->state != kDecorProviderDisabled) {
          p->state = kDecorProviderWinDisabled;
        }
      } else if (res.size >= 1) {
        Object first = res.items[0];
        if (first.type == kObjectTypeBoolean) {
          if (first.data.boolean == false) {
            p->state = kDecorProviderWinDisabled;
          }
        } else if (first.type == kObjectTypeInteger) {
          Integer row = first.data.integer;
          Integer col = 0;
          if (res.size >= 2) {
            Object second = res.items[1];
            if (second.type == kObjectTypeInteger) {
              col = second.data.integer;
            }
          }
          p->win_skip_row = (int)row;
          p->win_skip_col = (int)col;
        }
      }

      api_free_array(res);
      hl_check_ns();
      continue;
    }

    ptrdiff_t ps_idx = slice_win_find_provider_state(p->ns_id);
    if (ps_idx < 0) {
      continue;
    }

    // 1. Multibuffer-targeted on_range
    SliceTargetState *mb_st = &kv_A(slice_win_providers, (size_t)ps_idx).mbuf_state;
    if (mb_st->state == kSliceSegActive
        && !(mb_st->skip_row > end_row
             || (mb_st->skip_row == end_row && mb_st->skip_col >= end_col))) {
      MAXSIZE_TEMP_ARRAY(args, 6);
      ADD_C(args, WINDOW_OBJ(wp->handle));
      ADD_C(args, BUFFER_OBJ(wp->w_buffer->handle));
      ADD_C(args, INTEGER_OBJ(start_row));
      ADD_C(args, INTEGER_OBJ(start_col));
      ADD_C(args, INTEGER_OBJ(end_row));
      ADD_C(args, INTEGER_OBJ(end_col));
      Array res = ARRAY_DICT_INIT;
      slice_clear_provider_seg();
      bool errored = false;
      bool status = decor_provider_invoke((int)i, "range", p->redraw_range, args, true, &res,
                                          &errored);
      p = &kv_A(decor_providers, i);
      mb_st = &kv_A(slice_win_providers, (size_t)ps_idx).mbuf_state;
      if (!status) {
        if (errored && p->state != kDecorProviderDisabled) {
          p->state = kDecorProviderWinDisabled;
        } else {
          mb_st->state = kSliceSegDisabled;
        }
      } else {
        apply_range_result(res, mb_st);
      }
      api_free_array(res);
      hl_check_ns();
    }

    // 2. Source-buffer-targeted on_range
    p = &kv_A(decor_providers, i);
    if (seg_idx >= 0 && p->state == kDecorProviderActive && p->redraw_range != LUA_NOREF) {
      if (slice_ensure_seg_win_active(wp, i, (size_t)ps_idx, (size_t)seg_idx)) {
        p = &kv_A(decor_providers, i);
        SliceWinSeg seg = kv_A(slice_win_segs, (size_t)seg_idx);
        SliceTargetState *seg_st = &kv_A(kv_A(slice_win_providers, (size_t)ps_idx).seg_states,
                                         (size_t)seg_idx);
        int s_row = seg.full_src_start + (start_row - seg.full_mbuf_start);
        int e_row = s_row + (end_row - start_row);
        if (p->state == kDecorProviderActive && p->redraw_range != LUA_NOREF
            && bufref_valid(&seg.src_ref)
            && !(seg_st->skip_row > e_row
                 || (seg_st->skip_row == e_row && seg_st->skip_col >= end_col))) {
          MAXSIZE_TEMP_ARRAY(args, 6);
          ADD_C(args, WINDOW_OBJ(wp->handle));
          ADD_C(args, BUFFER_OBJ(seg.src_ref.br_buf->handle));
          ADD_C(args, INTEGER_OBJ(s_row));
          ADD_C(args, INTEGER_OBJ(start_col));
          ADD_C(args, INTEGER_OBJ(e_row));
          ADD_C(args, INTEGER_OBJ(end_col));
          Array res = ARRAY_DICT_INIT;
          slice_set_provider_seg(seg.src_ref.br_buf, seg.full_mbuf_start, seg.full_mbuf_end,
                                 seg.full_src_start, seg.full_src_end);
          bool errored = false;
          bool status = decor_provider_invoke((int)i, "range", p->redraw_range, args, true, &res,
                                              &errored);
          slice_clear_provider_seg();
          p = &kv_A(decor_providers, i);
          seg_st = &kv_A(kv_A(slice_win_providers, (size_t)ps_idx).seg_states, (size_t)seg_idx);
          if (!status) {
            if (errored && p->state != kDecorProviderDisabled) {
              p->state = kDecorProviderWinDisabled;
            } else {
              seg_st->state = kSliceSegDisabled;
            }
          } else {
            apply_range_result(res, seg_st);
          }
          api_free_array(res);
          hl_check_ns();
        }
      }
    }
  }
  decor_state.running_decor_provider = false;
}

/// For each provider invoke the 'buf' callback for a given buffer.
///
/// @param      buf       Buffer
/// @param      providers Decoration providers
/// @param[out] err       Provider error
void decor_providers_invoke_buf(buf_T *buf)
{
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state == kDecorProviderActive && p->redraw_buf != LUA_NOREF) {
      MAXSIZE_TEMP_ARRAY(args, 2);
      ADD_C(args, BUFFER_OBJ(buf->handle));
      ADD_C(args, INTEGER_OBJ((int64_t)display_tick));
      decor_provider_invoke((int)i, "buf", p->redraw_buf, args, true, NULL, NULL);
    }
  }
}

/// For each provider invoke the 'end' callback
///
/// @param      providers   Decoration providers
/// @param      displaytick Display tick
/// @param[out] err         Provider error
void decor_providers_invoke_end(void)
{
  slice_win_state_reset(NULL);
  slice_clear_provider_seg();
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->state != kDecorProviderDisabled && p->redraw_end != LUA_NOREF) {
      MAXSIZE_TEMP_ARRAY(args, 1);
      ADD_C(args, INTEGER_OBJ((int)display_tick));
      decor_provider_invoke((int)i, "end", p->redraw_end, args, true, NULL, NULL);
    }
  }
  decor_check_to_be_deleted();
}

/// Mark all cached state of per-namespace highlights as invalid. Revalidate
/// current namespace.
///
/// Expensive! Should on be called by an already throttled validity check
/// like highlight_changed() (throttled to the next redraw or mode change)
void decor_provider_invalidate_hl(void)
{
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    kv_A(decor_providers, i).hl_cached = false;
  }

  if (ns_hl_active) {
    ns_hl_active = -1;
    hl_check_ns();
  }
}

DecorProvider *get_decor_provider(NS ns_id, bool force)
{
  assert(ns_id > 0);
  size_t len = kv_size(decor_providers);
  for (size_t i = 0; i < len; i++) {
    DecorProvider *p = &kv_A(decor_providers, i);
    if (p->ns_id == ns_id) {
      return p;
    }
  }

  if (!force) {
    return NULL;
  }

  DecorProvider *item = &kv_a(decor_providers, len);
  *item = DECORATION_PROVIDER_INIT(ns_id);

  return item;
}

void decor_provider_clear(DecorProvider *p)
{
  if (p == NULL) {
    return;
  }
  NLUA_CLEAR_REF(p->redraw_start);
  NLUA_CLEAR_REF(p->redraw_buf);
  NLUA_CLEAR_REF(p->redraw_win);
  NLUA_CLEAR_REF(p->redraw_line);
  NLUA_CLEAR_REF(p->redraw_range);
  NLUA_CLEAR_REF(p->redraw_end);
  NLUA_CLEAR_REF(p->spell_nav);
  NLUA_CLEAR_REF(p->conceal_line);
  NLUA_CLEAR_REF(p->conceal);
  p->state = kDecorProviderDisabled;
}

void decor_free_all_mem(void)
{
  slice_win_state_reset(NULL);
  kv_destroy(slice_win_segs);
  kv_destroy(slice_win_providers);
  for (size_t i = 0; i < kv_size(decor_providers); i++) {
    decor_provider_clear(&kv_A(decor_providers, i));
  }
  kv_destroy(decor_providers);
}
