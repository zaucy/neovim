// Some of this code was adapted from 'if_py_both.h' from the original
// vim source

#include <lauxlib.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "klib/kvec.h"
#include "lua.h"
#include "nvim/api/buffer.h"
#include "nvim/api/keysets_defs.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/dispatch.h"
#include "nvim/api/private/helpers.h"
#include "nvim/api/private/validate.h"
#include "nvim/api/vim.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/autocmd_defs.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/buffer_updates.h"
#include "nvim/change.h"
#include "nvim/context.h"
#include "nvim/cursor.h"
#include "nvim/drawscreen.h"
#include "nvim/ex_cmds.h"
#include "nvim/extmark.h"
#include "nvim/extmark_defs.h"
#include "nvim/globals.h"
#include "nvim/lua/executor.h"
#include "nvim/mapping.h"
#include "nvim/mark.h"
#include "nvim/mark_defs.h"
#include "nvim/marktree_defs.h"
#include "nvim/memline.h"
#include "nvim/memline_defs.h"
#include "nvim/memory.h"
#include "nvim/memory_defs.h"
#include "nvim/move.h"
#include "nvim/ops.h"
#include "nvim/option.h"
#include "nvim/option_vars.h"
#include "nvim/path.h"
#include "nvim/pos_defs.h"
#include "nvim/slice.h"
#include "nvim/state_defs.h"
#include "nvim/strings.h"
#include "nvim/types_defs.h"
#include "nvim/undo.h"
#include "nvim/undo_defs.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"

#include "api/buffer.c.generated.h"

/// Ensures that a buffer is loaded.
buf_T *api_buf_ensure_loaded(Buffer buf, Error *err)
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return NULL;
  }

  if (b->b_ml.ml_mfp == NULL && !buf_ensure_loaded(b)) {
    api_set_error(err, kErrorTypeException, "Failed to load buffer");
    return NULL;
  }

  return b;
}

/// @brief <pre>help
/// For more information on buffers, see |buffers|.
///
/// Unloaded Buffers: ~
///
/// Buffers may be unloaded by the |:bunload| command or the buffer's
/// 'bufhidden' option. When a buffer is unloaded its file contents are freed
/// from memory and vim cannot operate on the buffer lines until it is reloaded
/// (usually by opening the buffer again in a new window). API methods such as
/// |nvim_buf_get_lines()| and |nvim_buf_line_count()| will be affected.
///
/// You can use |nvim_buf_is_loaded()| or |nvim_buf_line_count()| to check
/// whether a buffer is loaded.
/// </pre>

/// Returns the number of lines in the given buffer.
///
/// @param buf   Buffer id, or 0 for current buffer
/// @param[out] err Error details, if any
/// @return Line count, or 0 for unloaded buffer. |api-buffer|
Integer nvim_buf_line_count(Buffer buf, Error *err)
  FUNC_API_SINCE(1)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return 0;
  }

  // return sentinel value if the buffer isn't loaded
  if (b->b_ml.ml_mfp == NULL) {
    return 0;
  }

  return b->b_ml.ml_line_count;
}

/// Activates |api-buffer-updates| events on a channel, or as Lua callbacks.
///
/// Example (Lua): capture buffer updates in a global `events` variable
/// (use "vim.print(events)" to see its contents):
///
/// ```lua
/// events = {}
/// vim.api.nvim_buf_attach(0, false, {
///   on_lines = function(...)
///     table.insert(events, {...})
///   end,
/// })
/// ```
///
/// @see |nvim_buf_detach()|
/// @see |api-buffer-updates-lua|
///
/// @param channel_id
/// @param buf Buffer id, or 0 for current buffer
/// @param send_buffer True if the initial notification should contain the
///        whole buffer: first notification will be `nvim_buf_lines_event`.
///        Else the first notification will be `nvim_buf_changedtick_event`.
///        Not for Lua callbacks.
/// @param  opts  Optional parameters.
///             - on_bytes: Called on granular changes (compared to on_lines). Not called on buffer
///               reload (`:checktime`, `:edit`, …), see `on_reload`. Returning [lua-truthy] deletes
///               the callback. Args:
///               - the string "bytes"
///               - buffer id
///               - b:changedtick
///               - start row of the changed text (zero-indexed)
///               - start column of the changed text
///               - byte offset of the changed text (from the start of
///                   the buffer)
///               - old end row of the changed text (offset from start row)
///               - old end column of the changed text
///                 (if old end row = 0, offset from start column)
///               - old end byte length of the changed text
///               - new end row of the changed text (offset from start row)
///               - new end column of the changed text
///                 (if new end row = 0, offset from start column)
///               - new end byte length of the changed text
///             - on_changedtick: Called on [changetick] increment without text change. Args:
///               - the string "changedtick"
///               - buffer id
///               - b:changedtick
///             - on_detach: Called on detach, or when the buffer is unloaded or deleted. Not called
///               when a callback returns [lua-truthy] to delete itself. Args:
///               - the string "detach"
///               - buffer id
///             - on_lines: Called on linewise changes. Not called on buffer reload (`:checktime`,
///               `:edit`, …), see `on_reload`. Returning [lua-truthy] deletes the callback. Args:
///               - the string "lines"
///               - buffer id
///               - b:changedtick
///               - first line that changed (zero-indexed)
///               - last line that was changed
///               - last line in the updated range
///               - byte count of previous contents
///               - deleted_codepoints (if `utf_sizes` is true)
///               - deleted_codeunits (if `utf_sizes` is true)
///             - on_reload: Called on whole-buffer load (`:checktime`, `:edit`, …). Clients should
///               typically re-fetch the entire buffer contents. Args:
///               - the string "reload"
///               - buffer id
///             - preview: also attach to command preview (i.e. 'inccommand')
///               events.
///             - utf_sizes: include UTF-32 and UTF-16 size of the replaced
///               region, as args to `on_lines`.
/// @param[out] err Error details, if any
/// @return False if attach failed (invalid parameter, or buffer isn't loaded);
///         otherwise True.
Boolean nvim_buf_attach(uint64_t channel_id, Buffer buf, Boolean send_buffer,
                        Dict(buf_attach) *opts, Error *err)
  FUNC_API_SINCE(4)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return false;
  }

  BufUpdateCallbacks cb = BUF_UPDATE_CALLBACKS_INIT;

  if (channel_id == LUA_INTERNAL_CALL) {
    if (HAS_KEY(opts, buf_attach, on_lines)) {
      cb.on_lines = opts->on_lines;
      opts->on_lines = LUA_NOREF;
    }

    if (HAS_KEY(opts, buf_attach, on_bytes)) {
      cb.on_bytes = opts->on_bytes;
      opts->on_bytes = LUA_NOREF;
    }

    if (HAS_KEY(opts, buf_attach, on_changedtick)) {
      cb.on_changedtick = opts->on_changedtick;
      opts->on_changedtick = LUA_NOREF;
    }

    if (HAS_KEY(opts, buf_attach, on_detach)) {
      cb.on_detach = opts->on_detach;
      opts->on_detach = LUA_NOREF;
    }

    if (HAS_KEY(opts, buf_attach, on_reload)) {
      cb.on_reload = opts->on_reload;
      opts->on_reload = LUA_NOREF;
    }

    cb.utf_sizes = opts->utf_sizes;

    cb.preview = opts->preview;
  }

  return buf_updates_register(b, channel_id, cb, send_buffer);
}

/// Deactivates buffer-update events on the channel.
///
/// @see |nvim_buf_attach()|
/// @see |api-lua-detach| for detaching Lua callbacks
///
/// @param channel_id
/// @param buf Buffer id, or 0 for current buffer
/// @param[out] err Error details, if any
/// @return False if detach failed (because the buffer isn't loaded);
///         otherwise True.
Boolean nvim_buf_detach(uint64_t channel_id, Buffer buf, Error *err)
  FUNC_API_SINCE(4) FUNC_API_REMOTE_ONLY
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return false;
  }

  buf_updates_unregister(b, channel_id);
  return true;
}

/// Gets a line-range from the buffer.
///
/// Indexing is zero-based, end-exclusive. Negative indices are interpreted
/// as length+1+index: -1 refers to the index past the end. So to get the
/// last element use start=-2 and end=-1.
///
/// Out-of-bounds indices are clamped to the nearest valid value, unless
/// `strict_indexing` is set.
///
/// @see |nvim_buf_get_text()|
///
/// @param channel_id
/// @param buf           Buffer id, or 0 for current buffer
/// @param start            First line index
/// @param end              Last line index, exclusive
/// @param strict_indexing  Whether out-of-bounds should be an error.
/// @param[out] err         Error details, if any
/// @return Lines, or empty array for unloaded buffer. |api-lines|
ArrayOf(String) nvim_buf_get_lines(uint64_t channel_id,
                                   Buffer buf,
                                   Integer start,
                                   Integer end,
                                   Boolean strict_indexing,
                                   Arena *arena,
                                   lua_State *lstate,
                                   Error *err)
  FUNC_API_SINCE(1)
{
  Array rv = ARRAY_DICT_INIT;
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return rv;
  }

  // return sentinel value if the buffer isn't loaded
  if (b->b_ml.ml_mfp == NULL) {
    init_line_array(lstate, &rv, 0, arena);
    return rv;
  }

  bool oob = false;
  start = normalize_index(b, start, true, &oob);
  end = normalize_index(b, end, true, &oob);

  VALIDATE((!strict_indexing || !oob), "%s", "Index out of bounds", {
    return rv;
  });

  size_t size = end >= start ? (size_t)(end - start) : 0;

  init_line_array(lstate, &rv, size, arena);

  buf_collect_lines(b, size, (linenr_T)start, 0, (channel_id != VIML_INTERNAL_CALL), &rv,
                    lstate, arena);

  return rv;
}

/// Sets (replaces) a line-range in the buffer.
///
/// Indexing is zero-based, end-exclusive. Negative indices are interpreted
/// as length+1+index: -1 refers to the index past the end. So to change
/// or delete the last line use start=-2 and end=-1.
///
/// To insert lines at a given index, set `start` and `end` to the same index.
/// To delete a range of lines, set `lines` to an empty array.
///
/// Out-of-bounds indices are clamped to the nearest valid value, unless
/// `strict_indexing` is set.
///
/// @see |nvim_buf_set_text()|
///
/// @param channel_id
/// @param buf           Buffer id, or 0 for current buffer
/// @param start            First line index
/// @param end              Last line index, exclusive
/// @param strict_indexing  Whether out-of-bounds should be an error.
/// @param lines            List of lines |api-lines|, or a multiline String |api-string|: `"a\nb\n"` => `{ "a", "b" }`.
/// @param[out] err         Error details, if any
void nvim_buf_set_lines(uint64_t channel_id, Buffer buf, Integer start, Integer end,
                        Boolean strict_indexing, Union(String, ArrayOf(String)) lines, Arena *arena,
                        Error *err)
  FUNC_API_SINCE(1)
  FUNC_API_TEXTLOCK
{
  buf_T *b = api_buf_ensure_loaded(buf, err);

  if (!b) {
    return;
  }

  bool oob = false;
  start = normalize_index(b, start, true, &oob);
  end = normalize_index(b, end, true, &oob);

  VALIDATE((!strict_indexing || !oob), "%s", "Index out of bounds", {
    return;
  });
  VALIDATE((start <= end), "%s", "'start' is higher than 'end'", {
    return;
  });

  bool is_pure_insert = (start == end);
  bool insert_before = is_pure_insert && (start <= b->b_ml.ml_line_count);
  int slice_anchor = insert_before ? kSliceAppendBefore : kSliceAppendAfter;
  if (buf_is_slice(b)) {
    linenr_T check_lnum1;
    linenr_T check_lnum2;
    if (!is_pure_insert) {
      check_lnum1 = (linenr_T)start;
      check_lnum2 = (linenr_T)(end - 1);
    } else if (insert_before) {
      check_lnum1 = (linenr_T)start;
      check_lnum2 = check_lnum1;
    } else {
      check_lnum1 = (linenr_T)(start > 1 ? start - 1 : 1);
      check_lnum2 = check_lnum1;
    }
    if (!mbuf_validate_edit_slice(b, check_lnum1, check_lnum2, err)) {
      return;
    }
  }

  bool disallow_nl = (channel_id != VIML_INTERNAL_CALL);
  Array repl;
  if (!api_object_to_lines(lines, "lines", disallow_nl, false, &repl, arena, err)) {
    return;
  }

  size_t new_len = repl.size;
  size_t old_len = (size_t)(end - start);
  ptrdiff_t extra = 0;  // lines added to text, can be negative
  char **new_lines = (new_len != 0) ? arena_alloc(arena, new_len * sizeof(char *), true) : NULL;

  for (size_t i = 0; i < new_len; i++) {
    const String l = repl.items[i].data.string;

    // Fill new_lines[i] with l's contents. Convert NULs to newlines as required by
    // NL-used-for-NUL.
    new_lines[i] = arena_memdupz(arena, l.data, l.size);
    memchrsub(new_lines[i], NUL, NL, l.size);
  }

  TRY_WRAP(err, {
    if (!MODIFIABLE(b)) {
      api_set_error(err, kErrorTypeException, "Buffer is not 'modifiable'");
      goto end;
    }

    if (u_save_buf_anchor(b, (linenr_T)(start - 1), (linenr_T)end, slice_anchor) == FAIL) {
      api_set_error(err, kErrorTypeException, "Failed to save undo information");
      goto end;
    }

    bcount_t deleted_bytes = get_region_bytecount(b, (linenr_T)start, (linenr_T)end, 0, 0);

    // If the size of the range is reducing (ie, new_len < old_len) we
    // need to delete some old_len. We do this at the start, by
    // repeatedly deleting line "start".
    size_t to_delete = (new_len < old_len) ? old_len - new_len : 0;
    for (size_t i = 0; i < to_delete; i++) {
      if (ml_delete_buf(b, (linenr_T)start, false) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to delete line");
        goto end;
      }
    }

    if (to_delete > 0) {
      extra -= (ptrdiff_t)to_delete;
    }

    // For as long as possible, replace the existing old_len with the
    // new old_len. This is a more efficient operation, as it requires
    // less memory allocation and freeing.
    size_t to_replace = old_len < new_len ? old_len : new_len;
    bcount_t inserted_bytes = 0;
    for (size_t i = 0; i < to_replace; i++) {
      int64_t lnum = start + (int64_t)i;

      VALIDATE(lnum < MAXLNUM, "%s", "Index out of bounds", {
        goto end;
      });

      if (ml_replace_buf(b, (linenr_T)lnum, new_lines[i], false, true) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to replace line");
        goto end;
      }

      inserted_bytes += (bcount_t)strlen(new_lines[i]) + 1;
    }

    // Now we may need to insert the remaining new old_len
    for (size_t i = to_replace; i < new_len; i++) {
      int64_t lnum = start + (int64_t)i - 1;

      VALIDATE(lnum < MAXLNUM, "%s", "Index out of bounds", {
        goto end;
      });

      int app_anchor = (insert_before && i == 0) ? kSliceAppendBefore : kSliceAppendAfter;
      if (ml_append_buf_anchor(b, (linenr_T)lnum, new_lines[i], 0, false, app_anchor) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to insert line");
        goto end;
      }

      inserted_bytes += (bcount_t)strlen(new_lines[i]) + 1;

      extra++;
    }

    // Adjust marks. Invalidate any which lie in the
    // changed range, and move any in the remainder of the buffer.
    linenr_T adjust = end > start ? MAXLNUM : 0;
    mark_adjust_buf(b, (linenr_T)start, (linenr_T)(end - 1), adjust, (linenr_T)extra,
                    true, kMarkAdjustApi, kExtmarkNOOP);

    if (Visual.active && b == curbuf && Visual.start.lnum >= (linenr_T)start) {
      if (Visual.start.lnum >= (linenr_T)end) {
        Visual.start.lnum += (linenr_T)extra;
      }
      check_visual_pos();
    }

    extmark_splice(b, (int)start - 1, 0, (int)(end - start), 0,
                   deleted_bytes, (int)new_len, 0, inserted_bytes,
                   kExtmarkUndo);

    changed_lines(b, (linenr_T)start, 0, (linenr_T)end, (linenr_T)extra, true);

    FOR_ALL_TAB_WINDOWS(tp, win) {
      if (win->w_buffer == b) {
        fix_cursor(win, (linenr_T)start, (linenr_T)end, (linenr_T)extra);
      }
    }
    end:;
  });
}

