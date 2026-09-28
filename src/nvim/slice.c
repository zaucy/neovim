#include <string.h>

#include "nvim/slice.h"
#include "nvim/api/extmark.h"
#include "nvim/api/private/dispatch.h"
#include "nvim/api/private/helpers.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/buffer_updates.h"
#include "nvim/change.h"
#include "nvim/context.h"
#include "nvim/cursor.h"
#include "nvim/drawscreen.h"
#include "nvim/globals.h"
#include "nvim/highlight_group.h"
#include "nvim/memline.h"
#include "nvim/memory.h"
#include "nvim/option.h"
#include "nvim/option_vars.h"
#include "nvim/pos_defs.h"
#include "nvim/statusline.h"
#include "nvim/types_defs.h"
#include "nvim/window.h"

#include "slice.c.generated.h"

static bool in_slice_changed = false;
static bool in_slice_unchanged = false;
static buf_T *in_slice_ml_op = NULL;

/// Find the group containing line `lnum` in slice buffer `buf`.
///
/// @param buf   The buffer
/// @param lnum  1-based line number in `buf`
/// @return Pointer to buf_group_T or NULL if not found
buf_group_T *slice_find_group(const buf_T *buf, linenr_T lnum)
{
  if (!buf_is_slice(buf) || lnum < 1) {
    return NULL;
  }
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, i);
    if (lnum >= g->group_slice_start && lnum <= g->group_slice_end) {
      return g;
    }
  }
  return NULL;
}

/// Find the group corresponding to backing buffer `src_buf` in slice buffer `buf`.
///
/// @param buf      The slice buffer
/// @param src_buf  The backing buffer
/// @return Pointer to buf_group_T or NULL if not found
buf_group_T *slice_find_group_by_buf(const buf_T *buf, const buf_T *src_buf)
{
  if (!buf_is_slice(buf) || src_buf == NULL) {
    return NULL;
  }
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, i);
    if (g->src_buf == src_buf) {
      return g;
    }
  }
  return NULL;
}

/// Find the interval and group containing line `lnum` in slice buffer `buf`.
///
/// @param buf        The buffer
/// @param lnum       1-based line number in `buf`
/// @param group_out  Optional pointer to store the containing buf_group_T
/// @return Pointer to buf_interval_T or NULL if not found
buf_interval_T *slice_find_interval(const buf_T *buf, linenr_T lnum, buf_group_T **group_out)
{
  if (!buf_is_slice(buf) || lnum < 1) {
    return NULL;
  }
  buf_group_T *g = slice_find_group(buf, lnum);
  if (g == NULL) {
    return NULL;
  }
  if (group_out != NULL) {
    *group_out = g;
  }
  for (size_t i = 0; i < kv_size(g->intervals); i++) {
    buf_interval_T *it = &kv_A(g->intervals, i);
    if (lnum >= it->slice_start && lnum <= it->slice_end) {
      return it;
    }
  }
  return NULL;
}

