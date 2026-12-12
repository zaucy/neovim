// Some of this code was adapted from 'if_py_both.h' from the original
// vim source

#include <lauxlib.h>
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

  if (buf_is_slice(b)) {
    if (end > start) {
      buf_interval_T *it1 = slice_find_interval(b, (linenr_T)start, NULL);
      buf_interval_T *it2 = slice_find_interval(b, (linenr_T)(end - 1), NULL);
      if (it1 == NULL || it2 == NULL || it1 != it2) {
        api_set_error(err, kErrorTypeValidation, "Cannot operate across slice boundaries");
        return;
      }
    } else {
      buf_interval_T *it = slice_find_interval(b, (linenr_T)(start == 1 ? 1 : start - 1), NULL);
      if (it == NULL) {
        api_set_error(err, kErrorTypeValidation, "Cannot operate across slice boundaries");
        return;
      }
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

    if (u_save_buf(b, (linenr_T)(start - 1), (linenr_T)end) == FAIL) {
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

      if (ml_append_buf(b, (linenr_T)lnum, new_lines[i], 0, false) == FAIL) {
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
    buf_interval_T *it1 = slice_find_interval(b, (linenr_T)start_row, NULL);
    buf_interval_T *it2 = slice_find_interval(b, (linenr_T)end_row, NULL);
    if (it1 == NULL || it2 == NULL || it1 != it2) {
      api_set_error(err, kErrorTypeValidation, "Cannot operate across slice boundaries");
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

/// Configures an existing buffer as a multibuffer.
///
/// @param buffer   Buffer handle, or 0 for current buffer
/// @param groups   Array of group dictionaries { buf = bufnr, header = "..." (optional), slices = { {s, e}, ... } }
/// @param opts     Optional parameters (e.g. { header = "..." })
/// @param[out] err Error details, if any
/// @return true on success
Boolean nvim_buf_set_mbuf(Buffer buffer, Array groups, Dict(set_mbuf) *opts, Error *err)
  FUNC_API_SINCE(16)
{
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return false;
  }

  if (!buf_is_slice(buf) && buf->b_ffname != NULL) {
    api_set_error(err, kErrorTypeValidation, "Cannot turn loaded file buffer into a slice buffer");
    return false;
  }

  if (buf->b_ml.ml_mfp == NULL && !buf_ensure_loaded(buf)) {
    api_set_error(err, kErrorTypeException, "Failed to load buffer");
    return false;
  }

  if (groups.size == 0) {
    bool was_slice = buf_is_slice(buf);
    slice_clear(buf);
    if (was_slice) {
      bufref_T bufref;
      set_bufref(&bufref, buf);
      CtxSwitch aco = { 0 };
      bool switched = false;
      if (buf != curbuf) {
        ctx_switch(&aco, NULL, NULL, buf, 0);
        switched = true;
      }
      set_option_value(kOptBuftype, STATIC_CSTR_AS_OBJ(""), OPT_LOCAL, true, NULL);
      if (switched) {
        ctx_restore(&aco);
      }
      if (!bufref_valid(&bufref)) {
        return false;
      }
    }
    FOR_ALL_TAB_WINDOWS(tp, wp) {
      if (wp->w_buffer == buf) {
        check_cursor_lnum(wp);
      }
    }
    redraw_buf_later(buf, UPD_NOT_VALID);
    return true;
  }

  buf_slices_T *new_slices = xmalloc(sizeof(buf_slices_T));
  kv_init(new_slices->groups);
  new_slices->header_ns_id = 0;
  kv_init(new_slices->win_namespaces);

  for (size_t i = 0; i < groups.size; i++) {
    if (groups.items[i].type != kObjectTypeDict) {
      api_set_error(err, kErrorTypeValidation, "Group item must be a dictionary");
      goto error_cleanup;
    }
    Dict d = groups.items[i].data.dict;
    Buffer src_buf_handle = -1;
    char *custom_header = NULL;
    Array slices_arr = ARRAY_DICT_INIT;
    bool has_slices = false;

    for (size_t j = 0; j < d.size; j++) {
      String key = d.items[j].key;
      Object val = d.items[j].value;
      if (strcmp(key.data, "buf") == 0 || strcmp(key.data, "buffer") == 0) {
        if (val.type == kObjectTypeInteger || val.type == kObjectTypeBuffer) {
          src_buf_handle = (Buffer)val.data.integer;
        }
      } else if (strcmp(key.data, "header") == 0) {
        if (val.type == kObjectTypeString) {
          custom_header = xmemdupz(val.data.string.data, val.data.string.size);
        }
      } else if (strcmp(key.data, "slices") == 0) {
        if (val.type == kObjectTypeArray) {
          slices_arr = val.data.array;
          has_slices = true;
        }
      }
    }

    if (src_buf_handle < 0) {
      xfree(custom_header);
      api_set_error(err, kErrorTypeValidation, "Group dictionary missing 'buf'");
      goto error_cleanup;
    }

    buf_T *sbuf = find_buffer_by_handle(src_buf_handle, err);
    if (!sbuf) {
      xfree(custom_header);
      goto error_cleanup;
    }

    if (sbuf == buf) {
      xfree(custom_header);
      api_set_error(err, kErrorTypeValidation, "Cannot use buffer as its own slice");
      goto error_cleanup;
    }

    if (buf_is_slice(sbuf)) {
      xfree(custom_header);
      api_set_error(err, kErrorTypeValidation, "Cannot use a slice buffer as a slice source");
      goto error_cleanup;
    }

    if (sbuf->b_ml.ml_mfp == NULL && !buf_ensure_loaded(sbuf)) {
      xfree(custom_header);
      api_set_error(err, kErrorTypeValidation, "Source buffer not loaded");
      goto error_cleanup;
    }

    if (!has_slices || slices_arr.size == 0) {
      xfree(custom_header);
      api_set_error(err, kErrorTypeValidation, "Group dictionary missing 'slices'");
      goto error_cleanup;
    }

    buf_group_T g;
    g.src_buf = sbuf;
    set_bufref(&g.src_bufref, sbuf);
    g.header = custom_header;
    kv_init(g.intervals);
    g.group_slice_start = 0;
    g.group_slice_end = 0;

    for (size_t si = 0; si < slices_arr.size; si++) {
      Object sitem = slices_arr.items[si];
      linenr_T start_line = 0;
      linenr_T end_line = 0;
      if (sitem.type == kObjectTypeArray && sitem.data.array.size == 2
          && sitem.data.array.items[0].type == kObjectTypeInteger
          && sitem.data.array.items[1].type == kObjectTypeInteger) {
        start_line = (linenr_T)sitem.data.array.items[0].data.integer;
        end_line = (linenr_T)sitem.data.array.items[1].data.integer;
      } else if (sitem.type == kObjectTypeDict) {
        Dict sd = sitem.data.dict;
        for (size_t k = 0; k < sd.size; k++) {
          String skey = sd.items[k].key;
          Object sval = sd.items[k].value;
          if (strcmp(skey.data, "start") == 0 || strcmp(skey.data, "start_line") == 0) {
            if (sval.type == kObjectTypeInteger) {
              start_line = (linenr_T)sval.data.integer;
            }
          } else if (strcmp(skey.data, "end") == 0 || strcmp(skey.data, "end_line") == 0) {
            if (sval.type == kObjectTypeInteger) {
              end_line = (linenr_T)sval.data.integer;
            }
          }
        }
      } else {
        kv_destroy(g.intervals);
        xfree(custom_header);
        api_set_error(err, kErrorTypeValidation, "Slice must be an array of [start_line, end_line]");
        goto error_cleanup;
      }

      if (start_line < 1 || end_line < start_line || end_line > sbuf->b_ml.ml_line_count) {
        kv_destroy(g.intervals);
        xfree(custom_header);
        api_set_error(err, kErrorTypeValidation, "Slice line range out of bounds");
        goto error_cleanup;
      }

      buf_interval_T it = {
        .src_start = start_line,
        .src_end = end_line,
        .slice_start = 0,
        .slice_end = 0,
      };
      kv_push(g.intervals, it);
    }

    buf_group_T *existing_g = NULL;
    for (size_t eg = 0; eg < kv_size(new_slices->groups); eg++) {
      if (kv_A(new_slices->groups, eg).src_buf == sbuf) {
        existing_g = &kv_A(new_slices->groups, eg);
        break;
      }
    }

    if (existing_g != NULL) {
      if (custom_header != NULL) {
        xfree(existing_g->header);
        existing_g->header = custom_header;
      }
      for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
        kv_push(existing_g->intervals, kv_A(g.intervals, ii));
      }
      kv_destroy(g.intervals);
      slice_normalize_intervals(existing_g);
    } else {
      slice_normalize_intervals(&g);
      kv_push(new_slices->groups, g);
    }
  }

  if (buf_is_slice(buf) && !buf->b_u_synced) {
    u_sync(buf, true);
  }

  slice_clear(buf);
  buf->b_slices = new_slices;

  bufref_T bufref;
  set_bufref(&bufref, buf);
  CtxSwitch aco = { 0 };
  bool switched = false;
  if (buf != curbuf) {
    ctx_switch(&aco, NULL, NULL, buf, 0);
    switched = true;
  }
  if (opts != NULL && HAS_KEY(opts, set_mbuf, header)) {
    set_option_value(kOptMbufheader, STRING_OBJ(opts->header), OPT_LOCAL, true, NULL);
  }
  if (opts != NULL && HAS_KEY(opts, set_mbuf, separator)) {
    set_option_value(kOptMbufseparator, STRING_OBJ(opts->separator), OPT_LOCAL, true, NULL);
  }
  set_option_value(kOptBuftype, STATIC_CSTR_AS_OBJ("mbuf"), OPT_LOCAL, true, NULL);
  if (switched) {
    ctx_restore(&aco);
  }

  if (!bufref_valid(&bufref)) {
    return false;
  }

  slice_reindex(buf);
  buf_inc_changedtick(buf);
  slice_inherit_filetype(buf);
  redraw_buf_later(buf, UPD_NOT_VALID);
  return true;

error_cleanup:
  for (size_t i = 0; i < kv_size(new_slices->groups); i++) {
    buf_group_T *cg = &kv_A(new_slices->groups, i);
    xfree(cg->header);
    kv_destroy(cg->intervals);
  }
  kv_destroy(new_slices->groups);
  kv_destroy(new_slices->win_namespaces);
  xfree(new_slices);
  return false;
}

/// Gets the active group and slice configuration for a multibuffer.
///
/// @param buffer   Buffer handle, or 0 for current buffer
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Array of group dictionaries with resolved slice ranges
Array nvim_buf_get_mbuf(Buffer buffer, Arena *arena, Error *err)
  FUNC_API_SINCE(16)
{
  Array rv = ARRAY_DICT_INIT;
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return rv;
  }

  if (!buf_is_slice(buf)) {
    return rv;
  }

  rv = arena_array(arena, kv_size(buf->b_slices->groups));
  for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
    buf_group_T g = kv_A(buf->b_slices->groups, gi);
    Dict gd = arena_dict(arena, 5);
    PUT_C(gd, "buf", INTEGER_OBJ(g.src_buf ? g.src_buf->b_fnum : 0));
    if (g.header != NULL) {
      PUT_C(gd, "header", CSTR_AS_OBJ(arena_strdup(arena, g.header)));
    }
    PUT_C(gd, "group_slice_start", INTEGER_OBJ(g.group_slice_start));
    PUT_C(gd, "group_slice_end", INTEGER_OBJ(g.group_slice_end));

    Array slices_arr = arena_array(arena, kv_size(g.intervals));
    for (size_t ii = 0; ii < kv_size(g.intervals); ii++) {
      buf_interval_T it = kv_A(g.intervals, ii);
      Dict sd = arena_dict(arena, 6);
      PUT_C(sd, "src_start", INTEGER_OBJ(it.src_start));
      PUT_C(sd, "src_end", INTEGER_OBJ(it.src_end));
      PUT_C(sd, "start_line", INTEGER_OBJ(it.src_start));
      PUT_C(sd, "end_line", INTEGER_OBJ(it.src_end));
      PUT_C(sd, "slice_start", INTEGER_OBJ(it.slice_start));
      PUT_C(sd, "slice_end", INTEGER_OBJ(it.slice_end));
      ADD_C(slices_arr, DICT_OBJ(sd));
    }
    PUT_C(gd, "slices", ARRAY_OBJ(slices_arr));
    ADD_C(rv, DICT_OBJ(gd));
  }

  return rv;
}

/// Translates a position (row, col) in a slice buffer into the source buffer position.
///
/// @param buffer   Buffer handle, or 0 for current buffer
/// @param pos      Array [row, col] (1-indexed row, 0-indexed col)
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Dictionary { buf = bufnr, row = src_row, col = col }
Dict nvim_buf_get_source_pos(Buffer buffer, Array pos, Arena *arena, Error *err)
  FUNC_API_SINCE(16)
{
  Dict rv = ARRAY_DICT_INIT;
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return rv;
  }

  if (pos.size < 2 || pos.items[0].type != kObjectTypeInteger || pos.items[1].type != kObjectTypeInteger) {
    api_set_error(err, kErrorTypeValidation, "pos must be an array of [row, col]");
    return rv;
  }

  Integer row = pos.items[0].data.integer;
  Integer col = pos.items[1].data.integer;

  if (row < 1 || row > buf->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "Row index out of bounds");
    return rv;
  }
  if (col < 0) {
    api_set_error(err, kErrorTypeValidation, "Column index out of bounds");
    return rv;
  }

  Buffer src_buf = buf->b_fnum;
  Integer src_row = row;

  if (buf_is_slice(buf)) {
    buf_group_T *g = NULL;
    buf_interval_T *it = slice_find_interval(buf, (linenr_T)row, &g);
    if (it == NULL || g == NULL || g->src_buf == NULL || !bufref_valid(&g->src_bufref)) {
      api_set_error(err, kErrorTypeValidation, "Position is outside of any active slice");
      return rv;
    }
    src_buf = g->src_buf->b_fnum;
    src_row = it->src_start + (row - it->slice_start);
  }

  rv = arena_dict(arena, 3);
  PUT_C(rv, "buf", INTEGER_OBJ(src_buf));
  PUT_C(rv, "row", INTEGER_OBJ(src_row));
  PUT_C(rv, "col", INTEGER_OBJ(col));

  return rv;
}