/// Sets (replaces) a range in the buffer
///
/// This is recommended over |nvim_buf_set_lines()| when only modifying parts of
/// a line, as extmarks will be preserved on non-modified parts of the touched
/// lines.
///
/// Indexing is zero-based. Row indices are end-inclusive, and column indices
/// are end-exclusive.
///
/// To insert text at a given `(row, column)` location, use `start_row = end_row
/// = row` and `start_col = end_col = col`. To delete the text in a range, use
/// `text = {}`.
///
/// @note Prefer |nvim_buf_set_lines()| (for performance) to add or delete entire lines.
/// @note Prefer |nvim_paste()| or |nvim_put()| to insert (instead of replace) text at cursor.
///
/// @param channel_id
/// @param buf           Buffer id, or 0 for current buffer
/// @param start_row        First line index
/// @param start_col        Starting column (byte offset) on first line
/// @param end_row          Last line index, inclusive
/// @param end_col          Ending column (byte offset) on last line, exclusive
/// @param text             List of lines (|api-lines| binary mode), or a multiline String
///                         |api-string|: `"a\nb"` => `{ "a", "b" }`, `"a\n"` => `{ "a", "" }`.
/// @param[out] err         Error details, if any
void nvim_buf_set_text(uint64_t channel_id, Buffer buf, Integer start_row, Integer start_col,
                       Integer end_row, Integer end_col, Union(String, ArrayOf(String)) text,
                       Arena *arena, Error *err)
  FUNC_API_SINCE(7)
  FUNC_API_TEXTLOCK
{
  bool disallow_nl = (channel_id != VIML_INTERNAL_CALL);
  Array repl;
  if (!api_object_to_lines(text, "text", disallow_nl, true, &repl, arena, err)) {
    return;
  }
  MAXSIZE_TEMP_ARRAY(scratch, 1);
  if (repl.size == 0) {
    ADD_C(scratch, STATIC_CSTR_AS_OBJ(""));
    repl = scratch;
  }

  buf_T *b = api_buf_ensure_loaded(buf, err);
  if (!b) {
    return;
  }

  bool oob = false;

  // check range is ordered and everything!
  // start_row, end_row within buffer len (except add text past the end?)
  start_row = normalize_index(b, start_row, false, &oob);
  VALIDATE_RANGE((!oob), "start_row", {
    return;
  });

  end_row = normalize_index(b, end_row, false, &oob);
  VALIDATE_RANGE((!oob), "end_row", {
    return;
  });

  if (buf_is_slice(b)) {
    if (!mbuf_validate_edit_slice(b, (linenr_T)start_row, (linenr_T)end_row, err)) {
      return;
    }
  }

  // Another call to ml_get_buf() may free the lines, so we make copies
  char *str_at_start = ml_get_buf(b, (linenr_T)start_row);
  colnr_T len_at_start = ml_get_buf_len(b, (linenr_T)start_row);
  str_at_start = arena_memdupz(arena, str_at_start, (size_t)len_at_start);
  start_col = start_col < 0 ? len_at_start + start_col + 1 : start_col;
  VALIDATE_RANGE((start_col >= 0 && start_col <= len_at_start), "start_col", {
    return;
  });

  char *str_at_end = ml_get_buf(b, (linenr_T)end_row);
  colnr_T len_at_end = ml_get_buf_len(b, (linenr_T)end_row);
  str_at_end = arena_memdupz(arena, str_at_end, (size_t)len_at_end);
  end_col = end_col < 0 ? len_at_end + end_col + 1 : end_col;
  VALIDATE_RANGE((end_col >= 0 && end_col <= len_at_end), "end_col", {
    return;
  });

  VALIDATE((start_row <= end_row && !(end_row == start_row && start_col > end_col)),
           "%s", "'start' is higher than 'end'", {
    return;
  });

  size_t new_len = repl.size;

  bcount_t new_byte = 0;
  bcount_t old_byte = 0;

  // calculate byte size of old region before it gets modified/deleted
  if (start_row == end_row) {
    old_byte = (bcount_t)end_col - start_col;
  } else {
    old_byte += len_at_start - start_col;
    for (int64_t i = 1; i < end_row - start_row; i++) {
      int64_t lnum = start_row + i;
      old_byte += ml_get_buf_len(b, (linenr_T)lnum) + 1;
    }
    old_byte += (bcount_t)end_col + 1;
  }

  String first_item = repl.items[0].data.string;
  String last_item = repl.items[repl.size - 1].data.string;

  size_t firstlen = (size_t)start_col + first_item.size;
  size_t last_part_len = (size_t)len_at_end - (size_t)end_col;
  if (repl.size == 1) {
    firstlen += last_part_len;
  }
  char *first = arena_allocz(arena, firstlen);
  char *last = NULL;
  memcpy(first, str_at_start, (size_t)start_col);
  memcpy(first + start_col, first_item.data, first_item.size);
  memchrsub(first + start_col, NUL, NL, first_item.size);
  if (repl.size == 1) {
    memcpy(first + start_col + first_item.size, str_at_end + end_col, last_part_len);
  } else {
    last = arena_allocz(arena, last_item.size + last_part_len);
    memcpy(last, last_item.data, last_item.size);
    memchrsub(last, NUL, NL, last_item.size);
    memcpy(last + last_item.size, str_at_end + end_col, last_part_len);
  }

  char **lines = arena_alloc(arena, new_len * sizeof(char *), true);
  lines[0] = first;
  new_byte += (bcount_t)(first_item.size);
  for (size_t i = 1; i < new_len - 1; i++) {
    const String l = repl.items[i].data.string;

    // Fill lines[i] with l's contents. Convert NULs to newlines as required by
    // NL-used-for-NUL.
    lines[i] = arena_memdupz(arena, l.data, l.size);
    memchrsub(lines[i], NUL, NL, l.size);
    new_byte += (bcount_t)(l.size) + 1;
  }
  if (repl.size > 1) {
    lines[repl.size - 1] = last;
    new_byte += (bcount_t)(last_item.size) + 1;
  }

  TRY_WRAP(err, {
    if (!MODIFIABLE(b)) {
      api_set_error(err, kErrorTypeException, "Buffer is not 'modifiable'");
      goto end;
    }

    // Small note about undo states: unlike set_lines, we want to save the
    // undo state of one past the end_row, since end_row is inclusive.
    if (u_save_buf(b, (linenr_T)start_row - 1, (linenr_T)end_row + 1) == FAIL) {
      api_set_error(err, kErrorTypeException, "Failed to save undo information");
      goto end;
    }

    ptrdiff_t extra = 0;  // lines added to text, can be negative
    size_t old_len = (size_t)(end_row - start_row + 1);

    // If the size of the range is reducing (ie, new_len < old_len) we
    // need to delete some old_len. We do this at the start, by
    // repeatedly deleting line "start".
    size_t to_delete = (new_len < old_len) ? old_len - new_len : 0;
    for (size_t i = 0; i < to_delete; i++) {
      if (ml_delete_buf(b, (linenr_T)start_row, false) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to delete line");
        goto end;
      }
    }

    if (to_delete > 0) {
      extra -= (ptrdiff_t)to_delete;
    }

    // For as long as possible, replace the existing old_len with the
    // new old_len. This is a more efficient operation, as it requires
    // less memory allocation and freeing.
    size_t to_replace = old_len < new_len ? old_len : new_len;
    for (size_t i = 0; i < to_replace; i++) {
      int64_t lnum = start_row + (int64_t)i;

      VALIDATE((lnum < MAXLNUM), "%s", "Index out of bounds", {
        goto end;
      });

      if (ml_replace_buf(b, (linenr_T)lnum, lines[i], false, true) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to replace line");
        goto end;
      }
    }

    // Now we may need to insert the remaining new old_len
    for (size_t i = to_replace; i < new_len; i++) {
      int64_t lnum = start_row + (int64_t)i - 1;

      VALIDATE((lnum < MAXLNUM), "%s", "Index out of bounds", {
        goto end;
      });

      if (ml_append_buf(b, (linenr_T)lnum, lines[i], 0, false) == FAIL) {
        api_set_error(err, kErrorTypeException, "Failed to insert line");
        goto end;
      }

      extra++;
    }

    colnr_T col_extent = (colnr_T)(end_col
                                   - ((end_row == start_row) ? start_col : 0));

    // Adjust marks. Invalidate any which lie in the
    // changed range, and move any in the remainder of the buffer.
    // Do not adjust any cursors. need to use column-aware logic (below)
    linenr_T adjust = end_row >= start_row ? MAXLNUM : 0;
    mark_adjust_buf(b, (linenr_T)start_row, (linenr_T)end_row - 1, adjust, (linenr_T)extra,
                    true, kMarkAdjustApi, kExtmarkNOOP);

    if (Visual.active && b == curbuf && Visual.mode != Ctrl_V) {
      fix_pos_col(b, &Visual.start, (linenr_T)start_row, (colnr_T)start_col, (linenr_T)end_row,
                  (colnr_T)end_col, (linenr_T)new_len, (colnr_T)last_item.size, 1);
      check_visual_pos();
    }

    extmark_splice(b, (int)start_row - 1, (colnr_T)start_col,
                   (int)(end_row - start_row), col_extent, old_byte,
                   (int)new_len - 1, (colnr_T)last_item.size, new_byte,
                   kExtmarkUndo);

    changed_lines(b, (linenr_T)start_row, (colnr_T)start_col, (linenr_T)end_row + 1,
                  (linenr_T)extra, true);

    FOR_ALL_TAB_WINDOWS(tp, win) {
      if (win->w_buffer == b) {
        if (win->w_cursor.lnum >= start_row && win->w_cursor.lnum <= end_row) {
          fix_cursor_cols(win, (linenr_T)start_row, (colnr_T)start_col, (linenr_T)end_row,
                          (colnr_T)end_col, (linenr_T)new_len, (colnr_T)last_item.size);
        } else {
          fix_cursor(win, (linenr_T)start_row, (linenr_T)end_row, (linenr_T)extra);
        }
      }
    }
    end:;
  });
}

/// Gets a range from the buffer (may be partial lines, unlike |nvim_buf_get_lines()|).
///
/// Indexing is zero-based. Row indices are end-inclusive, and column indices
/// are end-exclusive.
///
/// Prefer |nvim_buf_get_lines()| when retrieving entire lines.
///
/// @param channel_id
/// @param buf     Buffer id, or 0 for current buffer
/// @param start_row  First line index
/// @param start_col  Starting column (byte offset) on first line
/// @param end_row    Last line index, inclusive
/// @param end_col    Ending column (byte offset) on last line, exclusive
/// @param opts       Optional parameters. Currently unused.
/// @param[out] err   Error details, if any
/// @return Lines (|api-lines| binary mode), or empty array for unloaded buffer.
ArrayOf(String) nvim_buf_get_text(uint64_t channel_id, Buffer buf,
                                  Integer start_row, Integer start_col,
                                  Integer end_row, Integer end_col,
                                  Dict(empty) *opts,
                                  Arena *arena, lua_State *lstate, Error *err)
  FUNC_API_SINCE(9)
{
  Array rv = ARRAY_DICT_INIT;

  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return rv;
  }

  // return sentinel value if the buffer isn't loaded
  if (b->b_ml.ml_mfp == NULL) {
    init_line_array(lstate, &rv, 0, arena);
    return rv;
  }

  bool oob = false;
  start_row = normalize_index(b, start_row, false, &oob);
  end_row = normalize_index(b, end_row, false, &oob);

  VALIDATE((!oob), "%s", "Index out of bounds", {
    return rv;
  });

  // nvim_buf_get_lines doesn't care if the start row is greater than the end
  // row (it will just return an empty array), but nvim_buf_get_text does in
  // order to maintain symmetry with nvim_buf_set_text.
  VALIDATE((start_row <= end_row), "%s", "'start' is higher than 'end'", {
    return rv;
  });

  bool replace_nl = (channel_id != VIML_INTERNAL_CALL);

  size_t size = (size_t)(end_row - start_row) + 1;

  init_line_array(lstate, &rv, size, arena);

  if (start_row == end_row) {
    String line = buf_get_text(b, start_row, start_col, end_col, err);
    if (ERROR_SET(err)) {
      goto end;
    }
    push_linestr(lstate, &rv, line.data, line.size, 0, replace_nl, arena);
    return rv;
  }

  String str = buf_get_text(b, start_row, start_col, MAXCOL - 1, err);
  if (ERROR_SET(err)) {
    goto end;
  }

  push_linestr(lstate, &rv, str.data, str.size, 0, replace_nl, arena);

  if (size > 2) {
    buf_collect_lines(b, size - 2, (linenr_T)start_row + 1, 1, replace_nl, &rv, lstate, arena);
  }

  str = buf_get_text(b, end_row, 0, end_col, err);
  if (ERROR_SET(err)) {
    goto end;
  }

  push_linestr(lstate, &rv, str.data, str.size, (int)(size - 1), replace_nl, arena);

end:
  if (ERROR_SET(err)) {
    return (Array)ARRAY_DICT_INIT;
  }

  return rv;
}