/// Translate line number `lnum` in slice buffer `buf` to the source buffer's line number.
///
/// @param buf   The buffer
/// @param lnum  1-based line number in `buf`
/// @return 1-based source line number, or `lnum` if not in a slice
linenr_T slice_get_source_lnum(const buf_T *buf, linenr_T lnum)
{
  buf_interval_T *it = slice_find_interval(buf, lnum, NULL);
  if (it != NULL) {
    return it->src_start + (lnum - it->slice_start);
  }
  return lnum;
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

/// Sort intervals by `src_start` and merge overlapping/contiguous intervals.
///
/// @param group The buffer group
void slice_normalize_intervals(buf_group_T *group)
{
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

/// Subtract the interval [sub_start, sub_end] from group->intervals.
/// Overlapping portions are removed, trimmed, or split.
///
/// @param group      The buffer group
/// @param sub_start  1-based start line to subtract (inclusive)
/// @param sub_end    1-based end line to subtract (inclusive)
void slice_subtract_interval(buf_group_T *group, linenr_T sub_start, linenr_T sub_end)
{
  if (group == NULL || sub_start > sub_end || kv_size(group->intervals) == 0) {
    return;
  }
  buf_intervals_vec_t remaining;
  kv_init(remaining);

  for (size_t i = 0; i < kv_size(group->intervals); i++) {
    buf_interval_T it = kv_A(group->intervals, i);
    if (sub_end < it.src_start || sub_start > it.src_end) {
      // No overlap: keep as is
      kv_push(remaining, it);
    } else if (sub_start <= it.src_start && sub_end >= it.src_end) {
      // Completely covered: drop
      continue;
    } else if (sub_start <= it.src_start && sub_end < it.src_end) {
      // Overlaps left portion: trim start
      it.src_start = sub_end + 1;
      kv_push(remaining, it);
    } else if (sub_start > it.src_start && sub_end >= it.src_end) {
      // Overlaps right portion: trim end
      it.src_end = sub_start - 1;
      kv_push(remaining, it);
    } else {
      // Sub interval is strictly inside it: split into two intervals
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

static void slice_render_extmarks_for_win(buf_T *buf, int ns_id, int win_width)
{
  Error err = ERROR_INIT;
  nvim_buf_clear_namespace(buf->b_fnum, ns_id, 0, -1, &err);
  dict_set_var(buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_width"),
               INTEGER_OBJ(win_width), false, false, NULL, &err);
  api_clear_error(&err);

  for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, gi);
    if (g->header == NULL || *g->header != NUL) {
      const char *fmt = g->header != NULL ? g->header
                        : (buf->b_p_mbh != NULL && buf->b_p_mbh != empty_string_option
                           ? buf->b_p_mbh : p_mbh);
      if (fmt == NULL || *fmt == NUL) {
        fmt = "%#Title# %f %m%*";
      }

      if (g->src_buf != NULL && bufref_valid(&g->src_bufref) && g->src_buf->b_ml.ml_mfp != NULL) {
        linenr_T first_start = kv_size(g->intervals) > 0 ? kv_A(g->intervals, 0).src_start : 1;
        linenr_T last_end = kv_size(g->intervals) > 0
                            ? kv_A(g->intervals, kv_size(g->intervals) - 1).src_end : 1;
        linenr_T total_lines = g->src_buf->b_ml.ml_line_count;
        bool has_above = first_start > 1;
        bool has_below = last_end < total_lines;
        const char *arrow = has_above ? "↑" : "";

        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_width"),
                     INTEGER_OBJ(win_width), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_arrows"),
                     CSTR_AS_OBJ(arrow), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_direction"),
                     CSTR_AS_OBJ(arrow), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_has_above"),
                     BOOLEAN_OBJ(has_above), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_has_below"),
                     BOOLEAN_OBJ(has_below), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_src_start"),
                     INTEGER_OBJ(first_start), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_src_end"),
                     INTEGER_OBJ(last_end), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_total_lines"),
                     INTEGER_OBJ(total_lines), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_hidden_lines"),
                     INTEGER_OBJ(0), false, false, NULL, &err);
        api_clear_error(&err);

        CtxSwitch aco = { 0 };
        bool switched = false;
        if (curbuf != g->src_buf) {
          ctx_switch(&aco, NULL, NULL, g->src_buf, 0);
          switched = true;
        }
        int saved_curwin_width = curwin->w_width;
        int saved_curwin_view_width = curwin->w_view_width;
        curwin->w_width = win_width;
        curwin->w_view_width = win_width;

        char stl_buf[MAXPATHL * 2];
        stl_hlrec_t *hltab = NULL;
        size_t hltab_len = 0;
        build_stl_str_hl(curwin, (CharBuf){ stl_buf, sizeof(stl_buf) }, (char *)fmt,
                         kOptInvalid, 0, 0, win_width, &hltab, &hltab_len, NULL, NULL);

        curwin->w_width = saved_curwin_width;
        curwin->w_view_width = saved_curwin_view_width;
        if (switched) {
          ctx_restore(&aco);
        }

        size_t len = strlen(stl_buf);
        Arena arena = ARENA_EMPTY;
        Array line_chunks = arena_array(&arena, 8);
        char *p = stl_buf;
        const char *curgroup = "";

        for (stl_hlrec_t *sp = hltab;; sp++) {
          int textlen = (int)(sp && sp->start ? sp->start - p : stl_buf + len - p);
          if (textlen > 0) {
            Array chunk = arena_array(&arena, 2);
            ADD_C(chunk, STRING_OBJ(CBUF_TO_ARENA_STR(&arena, p, (size_t)textlen)));
            ADD_C(chunk, CSTR_AS_OBJ(curgroup != NULL ? curgroup : ""));
            ADD_C(line_chunks, ARRAY_OBJ(chunk));
          }
          if (sp == NULL || sp->start == NULL) {
            break;
          } else if (sp->userhl == 0) {
            curgroup = "";
          } else if (sp->userhl < 0) {
            curgroup = syn_id2name(-sp->userhl);
          } else {
            char ubuf[32];
            snprintf(ubuf, sizeof(ubuf), "User%d", sp->userhl);
            curgroup = arena_strdup(&arena, ubuf);
          }
          p = sp->start;
        }

        if (line_chunks.size == 0) {
          Array chunk = arena_array(&arena, 2);
          ADD_C(chunk, STRING_OBJ(CSTR_TO_ARENA_STR(&arena, "")));
          ADD_C(chunk, CSTR_AS_OBJ("Title"));
          ADD_C(line_chunks, ARRAY_OBJ(chunk));
        }

        Array virt_lines = arena_array(&arena, 1);
        ADD_C(virt_lines, ARRAY_OBJ(line_chunks));

        Dict(set_extmark) ext_opts = KEYDICT_INIT;
        PUT_KEY(ext_opts, set_extmark, virt_lines, virt_lines);
        PUT_KEY(ext_opts, set_extmark, virt_lines_above, true);
        PUT_KEY(ext_opts, set_extmark, virt_lines_leftcol, true);

        if (g->group_slice_start >= 1 && g->group_slice_start <= buf->b_ml.ml_line_count) {
          nvim_buf_set_extmark(buf->b_fnum, ns_id, g->group_slice_start - 1, 0, &ext_opts, &err);
          api_clear_error(&err);
        }
        arena_mem_free(arena_finish(&arena));
      }
    }

    // Dividers between disjoint intervals in the same group
    for (size_t ii = 1; ii < kv_size(g->intervals); ii++) {
      buf_interval_T *prev_it = &kv_A(g->intervals, ii - 1);
      buf_interval_T *it = &kv_A(g->intervals, ii);
      const char *sep_fmt = (buf->b_p_mbs != NULL && buf->b_p_mbs != empty_string_option)
                            ? buf->b_p_mbs
                            : p_mbs;
      if (sep_fmt == NULL || *sep_fmt == NUL) {
        continue;
      }

      if (g->src_buf != NULL && bufref_valid(&g->src_bufref) && g->src_buf->b_ml.ml_mfp != NULL) {
        int64_t hidden_lines = (int64_t)it->src_start - (int64_t)prev_it->src_end - 1;
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_width"),
                     INTEGER_OBJ(win_width), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_arrows"),
                     CSTR_AS_OBJ("↕"), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_direction"),
                     CSTR_AS_OBJ("↕"), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_has_above"),
                     BOOLEAN_OBJ(true), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_has_below"),
                     BOOLEAN_OBJ(true), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_src_start"),
                     INTEGER_OBJ(it->src_start), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_src_end"),
                     INTEGER_OBJ(it->src_end), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_total_lines"),
                     INTEGER_OBJ(g->src_buf->b_ml.ml_line_count), false, false, NULL, &err);
        dict_set_var(g->src_buf->b_vars, STATIC_CSTR_AS_STRING("mbuf_hidden_lines"),
                     INTEGER_OBJ(hidden_lines > 0 ? hidden_lines : 0), false, false, NULL, &err);
        api_clear_error(&err);
      }

      char sep_buf[MAXPATHL * 2];
      stl_hlrec_t *hltab_sep = NULL;
      size_t hltab_sep_len = 0;

      CtxSwitch aco = { 0 };
      bool switched = false;
      if (g->src_buf != NULL && bufref_valid(&g->src_bufref) && g->src_buf->b_ml.ml_mfp != NULL) {
        if (curbuf != g->src_buf) {
          ctx_switch(&aco, NULL, NULL, g->src_buf, 0);
          switched = true;
        }
      }
      int saved_curwin_width = curwin->w_width;
      int saved_curwin_view_width = curwin->w_view_width;
      curwin->w_width = win_width;
      curwin->w_view_width = win_width;

      build_stl_str_hl(curwin, (CharBuf){ sep_buf, sizeof(sep_buf) }, (char *)sep_fmt,
                       kOptInvalid, 0, 0, win_width, &hltab_sep, &hltab_sep_len, NULL, NULL);

      curwin->w_width = saved_curwin_width;
      curwin->w_view_width = saved_curwin_view_width;
      if (switched) {
        ctx_restore(&aco);
      }

      size_t sep_len = strlen(sep_buf);
      if (sep_len == 0) {
        continue;
      }

      Arena arena_div = ARENA_EMPTY;
      Array div_chunks = arena_array(&arena_div, 8);
      char *p = sep_buf;
      const char *curgroup = "";

      for (stl_hlrec_t *sp = hltab_sep;; sp++) {
        int textlen = (int)(sp && sp->start ? sp->start - p : sep_buf + sep_len - p);
        if (textlen > 0) {
          Array chunk = arena_array(&arena_div, 2);
          ADD_C(chunk, STRING_OBJ(CBUF_TO_ARENA_STR(&arena_div, p, (size_t)textlen)));
          ADD_C(chunk, CSTR_AS_OBJ(curgroup != NULL ? curgroup : ""));
          ADD_C(div_chunks, ARRAY_OBJ(chunk));
        }
        if (sp == NULL || sp->start == NULL) {
          break;
        } else if (sp->userhl == 0) {
          curgroup = "";
        } else if (sp->userhl < 0) {
          curgroup = syn_id2name(-sp->userhl);
        } else {
          char ubuf[32];
          snprintf(ubuf, sizeof(ubuf), "User%d", sp->userhl);
          curgroup = arena_strdup(&arena_div, ubuf);
        }
        p = sp->start;
      }

      if (div_chunks.size > 0) {
        Array div_virt_lines = arena_array(&arena_div, 1);
        ADD_C(div_virt_lines, ARRAY_OBJ(div_chunks));

        Dict(set_extmark) div_opts = KEYDICT_INIT;
        PUT_KEY(div_opts, set_extmark, virt_lines, div_virt_lines);
        PUT_KEY(div_opts, set_extmark, virt_lines_above, true);
        PUT_KEY(div_opts, set_extmark, virt_lines_leftcol, true);

        if (it->slice_start >= 1 && it->slice_start <= buf->b_ml.ml_line_count) {
          nvim_buf_set_extmark(buf->b_fnum, ns_id, it->slice_start - 1, 0, &div_opts, &err);
          api_clear_error(&err);
        }
      }
      arena_mem_free(arena_finish(&arena_div));
    }
  }
}

/// Update virtual line headers and dividers for slice buffer `buf`.
///
/// @param buf The slice buffer
void slice_update_headers(buf_T *buf)
{
  slice_update_headers_win(buf, NULL);
}

/// Update virtual line headers and dividers for slice buffer `buf` using `target_win` for width.
///
/// @param buf The slice buffer
/// @param target_win Specific window displaying the slice buffer, or NULL for all windows
void slice_update_headers_win(buf_T *buf, win_T *target_win)
{
  static bool updating_headers = false;
  if (exiting || updating_headers || !buf_is_slice(buf)) {
    return;
  }
  updating_headers = true;

  if (buf->b_slices->header_ns_id == 0) {
    buf->b_slices->header_ns_id =
      (int)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.mbuf_headers"));
  }
  int base_ns_id = buf->b_slices->header_ns_id;

  if (target_win != NULL && (target_win->w_buffer != buf || is_ctx_win(target_win))) {
    target_win = NULL;
  }

  // Collect all active, non-context windows currently displaying buf.
  typedef kvec_t(win_T *) win_vec_t;
  win_vec_t active_windows;
  kv_init(active_windows);
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer == buf && !is_ctx_win(wp)) {
      kv_push(active_windows, wp);
    }
  }
  size_t n_wins = kv_size(active_windows);

  if (n_wins <= 1) {
    // 0 or 1 window: use unscoped base namespace.
    // 1. Clean up any window-specific namespaces.
    for (size_t i = 0; i < kv_size(buf->b_slices->win_namespaces); i++) {
      buf_win_ns_T *wns = &kv_A(buf->b_slices->win_namespaces, i);
      if (wns->ns_id != 0 && wns->ns_id != base_ns_id) {
        Error err = ERROR_INIT;
        nvim_buf_clear_namespace(buf->b_fnum, wns->ns_id, 0, -1, &err);
        api_clear_error(&err);
        set_del(uint32_t, &namespace_localscope, (uint32_t)wns->ns_id);
      }
    }
    kv_size(buf->b_slices->win_namespaces) = 0;

    // 2. Ensure base namespace is unscoped.
    set_del(uint32_t, &namespace_localscope, (uint32_t)base_ns_id);
    if (n_wins == 1) {
      win_T *w0 = kv_A(active_windows, 0);
      set_del(uint32_t, &w0->w_ns_set, (uint32_t)base_ns_id);
      int win_width = w0->w_width > 0 ? w0->w_width : w0->w_view_width;
      if (win_width <= 0) {
        win_width = Columns > 0 ? Columns : 80;
      }
      slice_render_extmarks_for_win(buf, base_ns_id, win_width);
      buf_win_ns_T entry = {
        .win_handle = w0->handle,
        .ns_id = base_ns_id,
        .width = win_width,
      };
      kv_push(buf->b_slices->win_namespaces, entry);
    } else {
      int win_width = Columns > 0 ? Columns : 80;
      slice_render_extmarks_for_win(buf, base_ns_id, win_width);
    }
    kv_destroy(active_windows);
    redraw_buf_later(buf, UPD_NOT_VALID);
    updating_headers = false;
    return;
  }

  // 2 or more windows: window-scoped namespaces.
  // 1. Clean up namespaces for any windows no longer active.
  for (size_t i = 0; i < kv_size(buf->b_slices->win_namespaces); i++) {
    buf_win_ns_T *wns = &kv_A(buf->b_slices->win_namespaces, i);
    bool still_active = false;
    for (size_t j = 0; j < n_wins; j++) {
      if (kv_A(active_windows, j)->handle == wns->win_handle) {
        still_active = true;
        break;
      }
    }
    if (!still_active) {
      if (wns->ns_id != 0 && wns->ns_id != base_ns_id) {
        Error err = ERROR_INIT;
        nvim_buf_clear_namespace(buf->b_fnum, wns->ns_id, 0, -1, &err);
        api_clear_error(&err);
        set_del(uint32_t, &namespace_localscope, (uint32_t)wns->ns_id);
        win_T *old_w = find_window_by_handle(wns->win_handle, &err);
        if (old_w != NULL) {
          set_del(uint32_t, &old_w->w_ns_set, (uint32_t)wns->ns_id);
        }
        api_clear_error(&err);
      }
    }
  }

  // Determine which window gets base_ns_id:
  // Prefer the active window that already owned base_ns_id.
  // Otherwise, use active_windows[0].
  win_T *base_win = NULL;
  for (size_t i = 0; i < n_wins; i++) {
    win_T *w = kv_A(active_windows, i);
    for (size_t j = 0; j < kv_size(buf->b_slices->win_namespaces); j++) {
      buf_win_ns_T *prev_entry = &kv_A(buf->b_slices->win_namespaces, j);
      if (prev_entry->win_handle == w->handle && prev_entry->ns_id == base_ns_id) {
        base_win = w;
        break;
      }
    }
    if (base_win != NULL) {
      break;
    }
  }
  if (base_win == NULL) {
    base_win = kv_A(active_windows, 0);
  }

  // Temporary list to build the new win_namespaces vector
  buf_win_ns_vec_t new_win_namespaces;
  kv_init(new_win_namespaces);

  for (size_t i = 0; i < n_wins; i++) {
    win_T *w = kv_A(active_windows, i);
    int win_ns = 0;
    int prev_width = -1;

    // Check if this window already had an allocated namespace
    for (size_t j = 0; j < kv_size(buf->b_slices->win_namespaces); j++) {
      buf_win_ns_T *prev_entry = &kv_A(buf->b_slices->win_namespaces, j);
      if (prev_entry->win_handle == w->handle) {
        win_ns = prev_entry->ns_id;
        prev_width = prev_entry->width;
        break;
      }
    }

    if (w == base_win) {
      if (win_ns != 0 && win_ns != base_ns_id) {
        // Window was promoted to primary window, clean up previous namespace
        Error err = ERROR_INIT;
        nvim_buf_clear_namespace(buf->b_fnum, win_ns, 0, -1, &err);
        api_clear_error(&err);
        set_del(uint32_t, &namespace_localscope, (uint32_t)win_ns);
        prev_width = -1;
      }
      win_ns = base_ns_id;
    } else {
      if (win_ns == 0 || win_ns == base_ns_id) {
        char ns_name[64];
        snprintf(ns_name, sizeof(ns_name), "nvim.mbuf_headers.w%d", w->handle);
        win_ns = (int)nvim_create_namespace(cstr_as_string(ns_name));
        prev_width = -1;
      }
    }

    // Scope win_ns to w
    set_put(uint32_t, &w->w_ns_set, (uint32_t)win_ns);
    set_put(uint32_t, &namespace_localscope, (uint32_t)win_ns);

    // Ensure all other windows do not have win_ns in w_ns_set
    for (size_t j = 0; j < n_wins; j++) {
      if (j != i) {
        set_del(uint32_t, &kv_A(active_windows, j)->w_ns_set, (uint32_t)win_ns);
      }
    }

    int win_width = w->w_width > 0 ? w->w_width : w->w_view_width;
    if (win_width <= 0) {
      win_width = Columns > 0 ? Columns : 80;
    }

    if (target_win == NULL || target_win == w || prev_width != win_width) {
      slice_render_extmarks_for_win(buf, win_ns, win_width);
    }

    buf_win_ns_T entry = {
      .win_handle = w->handle,
      .ns_id = win_ns,
      .width = win_width,
    };
    kv_push(new_win_namespaces, entry);
  }

  kv_destroy(buf->b_slices->win_namespaces);
  buf->b_slices->win_namespaces = new_win_namespaces;
  kv_destroy(active_windows);

  redraw_buf_later(buf, UPD_NOT_VALID);
  updating_headers = false;
}