/// Creates a multibuffer (buftype=mbuf) populated with grouped slices.
///
/// @param groups   Array of group dictionaries
/// @param opts     Optional parameters (e.g. { header = "..." })
/// @param[out] err Error details, if any
/// @return New buffer handle
Buffer nvim_create_mbuf(Array groups, Dict(create_mbuf) *opts, Error *err)
  FUNC_API_SINCE(16)
{
  if (groups.size == 0) {
    api_set_error(err, kErrorTypeValidation, "Cannot create multibuffer without groups");
    return 0;
  }

  Buffer buf = nvim_create_buf(false, true, err);
  if (ERROR_SET(err)) {
    return 0;
  }

  Dict(set_mbuf) set_opts = KEYDICT_INIT;
  if (opts != NULL && HAS_KEY(opts, create_mbuf, header)) {
    PUT_KEY(set_opts, set_mbuf, header, opts->header);
  }
  if (opts != NULL && HAS_KEY(opts, create_mbuf, separator)) {
    PUT_KEY(set_opts, set_mbuf, separator, opts->separator);
  }

  if (!nvim_buf_set_mbuf(buf, groups, &set_opts, err)) {
    Error stub = ERROR_INIT;
    buf_T *b = find_buffer_by_handle(buf, &stub);
    api_clear_error(&stub);
    if (b != NULL) {
      do_buffer(DOBUF_WIPE, DOBUF_FIRST, FORWARD, b->handle, true);
    }
    return 0;
  }

  return buf;
}