/// Returns the byte offset of a line (0-indexed). |api-indexing|
///
/// Line 1 (index=0) has offset 0. UTF-8 bytes are counted. EOL is one byte.
/// 'fileformat' and 'fileencoding' are ignored. The line index just after the
/// last line gives the total byte-count of the buffer. A final EOL byte is
/// counted if it would be written, see 'eol'.
///
/// Unlike |line2byte()|, throws error for out-of-bounds indexing.
/// Returns -1 for unloaded buffer.
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param index      Line index
/// @param[out] err   Error details, if any
/// @return Integer byte offset, or -1 for unloaded buffer.
Integer nvim_buf_get_offset(Buffer buf, Integer index, Error *err)
  FUNC_API_SINCE(5)
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return 0;
  }

  // return sentinel value if the buffer isn't loaded
  if (b->b_ml.ml_mfp == NULL) {
    return -1;
  }

  VALIDATE((index >= 0 && index <= b->b_ml.ml_line_count), "%s", "Index out of bounds", {
    return 0;
  });

  return ml_find_line_or_offset(b, (int)index + 1, NULL, true);
}

/// Gets a buffer-scoped (b:) variable.
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param name       Variable name
/// @param[out] err   Error details, if any
/// @return Variable value
Object nvim_buf_get_var(Buffer buf, String name, Arena *arena, Error *err)
  FUNC_API_SINCE(1)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return (Object)OBJECT_INIT;
  }

  return dict_get_value(b->b_vars, name, arena, err);
}

/// Gets a changed tick of a buffer
///
/// @param[in]  buf  Buffer id, or 0 for current buffer
/// @param[out] err     Error details, if any
///
/// @return `b:changedtick` value.
Integer nvim_buf_get_changedtick(Buffer buf, Error *err)
  FUNC_API_SINCE(2)
{
  const buf_T *const b = find_buffer_by_handle(buf, err);

  if (!b) {
    return -1;
  }

  return buf_get_changedtick(b);
}

/// Gets a list of buffer-local |mapping| definitions.
///
/// @param  buf     Buffer id, or 0 for current buffer
/// @param  mode       Mode short-name ("n", "i", "v", ...)
/// @param[out]  err   Error details, if any
/// @returns Array of |maparg()|-like dictionaries describing mappings.
///          The "buf" key holds the associated buffer id.
ArrayOf(DictAs(get_keymap)) nvim_buf_get_keymap(Buffer buf, String mode, Arena *arena,
                                                Error *err)
  FUNC_API_SINCE(3)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return (Array)ARRAY_DICT_INIT;
  }

  return keymap_array(mode, b, arena);
}

/// Sets a buffer-local |mapping| for the given mode.
///
/// @see |nvim_set_keymap()|
///
/// @param  buf  Buffer id, or 0 for current buffer
void nvim_buf_set_keymap(uint64_t channel_id, Buffer buf, String mode, String lhs, String rhs,
                         Dict(keymap) *opts, Error *err)
  FUNC_API_SINCE(6)
{
  modify_keymap(channel_id, buf, MAPTYPE_MAP, mode, lhs, rhs, opts, err);
}

/// Unmaps a buffer-local |mapping| for the given mode.
///
/// @see |nvim_del_keymap()|
///
/// @param  buf   Buffer id, or 0 for current buffer
/// @param  mode  Mode short-name ("n", "i", "v", ...)
/// @param  lhs   Left-hand-side |{lhs}| of the mapping.
/// @param  opts  Optional parameters.
///               - lhs: When true, only match {lhs}, not {rhs}.
void nvim_buf_del_keymap(uint64_t channel_id, Buffer buf, String mode, String lhs,
                         Dict(keymap_del) *opts, Error *err)
  FUNC_API_SINCE(6)
{
  String rhs = { .data = "", .size = 0 };
  int maptype = opts && opts->lhs ? MAPTYPE_UNMAP_LHS : MAPTYPE_UNMAP;
  modify_keymap(channel_id, buf, maptype, mode, lhs, rhs, NULL, err);
}

/// Sets a buffer-scoped (b:) variable
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param name       Variable name
/// @param value      Variable value
/// @param[out] err   Error details, if any
void nvim_buf_set_var(Buffer buf, String name, Object value, Error *err)
  FUNC_API_SINCE(1)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return;
  }

  dict_set_var(b->b_vars, name, value, false, false, NULL, err);
}

/// Removes a buffer-scoped (b:) variable
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param name       Variable name
/// @param[out] err   Error details, if any
void nvim_buf_del_var(Buffer buf, String name, Error *err)
  FUNC_API_SINCE(1)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return;
  }

  dict_set_var(b->b_vars, name, NIL, true, false, NULL, err);
}

/// Gets the full/absolute filepath of the buffer, or the buffer name for non-file buffers.
///
/// If the buffer represents a directory, the name ends with a path separator,
/// unless it was changed by |:file| or |nvim_buf_set_name()|.
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param[out] err   Error details, if any
/// @return Buffer name
String nvim_buf_get_name(Buffer buf, Error *err)
  FUNC_API_SINCE(1)
{
  String rv = STRING_INIT;
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b || b->b_ffname == NULL) {
    return rv;
  }

  return cstr_as_string(b->b_ffname);
}

/// Sets the full file name for a buffer, like |:file_f|
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param name       Buffer name
/// @param[out] err   Error details, if any
void nvim_buf_set_name(Buffer buf, String name, Error *err)
  FUNC_API_SINCE(1)
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return;
  }

  int ren_ret = OK;
  TRY_WRAP(err, {
    const bool is_curbuf = b == curbuf;
    const int save_acd = p_acd;
    if (!is_curbuf) {
      // Don't update 'title' and 'autochdir' when setting file name for another buffer.
      RedrawingDisabled++;
      p_acd = false;
    }

    // Resolve relative name before ctx_switch() (which may apply :bcd).
    char *ffname = *name.data != NUL ? fix_fname(name.data) : NULL;

    // Switch context to `b`. Autocommands will be executed by rename_buffer.
    CtxSwitch aco = { 0 };
    ctx_switch(&aco, NULL, NULL, b, 0);
    ren_ret = rename_buffer(ctx_cwd_changed(&aco) && ffname != NULL ? ffname : name.data);
    ctx_restore(&aco);
    xfree(ffname);

    if (!is_curbuf) {
      RedrawingDisabled--;
      p_acd = save_acd;
    }
  });

  if (ERROR_SET(err)) {
    return;
  }

  if (ren_ret == FAIL) {
    api_set_error(err, kErrorTypeException, "Failed to rename buffer");
  }
}

/// Checks if a buffer is valid and loaded. See |api-buffer| for more info
/// about unloaded buffers.
///
/// @param buf Buffer id, or 0 for current buffer
/// @return true if the buffer is valid and loaded, false otherwise.
Boolean nvim_buf_is_loaded(Buffer buf)
  FUNC_API_SINCE(5)
{
  Error stub = ERROR_INIT;
  buf_T *b = find_buffer_by_handle(buf, &stub);
  api_clear_error(&stub);
  return b && b->b_ml.ml_mfp != NULL;
}

/// Deletes a buffer and its metadata (like |:bwipeout|).
///
/// To get |:bdelete| behavior, reset 'buflisted' and pass `unload=true`:
/// ```lua
/// vim.bo.buflisted = false
/// vim.api.nvim_buf_delete(0, { unload = true })
/// ```
///
/// @param buf Buffer id, or 0 for current buffer
/// @param opts  Optional parameters. Keys:
///          - force:  Force deletion, ignore unsaved changes.
///          - unload: Unloaded only (|:bunload|), do not delete.
void nvim_buf_delete(Buffer buf, Dict(buf_delete) *opts, Error *err)
  FUNC_API_SINCE(7)
  FUNC_API_TEXTLOCK
{
  buf_T *b = find_buffer_by_handle(buf, err);

  if (ERROR_SET(err)) {
    return;
  }

  bool force = opts->force;

  bool unload = opts->unload;

  int result = do_buffer(unload ? DOBUF_UNLOAD : DOBUF_WIPE,
                         DOBUF_FIRST,
                         FORWARD,
                         b->handle,
                         force);

  if (result == FAIL) {
    api_set_error(err, kErrorTypeException, "Failed to unload buffer.");
    return;
  }
}

/// Checks if a buffer is valid.
///
/// @note Even if a buffer is valid it may have been unloaded. See |api-buffer|
/// for more info about unloaded buffers.
///
/// @param buf Buffer id, or 0 for current buffer
/// @return true if the buffer is valid, false otherwise.
Boolean nvim_buf_is_valid(Buffer buf)
  FUNC_API_SINCE(1)
{
  Error stub = ERROR_INIT;
  Boolean ret = find_buffer_by_handle(buf, &stub) != NULL;
  api_clear_error(&stub);
  return ret;
}

/// Deletes a named mark in the buffer. See |mark-motions|.
///
/// @note only deletes marks set in the buffer, if the mark is not set
/// in the buffer it will return false.
/// @param buf     Buffer to set the mark on
/// @param name       Mark name
/// @return true if the mark was deleted, else false.
/// @see |nvim_buf_set_mark()|
/// @see |nvim_del_mark()|
Boolean nvim_buf_del_mark(Buffer buf, String name, Error *err)
  FUNC_API_SINCE(8)
{
  bool res = false;
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return res;
  }

  VALIDATE_S((name.size == 1), "mark name (must be a single char)", name.data, {
    return res;
  });

  fmark_T *fm = mark_get(b, curwin, NULL, kMarkAllNoResolve, *name.data);

  // fm is NULL when there's no mark with the given name
  VALIDATE_S((fm != NULL), "mark name", name.data, {
    return res;
  });

  // mark.lnum is 0 when the mark is not valid in the buffer, or is not set.
  if (fm->mark.lnum != 0 && fm->fnum == b->handle) {
    // since the mark belongs to the buffer delete it.
    res = set_mark(b, name, 0, 0, err);
  }

  return res;
}

/// Sets a named mark in the given buffer, all marks are allowed
/// file/uppercase, visual, last change, etc. See |mark-motions|.
///
/// Marks are (1,0)-indexed. |api-indexing|
///
/// @note Passing 0 as line deletes the mark
///
/// @param buf     Buffer to set the mark on
/// @param name       Mark name
/// @param line       Line number
/// @param col        Column/row number
/// @param opts       Optional parameters. Reserved for future use.
/// @return true if the mark was set, else false.
/// @see |nvim_buf_del_mark()|
/// @see |nvim_buf_get_mark()|
Boolean nvim_buf_set_mark(Buffer buf, String name, Integer line, Integer col, Dict(empty) *opts,
                          Error *err)
  FUNC_API_SINCE(8)
{
  bool res = false;
  buf_T *b = api_buf_ensure_loaded(buf, err);

  if (!b) {
    return res;
  }

  VALIDATE_S((name.size == 1), "mark name (must be a single char)", name.data, {
    return res;
  });

  res = set_mark(b, name, line, col, err);

  return res;
}

/// Returns a `(row,col)` tuple representing the position of the named mark.
/// "End of line" column position is returned as |v:maxcol| (big number).
/// See |mark-motions|.
///
/// Marks are (1,0)-indexed. |api-indexing|
///
/// @param buf     Buffer id, or 0 for current buffer
/// @param name       Mark name
/// @param[out] err   Error details, if any
/// @return (row, col) tuple, (0, 0) if the mark is not set, or is an
/// uppercase/file mark set in another buffer.
/// @see |nvim_buf_set_mark()|
/// @see |nvim_buf_del_mark()|
ArrayOf(Integer, 2) nvim_buf_get_mark(Buffer buf, String name, Arena *arena, Error *err)
  FUNC_API_SINCE(1)
{
  Array rv = ARRAY_DICT_INIT;
  buf_T *b = find_buffer_by_handle(buf, err);

  if (!b) {
    return rv;
  }

  VALIDATE_S((name.size == 1), "mark name (must be a single char)", name.data, {
    return rv;
  });

  fmark_T *fm;
  pos_T pos;
  char mark = *name.data;

  fm = mark_get(b, curwin, NULL, kMarkAllNoResolve, mark);
  VALIDATE_S((fm != NULL), "mark name", name.data, {
    return rv;
  });
  // (0, 0) uppercase/file mark set in another buffer.
  if (fm->fnum != b->handle) {
    pos.lnum = 0;
    pos.col = 0;
  } else {
    pos = fm->mark;
  }

  rv = arena_array(arena, 2);
  ADD_C(rv, INTEGER_OBJ(pos.lnum));
  ADD_C(rv, INTEGER_OBJ(pos.col));

  return rv;
}

/// Calls function `fn` in the context of buffer `buf` and returns its result (may be multiple
/// values).
///
/// This temporarily switches current buffer to `buf`.
/// If the current window already shows `buf`, the window is not switched.
/// If a window inside the current tabpage (including a float) already shows the
/// buffer, then one of those windows will be set as current window temporarily.
/// Otherwise a temporary scratch window (called the "autocmd window" for
/// historical reasons) will be used.
///
/// This is useful e.g. to call Vimscript functions that only work with the
/// current buffer/window currently, like `jobstart(…, {'term': v:true})`.
///
/// @param buf  Buffer id, or 0 for current buffer.
/// @param fn   Lua function to call inside the buffer.
/// @param err  Error details, if any.
/// @return     Value(s) returned by `fn()`.
Object nvim_buf_call(Buffer buf, LuaRef fn, lua_State *lstate, Error *err)
  FUNC_API_SINCE(7)
  FUNC_API_LUA_ONLY
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return NIL;
  }

  TRY_WRAP(err, {
    CtxSwitch cs = { 0 };
    ctx_switch(&cs, NULL, NULL, b, 0);

    Array args = ARRAY_DICT_INIT;
    nlua_call_ref(fn, NULL, args, kRetMultiStack, NULL, err);

    ctx_restore(&cs);
  });

  return NIL;  // kRetMultiStack: values are already on the lua stack
}

/// @nodoc
Dict nvim__buf_stats(Buffer buf, Arena *arena, Error *err)
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return (Dict)ARRAY_DICT_INIT;
  }

  Dict rv = arena_dict(arena, 8);
  // Number of times the cached line was flushed.
  // This should generally not increase while editing the same
  // line in the same mode.
  PUT_C(rv, "flush_count", INTEGER_OBJ(b->flush_count));
  // lnum of current line
  PUT_C(rv, "current_lnum", INTEGER_OBJ(b->b_ml.ml_line_lnum));
  // whether the line has unflushed changes.
  PUT_C(rv, "line_dirty", BOOLEAN_OBJ(b->b_ml.ml_flags & ML_LINE_DIRTY));
  // NB: this should be zero at any time API functions are called,
  // this exists to debug issues
  PUT_C(rv, "dirty_bytes", INTEGER_OBJ((Integer)b->deleted_bytes));
  PUT_C(rv, "dirty_bytes2", INTEGER_OBJ((Integer)b->deleted_bytes2));
  PUT_C(rv, "virt_blocks", INTEGER_OBJ((Integer)buf_meta_total(b, kMTMetaLines)));
  PUT_C(rv, "conceal_providers", INTEGER_OBJ(b->b_conceal_providers));

  u_header_T *uhp = NULL;
  if (b->b_u_curhead != NULL) {
    uhp = b->b_u_curhead;
  } else if (b->b_u_newhead) {
    uhp = b->b_u_newhead;
  }
  if (uhp) {
    PUT_C(rv, "uhp_extmark_size", INTEGER_OBJ((Integer)kv_size(uhp->uh_extmark)));
  }

  return rv;
}