/// Reindex slice ranges and recalculate line count.
///
/// @param buf The slice buffer
void slice_reindex(buf_T *buf)
{
  if (!buf_is_slice(buf)) {
    return;
  }
  linenr_T cur_line = 1;
  size_t write_group_idx = 0;
  for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
    buf_group_T g = kv_A(buf->b_slices->groups, gi);
    size_t write_int_idx = 0;
    linenr_T g_start = cur_line;
    linenr_T g_end = cur_line;

    for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
      buf_interval_T it = kv_A(g.intervals, ii);
      if (g.src_buf != NULL && bufref_valid(&g.src_bufref) && g.src_buf->b_ml.ml_mfp != NULL) {
        if (it.src_end > g.src_buf->b_ml.ml_line_count) {
          it.src_end = g.src_buf->b_ml.ml_line_count;
        }
      }
      if (it.src_end >= it.src_start) {
        linenr_T count = it.src_end - it.src_start + 1;
        it.slice_start = cur_line;
        it.slice_end = cur_line + count - 1;
        g_end = it.slice_end;
        cur_line += count;
        kv_A(g.intervals, write_int_idx++) = it;
      }
    }
    kv_size(g.intervals) = write_int_idx;

    if (write_int_idx > 0) {
      g.group_slice_start = g_start;
      g.group_slice_end = g_end;
      kv_A(buf->b_slices->groups, write_group_idx++) = g;
    } else {
      xfree(g.header);
      kv_destroy(g.intervals);
    }
  }
  kv_size(buf->b_slices->groups) = write_group_idx;

  if (write_group_idx == 0) {
    slice_clear(buf);
    set_option_direct_for(kOptBuftype, STATIC_CSTR_AS_OBJ(""), OPT_LOCAL, 0,
                          kOptScopeBuf, buf);
  } else {
    buf->b_ml.ml_line_count = cur_line > 1 ? (cur_line - 1) : 1;
    buf->b_ml.ml_flags &= ~ML_EMPTY;
    slice_update_headers(buf);
  }

  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer == buf) {
      wp->w_nrwidth_line_count = 0;
      check_cursor(wp);
    }
  }
}