/// Adds a slice to a multibuffer.
/// If the source buffer already has a group in the multibuffer, the new slice is
/// merged and sorted into that group. If not, a new group is created.
///
/// @param buffer   Multibuffer handle, or 0 for current buffer
/// @param src_buf  Source buffer handle
/// @param slice    Array of 2 integers [start_line, end_line] (1-indexed, inclusive)
/// @param opts     Optional parameters (e.g. { header = "..." })
/// @param[out] err Error details, if any
/// @return True on success, false on error
Boolean nvim_buf_add_slice(Buffer buffer, Buffer src_buf, Array slice, Dict(add_slice) *opts,
                           Error *err)
  FUNC_API_SINCE(16)
{
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return false;
  }

  if (!buf_is_slice(buf)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return false;
  }

  buf_T *sbuf = find_buffer_by_handle(src_buf, err);
  if (!sbuf) {
    return false;
  }

  if (sbuf == buf) {
    api_set_error(err, kErrorTypeValidation, "Cannot use buffer as its own slice");
    return false;
  }

  if (buf_is_slice(sbuf)) {
    api_set_error(err, kErrorTypeValidation, "Cannot use a slice buffer as a slice source");
    return false;
  }

  if (sbuf->b_ml.ml_mfp == NULL && !buf_ensure_loaded(sbuf)) {
    api_set_error(err, kErrorTypeValidation, "Source buffer not loaded");
    return false;
  }

  linenr_T start_line = 0;
  linenr_T end_line = 0;
  if (slice.size == 2
      && slice.items[0].type == kObjectTypeInteger
      && slice.items[1].type == kObjectTypeInteger) {
    start_line = (linenr_T)slice.items[0].data.integer;
    end_line = (linenr_T)slice.items[1].data.integer;
  } else {
    api_set_error(err, kErrorTypeValidation, "Slice must be an array of [start_line, end_line]");
    return false;
  }

  if (start_line < 1 || end_line < start_line || end_line > sbuf->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "Slice line range out of bounds");
    return false;
  }

  char *custom_header = NULL;
  if (opts != NULL && HAS_KEY(opts, add_slice, header)) {
    custom_header = xstrdup(opts->header.data);
  }

  buf_group_T *existing_group = slice_find_group_by_buf(buf, sbuf);
  if (existing_group != NULL) {
    if (custom_header != NULL) {
      xfree(existing_group->header);
      existing_group->header = custom_header;
    }
    buf_interval_T it = {
      .src_start = start_line,
      .src_end = end_line,
      .slice_start = 0,
      .slice_end = 0,
    };
    kv_push(existing_group->intervals, it);
    slice_normalize_intervals(existing_group);
  } else {
    buf_group_T g;
    g.src_buf = sbuf;
    set_bufref(&g.src_bufref, sbuf);
    g.header = custom_header;
    kv_init(g.intervals);
    g.group_slice_start = 0;
    g.group_slice_end = 0;
    buf_interval_T it = {
      .src_start = start_line,
      .src_end = end_line,
      .slice_start = 0,
      .slice_end = 0,
    };
    kv_push(g.intervals, it);
    kv_push(buf->b_slices->groups, g);
  }

  slice_reindex(buf);
  buf_inc_changedtick(buf);
  buf_updates_changedtick(buf);
  slice_inherit_filetype(buf);
  redraw_buf_later(buf, UPD_NOT_VALID);
  return true;
}