// Check if deleting lines made the cursor position invalid.
// Changed lines from `lo` to `hi`; added `extra` lines (negative if deleted).
static void fix_cursor(win_T *win, linenr_T lo, linenr_T hi, linenr_T extra)
{
  if (win->w_cursor.lnum >= lo) {
    // Adjust cursor position if it's in/after the changed lines.
    if (win->w_cursor.lnum >= hi) {
      win->w_cursor.lnum += extra;
    } else if (extra < 0) {
      check_cursor_lnum(win);
    }
    check_cursor_col(win);
    changed_cline_bef_curs(win);
    win->w_valid &= ~(VALID_BOTLINE_AP);
    update_topline(win);
  } else {
    invalidate_botline_win(win);
  }
}

/// Adjust pos's col/lnum after text replacement between
/// (start_row, start_col) and (end_row, end_col).
static void fix_pos_col(buf_T *buf, pos_T *pos, linenr_T start_row, colnr_T start_col,
                        linenr_T end_row, colnr_T end_col, linenr_T new_rows,
                        colnr_T new_cols_at_end_row, colnr_T mode_col_adj)
{
  if (pos->lnum < start_row) {
    return;
  }

  linenr_T old_rows = end_row - start_row + 1;
  linenr_T lnum_shift = new_rows - old_rows;

  if (pos->lnum > end_row) {
    pos->lnum += lnum_shift;
    return;
  }

  colnr_T end_row_change_start = new_rows == 1 ? start_col : 0;
  colnr_T end_row_change_end = end_row_change_start + new_cols_at_end_row;

  // check if pos is after replaced range or not
  if (pos->lnum == end_row && pos->col + mode_col_adj > end_col) {
    // if pos is after replaced range, it's shifted
    // to keep its position the same, relative to end_col
    pos->lnum += lnum_shift;
    pos->col += end_row_change_end - end_col;
    return;
  }

  // if pos is inside replaced range
  // and the new range got smaller,
  // it's shifted to keep it inside the new range
  //
  // if pos is before range or range did not
  // get smaller, position is not changed

  colnr_T old_coladd = pos->coladd;

  // it's easier to work with a single value here.
  // col and coladd are fixed by a later call
  // to check_cursor_col when necessary
  pos->col += pos->coladd;
  pos->coladd = 0;

  linenr_T new_end_row = start_row + new_rows - 1;

  // make sure pos row is in the new row range
  if (pos->lnum > new_end_row) {
    pos->lnum = new_end_row;

    // don't simply move pos up, but to the end
    // of new_end_row, if it's not at or after
    // it already (in case virtualedit is active)
    // column might be additionally adjusted below
    // to keep it inside col range if needed
    colnr_T len = ml_get_buf_len(buf, new_end_row);
    if (pos->col < len) {
      pos->col = len;
    }
  }

  // if pos is at the last row and
  // it wasn't after eol before, move it exactly
  // to end_row_change_end
  if (pos->lnum == new_end_row
      && pos->col > end_row_change_end && old_coladd == 0) {
    pos->col = end_row_change_end;

    // make sure pos is inside range, not after it,
    // except when doing so would move it before new range
    if (pos->col - mode_col_adj >= end_row_change_start) {
      pos->col -= mode_col_adj;
    }
  }
}

/// Fix cursor position after replacing text
/// between (start_row, start_col) and (end_row, end_col).
///
/// win->w_cursor.lnum is assumed to be >= start_row and <= end_row.
static void fix_cursor_cols(win_T *win, linenr_T start_row, colnr_T start_col, linenr_T end_row,
                            colnr_T end_col, linenr_T new_rows, colnr_T new_cols_at_end_row)
{
  colnr_T mode_col_adj = (win == curwin && (State & MODE_INSERT)) ? 0 : 1;
  fix_pos_col(win->w_buffer, &win->w_cursor,
              start_row, start_col, end_row, end_col,
              new_rows, new_cols_at_end_row, mode_col_adj);

  check_cursor_col(win);
  changed_cline_bef_curs(win);
  invalidate_botline_win(win);
}

/// Initialise a string array either:
/// - on the Lua stack (as a table) (if lstate is not NULL)
/// - as an API array object (if lstate is NULL).
///
/// @param lstate  Lua state. When NULL the Array is initialized instead.
/// @param a       Array to initialize
/// @param size    Size of array
static inline void init_line_array(lua_State *lstate, Array *a, size_t size, Arena *arena)
{
  if (lstate) {
    lua_createtable(lstate, (int)size, 0);
  } else {
    *a = arena_array(arena, size);
  }
}

/// Push a string onto either the Lua stack (as a table element) or an API array object.
///
/// For Lua, a table of the correct size must be created first.
/// API array objects must be pre allocated.
///
/// @param lstate      Lua state. When NULL the Array is pushed to instead.
/// @param a           Array to push onto when not using Lua
/// @param s           String to push
/// @param len         Size of string
/// @param idx         0-based index to place s (only used for Lua)
/// @param replace_nl  Replace newlines ('\n') with null (NUL)
static void push_linestr(lua_State *lstate, Array *a, const char *s, size_t len, int idx,
                         bool replace_nl, Arena *arena)
{
  if (lstate) {
    // Vim represents NULs as NLs
    if (s && replace_nl && strchr(s, '\n')) {
      // TODO(bfredl): could manage scratch space in the arena, for the NUL case
      char *tmp = xmemdupz(s, len);
      strchrsub(tmp, '\n', NUL);
      lua_pushlstring(lstate, tmp, len);
      xfree(tmp);
    } else {
      lua_pushlstring(lstate, s, len);
    }
    lua_rawseti(lstate, -2, idx + 1);
  } else {
    String str = STRING_INIT;
    if (len > 0) {
      str = CBUF_TO_ARENA_STR(arena, s, len);
      if (replace_nl) {
        // Vim represents NULs as NLs, but this may confuse clients.
        strchrsub(str.data, '\n', NUL);
      }
    }

    ADD_C(*a, STRING_OBJ(str));
  }
}

/// Collects `n` buffer lines into array `l` and/or lua_State `lstate`, optionally replacing
/// newlines with NUL.
///
/// @param buf Buffer to get lines from
/// @param n Number of lines to collect
/// @param replace_nl Replace newlines ("\n") with NUL
/// @param start Line number to start from
/// @param start_idx First index to push to (only used for Lua)
/// @param[out] l If not NULL, Lines are copied here
/// @param[out] lstate If not NULL, Lines are pushed into a table onto the stack
/// @param err[out] Error, if any
/// @return true unless `err` was set
void buf_collect_lines(buf_T *buf, size_t n, linenr_T start, int start_idx, bool replace_nl,
                       Array *l, lua_State *lstate, Arena *arena)
{
  for (size_t i = 0; i < n; i++) {
    linenr_T lnum = start + (linenr_T)i;
    char *bufstr = ml_get_buf(buf, lnum);
    size_t bufstrlen = (size_t)ml_get_buf_len(buf, lnum);
    push_linestr(lstate, l, bufstr, bufstrlen, start_idx + (int)i, replace_nl, arena);
  }
}

/// Validate that a slice-buffer edit range [lnum1, lnum2] lies inside a single modifiable slice.
static bool mbuf_validate_edit_slice(buf_T *b, linenr_T lnum1, linenr_T lnum2, Error *err)
{
  if (kv_size(b->b_slices->flat) == 0) {
    api_set_error(err, kErrorTypeValidation, "Cannot modify empty multibuffer");
    return false;
  }
  buf_group_T *g1 = NULL;
  buf_group_T *g2 = NULL;
  buf_interval_T *it1 = slice_find_interval(b, lnum1, &g1);
  buf_interval_T *it2 = slice_find_interval(b, lnum2, &g2);
  if (it1 == NULL || it2 == NULL || it1 != it2 || g1 == NULL) {
    api_set_error(err, kErrorTypeValidation, "Cannot operate across slice boundaries");
    return false;
  }
  if (g1->is_virtual) {
    api_set_error(err, kErrorTypeValidation, "Cannot modify read-only virtual slice");
    return false;
  }
  if (g1->src_buf == NULL || g1->src_buf->b_ml.ml_mfp == NULL) {
    api_set_error(err, kErrorTypeException, "Source buffer is not loaded");
    return false;
  }
  if (bt_terminal(g1->src_buf) || g1->src_buf->terminal != NULL) {
    api_set_error(err, kErrorTypeValidation, "Cannot modify terminal slice");
    return false;
  }
  if (!MODIFIABLE(g1->src_buf)) {
    api_set_error(err, kErrorTypeException, "Buffer is not 'modifiable'");
    return false;
  }
  return true;
}

/// Validate that `b` is eligible to become a multibuffer.
static bool mbuf_validate_target_buf(buf_T *b, Error *err)
{
  if (buf_is_slice(b)) {
    return true;
  }
  if (kv_size(b->b_slice_observers) > 0) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert an active slice source buffer into a multibuffer");
    return false;
  }
  if (b->b_ffname != NULL) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert a file-backed buffer into a multibuffer");
    return false;
  }
  if (bt_terminal(b) || b->terminal != NULL) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert a terminal buffer into a multibuffer");
    return false;
  }
  if (bt_quickfix(b)) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert a quickfix buffer into a multibuffer");
    return false;
  }
  if (bt_prompt(b)) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert a prompt buffer into a multibuffer");
    return false;
  }
  if (bt_help(b)) {
    api_set_error(err, kErrorTypeValidation,
                  "Cannot convert a help buffer into a multibuffer");
    return false;
  }
  return true;
}

/// Validate that `sbuf` can serve as a live source buffer for `mbuf`.
static bool mbuf_validate_source_buf(buf_T *mbuf, buf_T *sbuf, Error *err)
{
  if (sbuf == mbuf) {
    api_set_error(err, kErrorTypeValidation, "Cannot use buffer as its own slice");
    return false;
  }
  if (buf_is_slice(sbuf)) {
    api_set_error(err, kErrorTypeValidation, "Cannot use a multibuffer as a slice source");
    return false;
  }
  return true;
}

/// Reset a buffer's private memline and undo tree before converting it into a multibuffer.
static bool mbuf_reset_memline(buf_T *b, Error *err)
{
  u_clearallandblockfree(b);
  b->b_p_swf = false;
  b->b_may_swap = false;
  ml_close(b, true);
  if (ml_open(b) == FAIL) {
    api_set_error(err, kErrorTypeException, "Failed to initialize multibuffer memline");
    return false;
  }
  return true;
}

/// Normalize a 0-indexed, end-exclusive [start_row, end_row) range (-1 = EOF) on `sbuf`
/// into 1-indexed inclusive [src_start_out, src_end_out], overflow-safe.
static bool mbuf_normalize_range(buf_T *sbuf, int64_t start_row, int64_t end_row, bool clamp,
                                 linenr_T *src_start_out, linenr_T *src_end_out, Error *err)
{
  int64_t line_count = (int64_t)sbuf->b_ml.ml_line_count;
  int64_t s = start_row;
  int64_t e = end_row;

  if (s < 0) {
    if (s < -(line_count + 1)) {
      if (!clamp) {
        api_set_error(err, kErrorTypeValidation, "Slice start_row out of bounds");
        return false;
      }
      s = 0;
    } else {
      s = line_count + 1 + s;
    }
  }
  if (e < 0) {
    if (e < -(line_count + 1)) {
      if (!clamp) {
        api_set_error(err, kErrorTypeValidation, "Slice end_row out of bounds");
        return false;
      }
      e = 0;
    } else {
      e = line_count + 1 + e;
    }
  }

  if (s > line_count || e > line_count) {
    if (!clamp) {
      api_set_error(err, kErrorTypeValidation, "Slice line range out of bounds");
      return false;
    }
    if (s > line_count) {
      s = line_count;
    }
    if (e > line_count) {
      e = line_count;
    }
  }

  if (s < 0 || e <= s || s >= line_count || e > MAXLNUM) {
    api_set_error(err, kErrorTypeValidation, "Slice line range is empty or invalid");
    return false;
  }

  *src_start_out = (linenr_T)(s + 1);
  *src_end_out = (linenr_T)e;
  return true;
}

/// Parse an array of strings into an owned virtual-line buf_interval_T.
static bool mbuf_parse_virtual_lines(Array lines_arr, int64_t start_row, buf_interval_T *it_out,
                                     Error *err)
{
  if (lines_arr.size == 0) {
    api_set_error(err, kErrorTypeValidation, "Virtual slice 'lines' must be non-empty");
    return false;
  }
  if (start_row < 0 || (int64_t)lines_arr.size > (int64_t)MAXLNUM - start_row) {
    api_set_error(err, kErrorTypeValidation, "Virtual slice 'start_row' out of bounds");
    return false;
  }
  for (size_t i = 0; i < lines_arr.size; i++) {
    if (lines_arr.items[i].type != kObjectTypeString) {
      api_set_error(err, kErrorTypeValidation, "Virtual slice 'lines' entries must be strings");
      return false;
    }
  }

  char **vlines = xmalloc(lines_arr.size * sizeof(char *));
  size_t *vlens = xmalloc(lines_arr.size * sizeof(size_t));
  for (size_t i = 0; i < lines_arr.size; i++) {
    String s = lines_arr.items[i].data.string;
    char *copy = xmemdupz(s.data, s.size);
    memchrsub(copy, NUL, NL, s.size);
    vlines[i] = copy;
    vlens[i] = s.size;
  }

  *it_out = (buf_interval_T){
    .src_start = (linenr_T)(start_row + 1),
    .src_end = (linenr_T)(start_row + (int64_t)lines_arr.size),
    .slice_start = 0,
    .slice_end = 0,
    .virt_lines = vlines,
    .virt_lens = vlens,
    .virt_count = lines_arr.size,
  };
  return true;
}

/// Notify buffer-update listeners after a structural slice change on `b`.
static void mbuf_notify_structure_change(buf_T *b, linenr_T old_line_count)
{
  buf_inc_changedtick(b);
  if (buf_updates_active(b)) {
    buf_updates_send_changes(b, 1, b->b_ml.ml_line_count, old_line_count);
  }
}