/// Clear slices and deallocate slice table.
///
/// @param buf The buffer
void slice_clear(buf_T *buf)
{
  if (buf == NULL || buf->b_slices == NULL) {
    return;
  }
  if (buf->b_slices->header_ns_id != 0) {
    Error err = ERROR_INIT;
    nvim_buf_clear_namespace(buf->b_fnum, buf->b_slices->header_ns_id, 0, -1, &err);
    api_clear_error(&err);
    set_del(uint32_t, &namespace_localscope, (uint32_t)buf->b_slices->header_ns_id);
  }
  for (size_t i = 0; i < kv_size(buf->b_slices->win_namespaces); i++) {
    buf_win_ns_T *wns = &kv_A(buf->b_slices->win_namespaces, i);
    if (wns->ns_id != 0 && wns->ns_id != buf->b_slices->header_ns_id) {
      Error err = ERROR_INIT;
      nvim_buf_clear_namespace(buf->b_fnum, wns->ns_id, 0, -1, &err);
      api_clear_error(&err);
      set_del(uint32_t, &namespace_localscope, (uint32_t)wns->ns_id);
    }
  }
  kv_destroy(buf->b_slices->win_namespaces);
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, i);
    xfree(g->header);
    kv_destroy(g->intervals);
  }
  kv_destroy(buf->b_slices->groups);
  xfree(buf->b_slices);
  buf->b_slices = NULL;
  buf->b_ml.ml_line_count = 1;
  buf->b_ml.ml_flags |= ML_EMPTY;
  buf->b_ml.ml_line_lnum = 0;
  buf->b_ml.ml_line_ptr = NULL;
}