/// Deletes a slice or group from a multibuffer.
///
/// Target can be:
/// - An integer: 1-indexed line number in the multibuffer. The interval
///   containing this line will be removed.
/// - An array [start_lnum, end_lnum]: range of 1-indexed lines in the multibuffer.
///   All intervals overlapping this range will be removed.
/// - A dictionary with:
///   - "buf": source buffer handle. If "slice" is omitted, removes the entire group
///     for this buffer. If "slice" = [start_line, end_line] is specified, subtracts
///     that interval from the buffer's slices.
///   - "lnum" or "line": integer line number in the multibuffer (removes containing interval).
///
/// @param buffer   Multibuffer handle, or 0 for current buffer
/// @param target   Integer, Array, or Dictionary specifying what to delete
/// @param opts     Optional parameters
/// @param[out] err Error details, if any
/// @return True on success, false on error
Boolean nvim_buf_del_slice(Buffer buffer, Object target, Dict(del_slice) *opts, Error *err)
  FUNC_API_SINCE(16)
{
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return false;
  }

  if (!buf_is_slice(buf)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return false;
  }

  if (target.type == kObjectTypeInteger) {
    linenr_T lnum = (linenr_T)target.data.integer;
    if (lnum < 1 || lnum > buf->b_ml.ml_line_count) {
      api_set_error(err, kErrorTypeValidation, "Line number out of bounds");
      return false;
    }
    buf_group_T *g = NULL;
    buf_interval_T *it = slice_find_interval(buf, lnum, &g);
    if (it == NULL || g == NULL) {
      api_set_error(err, kErrorTypeValidation, "No slice found at the specified line");
      return false;
    }
    for (size_t i = 0; i < kv_size(g->intervals); i++) {
      buf_interval_T *cur = &kv_A(g->intervals, i);
      if (cur->src_start == it->src_start && cur->src_end == it->src_end) {
        for (size_t j = i; j + 1 < kv_size(g->intervals); j++) {
          kv_A(g->intervals, j) = kv_A(g->intervals, j + 1);
        }
        kv_size(g->intervals)--;
        break;
      }
    }
  } else if (target.type == kObjectTypeArray) {
    Array arr = target.data.array;
    if (arr.size != 2
        || arr.items[0].type != kObjectTypeInteger
        || arr.items[1].type != kObjectTypeInteger) {
      api_set_error(err, kErrorTypeValidation, "Array target must be [start_lnum, end_lnum]");
      return false;
    }
    linenr_T start_lnum = (linenr_T)arr.items[0].data.integer;
    linenr_T end_lnum = (linenr_T)arr.items[1].data.integer;
    if (start_lnum < 1 || end_lnum < start_lnum || end_lnum > buf->b_ml.ml_line_count) {
      api_set_error(err, kErrorTypeValidation, "Line range out of bounds");
      return false;
    }
    for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
      buf_group_T *g = &kv_A(buf->b_slices->groups, gi);
      size_t w_idx = 0;
      for (size_t ii = 0; ii < kv_size(g->intervals); ii++) {
        buf_interval_T cur = kv_A(g->intervals, ii);
        if (cur.slice_end < start_lnum || cur.slice_start > end_lnum) {
          kv_A(g->intervals, w_idx++) = cur;
        }
      }
      kv_size(g->intervals) = w_idx;
    }
  } else if (target.type == kObjectTypeDict) {
    Dict td = target.data.dict;
    int64_t target_lnum = -1;
    int64_t target_buf = -1;
    linenr_T sub_start = 0;
    linenr_T sub_end = 0;
    bool has_sub = false;

    for (size_t k = 0; k < td.size; k++) {
      String key = td.items[k].key;
      Object val = td.items[k].value;
      if ((strcmp(key.data, "lnum") == 0 || strcmp(key.data, "line") == 0)
          && val.type == kObjectTypeInteger) {
        target_lnum = val.data.integer;
      } else if ((strcmp(key.data, "buf") == 0 || strcmp(key.data, "buffer") == 0)
                 && val.type == kObjectTypeInteger) {
        target_buf = val.data.integer;
      } else if ((strcmp(key.data, "slice") == 0 || strcmp(key.data, "interval") == 0)
                 && val.type == kObjectTypeArray && val.data.array.size == 2
                 && val.data.array.items[0].type == kObjectTypeInteger
                 && val.data.array.items[1].type == kObjectTypeInteger) {
        sub_start = (linenr_T)val.data.array.items[0].data.integer;
        sub_end = (linenr_T)val.data.array.items[1].data.integer;
        has_sub = true;
      }
    }

    if (target_lnum >= 0) {
      if (target_lnum < 1 || target_lnum > buf->b_ml.ml_line_count) {
        api_set_error(err, kErrorTypeValidation, "Line number out of bounds");
        return false;
      }
      buf_group_T *g = NULL;
      buf_interval_T *it = slice_find_interval(buf, (linenr_T)target_lnum, &g);
      if (it == NULL || g == NULL) {
        api_set_error(err, kErrorTypeValidation, "No slice found at the specified line");
        return false;
      }
      for (size_t i = 0; i < kv_size(g->intervals); i++) {
        buf_interval_T *cur = &kv_A(g->intervals, i);
        if (cur->src_start == it->src_start && cur->src_end == it->src_end) {
          for (size_t j = i; j + 1 < kv_size(g->intervals); j++) {
            kv_A(g->intervals, j) = kv_A(g->intervals, j + 1);
          }
          kv_size(g->intervals)--;
          break;
        }
      }
    } else if (target_buf >= 0) {
      buf_T *sbuf = find_buffer_by_handle((Buffer)target_buf, err);
      if (!sbuf) {
        return false;
      }
      buf_group_T *g = slice_find_group_by_buf(buf, sbuf);
      if (g == NULL) {
        api_set_error(err, kErrorTypeValidation, "Buffer not found in multibuffer");
        return false;
      }
      if (has_sub) {
        if (sub_start < 1 || sub_end < sub_start) {
          api_set_error(err, kErrorTypeValidation, "Slice range out of bounds");
          return false;
        }
        slice_subtract_interval(g, sub_start, sub_end);
      } else {
        kv_destroy(g->intervals);
        kv_init(g->intervals);
      }
    } else {
      api_set_error(err, kErrorTypeValidation, "Dictionary target must specify 'buf' or 'lnum'");
      return false;
    }
  } else {
    api_set_error(err, kErrorTypeValidation, "target must be an integer, array, or dictionary");
    return false;
  }

  slice_reindex(buf);
  buf_inc_changedtick(buf);
  buf_updates_changedtick(buf);
  slice_inherit_filetype(buf);
  redraw_buf_later(buf, UPD_NOT_VALID);
  return true;
}