/// Helper to check String equality against a C literal.
static bool str_eq_cstr(String s, const char *lit)
{
  size_t len = strlen(lit);
  return s.size == len && memcmp(s.data, lit, len) == 0;
}

/// Creates a new multibuffer (`buftype=mbuf`), optionally populated with groups.
///
/// If `opts.groups` is omitted or empty, creates an empty multibuffer that preserves
/// `buftype=mbuf` and can later receive slices via |nvim_buf_add_slice()| or
/// |nvim_buf_set_mbuf()|.
///
/// @param opts  Optional parameters:
///              - `listed`: (boolean, default false) sets `'buflisted'`.
///              - `groups`: (table[], optional) initial group specifications (see
///                |nvim_buf_set_mbuf()|).
///              - `clamp`: (boolean, default false) clamp out-of-bounds slice ranges.
/// @param[out] err Error details, if any
/// @return New buffer handle, or 0 on error
Buffer nvim_create_mbuf(Dict(create_mbuf) *opts, Error *err)
  FUNC_API_SINCE(15)
  FUNC_API_TEXTLOCK
{
  Boolean listed = (opts != NULL && HAS_KEY(opts, create_mbuf, listed)) ? opts->listed : false;

  Buffer buf_handle = nvim_create_buf(listed, true, err);
  if (ERROR_SET(err) || buf_handle == 0) {
    return 0;
  }

  buf_T *b = find_buffer_by_handle(buf_handle, err);
  if (!b) {
    return 0;
  }

  b->b_slices = slice_alloc();
  b->b_p_swf = false;
  b->b_may_swap = false;
  set_option_direct_for(kOptBuftype, STATIC_CSTR_AS_OBJ("mbuf"), OPT_LOCAL, 0,
                        kOptScopeBuf, b);
  slice_reindex(b);

  if (opts != NULL && HAS_KEY(opts, create_mbuf, groups) && opts->groups.size > 0) {
    Dict(set_mbuf) set_opts = KEYDICT_INIT;
    if (HAS_KEY(opts, create_mbuf, clamp)) {
      PUT_KEY(set_opts, set_mbuf, clamp, opts->clamp);
    }
    nvim_buf_set_mbuf(buf_handle, opts->groups, &set_opts, err);
    if (ERROR_SET(err)) {
      Error stub = ERROR_INIT;
      buf_T *cleanup_b = find_buffer_by_handle(buf_handle, &stub);
      api_clear_error(&stub);
      if (cleanup_b != NULL) {
        do_buffer(DOBUF_WIPE, DOBUF_FIRST, FORWARD, cleanup_b->handle, true);
      }
      return 0;
    }
  }

  return buf_handle;
}

/// Configures a buffer as a multibuffer (`buftype=mbuf`) and replaces its groups.
///
/// All row ranges are 0-indexed, end-exclusive `[start_row, end_row)`, with `-1`
/// meaning EOF (see |api-indexing|). Passing an empty `groups` list clears all slices
/// while preserving `buftype=mbuf`.
///
/// Each entry in `groups` is either:
/// - A live group: `{ buf = bufnr, slices = { { start_row, end_row }, ... }, id? = str,
///   merge? = bool, show_lnum? = bool }`, where each slice may also be
///   `{ start_row = int, end_row = int }`.
/// - A virtual read-only group: `{ lines = { ... }, start_row? = int, path? = str,
///   filetype? = str, total_lines? = int, show_lnum? = bool, id? = str }` or
///   `{ slices = { { lines = { ... }, start_row? = int, show_lnum? = bool }, ... },
///   path? = str, filetype? = str, total_lines? = int, show_lnum? = bool, id? = str }`.
///
/// @param buf      Buffer handle, or 0 for current buffer
/// @param groups   Array of group dictionaries
/// @param opts     Optional parameters:
///                 - `clamp`: (boolean, default false) clamp out-of-bounds live ranges.
/// @param[out] err Error details, if any
void nvim_buf_set_mbuf(Buffer buf, Array groups, Dict(set_mbuf) *opts, Error *err)
  FUNC_API_SINCE(15)
  FUNC_API_TEXTLOCK
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return;
  }

  if (!mbuf_validate_target_buf(b, err)) {
    return;
  }

  bufref_T target_ref;
  set_bufref(&target_ref, b);

  if (b->b_ml.ml_mfp == NULL) {
    if (!buf_ensure_loaded(b)) {
      api_set_error(err, kErrorTypeException, "Failed to load buffer");
      return;
    }
    if (!bufref_valid(&target_ref) || b->b_ml.ml_mfp == NULL
        || !mbuf_validate_target_buf(b, err)) {
      if (!ERROR_SET(err)) {
        api_set_error(err, kErrorTypeException, "Buffer became invalid while loading");
      }
      return;
    }
  }

  bool clamp = (opts != NULL && HAS_KEY(opts, set_mbuf, clamp)) ? opts->clamp : false;

  buf_groups_vec_t new_groups = KV_INITIAL_VALUE;
  kvec_t(bufref_T) loaded_src_refs = KV_INITIAL_VALUE;

  for (size_t i = 0; i < groups.size; i++) {
    if (groups.items[i].type != kObjectTypeDict) {
      api_set_error(err, kErrorTypeValidation, "Group item must be a dictionary");
      goto error_cleanup;
    }

    Dict d = groups.items[i].data.dict;
    bool has_buf = false;
    Buffer src_buf_handle = -1;
    bool has_slices = false;
    Array slices_arr = ARRAY_DICT_INIT;
    bool has_lines = false;
    Array lines_arr = ARRAY_DICT_INIT;
    bool has_start_row = false;
    int64_t virt_start_row = 0;
    bool has_merge = false;
    bool merge = false;
    bool has_show_lnum = false;
    bool show_lnum = true;
    bool has_total_lines = false;
    int64_t total_lines = 0;
    bool has_id = false;
    String id_str = STRING_INIT;
    bool has_path = false;
    String path_str = STRING_INIT;
    bool has_filetype = false;
    String filetype_str = STRING_INIT;

    for (size_t j = 0; j < d.size; j++) {
      String key = d.items[j].key;
      Object val = d.items[j].value;
      if (str_eq_cstr(key, "buf")) {
        if (val.type != kObjectTypeInteger && val.type != kObjectTypeBuffer) {
          api_set_error(err, kErrorTypeValidation, "Group 'buf' must be a buffer handle");
          goto error_cleanup;
        }
        has_buf = true;
        src_buf_handle = (Buffer)val.data.integer;
      } else if (str_eq_cstr(key, "slices")) {
        if (val.type != kObjectTypeArray) {
          api_set_error(err, kErrorTypeValidation, "Group 'slices' must be an array");
          goto error_cleanup;
        }
        has_slices = true;
        slices_arr = val.data.array;
      } else if (str_eq_cstr(key, "lines")) {
        if (val.type != kObjectTypeArray) {
          api_set_error(err, kErrorTypeValidation, "Group 'lines' must be an array");
          goto error_cleanup;
        }
        has_lines = true;
        lines_arr = val.data.array;
      } else if (str_eq_cstr(key, "start_row")) {
        if (val.type != kObjectTypeInteger) {
          api_set_error(err, kErrorTypeValidation, "Group 'start_row' must be an integer");
          goto error_cleanup;
        }
        has_start_row = true;
        virt_start_row = val.data.integer;
      } else if (str_eq_cstr(key, "id")) {
        if (val.type != kObjectTypeString) {
          api_set_error(err, kErrorTypeValidation, "Group 'id' must be a string");
          goto error_cleanup;
        }
        has_id = true;
        id_str = val.data.string;
      } else if (str_eq_cstr(key, "merge")) {
        if (val.type != kObjectTypeBoolean) {
          api_set_error(err, kErrorTypeValidation, "Group 'merge' must be a boolean");
          goto error_cleanup;
        }
        has_merge = true;
        merge = val.data.boolean;
      } else if (str_eq_cstr(key, "show_lnum")) {
        if (val.type != kObjectTypeBoolean) {
          api_set_error(err, kErrorTypeValidation, "Group 'show_lnum' must be a boolean");
          goto error_cleanup;
        }
        has_show_lnum = true;
        show_lnum = val.data.boolean;
      } else if (str_eq_cstr(key, "path")) {
        if (val.type != kObjectTypeString) {
          api_set_error(err, kErrorTypeValidation, "Group 'path' must be a string");
          goto error_cleanup;
        }
        has_path = true;
        path_str = val.data.string;
      } else if (str_eq_cstr(key, "filetype")) {
        if (val.type != kObjectTypeString) {
          api_set_error(err, kErrorTypeValidation, "Group 'filetype' must be a string");
          goto error_cleanup;
        }
        has_filetype = true;
        filetype_str = val.data.string;
      } else if (str_eq_cstr(key, "total_lines")) {
        if (val.type != kObjectTypeInteger) {
          api_set_error(err, kErrorTypeValidation, "Group 'total_lines' must be an integer");
          goto error_cleanup;
        }
        has_total_lines = true;
        total_lines = val.data.integer;
      } else {
        api_set_error(err, kErrorTypeValidation, "Invalid group key: '%.*s'",
                      (int)key.size, key.data);
        goto error_cleanup;
      }
    }

    if (has_buf) {
      if (has_lines || has_start_row || has_path || has_filetype || has_total_lines) {
        api_set_error(err, kErrorTypeValidation,
                      "Virtual-only keys ('lines', 'start_row', 'path', 'filetype', "
                      "'total_lines') are not allowed on a live buffer group");
        goto error_cleanup;
      }
      if (!has_slices || slices_arr.size == 0) {
        api_set_error(err, kErrorTypeValidation, "Live group requires non-empty 'slices'");
        goto error_cleanup;
      }

      buf_T *sbuf = find_buffer_by_handle(src_buf_handle, err);
      if (!sbuf || !mbuf_validate_source_buf(b, sbuf, err)) {
        goto error_cleanup;
      }

      bufref_T sref;
      set_bufref(&sref, sbuf);
      if (sbuf->b_ml.ml_mfp == NULL && !buf_ensure_loaded(sbuf)) {
        api_set_error(err, kErrorTypeException, "Failed to load source buffer");
        goto error_cleanup;
      }
      if (!bufref_valid(&target_ref) || b->b_ml.ml_mfp == NULL) {
        api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
        goto error_cleanup;
      }
      if (!bufref_valid(&sref) || sbuf->b_ml.ml_mfp == NULL || buf_is_slice(sbuf)) {
        api_set_error(err, kErrorTypeException, "Source buffer became invalid while loading");
        goto error_cleanup;
      }
      kv_push(loaded_src_refs, sref);

      buf_group_T g = {
        .src_buf = sbuf,
        .id = has_id ? xmemdupz(id_str.data, id_str.size) : NULL,
        .path = NULL,
        .filetype = NULL,
        .is_virtual = false,
        .show_lnum = show_lnum,
        .total_lines = 0,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };

      for (size_t si = 0; si < slices_arr.size; si++) {
        Object sitem = slices_arr.items[si];
        int64_t raw_start = 0;
        int64_t raw_end = 0;
        if (sitem.type == kObjectTypeArray && sitem.data.array.size == 2
            && sitem.data.array.items[0].type == kObjectTypeInteger
            && sitem.data.array.items[1].type == kObjectTypeInteger) {
          raw_start = sitem.data.array.items[0].data.integer;
          raw_end = sitem.data.array.items[1].data.integer;
        } else if (sitem.type == kObjectTypeDict) {
          Dict sd = sitem.data.dict;
          bool got_s = false;
          bool got_e = false;
          for (size_t k = 0; k < sd.size; k++) {
            String skey = sd.items[k].key;
            Object sval = sd.items[k].value;
            if (str_eq_cstr(skey, "start_row")) {
              if (sval.type != kObjectTypeInteger) {
                slice_free_group(&g);
                api_set_error(err, kErrorTypeValidation, "Slice 'start_row' must be an integer");
                goto error_cleanup;
              }
              raw_start = sval.data.integer;
              got_s = true;
            } else if (str_eq_cstr(skey, "end_row")) {
              if (sval.type != kObjectTypeInteger) {
                slice_free_group(&g);
                api_set_error(err, kErrorTypeValidation, "Slice 'end_row' must be an integer");
                goto error_cleanup;
              }
              raw_end = sval.data.integer;
              got_e = true;
            } else {
              slice_free_group(&g);
              api_set_error(err, kErrorTypeValidation, "Invalid slice key: '%.*s'",
                            (int)skey.size, skey.data);
              goto error_cleanup;
            }
          }
          if (!got_s || !got_e) {
            slice_free_group(&g);
            api_set_error(err, kErrorTypeValidation,
                          "Slice dictionary requires 'start_row' and 'end_row'");
            goto error_cleanup;
          }
        } else {
          slice_free_group(&g);
          api_set_error(err, kErrorTypeValidation,
                        "Live slice must be [start_row, end_row] or { start_row, end_row }");
          goto error_cleanup;
        }

        linenr_T src_start = 0;
        linenr_T src_end = 0;
        if (!mbuf_normalize_range(sbuf, raw_start, raw_end, clamp, &src_start, &src_end, err)) {
          slice_free_group(&g);
          goto error_cleanup;
        }
        buf_interval_T it = {
          .src_start = src_start,
          .src_end = src_end,
          .slice_start = 0,
          .slice_end = 0,
          .virt_lines = NULL,
          .virt_lens = NULL,
          .virt_count = 0,
        };
        kv_push(g.intervals, it);
      }

      buf_group_T *existing_g = NULL;
      if (merge) {
        for (size_t eg = 0; eg < kv_size(new_groups); eg++) {
          buf_group_T *cand = &kv_A(new_groups, eg);
          if (!cand->is_virtual && cand->src_buf == sbuf) {
            if (!has_id || (cand->id != NULL && strcmp(cand->id, g.id) == 0)) {
              existing_g = cand;
              break;
            }
          }
        }
      }

      if (existing_g != NULL) {
        for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
          kv_push(existing_g->intervals, kv_A(g.intervals, ii));
        }
        kv_size(g.intervals) = 0;
        slice_free_group(&g);
        slice_normalize_intervals(existing_g);
      } else {
        slice_normalize_intervals(&g);
        kv_push(new_groups, g);
      }
    } else {
      // Virtual group
      if (has_merge) {
        api_set_error(err, kErrorTypeValidation, "'merge' is not supported on virtual groups");
        goto error_cleanup;
      }
      if (has_lines == has_slices) {
        api_set_error(err, kErrorTypeValidation,
                      "Virtual group requires exactly one of 'lines' or 'slices'");
        goto error_cleanup;
      }
      if (has_slices && has_start_row) {
        api_set_error(err, kErrorTypeValidation,
                      "Group 'start_row' cannot be combined with 'slices'");
        goto error_cleanup;
      }
      if (has_total_lines && (total_lines < 0 || total_lines > MAXLNUM)) {
        api_set_error(err, kErrorTypeValidation, "Group 'total_lines' out of bounds");
        goto error_cleanup;
      }

      buf_group_T g = {
        .src_buf = NULL,
        .id = has_id ? xmemdupz(id_str.data, id_str.size) : NULL,
        .path = has_path ? xmemdupz(path_str.data, path_str.size) : NULL,
        .filetype = has_filetype ? xmemdupz(filetype_str.data, filetype_str.size) : NULL,
        .is_virtual = true,
        .show_lnum = show_lnum,
        .total_lines = has_total_lines ? (linenr_T)total_lines : 0,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };

      linenr_T max_end = 0;
      if (has_lines) {
        buf_interval_T it;
        if (!mbuf_parse_virtual_lines(lines_arr, virt_start_row, &it, err)) {
          slice_free_group(&g);
          goto error_cleanup;
        }
        max_end = it.src_end;
        kv_push(g.intervals, it);
      } else {
        if (slices_arr.size == 0) {
          slice_free_group(&g);
          api_set_error(err, kErrorTypeValidation, "Virtual group requires non-empty 'slices'");
          goto error_cleanup;
        }
        for (size_t si = 0; si < slices_arr.size; si++) {
          if (slices_arr.items[si].type != kObjectTypeDict) {
            slice_free_group(&g);
            api_set_error(err, kErrorTypeValidation,
                          "Virtual slice item must be a dictionary with 'lines'");
            goto error_cleanup;
          }
          Dict sd = slices_arr.items[si].data.dict;
          bool got_lines = false;
          Array slines = ARRAY_DICT_INIT;
          int64_t sstart = 0;
          bool slice_has_show_lnum = false;
          bool slice_show_lnum_val = true;

          for (size_t k = 0; k < sd.size; k++) {
            String skey = sd.items[k].key;
            Object sval = sd.items[k].value;
            if (str_eq_cstr(skey, "lines")) {
              if (sval.type != kObjectTypeArray) {
                slice_free_group(&g);
                api_set_error(err, kErrorTypeValidation, "Virtual slice 'lines' must be an array");
                goto error_cleanup;
              }
              got_lines = true;
              slines = sval.data.array;
            } else if (str_eq_cstr(skey, "start_row")) {
              if (sval.type != kObjectTypeInteger) {
                slice_free_group(&g);
                api_set_error(err, kErrorTypeValidation,
                              "Virtual slice 'start_row' must be an integer");
                goto error_cleanup;
              }
              sstart = sval.data.integer;
            } else if (str_eq_cstr(skey, "show_lnum")) {
              if (sval.type != kObjectTypeBoolean) {
                slice_free_group(&g);
                api_set_error(err, kErrorTypeValidation,
                              "Virtual slice 'show_lnum' must be a boolean");
                goto error_cleanup;
              }
              slice_has_show_lnum = true;
              slice_show_lnum_val = sval.data.boolean;
            } else {
              slice_free_group(&g);
              api_set_error(err, kErrorTypeValidation, "Invalid virtual slice key: '%.*s'",
                            (int)skey.size, skey.data);
              goto error_cleanup;
            }
          }
          if (!got_lines) {
            slice_free_group(&g);
            api_set_error(err, kErrorTypeValidation, "Virtual slice requires 'lines'");
            goto error_cleanup;
          }
          if (!has_show_lnum && slice_has_show_lnum) {
            g.show_lnum = slice_show_lnum_val;
          }
          buf_interval_T it;
          if (!mbuf_parse_virtual_lines(slines, sstart, &it, err)) {
            slice_free_group(&g);
            goto error_cleanup;
          }
          if (it.src_end > max_end) {
            max_end = it.src_end;
          }
          kv_push(g.intervals, it);
        }
      }
      if (!has_total_lines) {
        g.total_lines = max_end;
      }
      kv_push(new_groups, g);
    }
  }

  // Re-validate target buffer and all loaded source buffers after any buf_ensure_loaded() autocmds
  if (!bufref_valid(&target_ref) || b->b_ml.ml_mfp == NULL
      || !mbuf_validate_target_buf(b, err)) {
    if (!ERROR_SET(err)) {
      api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
    }
    goto error_cleanup;
  }
  for (size_t i = 0; i < kv_size(loaded_src_refs); i++) {
    bufref_T *sref = &kv_A(loaded_src_refs, i);
    if (!bufref_valid(sref) || sref->br_buf->b_ml.ml_mfp == NULL || buf_is_slice(sref->br_buf)) {
      api_set_error(err, kErrorTypeException,
                    "Source buffer became invalid while loading groups");
      goto error_cleanup;
    }
  }
  kv_destroy(loaded_src_refs);

  linenr_T old_line_count = b->b_ml.ml_line_count;
  bool was_slice = buf_is_slice(b);

  if (!was_slice) {
    if (!mbuf_reset_memline(b, err)) {
      for (size_t i = 0; i < kv_size(new_groups); i++) {
        slice_free_group(&kv_A(new_groups, i));
      }
      kv_destroy(new_groups);
      return;
    }
    b->b_slices = slice_alloc();
  } else {
    if (!b->b_u_synced) {
      u_sync(b, true);
    }
    slice_clear_groups(b);
  }

  kv_destroy(b->b_slices->groups);
  b->b_slices->groups = new_groups;
  slice_attach_all_observers(b);
  slice_reindex(b);

  if (!was_slice) {
    CtxSwitch aco = { 0 };
    bool switched = false;
    if (b != curbuf) {
      ctx_switch(&aco, NULL, NULL, b, 0);
      switched = true;
    }
    set_option_value(kOptBuftype, STATIC_CSTR_AS_OBJ("mbuf"), OPT_LOCAL, true, NULL);
    if (switched) {
      ctx_restore(&aco);
    }
    if (!bufref_valid(&target_ref)) {
      return;
    }
  }

  mbuf_notify_structure_change(b, old_line_count);
  if (bufref_valid(&target_ref)) {
    redraw_buf_later(b, UPD_NOT_VALID);
  }
  return;