/// Delegate line retrieval for slice buffer `buf` to the source buffer's memline.
char *slice_ml_get_buf(buf_T *buf, linenr_T lnum, bool will_change)
{
  lnum = MAX(lnum, 1);
  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, lnum, &g);
  if (it != NULL && g != NULL && g->src_buf != NULL && bufref_valid(&g->src_bufref)
      && g->src_buf->b_ml.ml_mfp != NULL) {
    linenr_T src_lnum = it->src_start + (lnum - it->slice_start);
    if (src_lnum >= 1 && src_lnum <= g->src_buf->b_ml.ml_line_count) {
      char *line = will_change ? ml_get_buf_mut(g->src_buf, src_lnum)
                               : ml_get_buf(g->src_buf, src_lnum);
      buf->b_ml.ml_line_textlen = g->src_buf->b_ml.ml_line_textlen;
      buf->b_ml.ml_line_lnum = lnum;
      buf->b_ml.ml_line_ptr = line;
      if (will_change) {
        if (!bt_dontwrite(g->src_buf)) {
          g->src_buf->b_changed = true;
          buf->b_changed = true;
        }
      }
      return line;
    }
  }
  buf->b_ml.ml_line_textlen = 1;
  buf->b_ml.ml_line_ptr = "";
  return "";
}