/// Gets information about the slice containing line `lnum` in a multibuffer.
///
/// @param buffer   Multibuffer handle, or 0 for current buffer
/// @param lnum     1-indexed line number in multibuffer, or 0 for current cursor line
/// @param arena    Arena for allocations
/// @param[out] err Error details, if any
/// @return Dictionary containing slice coordinates and metadata:
///         { buf, src_start, src_end, slice_start, slice_end, group_slice_start, group_slice_end, header }
Dict nvim_buf_get_slice(Buffer buffer, Integer lnum, Arena *arena, Error *err)
  FUNC_API_SINCE(16)
{
  Dict rv = ARRAY_DICT_INIT;
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return rv;
  }

  if (!buf_is_slice(buf)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return rv;
  }

  if (lnum == 0) {
    lnum = (curwin->w_buffer == buf) ? curwin->w_cursor.lnum : 1;
  }

  if (lnum < 1 || lnum > buf->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "Line number out of bounds");
    return rv;
  }

  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, (linenr_T)lnum, &g);
  if (it == NULL || g == NULL || g->src_buf == NULL || !bufref_valid(&g->src_bufref)) {
    api_set_error(err, kErrorTypeValidation, "No slice found at the specified line");
    return rv;
  }

  rv = arena_dict(arena, 8);
  PUT_C(rv, "buf", INTEGER_OBJ(g->src_buf->b_fnum));
  PUT_C(rv, "src_start", INTEGER_OBJ(it->src_start));
  PUT_C(rv, "src_end", INTEGER_OBJ(it->src_end));
  PUT_C(rv, "slice_start", INTEGER_OBJ(it->slice_start));
  PUT_C(rv, "slice_end", INTEGER_OBJ(it->slice_end));
  PUT_C(rv, "group_slice_start", INTEGER_OBJ(g->group_slice_start));
  PUT_C(rv, "group_slice_end", INTEGER_OBJ(g->group_slice_end));
  if (g->header != NULL) {
    PUT_C(rv, "header", CSTR_AS_OBJ(arena_strdup(arena, g->header)));
  }

  return rv;
}