error_cleanup:
  for (size_t i = 0; i < kv_size(new_groups); i++) {
    slice_free_group(&kv_A(new_groups, i));
  }
  kv_destroy(new_groups);
  kv_destroy(loaded_src_refs);
}

/// Gets the active group and slice configuration for a multibuffer.
///
/// All row coordinates are 0-indexed, end-exclusive `[start, end)`.
///
/// @param buf      Buffer handle, or 0 for current buffer
/// @param opts     Optional parameters (unused)
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Array of canonical group dictionaries
Array nvim_buf_get_mbuf(Buffer buf, Dict(empty) *opts FUNC_ATTR_UNUSED, Arena *arena, Error *err)
  FUNC_API_SINCE(15)
{
  Array rv = ARRAY_DICT_INIT;
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b || !buf_is_slice(b)) {
    return rv;
  }

  size_t ng = kv_size(b->b_slices->groups);
  rv = arena_array(arena, ng);
  for (size_t gi = 0; gi < ng; gi++) {
    buf_group_T g = kv_A(b->b_slices->groups, gi);
    Dict gd = arena_dict(arena, 10);
    Buffer bnum = (g.is_virtual || g.src_buf == NULL) ? 0 : g.src_buf->b_fnum;
    linenr_T total_lines = g.is_virtual
                           ? g.total_lines
                           : (g.src_buf != NULL && g.src_buf->b_ml.ml_mfp != NULL
                              ? g.src_buf->b_ml.ml_line_count : 0);

    PUT_C(gd, "buf", INTEGER_OBJ(bnum));
    if (g.id != NULL) {
      PUT_C(gd, "id", CSTR_AS_OBJ(arena_strdup(arena, g.id)));
    }
    if (g.path != NULL) {
      PUT_C(gd, "path", CSTR_AS_OBJ(arena_strdup(arena, g.path)));
    }
    if (g.filetype != NULL) {
      PUT_C(gd, "filetype", CSTR_AS_OBJ(arena_strdup(arena, g.filetype)));
    }
    PUT_C(gd, "is_virtual", BOOLEAN_OBJ(g.is_virtual));
    PUT_C(gd, "show_lnum", BOOLEAN_OBJ(g.show_lnum));
    PUT_C(gd, "total_lines", INTEGER_OBJ(total_lines));
    PUT_C(gd, "slice_start", INTEGER_OBJ(g.group_slice_start - 1));
    PUT_C(gd, "slice_end", INTEGER_OBJ(g.group_slice_end));

    Array slices_arr = arena_array(arena, kv_size(g.intervals));
    for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
      buf_interval_T it = kv_A(g.intervals, ii);
      Dict sd = arena_dict(arena, 4);
      PUT_C(sd, "src_start", INTEGER_OBJ(it.src_start - 1));
      PUT_C(sd, "src_end", INTEGER_OBJ(it.src_end));
      PUT_C(sd, "slice_start", INTEGER_OBJ(it.slice_start - 1));
      PUT_C(sd, "slice_end", INTEGER_OBJ(it.slice_end));
      ADD_C(slices_arr, DICT_OBJ(sd));
    }
    PUT_C(gd, "slices", ARRAY_OBJ(slices_arr));
    ADD_C(rv, DICT_OBJ(gd));
  }

  return rv;
}