/// Delegate in-place line replacement for slice buffer `buf`.
int slice_ml_replace_buf_len(buf_T *buf, linenr_T lnum, char *line_arg, size_t len_arg,
                             bool copy, bool noalloc)
{
  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, lnum, &g);
  if (it != NULL && g != NULL && g->src_buf != NULL && bufref_valid(&g->src_bufref)
      && g->src_buf->b_ml.ml_mfp != NULL) {
    linenr_T src_lnum = it->src_start + (lnum - it->slice_start);
    if (src_lnum < 1 || src_lnum > g->src_buf->b_ml.ml_line_count) {
      return FAIL;
    }
    ml_flush_line(g->src_buf, false);
    in_slice_ml_op = buf;
    int res = ml_replace_buf_len(g->src_buf, src_lnum, line_arg, len_arg, copy, noalloc);
    if (res == OK) {
      ml_flush_line(g->src_buf, false);
      if (!bt_dontwrite(g->src_buf)) {
        g->src_buf->b_changed = true;
        buf->b_changed = true;
      }
      buf->b_ml.ml_line_textlen = g->src_buf->b_ml.ml_line_textlen;
      buf->b_ml.ml_line_lnum = lnum;
      slice_update_headers(buf);

      changed_lines(g->src_buf, src_lnum, 0, src_lnum + 1, 0, true);
      redraw_buf_later(g->src_buf, UPD_NOT_VALID);
    }
    in_slice_ml_op = NULL;
    return res;
  }
  return FAIL;
}

/// Delegate line append for slice buffer `buf`.
int slice_ml_append_buf(buf_T *buf, linenr_T lnum, char *line, colnr_T len, bool newfile)
{
  buf_group_T *g = NULL;
  buf_interval_T *it = NULL;
  if (lnum == 0 && kv_size(buf->b_slices->groups) > 0
      && kv_size(kv_A(buf->b_slices->groups, 0).intervals) > 0) {
    g = &kv_A(buf->b_slices->groups, 0);
    it = &kv_A(g->intervals, 0);
  } else {
    it = slice_find_interval(buf, lnum, &g);
  }
  if (it != NULL && g != NULL && g->src_buf != NULL && bufref_valid(&g->src_bufref)
      && g->src_buf->b_ml.ml_mfp != NULL) {
    linenr_T src_lnum = (lnum == 0)
                        ? (it->src_start - 1)
                        : (it->src_start + (lnum - it->slice_start));
    if (src_lnum < 0 || src_lnum > g->src_buf->b_ml.ml_line_count) {
      return FAIL;
    }
    if ((g->src_buf->b_ml.ml_flags & ML_EMPTY) && src_lnum == 0) {
      ml_flush_line(g->src_buf, false);
      in_slice_ml_op = buf;
      size_t line_len = (len > 0) ? (size_t)(len - 1) : strlen(line);
      int res = ml_replace_buf_len(g->src_buf, 1, line, line_len, true, false);
      if (res == OK) {
        ml_flush_line(g->src_buf, false);
        g->src_buf->b_ml.ml_flags &= ~ML_EMPTY;
        if (!bt_dontwrite(g->src_buf)) {
          g->src_buf->b_changed = true;
          buf->b_changed = true;
        }
        slice_reindex(buf);
        changed_lines(g->src_buf, 1, 0, 2, 0, true);
        redraw_buf_later(g->src_buf, UPD_NOT_VALID);
      }
      in_slice_ml_op = NULL;
      return res;
    }
    ml_flush_line(g->src_buf, false);
    in_slice_ml_op = buf;
    int res = ml_append_buf(g->src_buf, src_lnum, line, len, false);
    if (res == OK) {
      ml_flush_line(g->src_buf, false);
      it->src_end++;
      it->slice_end++;
      for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
        buf_group_T *other_g = &kv_A(buf->b_slices->groups, gi);
        if (other_g->src_buf == g->src_buf) {
          for (size_t ii = 0; ii < kv_size(other_g->intervals); ii++) {
            buf_interval_T *other = &kv_A(other_g->intervals, ii);
            if (other != it) {
              if (other->src_start > src_lnum) {
                other->src_start++;
                other->src_end++;
              } else if (other->src_end >= src_lnum) {
                other->src_end++;
              }
            }
          }
        }
      }
      if (!bt_dontwrite(g->src_buf)) {
        g->src_buf->b_changed = true;
        buf->b_changed = true;
      }
      slice_reindex(buf);

      changed_lines(g->src_buf, src_lnum + 1, 0, src_lnum + 1, 1, true);
      redraw_buf_later(g->src_buf, UPD_NOT_VALID);
    }
    in_slice_ml_op = NULL;
    return res;
  }
  return FAIL;
}