/// Atomically resizes (expands or shrinks) the slice containing line `lnum`.
///
/// Offsets are applied to the slice's source interval [src_start, src_end]:
/// - delta_start < 0 expands upward; delta_start > 0 shrinks top.
/// - delta_end > 0 expands downward; delta_end < 0 shrinks bottom.
///
/// Clamping:
/// - Bounds are clamped to the source buffer's actual line count [1, ml_line_count].
/// - If expanded into an adjacent interval within the group, intervals automatically merge.
/// - If shrunk such that src_start > src_end, the slice is removed.
///
/// @param buffer       Multibuffer handle, or 0 for current buffer
/// @param lnum         1-indexed line number in multibuffer, or 0 for current cursor line
/// @param delta_start  Offset applied to start line (< 0 to expand up, > 0 to shrink top)
/// @param delta_end    Offset applied to end line (> 0 to expand down, < 0 to shrink bottom)
/// @param opts         Optional parameters
/// @param[out] err     Error details, if any
/// @return True on success, false on error
Boolean nvim_buf_resize_slice(Buffer buffer, Integer lnum, Integer delta_start, Integer delta_end,
                              Dict(resize_slice) *opts, Error *err)
  FUNC_API_SINCE(16)
{
  buf_T *buf = find_buffer_by_handle(buffer, err);
  if (!buf) {
    return false;
  }

  if (!buf_is_slice(buf)) {
    api_set_error(err, kErrorTypeValidation, "Buffer is not a multibuffer (mbuf)");
    return false;
  }

  if (lnum == 0) {
    lnum = (curwin->w_buffer == buf) ? curwin->w_cursor.lnum : 1;
  }

  if (lnum < 1 || lnum > buf->b_ml.ml_line_count) {
    api_set_error(err, kErrorTypeValidation, "Line number out of bounds");
    return false;
  }

  buf_group_T *g = NULL;
  buf_interval_T *it = slice_find_interval(buf, (linenr_T)lnum, &g);
  if (it == NULL || g == NULL || g->src_buf == NULL || !bufref_valid(&g->src_bufref)) {
    api_set_error(err, kErrorTypeValidation, "No slice found at the specified line");
    return false;
  }

  linenr_T old_start = it->src_start;
  linenr_T old_end = it->src_end;
  int64_t new_start = (int64_t)old_start + delta_start;
  int64_t new_end = (int64_t)old_end + delta_end;

  if (new_start < 1) {
    new_start = 1;
  }
  if (new_end > g->src_buf->b_ml.ml_line_count) {
    new_end = g->src_buf->b_ml.ml_line_count;
  }

  // Preserve source line currently under window cursor to keep view stable
  linenr_T curs_src_lnum = 0;
  if (curwin->w_buffer == buf && curwin->w_cursor.lnum >= it->slice_start
      && curwin->w_cursor.lnum <= it->slice_end) {
    curs_src_lnum = it->src_start + (curwin->w_cursor.lnum - it->slice_start);
  }

  if (new_start > new_end) {
    // Slice has shrunk to zero lines: remove it
    for (size_t i = 0; i < kv_size(g->intervals); i++) {
      buf_interval_T *cur = &kv_A(g->intervals, i);
      if (cur->src_start == old_start && cur->src_end == old_end) {
        for (size_t j = i; j + 1 < kv_size(g->intervals); j++) {
          kv_A(g->intervals, j) = kv_A(g->intervals, j + 1);
        }
        kv_size(g->intervals)--;
        break;
      }
    }
  } else {
    // Update interval and auto-merge if overlapping with adjacent intervals
    for (size_t i = 0; i < kv_size(g->intervals); i++) {
      buf_interval_T *cur = &kv_A(g->intervals, i);
      if (cur->src_start == old_start && cur->src_end == old_end) {
        cur->src_start = (linenr_T)new_start;
        cur->src_end = (linenr_T)new_end;
        break;
      }
    }
    slice_normalize_intervals(g);
  }

  slice_reindex(buf);
  buf_inc_changedtick(buf);
  buf_updates_changedtick(buf);

  // Restore cursor onto the exact same source line if still present
  if (curs_src_lnum > 0 && curwin->w_buffer == buf && buf_is_slice(buf)) {
    for (size_t gi = 0; gi < kv_size(buf->b_slices->groups); gi++) {
      buf_group_T *cg = &kv_A(buf->b_slices->groups, gi);
      if (cg->src_buf == g->src_buf) {
        for (size_t ii = 0; ii < kv_size(cg->intervals); ii++) {
          buf_interval_T cit = kv_A(cg->intervals, ii);
          if (curs_src_lnum >= cit.src_start && curs_src_lnum <= cit.src_end) {
            curwin->w_cursor.lnum = cit.slice_start + (curs_src_lnum - cit.src_start);
            check_cursor_col(curwin);
            changed_cline_bef_curs(curwin);
            break;
          }
        }
        break;
      }
    }
  }

  redraw_buf_later(buf, UPD_NOT_VALID);
  return true;
}