/// Adds a live or virtual slice to a multibuffer (`buftype=mbuf`).
///
/// `start_row` and `end_row` are 0-indexed, end-exclusive `[start_row, end_row)`,
/// with `-1` meaning EOF.
///
/// @param buf       Multibuffer handle, or 0 for current buffer
/// @param src       Live source buffer handle OR array of strings (virtual read-only slice)
/// @param start_row 0-indexed start row (or 0-indexed display start row for virtual slice)
/// @param end_row   0-indexed end-exclusive row, or -1 for EOF
/// @param opts      Optional parameters:
///                  - `id`: optional group id string
///                  - `merge`: (boolean, default false) merge into an existing matching group
///                  - `clamp`: (boolean, default false) clamp out-of-bounds live ranges
///                  - `path`: optional virtual path string
///                  - `filetype`: optional virtual filetype string
///                  - `total_lines`: optional virtual file line count
///                  - `show_lnum`: (boolean, default true) display line numbers in gutter
///                  - `replace_group`: 0-indexed group index to replace atomically
/// @param[out] err  Error details, if any
void nvim_buf_add_slice(Buffer buf, Object src, Integer start_row, Integer end_row,
                        Dict(add_slice) *opts, Error *err)
  FUNC_API_SINCE(15)
  FUNC_API_TEXTLOCK
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return;
  }
  if (!buf_is_slice(b)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return;
  }

  bool merge = (opts != NULL && HAS_KEY(opts, add_slice, merge)) ? opts->merge : false;
  bool clamp = (opts != NULL && HAS_KEY(opts, add_slice, clamp)) ? opts->clamp : false;
  bool show_lnum = (opts != NULL && HAS_KEY(opts, add_slice, show_lnum)) ? opts->show_lnum : true;
  bool has_id = (opts != NULL && HAS_KEY(opts, add_slice, id));
  bool has_path = (opts != NULL && HAS_KEY(opts, add_slice, path));
  bool has_ft = (opts != NULL && HAS_KEY(opts, add_slice, filetype));
  bool has_total = (opts != NULL && HAS_KEY(opts, add_slice, total_lines));
  bool has_replace = (opts != NULL && HAS_KEY(opts, add_slice, replace_group));
  Integer replace_idx = has_replace ? opts->replace_group : -1;

  if (has_replace && merge) {
    api_set_error(err, kErrorTypeValidation, "'replace_group' cannot be combined with 'merge'");
    return;
  }

  bufref_T target_ref;
  set_bufref(&target_ref, b);

  if (b->b_ml.ml_mfp == NULL) {
    if (!buf_ensure_loaded(b)) {
      api_set_error(err, kErrorTypeException, "Failed to load multibuffer");
      return;
    }
    if (!bufref_valid(&target_ref) || !buf_is_slice(b) || b->b_ml.ml_mfp == NULL) {
      api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
      return;
    }
  }

  if (has_replace && (replace_idx < 0 || (size_t)replace_idx >= kv_size(b->b_slices->groups))) {
    api_set_error(err, kErrorTypeValidation, "'replace_group' index out of bounds");
    return;
  }

  if (src.type == kObjectTypeInteger || src.type == kObjectTypeBuffer) {
    if (has_path || has_ft || has_total) {
      api_set_error(err, kErrorTypeValidation,
                    "Virtual-only options ('path', 'filetype', 'total_lines') are not allowed "
                    "for live buffer slices");
      return;
    }

    buf_T *sbuf = find_buffer_by_handle((Buffer)src.data.integer, err);
    if (!sbuf || !mbuf_validate_source_buf(b, sbuf, err)) {
      return;
    }

    bufref_T src_ref;
    set_bufref(&src_ref, sbuf);
    if (sbuf->b_ml.ml_mfp == NULL && !buf_ensure_loaded(sbuf)) {
      api_set_error(err, kErrorTypeException, "Failed to load source buffer");
      return;
    }
    if (!bufref_valid(&target_ref) || !buf_is_slice(b) || b->b_ml.ml_mfp == NULL) {
      api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
      return;
    }
    if (!bufref_valid(&src_ref) || sbuf->b_ml.ml_mfp == NULL || buf_is_slice(sbuf)) {
      api_set_error(err, kErrorTypeException, "Source buffer became invalid while loading");
      return;
    }
    if (has_replace && (size_t)replace_idx >= kv_size(b->b_slices->groups)) {
      api_set_error(err, kErrorTypeValidation, "'replace_group' index out of bounds");
      return;
    }

    linenr_T src_start = 0;
    linenr_T src_end = 0;
    if (!mbuf_normalize_range(sbuf, start_row, end_row, clamp, &src_start, &src_end, err)) {
      return;
    }

    linenr_T old_line_count = b->b_ml.ml_line_count;
    buf_interval_T it = {
      .src_start = src_start,
      .src_end = src_end,
      .slice_start = 0,
      .slice_end = 0,
      .virt_lines = NULL,
      .virt_lens = NULL,
      .virt_count = 0,
    };

    if (has_replace) {
      buf_group_T *old_g = &kv_A(b->b_slices->groups, (size_t)replace_idx);
      buf_T *old_src = old_g->is_virtual ? NULL : old_g->src_buf;
      slice_free_group(old_g);

      buf_group_T new_g = {
        .src_buf = sbuf,
        .id = has_id ? xmemdupz(opts->id.data, opts->id.size) : NULL,
        .path = NULL,
        .filetype = NULL,
        .is_virtual = false,
        .show_lnum = show_lnum,
        .total_lines = 0,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };
      kv_push(new_g.intervals, it);
      kv_A(b->b_slices->groups, (size_t)replace_idx) = new_g;
      if (old_src != NULL && old_src != sbuf) {
        slice_sync_observer(b, old_src);
      }
      slice_observer_add(sbuf, b);
    } else if (merge) {
      buf_group_T *existing = NULL;
      for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
        buf_group_T *cand = &kv_A(b->b_slices->groups, gi);
        if (!cand->is_virtual && cand->src_buf == sbuf) {
          if (!has_id
              || (cand->id != NULL && strlen(cand->id) == opts->id.size
                  && memcmp(cand->id, opts->id.data, opts->id.size) == 0)) {
            existing = cand;
            break;
          }
        }
      }
      if (existing != NULL) {
        kv_push(existing->intervals, it);
        slice_normalize_intervals(existing);
      } else {
        buf_group_T g = {
          .src_buf = sbuf,
          .id = has_id ? xmemdupz(opts->id.data, opts->id.size) : NULL,
          .path = NULL,
          .filetype = NULL,
          .is_virtual = false,
          .show_lnum = show_lnum,
          .total_lines = 0,
          .intervals = KV_INITIAL_VALUE,
          .group_slice_start = 0,
          .group_slice_end = 0,
        };
        kv_push(g.intervals, it);
        kv_push(b->b_slices->groups, g);
        slice_observer_add(sbuf, b);
      }
    } else {
      buf_group_T g = {
        .src_buf = sbuf,
        .id = has_id ? xmemdupz(opts->id.data, opts->id.size) : NULL,
        .path = NULL,
        .filetype = NULL,
        .is_virtual = false,
        .show_lnum = show_lnum,
        .total_lines = 0,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };
      kv_push(g.intervals, it);
      kv_push(b->b_slices->groups, g);
      slice_observer_add(sbuf, b);
    }

    slice_reindex(b);
    mbuf_notify_structure_change(b, old_line_count);
    if (bufref_valid(&target_ref)) {
      redraw_buf_later(b, UPD_NOT_VALID);
    }
    return;
  }

  if (src.type == kObjectTypeArray) {
    Array lines_arr = src.data.array;
    if (has_total && (opts->total_lines < 0 || opts->total_lines > MAXLNUM)) {
      api_set_error(err, kErrorTypeValidation, "'total_lines' out of bounds");
      return;
    }
    if (start_row < 0 || start_row >= MAXLNUM
        || (int64_t)lines_arr.size > (int64_t)MAXLNUM - start_row) {
      api_set_error(err, kErrorTypeValidation, "Virtual slice 'start_row' out of bounds");
      return;
    }
    if (end_row != -1 && end_row != start_row + (int64_t)lines_arr.size) {
      api_set_error(err, kErrorTypeValidation,
                    "'end_row' must be -1 or start_row + #lines for virtual slices");
      return;
    }

    buf_interval_T it;
    if (!mbuf_parse_virtual_lines(lines_arr, start_row, &it, err)) {
      return;
    }

    linenr_T old_line_count = b->b_ml.ml_line_count;
    linenr_T tot = has_total ? (linenr_T)opts->total_lines : it.src_end;

    if (has_replace) {
      buf_group_T *old_g = &kv_A(b->b_slices->groups, (size_t)replace_idx);
      buf_T *old_src = old_g->is_virtual ? NULL : old_g->src_buf;
      slice_free_group(old_g);

      buf_group_T new_g = {
        .src_buf = NULL,
        .id = has_id ? xmemdupz(opts->id.data, opts->id.size) : NULL,
        .path = has_path ? xmemdupz(opts->path.data, opts->path.size) : NULL,
        .filetype = has_ft ? xmemdupz(opts->filetype.data, opts->filetype.size) : NULL,
        .is_virtual = true,
        .show_lnum = show_lnum,
        .total_lines = tot,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };
      kv_push(new_g.intervals, it);
      kv_A(b->b_slices->groups, (size_t)replace_idx) = new_g;
      if (old_src != NULL) {
        slice_sync_observer(b, old_src);
      }
    } else if (merge && has_id) {
      buf_group_T *existing = NULL;
      for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
        buf_group_T *cand = &kv_A(b->b_slices->groups, gi);
        if (cand->is_virtual && cand->id != NULL
            && strlen(cand->id) == opts->id.size
            && memcmp(cand->id, opts->id.data, opts->id.size) == 0) {
          existing = cand;
          break;
        }
      }
      if (existing != NULL) {
        kv_push(existing->intervals, it);
        if (has_total) {
          existing->total_lines = (linenr_T)opts->total_lines;
        } else if (it.src_end > existing->total_lines) {
          existing->total_lines = it.src_end;
        }
      } else {
        buf_group_T g = {
          .src_buf = NULL,
          .id = xmemdupz(opts->id.data, opts->id.size),
          .path = has_path ? xmemdupz(opts->path.data, opts->path.size) : NULL,
          .filetype = has_ft ? xmemdupz(opts->filetype.data, opts->filetype.size) : NULL,
          .is_virtual = true,
          .show_lnum = show_lnum,
          .total_lines = tot,
          .intervals = KV_INITIAL_VALUE,
          .group_slice_start = 0,
          .group_slice_end = 0,
        };
        kv_push(g.intervals, it);
        kv_push(b->b_slices->groups, g);
      }
    } else {
      buf_group_T g = {
        .src_buf = NULL,
        .id = has_id ? xmemdupz(opts->id.data, opts->id.size) : NULL,
        .path = has_path ? xmemdupz(opts->path.data, opts->path.size) : NULL,
        .filetype = has_ft ? xmemdupz(opts->filetype.data, opts->filetype.size) : NULL,
        .is_virtual = true,
        .show_lnum = show_lnum,
        .total_lines = tot,
        .intervals = KV_INITIAL_VALUE,
        .group_slice_start = 0,
        .group_slice_end = 0,
      };
      kv_push(g.intervals, it);
      kv_push(b->b_slices->groups, g);
    }

    slice_reindex(b);
    mbuf_notify_structure_change(b, old_line_count);
    if (bufref_valid(&target_ref)) {
      redraw_buf_later(b, UPD_NOT_VALID);
    }
    return;
  }

  api_set_error(err, kErrorTypeValidation, "'src' must be a buffer handle or array of strings");
}

/// Deletes a slice, range of slices, or group from a multibuffer.
///
/// Specify exactly one selector mode in `opts`:
/// - `{ row = r }`: remove the slice containing 0-indexed mbuf row `r`.
/// - `{ start_row = s, end_row = e }`: remove all slices overlapping 0-indexed half-open
///   mbuf range `[s, e)` (`-1` = EOF).
/// - `{ buf = bufnr }` (with optional `start_row`, `end_row`): remove all groups for
///   `bufnr`, or subtract 0-indexed half-open source range `[start_row, end_row)` from them.
/// - `{ group = idx }`: remove 0-indexed group `idx`.
/// - `{ id = str }`: remove all groups matching `id`.
///
/// @param buf      Multibuffer handle, or 0 for current buffer
/// @param opts     Selector dictionary
/// @param[out] err Error details, if any
void nvim_buf_del_slice(Buffer buf, Dict(del_slice) *opts, Error *err)
  FUNC_API_SINCE(15)
  FUNC_API_TEXTLOCK
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return;
  }
  if (!buf_is_slice(b)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return;
  }
  if (opts == NULL) {
    api_set_error(err, kErrorTypeValidation,
                  "Must specify one of 'row', 'start_row'/'end_row', 'buf', 'group', or 'id'");
    return;
  }

  bool has_row = HAS_KEY(opts, del_slice, row);
  bool has_start = HAS_KEY(opts, del_slice, start_row);
  bool has_end = HAS_KEY(opts, del_slice, end_row);
  bool has_buf = HAS_KEY(opts, del_slice, buf);
  bool has_group = HAS_KEY(opts, del_slice, group);
  bool has_id = HAS_KEY(opts, del_slice, id);
  bool has_mbuf_range = !has_buf && (has_start || has_end);

  int mode_count = (int)has_row + (int)has_mbuf_range + (int)has_buf
                   + (int)has_group + (int)has_id;
  if (mode_count != 1) {
    api_set_error(err, kErrorTypeValidation,
                  "Must specify exactly one of 'row', 'start_row'/'end_row', 'buf', "
                  "'group', or 'id'");
    return;
  }

  bufref_T target_ref;
  set_bufref(&target_ref, b);
  if (b->b_ml.ml_mfp == NULL) {
    if (!buf_ensure_loaded(b)) {
      api_set_error(err, kErrorTypeException, "Failed to load multibuffer");
      return;
    }
    if (!bufref_valid(&target_ref) || !buf_is_slice(b) || b->b_ml.ml_mfp == NULL) {
      api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
      return;
    }
  }
  linenr_T old_line_count = b->b_ml.ml_line_count;

  if (has_group) {
    if (opts->group < 0 || (size_t)opts->group >= kv_size(b->b_slices->groups)) {
      api_set_error(err, kErrorTypeValidation, "'group' index out of bounds");
      return;
    }
    buf_group_T *g = &kv_A(b->b_slices->groups, (size_t)opts->group);
    for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
      slice_free_interval(&kv_A(g->intervals, ii));
    }
    kv_size(g->intervals) = 0;
  } else if (has_id) {
    bool found = false;
    for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
      buf_group_T *g = &kv_A(b->b_slices->groups, gi);
      if (g->id != NULL && strlen(g->id) == opts->id.size
          && memcmp(g->id, opts->id.data, opts->id.size) == 0) {
        for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
          slice_free_interval(&kv_A(g->intervals, ii));
        }
        kv_size(g->intervals) = 0;
        found = true;
      }
    }
    if (!found) {
      api_set_error(err, kErrorTypeValidation, "Group id not found in multibuffer");
      return;
    }
  } else if (has_buf) {
    if (has_start != has_end) {
      api_set_error(err, kErrorTypeValidation,
                    "Both 'start_row' and 'end_row' must be specified when subtracting a range");
      return;
    }
    buf_T *sbuf = find_buffer_by_handle(opts->buf, err);
    if (!sbuf) {
      return;
    }
    if (!slice_has_source(b, sbuf)) {
      api_set_error(err, kErrorTypeValidation, "Buffer not found in multibuffer");
      return;
    }
    linenr_T sub_start = 0;
    linenr_T sub_end = 0;
    if (has_start) {
      if (sbuf->b_ml.ml_mfp == NULL) {
        api_set_error(err, kErrorTypeException, "Source buffer is not loaded");
        return;
      }
      if (!mbuf_normalize_range(sbuf, opts->start_row, opts->end_row, false,
                                &sub_start, &sub_end, err)) {
        return;
      }
    }
    for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
      buf_group_T *g = &kv_A(b->b_slices->groups, gi);
      if (!g->is_virtual && g->src_buf == sbuf) {
        if (has_start) {
          slice_subtract_interval(g, sub_start, sub_end);
        } else {
          kv_size(g->intervals) = 0;
        }
      }
    }
  } else if (has_row) {
    if (kv_size(b->b_slices->flat) == 0 || opts->row < 0
        || opts->row >= b->b_ml.ml_line_count) {
      api_set_error(err, kErrorTypeValidation, "'row' out of bounds");
      return;
    }
    buf_slice_entry_T *e = slice_find_flat(b, (linenr_T)(opts->row + 1));
    if (e == NULL) {
      api_set_error(err, kErrorTypeValidation, "No slice found at the specified row");
      return;
    }
    buf_group_T *g = &kv_A(b->b_slices->groups, e->group_idx);
    size_t idx = e->interval_idx;
    slice_free_interval(&kv_A(g->intervals, idx));
    for (size_t j = idx; j + 1 < kv_size(g->intervals); j++) {
      kv_A(g->intervals, j) = kv_A(g->intervals, j + 1);
    }
    kv_size(g->intervals)--;
  } else {
    // has_mbuf_range
    if (!has_start || !has_end) {
      api_set_error(err, kErrorTypeValidation,
                    "Both 'start_row' and 'end_row' must be specified");
      return;
    }
    if (kv_size(b->b_slices->flat) == 0) {
      api_set_error(err, kErrorTypeValidation, "Multibuffer has no slices");
      return;
    }
    linenr_T del_start = 0;
    linenr_T del_end = 0;
    if (!mbuf_normalize_range(b, opts->start_row, opts->end_row, false,
                              &del_start, &del_end, err)) {
      return;
    }
    for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
      buf_group_T *g = &kv_A(b->b_slices->groups, gi);
      size_t w = 0;
      for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
        buf_interval_T cur = kv_A(g->intervals, ii);
        if (cur.slice_end < del_start || cur.slice_start > del_end) {
          kv_A(g->intervals, w++) = cur;
        } else {
          slice_free_interval(&cur);
        }
      }
      kv_size(g->intervals) = w;
    }
  }

  slice_reindex(b);
  mbuf_notify_structure_change(b, old_line_count);
  if (bufref_valid(&target_ref)) {
    redraw_buf_later(b, UPD_NOT_VALID);
  }
}

typedef struct {
  handle_T win_handle;
  buf_T *src_buf;
  linenr_T src_lnum;
  size_t group_idx;
} mbuf_win_cursor_save_T;