/// Delegate line deletion for slice buffer `buf`.
int slice_ml_delete_int(buf_T *buf, linenr_T lnum, int flags)
{
  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, lnum, &g);
  if (it != NULL && g != NULL && g->src_buf != NULL && bufref_valid(&g->src_bufref)
      && g->src_buf->b_ml.ml_mfp != NULL) {
    linenr_T src_lnum = it->src_start + (lnum - it->slice_start);
    if (src_lnum < 1 || src_lnum > g->src_buf->b_ml.ml_line_count) {
      return FAIL;
    }
    ml_flush_line(g->src_buf, false);
    in_slice_ml_op = buf;
    linenr_T prev_line_count = g->src_buf->b_ml.ml_line_count;
    int res = ml_delete_int(g->src_buf, src_lnum, flags);
    if (res == OK) {
      ml_flush_line(g->src_buf, false);
      if (g->src_buf->b_ml.ml_line_count < prev_line_count) {
        it->src_end--;
        it->slice_end--;
        for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
          buf_group_T *other_g = &kv_A(buf->b_slices->groups, gi);
          if (other_g->src_buf == g->src_buf) {
            for (size_t ii = 0; ii < kv_size(other_g->intervals); ii++) {
              buf_interval_T *other = &kv_A(other_g->intervals, ii);
              if (other != it) {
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
      }
      if (!bt_dontwrite(g->src_buf)) {
        g->src_buf->b_changed = true;
        buf->b_changed = true;
      }
      slice_reindex(buf);

      changed_lines(g->src_buf, src_lnum, 0, src_lnum + 1,
                    (g->src_buf->b_ml.ml_line_count < prev_line_count) ? -1 : 0, true);
      redraw_buf_later(g->src_buf, UPD_NOT_VALID);
    }
    in_slice_ml_op = NULL;
    return res;
  }
  return FAIL;
}


/// If slice buffer has no filetype set, and all backing buffers share the same non-empty
/// filetype, inherit filetype and syntax.
void slice_inherit_filetype(buf_T *buf)
{
  if (!buf_is_slice(buf) || buf->b_p_ft == NULL) {
    return;
  }
  const char *common_ft = NULL;
  for (size_t i = 0; i < kv_size(buf->b_slices->groups); i++) {
    buf_group_T *cg = &kv_A(buf->b_slices->groups, i);
    if (cg->src_buf == NULL || !bufref_valid(&cg->src_bufref)) {
      continue;
    }
    // Skip scratch / prompt buffers that don't have a filetype
    if (bt_dontwrite(cg->src_buf)
        && (cg->src_buf->b_p_ft == NULL || cg->src_buf->b_p_ft[0] == NUL)) {
      continue;
    }
    if (cg->src_buf->b_p_ft != NULL && cg->src_buf->b_p_ft[0] != NUL) {
      if (common_ft == NULL) {
        common_ft = cg->src_buf->b_p_ft;
      } else if (strcmp(common_ft, cg->src_buf->b_p_ft) != 0) {
        return;
      }
    } else {
      return;
    }
  }
  if (common_ft != NULL && *common_ft != NUL) {
    if (buf->b_p_ft != NULL && strcmp(buf->b_p_ft, common_ft) == 0) {
      return;
    }
    CtxSwitch aco = { 0 };
    bool switched = false;
    if (buf != curbuf) {
      ctx_switch(&aco, NULL, NULL, buf, 0);
      switched = true;
    }
    set_option_value(kOptFiletype, CSTR_AS_OBJ(common_ft), OPT_LOCAL, true, NULL);
    set_option_value(kOptSyntax, CSTR_AS_OBJ(common_ft), OPT_LOCAL, true, NULL);
    if (switched) {
      ctx_restore(&aco);
    }
  }
}

/// Adjust a slice interval [it->src_start, it->src_end] when a change occurs in the source buffer.
///
/// @param it     The interval to adjust
/// @param lnum   1-based first line with change
/// @param lnume  1-based line below last changed line (prior to change)
/// @param xtra   Number of extra lines (positive for insertion, negative for deletion)
static void slice_adjust_interval(buf_interval_T *it, linenr_T lnum, linenr_T lnume, linenr_T xtra)
{
  linenr_T del_start = lnum;
  linenr_T del_end = lnume - 1;
  linenr_T num_deleted = (lnume > lnum) ? (lnume - lnum) : 0;
  linenr_T num_added = num_deleted + xtra;

  if (num_deleted == 0) {
    if (lnum <= it->src_start) {
      it->src_start += num_added;
      it->src_end += num_added;
    } else if (lnum <= it->src_end + 1) {
      it->src_end += num_added;
    }
  } else {
    if (del_start > it->src_end) {
      // Entirely below interval: unaffected
    } else if (del_end < it->src_start) {
      // Entirely above interval: shift by xtra
      it->src_start += xtra;
      it->src_end += xtra;
    } else if (del_start <= it->src_start && del_end >= it->src_end) {
      // Deletion completely covers interval
      it->src_end = it->src_start - 1;
    } else if (del_start <= it->src_start && del_end < it->src_end) {
      // Overlaps start of interval
      it->src_start = del_start + num_added;
      it->src_end += xtra;
    } else if (del_start > it->src_start && del_end >= it->src_end) {
      // Overlaps end of interval
      it->src_end = del_start - 1;
    } else {
      // Strictly inside interval
      it->src_end += xtra;
    }
  }

  if (it->src_start < 1) {
    it->src_start = 1;
  }
}

/// Called when lines are added, removed, or modified in source buffer `src_buf`.
/// Shifts slice intervals in all referencing slice buffers and triggers redraw.
///
/// @param src_buf  The source buffer that changed
/// @param lnum     1-based first line with change
/// @param lnume    1-based line below last changed line (prior to change)
/// @param xtra     Number of extra lines (positive for insertion, negative for deletion)
void slice_on_source_lines_changed(buf_T *src_buf, linenr_T lnum, linenr_T lnume, linenr_T xtra)
{
  if (src_buf == NULL) {
    return;
  }

  FOR_ALL_BUFFERS(sbuf) {
    if (sbuf != src_buf && buf_is_slice(sbuf) && slice_has_source(sbuf, src_buf)) {
      if (sbuf == in_slice_ml_op) {
        continue;
      }
      if (xtra != 0) {
        for (size_t gi = 0; gi < kv_size(sbuf->b_slices->groups); gi++) {
          buf_group_T *g = &kv_A(sbuf->b_slices->groups, gi);
          if (g->src_buf == src_buf) {
            for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
              buf_interval_T *it = &kv_A(g->intervals, ii);
              slice_adjust_interval(it, lnum, lnume, xtra);
            }
          }
        }
        slice_reindex(sbuf);
        buf_inc_changedtick(sbuf);
        buf_updates_changedtick(sbuf);
      }
      slice_update_headers(sbuf);
      redraw_buf_later(sbuf, UPD_NOT_VALID);
    }
  }
}

/// Called when buffer `src_buf` becomes modified (`changed_internal`).
/// Propagates modified status to referencing slice buffers.
void slice_on_source_changed(buf_T *src_buf)
{
  if (in_slice_changed || src_buf == NULL) {
    return;
  }
  in_slice_changed = true;

  if (buf_is_slice(src_buf)) {
    bool any_dirty = false;
    for (size_t i = 0; i < kv_size(src_buf->b_slices->groups); i++) {
      buf_T *sb = kv_A(src_buf->b_slices->groups, i).src_buf;
      if (sb != NULL && !bt_dontwrite(sb)) {
        if (sb->b_changed) {
          any_dirty = true;
        }
      }
    }
    if (!any_dirty) {
      unchanged(src_buf, false, false);
      in_slice_changed = false;
      return;
    }
  }

  if (!bt_dontwrite(src_buf)) {
    FOR_ALL_BUFFERS(sbuf) {
      if (sbuf != src_buf && buf_is_slice(sbuf) && slice_has_source(sbuf, src_buf)) {
        if (!sbuf->b_changed) {
          changed_internal(sbuf);
        }
        slice_update_headers(sbuf);
        redraw_buf_later(sbuf, UPD_NOT_VALID);
      }
    }
  }

  in_slice_changed = false;
}

/// Called when buffer `src_buf` becomes clean (`unchanged`).
/// Propagates clean status to referencing slice buffers if all their source buffers are clean.
void slice_on_source_unchanged(buf_T *src_buf)
{
  if (in_slice_unchanged || src_buf == NULL) {
    return;
  }
  in_slice_unchanged = true;

  FOR_ALL_BUFFERS(sbuf) {
    if (sbuf != src_buf && buf_is_slice(sbuf) && slice_has_source(sbuf, src_buf)) {
      bool any_dirty = false;
      for (size_t i = 0; i < kv_size(sbuf->b_slices->groups); i++) {
        buf_T *sb = kv_A(sbuf->b_slices->groups, i).src_buf;
        if (sb != NULL && !bt_dontwrite(sb) && sb->b_changed) {
          any_dirty = true;
          break;
        }
      }
      if (!any_dirty && sbuf->b_changed) {
        unchanged(sbuf, false, false);
      }
      slice_update_headers(sbuf);
      redraw_buf_later(sbuf, UPD_NOT_VALID);
    }
  }

  in_slice_unchanged = false;
}

/// Maps a 0-indexed row in slice buffer `buf` to its source buffer and source 0-indexed row.
///
/// @param[in]  buf          Slice buffer
/// @param[in]  row          0-indexed row in `buf`
/// @param[out] src_buf_out  Source buffer pointer
/// @param[out] src_row_out  0-indexed row in source buffer
/// @return true if row is in a valid slice, false otherwise
bool slice_get_source_row(const buf_T *buf, int row, buf_T **src_buf_out, int *src_row_out)
{
  if (!buf_is_slice(buf) || row < 0) {
    return false;
  }
  linenr_T lnum = (linenr_T)(row + 1);
  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, lnum, &g);
  if (it == NULL || g == NULL || g->src_buf == NULL || !bufref_valid(&g->src_bufref)) {
    return false;
  }
  if (src_buf_out != NULL) {
    *src_buf_out = g->src_buf;
  }
  if (src_row_out != NULL) {
    *src_row_out = (int)(it->src_start + (lnum - it->slice_start) - 1);
  }
  return true;
}

/// Maps a 0-indexed row in `src_buf` to its 0-indexed row in slice buffer `buf` (if visible).
///
/// @param buf      Slice buffer
/// @param src_buf  Source buffer
/// @param src_row  0-indexed row in `src_buf`
/// @return 0-indexed row in `buf`, or -1 if not in any slice in `buf`
int slice_src_row_to_mbuf_row(const buf_T *buf, const buf_T *src_buf, int src_row)
{
  if (!buf_is_slice(buf) || src_buf == NULL || src_row < 0) {
    return -1;
  }
  linenr_T src_lnum = (linenr_T)(src_row + 1);
  for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
    buf_group_T *g = &kv_A(buf->b_slices->groups, gi);
    if (g->src_buf == src_buf) {
      for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
        buf_interval_T *it = &kv_A(g->intervals, ii);
        if (src_lnum >= it->src_start && src_lnum <= it->src_end) {
          return (int)(it->slice_start + (src_lnum - it->src_start) - 1);
        }
      }
    }
  }
  return -1;
}