/// Atomically resizes (expands or shrinks) the live slice containing 0-indexed `row`.
///
/// Offsets are applied to the slice's source range:
/// - `delta_start < 0` expands upward; `delta_start > 0` shrinks top.
/// - `delta_end > 0` expands downward; `delta_end < 0` shrinks bottom.
///
/// Bounds clamp to the source buffer `[0, line_count)`. Adjacent/overlapping intervals
/// in the same group automatically merge; shrinking to empty removes the slice.
/// Cursor positions are preserved on the same source line across all windows viewing `buf`.
///
/// @param buf         Multibuffer handle, or 0 for current buffer
/// @param row         0-indexed row in multibuffer
/// @param delta_start Offset applied to slice start
/// @param delta_end   Offset applied to slice end
/// @param opts        Optional parameters (unused)
/// @param[out] err    Error details, if any
void nvim_buf_resize_slice(Buffer buf, Integer row, Integer delta_start, Integer delta_end,
                           Dict(empty) *opts FUNC_ATTR_UNUSED, Error *err)
  FUNC_API_SINCE(15)
  FUNC_API_TEXTLOCK
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return;
  }
  if (!buf_is_slice(b)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return;
  }
  bufref_T target_ref;
  set_bufref(&target_ref, b);
  if (b->b_ml.ml_mfp == NULL) {
    if (!buf_ensure_loaded(b)) {
      api_set_error(err, kErrorTypeException, "Failed to load multibuffer");
      return;
    }
    if (!bufref_valid(&target_ref) || !buf_is_slice(b) || b->b_ml.ml_mfp == NULL) {
      api_set_error(err, kErrorTypeException, "Target multibuffer became invalid while loading");
      return;
    }
  }
  if (kv_size(b->b_slices->flat) == 0 || row < 0 || row >= b->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "'row' out of bounds");
    return;
  }

  buf_slice_entry_T *entry = slice_find_flat(b, (linenr_T)(row + 1));
  if (entry == NULL) {
    api_set_error(err, kErrorTypeValidation, "No slice found at the specified row");
    return;
  }

  size_t group_idx = entry->group_idx;
  size_t interval_idx = entry->interval_idx;
  buf_group_T *g = &kv_A(b->b_slices->groups, group_idx);
  if (g->is_virtual || g->src_buf == NULL || g->src_buf->b_ml.ml_mfp == NULL) {
    api_set_error(err, kErrorTypeValidation, "Cannot resize a virtual or unloaded slice");
    return;
  }

  buf_interval_T *it = &kv_A(g->intervals, interval_idx);
  int64_t old_start = it->src_start;
  int64_t old_end = it->src_end;

  // Overflow-safe int64_t range arithmetic
  int64_t new_start;
  if (delta_start < 0 && old_start < INT64_MIN - delta_start) {
    new_start = 1;
  } else if (delta_start > 0 && old_start > INT64_MAX - delta_start) {
    new_start = INT64_MAX;
  } else {
    new_start = old_start + delta_start;
  }

  int64_t new_end;
  if (delta_end < 0 && old_end < INT64_MIN - delta_end) {
    new_end = 0;
  } else if (delta_end > 0 && old_end > INT64_MAX - delta_end) {
    new_end = INT64_MAX;
  } else {
    new_end = old_end + delta_end;
  }

  if (new_start < 1) {
    new_start = 1;
  }
  if (new_end > g->src_buf->b_ml.ml_line_count) {
    new_end = g->src_buf->b_ml.ml_line_count;
  }

  // Snapshot source positions of cursors in ALL windows currently displaying `b`
  // BEFORE slice_reindex() can compact/free groups.
  kvec_t(mbuf_win_cursor_save_T) saved_cursors = KV_INITIAL_VALUE;
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer == b) {
      buf_slice_entry_T *ce = slice_find_flat(b, wp->w_cursor.lnum);
      if (ce != NULL) {
        buf_group_T *cg = &kv_A(b->b_slices->groups, ce->group_idx);
        if (!cg->is_virtual && cg->src_buf != NULL) {
          mbuf_win_cursor_save_T sc = {
            .win_handle = wp->handle,
            .src_buf = cg->src_buf,
            .src_lnum = ce->src_start + (wp->w_cursor.lnum - ce->slice_start),
            .group_idx = ce->group_idx,
          };
          kv_push(saved_cursors, sc);
        }
      }
    }
  }

  linenr_T old_line_count = b->b_ml.ml_line_count;

  if (new_start > new_end) {
    for (size_t j = interval_idx; j + 1 < kv_size(g->intervals); j++) {
      kv_A(g->intervals, j) = kv_A(g->intervals, j + 1);
    }
    kv_size(g->intervals)--;
  } else {
    it->src_start = (linenr_T)new_start;
    it->src_end = (linenr_T)new_end;
    slice_normalize_intervals(g);
  }

  slice_reindex(b);

  // Restore cursors onto their exact original source lines across all windows
  for (size_t si = 0; si < kv_size(saved_cursors); si++) {
    mbuf_win_cursor_save_T sc = kv_A(saved_cursors, si);
    win_T *wp = handle_get_window(sc.win_handle);
    if (wp == NULL || wp->w_buffer != b) {
      continue;
    }
    linenr_T restored = 0;
    // Prefer the same group index if it still belongs to the same src_buf
    if (sc.group_idx < kv_size(b->b_slices->groups)) {
      buf_group_T *cg = &kv_A(b->b_slices->groups, sc.group_idx);
      if (!cg->is_virtual && cg->src_buf == sc.src_buf) {
        for (size_t ii = 0; ii < kv_size(cg->intervals); ii++) {
          buf_interval_T cit = kv_A(cg->intervals, ii);
          if (sc.src_lnum >= cit.src_start && sc.src_lnum <= cit.src_end) {
            restored = cit.slice_start + (sc.src_lnum - cit.src_start);
            break;
          }
        }
      }
    }
    if (restored == 0) {
      int mb_row = slice_src_row_to_mbuf_row(b, sc.src_buf, (int)(sc.src_lnum - 1));
      if (mb_row >= 0) {
        restored = (linenr_T)(mb_row + 1);
      }
    }
    if (restored >= 1 && restored <= b->b_ml.ml_line_count) {
      wp->w_cursor.lnum = restored;
      check_cursor_col(wp);
      changed_cline_bef_curs(wp);
    }
  }
  kv_destroy(saved_cursors);

  mbuf_notify_structure_change(b, old_line_count);
  if (bufref_valid(&target_ref)) {
    redraw_buf_later(b, UPD_NOT_VALID);
  }
}

/// Gets O(log S) slice and gap metadata for 0-indexed `row` in a multibuffer.
///
/// @param buf      Multibuffer handle, or 0 for current buffer
/// @param row      0-indexed row in multibuffer
/// @param opts     Optional parameters (unused)
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Dictionary with fields `buf`, `id`, `path`, `filetype`, `is_virtual`,
///         `show_lnum`, `src_row`, `src_start`, `src_end`, `slice_start`, `slice_end`,
///         `group_idx`, `slice_idx`, `total_lines`, `hidden_above`, `hidden_below`,
///         `prev_src_end`, `next_src_start` (all row values 0-indexed, ends exclusive).
Dict nvim_buf_get_slice_info(Buffer buf, Integer row, Dict(empty) *opts FUNC_ATTR_UNUSED,
                             Arena *arena, Error *err)
  FUNC_API_SINCE(15)
{
  Dict rv = ARRAY_DICT_INIT;
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return rv;
  }
  if (!buf_is_slice(b)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return rv;
  }
  if (row < 0 || row >= b->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "'row' out of bounds");
    return rv;
  }
  if (kv_size(b->b_slices->flat) == 0) {
    return rv;
  }

  buf_slice_entry_T *entry = slice_find_flat(b, (linenr_T)(row + 1));
  if (entry == NULL) {
    api_set_error(err, kErrorTypeValidation, "No slice found at the specified row");
    return rv;
  }

  buf_group_T *g = &kv_A(b->b_slices->groups, entry->group_idx);
  buf_interval_T *it = &kv_A(g->intervals, entry->interval_idx);

  Buffer src_bnum = (g->is_virtual || g->src_buf == NULL) ? 0 : g->src_buf->b_fnum;
  int64_t src_start = (int64_t)it->src_start - 1;
  int64_t src_end = (int64_t)it->src_end;
  int64_t slice_start = (int64_t)it->slice_start - 1;
  int64_t slice_end = (int64_t)it->slice_end;
  int64_t src_row = src_start + (row - slice_start);
  int64_t total_lines = g->is_virtual
                        ? (int64_t)g->total_lines
                        : (g->src_buf != NULL && g->src_buf->b_ml.ml_mfp != NULL
                           ? (int64_t)g->src_buf->b_ml.ml_line_count : 0);
  int64_t prev_src_end = (entry->interval_idx > 0)
                         ? (int64_t)kv_A(g->intervals, entry->interval_idx - 1).src_end
                         : 0;
  int64_t next_src_start = (entry->interval_idx + 1 < kv_size(g->intervals))
                           ? (int64_t)kv_A(g->intervals, entry->interval_idx + 1).src_start - 1
                           : total_lines;
  int64_t hidden_above = src_start > prev_src_end ? (src_start - prev_src_end) : 0;
  int64_t hidden_below = next_src_start > src_end ? (next_src_start - src_end) : 0;

  rv = arena_dict(arena, 18);
  PUT_C(rv, "buf", INTEGER_OBJ(src_bnum));
  if (g->id != NULL) {
    PUT_C(rv, "id", CSTR_AS_OBJ(arena_strdup(arena, g->id)));
  }
  if (g->path != NULL) {
    PUT_C(rv, "path", CSTR_AS_OBJ(arena_strdup(arena, g->path)));
  }
  if (g->filetype != NULL) {
    PUT_C(rv, "filetype", CSTR_AS_OBJ(arena_strdup(arena, g->filetype)));
  }
  PUT_C(rv, "is_virtual", BOOLEAN_OBJ(g->is_virtual));
  PUT_C(rv, "show_lnum", BOOLEAN_OBJ(g->show_lnum));
  PUT_C(rv, "src_row", INTEGER_OBJ(src_row));
  PUT_C(rv, "src_start", INTEGER_OBJ(src_start));
  PUT_C(rv, "src_end", INTEGER_OBJ(src_end));
  PUT_C(rv, "slice_start", INTEGER_OBJ(slice_start));
  PUT_C(rv, "slice_end", INTEGER_OBJ(slice_end));
  PUT_C(rv, "group_idx", INTEGER_OBJ((Integer)entry->group_idx));
  PUT_C(rv, "slice_idx", INTEGER_OBJ((Integer)entry->interval_idx));
  PUT_C(rv, "total_lines", INTEGER_OBJ(total_lines));
  PUT_C(rv, "hidden_above", INTEGER_OBJ(hidden_above));
  PUT_C(rv, "hidden_below", INTEGER_OBJ(hidden_below));
  PUT_C(rv, "prev_src_end", INTEGER_OBJ(prev_src_end));
  PUT_C(rv, "next_src_start", INTEGER_OBJ(next_src_start));
  return rv;
}

/// Bidirectionally maps a 0-indexed `[row, col]` position between a multibuffer and its sources.
///
/// Forward mode (default, `opts.reverse = false`):
/// - Maps multibuffer `(row, col)` -> `{ buf, row, col, is_virtual, group_idx, slice_idx }`,
///   or `vim.NIL` if unmapped.
///
/// Reverse mode (`opts.reverse = true`, requires `opts.src_buf`):
/// - Maps source buffer `(row, col)` -> `{ row, col, group_idx, slice_idx }`,
///   or an array of all matches when `opts.all = true`, or `vim.NIL` if unmapped.
///
/// @param buf      Multibuffer handle, or 0 for current buffer
/// @param pos      2-element array `[row, col]` (both 0-indexed)
/// @param opts     Optional parameters:
///                 - `src_buf`: source buffer handle (required when `reverse = true`)
///                 - `reverse`: (boolean, default false) map from source to multibuffer
///                 - `all`: (boolean, default false) return all matches in reverse mode
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Mapped position dict, array of dicts (when `reverse` and `all`), or `NIL`
Object nvim_buf_map_pos(Buffer buf, Array pos, Dict(map_pos) *opts, Arena *arena, Error *err)
  FUNC_API_SINCE(15)
{
  buf_T *b = find_buffer_by_handle(buf, err);
  if (!b) {
    return NIL;
  }

  if (pos.size != 2 || pos.items[0].type != kObjectTypeInteger
      || pos.items[1].type != kObjectTypeInteger) {
    api_set_error(err, kErrorTypeValidation, "'pos' must be a 2-element array [row, col]");
    return NIL;
  }

  Integer row = pos.items[0].data.integer;
  Integer col = pos.items[1].data.integer;
  if (row < 0 || row >= MAXLNUM) {
    api_set_error(err, kErrorTypeValidation, "Row index out of bounds");
    return NIL;
  }
  if (col < 0) {
    api_set_error(err, kErrorTypeValidation, "Column index out of bounds");
    return NIL;
  }

  bool reverse = (opts != NULL && HAS_KEY(opts, map_pos, reverse)) ? opts->reverse : false;
  bool all = (opts != NULL && HAS_KEY(opts, map_pos, all)) ? opts->all : false;

  if (!reverse) {
    if (!buf_is_slice(b) || kv_size(b->b_slices->flat) == 0 || row >= b->b_ml.ml_line_count) {
      return NIL;
    }
    buf_slice_entry_T *e = slice_find_flat(b, (linenr_T)(row + 1));
    if (e == NULL) {
      return NIL;
    }
    buf_group_T *g = &kv_A(b->b_slices->groups, e->group_idx);
    Buffer src_bnum = (g->is_virtual || g->src_buf == NULL) ? 0 : g->src_buf->b_fnum;
    Integer src_row = (Integer)(e->src_start - 1) + (row - (Integer)(e->slice_start - 1));

    Dict rv = arena_dict(arena, 6);
    PUT_C(rv, "buf", INTEGER_OBJ(src_bnum));
    PUT_C(rv, "row", INTEGER_OBJ(src_row));
    PUT_C(rv, "col", INTEGER_OBJ(col));
    PUT_C(rv, "is_virtual", BOOLEAN_OBJ(g->is_virtual));
    PUT_C(rv, "group_idx", INTEGER_OBJ((Integer)e->group_idx));
    PUT_C(rv, "slice_idx", INTEGER_OBJ((Integer)e->interval_idx));
    return DICT_OBJ(rv);
  }

  // Reverse mapping: (src_buf, row, col) -> mbuf row(s)
  if (opts == NULL || !HAS_KEY(opts, map_pos, src_buf)) {
    api_set_error(err, kErrorTypeValidation, "'src_buf' is required when 'reverse' is true");
    return NIL;
  }
  buf_T *sbuf = find_buffer_by_handle(opts->src_buf, err);
  if (!sbuf) {
    return NIL;
  }
  if (!buf_is_slice(b) || !slice_has_source(b, sbuf)) {
    return all ? ARRAY_OBJ((Array)ARRAY_DICT_INIT) : NIL;
  }

  linenr_T src_lnum = (linenr_T)(row + 1);
  kvec_t(Object) matches = KV_INITIAL_VALUE;

  for (size_t gi = 0; gi < kv_size(b->b_slices->groups); gi++) {
    buf_group_T *g = &kv_A(b->b_slices->groups, gi);
    if (g->is_virtual || g->src_buf != sbuf) {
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
        Integer mb_row = (Integer)(it->slice_start - 1) + (row - (Integer)(it->src_start - 1));
        Dict m = arena_dict(arena, 4);
        PUT_C(m, "row", INTEGER_OBJ(mb_row));
        PUT_C(m, "col", INTEGER_OBJ(col));
        PUT_C(m, "group_idx", INTEGER_OBJ((Integer)gi));
        PUT_C(m, "slice_idx", INTEGER_OBJ((Integer)mid));
        if (!all) {
          kv_destroy(matches);
          return DICT_OBJ(m);
        }
        kv_push(matches, DICT_OBJ(m));
        break;
      }
    }
  }

  if (kv_size(matches) == 0) {
    kv_destroy(matches);
    return all ? ARRAY_OBJ((Array)ARRAY_DICT_INIT) : NIL;
  }

  Array rv = arena_array(arena, kv_size(matches));
  for (size_t i = 0; i < kv_size(matches); i++) {
    ADD_C(rv, kv_A(matches, i));
  }
  kv_destroy(matches);
  return ARRAY_OBJ(rv);
}
