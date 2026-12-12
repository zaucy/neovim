local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local eq = t.eq
local neq = t.neq
local ok = t.ok
local matches = t.matches
local api = n.api
local fn = n.fn
local eval = n.eval
local command = n.command
local feed = n.feed
local exec_lua = n.exec_lua
local pcall_err = t.pcall_err
local assert_alive = n.assert_alive
local retry = t.retry

--- Helper to track and delete all temporary files created during a test.
local temp_files = {} --- @type string[]

--- @param lines string[]
--- @param ext? string
--- @return string
local function make_temp_file(lines, ext)
  local path = fn.tempname() .. (ext or '.txt')
  t.write_file(path, table.concat(lines, '\n') .. '\n')
  table.insert(temp_files, path)
  return path
end

--- @param ext? string
--- @return string
local function reserve_temp_path(ext)
  local path = fn.tempname() .. (ext or '.txt')
  table.insert(temp_files, path)
  return path
end

local function cleanup_temp_files()
  for i = #temp_files, 1, -1 do
    os.remove(temp_files[i])
    temp_files[i] = nil
  end
end

--- @param lines string[]
--- @return integer
local function make_buf(lines)
  local b = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(b, 0, -1, false, lines)
  return b
end

--- @param lines string[]
--- @param ext? string
--- @return integer, string
local function make_file_buf(lines, ext)
  local path = make_temp_file(lines, ext)
  local b = fn.bufadd(path)
  fn.bufload(b)
  return b, path
end

describe('multibuffer (mbuf) core 0-indexed API and lifecycle', function()
  before_each(clear)
  after_each(cleanup_temp_files)

  it('creates persistent empty mbuf and preserves buftype=mbuf across clears', function()
    local mbuf = api.nvim_create_mbuf({})
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq(false, api.nvim_get_option_value('buflisted', { buf = mbuf }))
    eq(false, api.nvim_get_option_value('swapfile', { buf = mbuf }))
    eq(1, api.nvim_buf_line_count(mbuf))
    eq({ '' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({}, api.nvim_buf_get_mbuf(mbuf, {}))
    eq({}, api.nvim_buf_get_slice_info(mbuf, 0, {}))
    eq(vim.NIL, api.nvim_buf_map_pos(mbuf, { 0, 0 }, {}))

    -- Listed option & initial groups
    local b1 = make_buf({ 'alpha', 'beta', 'gamma', 'delta' })
    local mbuf2 = api.nvim_create_mbuf({
      listed = true,
      groups = {
        { buf = b1, slices = { { 1, 3 } } },
      },
    })
    eq(true, api.nvim_get_option_value('buflisted', { buf = mbuf2 }))
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf2 }))
    eq({ 'beta', 'gamma' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))

    -- Clearing all groups keeps buftype=mbuf and 1 empty read-only line
    api.nvim_buf_set_mbuf(mbuf2, {}, {})
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf2 }))
    eq({}, api.nvim_buf_get_mbuf(mbuf2, {}))
    eq(1, api.nvim_buf_line_count(mbuf2))
    eq({ '' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))
    eq({}, api.nvim_buf_get_slice_info(mbuf2, 0, {}))

    -- Non-mbuf returns empty list from nvim_buf_get_mbuf
    eq({}, api.nvim_buf_get_mbuf(b1, {}))

    -- Failed nvim_create_mbuf cleans up its buffer without leaking
    local before_cnt = #api.nvim_list_bufs()
    matches(
      'Slice line range out of bounds',
      pcall_err(api.nvim_create_mbuf, {
        groups = { { buf = b1, slices = { { 0, 99 } } } },
      })
    )
    eq(before_cnt, #api.nvim_list_bufs())
  end)

  it('supports virtual + live dual backing, sorting/merging, distinct ids, and clamp', function()
    local b1 = make_buf({ 'L0', 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7' })
    local mbuf = api.nvim_create_mbuf({})

    -- Test tuple & dict slice forms, scrambled overlapping/contiguous intervals,
    -- distinct same-buf groups via `id`, virtual `lines` & `slices` forms, and `clamp`.
    api.nvim_buf_set_mbuf(mbuf, {
      {
        buf = b1,
        id = 'first-live',
        slices = {
          { 5, 7 },
          { start_row = 1, end_row = 3 },
          { 2, 4 }, -- overlaps [1, 3) -> merges to [1, 4)
        },
      },
      {
        buf = b1,
        id = 'second-live',
        show_lnum = false,
        slices = { { 6, 999 } }, -- clamped to [6, 8)
      },
      {
        lines = { 'V_top0', 'V_top1' },
        start_row = 10,
        path = '/virtual/one.lua',
        filetype = 'lua',
        total_lines = 40,
        id = 'virt-single',
      },
      {
        slices = {
          { lines = { 'V_a0', 'V_a1' }, start_row = 2 },
          { lines = { 'V_b0' }, start_row = 20 },
        },
        path = '/virtual/multi.c',
        filetype = 'c',
        total_lines = 50,
        show_lnum = false,
        id = 'virt-multi',
      },
    }, { clamp = true })

    local groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(4, #groups)

    -- Group 0: live b1 with 2 normalized intervals [1,4) and [5,7)
    eq(b1, groups[1].buf)
    eq('first-live', groups[1].id)
    eq(false, groups[1].is_virtual)
    eq(true, groups[1].show_lnum)
    eq(8, groups[1].total_lines)
    eq(0, groups[1].slice_start)
    eq(5, groups[1].slice_end)
    eq({
      { src_start = 1, src_end = 4, slice_start = 0, slice_end = 3 },
      { src_start = 5, src_end = 7, slice_start = 3, slice_end = 5 },
    }, groups[1].slices)

    -- Group 1: distinct second group for same b1
    eq(b1, groups[2].buf)
    eq('second-live', groups[2].id)
    eq(false, groups[2].show_lnum)
    eq(5, groups[2].slice_start)
    eq(7, groups[2].slice_end)
    eq({
      { src_start = 6, src_end = 8, slice_start = 5, slice_end = 7 },
    }, groups[2].slices)

    -- Group 2: virtual single-slice group
    eq(0, groups[3].buf)
    eq(true, groups[3].is_virtual)
    eq('virt-single', groups[3].id)
    eq('/virtual/one.lua', groups[3].path)
    eq('lua', groups[3].filetype)
    eq(40, groups[3].total_lines)
    eq(7, groups[3].slice_start)
    eq(9, groups[3].slice_end)
    eq({
      { src_start = 10, src_end = 12, slice_start = 7, slice_end = 9 },
    }, groups[3].slices)

    -- Group 3: virtual multi-slice group
    eq(0, groups[4].buf)
    eq(true, groups[4].is_virtual)
    eq('virt-multi', groups[4].id)
    eq('/virtual/multi.c', groups[4].path)
    eq('c', groups[4].filetype)
    eq(50, groups[4].total_lines)
    eq(false, groups[4].show_lnum)
    eq(9, groups[4].slice_start)
    eq(12, groups[4].slice_end)
    eq({
      { src_start = 2, src_end = 4, slice_start = 9, slice_end = 11 },
      { src_start = 20, src_end = 21, slice_start = 11, slice_end = 12 },
    }, groups[4].slices)

    eq({
      'L1',
      'L2',
      'L3',
      'L5',
      'L6',
      'L6',
      'L7',
      'V_top0',
      'V_top1',
      'V_a0',
      'V_a1',
      'V_b0',
    }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Verify nvim_buf_get_slice_info metadata on live & virtual rows
    local info_live2 = api.nvim_buf_get_slice_info(mbuf, 3, {})
    eq({
      buf = b1,
      id = 'first-live',
      is_virtual = false,
      show_lnum = true,
      src_row = 5,
      src_start = 5,
      src_end = 7,
      slice_start = 3,
      slice_end = 5,
      group_idx = 0,
      slice_idx = 1,
      total_lines = 8,
      hidden_above = 1, -- line 4 is hidden between [1,4) and [5,7)
      hidden_below = 1, -- line 7 is hidden after [5,7)
      prev_src_end = 4,
      next_src_start = 8,
    }, info_live2)

    local info_virt = api.nvim_buf_get_slice_info(mbuf, 11, {})
    eq({
      buf = 0,
      id = 'virt-multi',
      path = '/virtual/multi.c',
      filetype = 'c',
      is_virtual = true,
      show_lnum = false,
      src_row = 20,
      src_start = 20,
      src_end = 21,
      slice_start = 11,
      slice_end = 12,
      group_idx = 3,
      slice_idx = 1,
      total_lines = 50,
      hidden_above = 16, -- 20 - 4
      hidden_below = 29, -- 50 - 21
      prev_src_end = 4,
      next_src_start = 50,
    }, info_virt)

    -- Verify bidirectional nvim_buf_map_pos (forward + reverse single + reverse all)
    eq({
      buf = b1,
      row = 6,
      col = 2,
      is_virtual = false,
      group_idx = 0,
      slice_idx = 1,
    }, api.nvim_buf_map_pos(mbuf, { 4, 2 }, {}))

    eq({
      buf = 0,
      row = 11,
      col = 1,
      is_virtual = true,
      group_idx = 2,
      slice_idx = 0,
    }, api.nvim_buf_map_pos(mbuf, { 8, 1 }, {}))

    eq(vim.NIL, api.nvim_buf_map_pos(mbuf, { 99, 0 }, {}))

    -- Source row 6 appears in BOTH group 0 (mbuf row 4) and group 1 (mbuf row 5)
    eq({
      row = 4,
      col = 3,
      group_idx = 0,
      slice_idx = 1,
    }, api.nvim_buf_map_pos(mbuf, { 6, 3 }, { reverse = true, src_buf = b1 }))

    eq({
      { row = 4, col = 3, group_idx = 0, slice_idx = 1 },
      { row = 5, col = 3, group_idx = 1, slice_idx = 0 },
    }, api.nvim_buf_map_pos(mbuf, { 6, 3 }, { reverse = true, src_buf = b1, all = true }))

    -- Unmapped source row 4 (hidden gap)
    eq(vim.NIL, api.nvim_buf_map_pos(mbuf, { 4, 0 }, { reverse = true, src_buf = b1 }))
    eq({}, api.nvim_buf_map_pos(mbuf, { 4, 0 }, { reverse = true, src_buf = b1, all = true }))
  end)

  it('supports nvim_buf_add_slice (merge, id, replace_group) and nvim_buf_del_slice modes', function()
    local b1 = make_buf({ 'A0', 'A1', 'A2', 'A3', 'A4', 'A5' })
    local b2 = make_buf({ 'B0', 'B1', 'B2', 'B3' })
    local mbuf = api.nvim_create_mbuf({})

    -- Add virtual group 0
    api.nvim_buf_add_slice(mbuf, { 'V0', 'V1' }, 3, -1, {
      id = 'vg',
      path = '/tmp/v.lua',
      filetype = 'lua',
      total_lines = 10,
    })
    -- Merge second virtual slice into same id
    api.nvim_buf_add_slice(mbuf, { 'V2' }, 7, 8, {
      id = 'vg',
      merge = true,
    })
    -- Add live b1 slice (group 1)
    api.nvim_buf_add_slice(mbuf, b1, 0, 2, { id = 'g1' })
    -- Merge another slice into g1
    api.nvim_buf_add_slice(mbuf, b1, 4, -1, { id = 'g1', merge = true })
    -- Add distinct group for same b1 (group 2)
    api.nvim_buf_add_slice(mbuf, b1, 1, 5, { id = 'g2' })

    local groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(3, #groups)
    eq(2, #groups[1].slices)
    eq(2, #groups[2].slices)
    eq(1, #groups[3].slices)

    -- Atomic replace_group: upgrade virtual group 0 to live b2
    api.nvim_buf_add_slice(mbuf, b2, 0, 3, { replace_group = 0, id = 'promoted' })
    groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(3, #groups)
    eq(b2, groups[1].buf)
    eq(false, groups[1].is_virtual)
    eq('promoted', groups[1].id)
    eq({ 'B0', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, 3, false))

    -- Atomic replace_group: live -> virtual detaches observer on b2
    api.nvim_buf_add_slice(mbuf, { 'BACK_V' }, 0, -1, { replace_group = 0, id = 'virt-again' })
    eq(true, api.nvim_buf_get_mbuf(mbuf, {})[1].is_virtual)
    -- Editing b2 now should NOT affect mbuf
    local tick_before = api.nvim_buf_get_changedtick(mbuf)
    api.nvim_buf_set_lines(b2, 0, 1, false, { 'B0_CHANGED' })
    eq(tick_before, api.nvim_buf_get_changedtick(mbuf))

    -- Delete mode 1: { buf, start_row, end_row } subtracts middle of g2 [1,5) -> [1,2) and [4,5)
    api.nvim_buf_del_slice(mbuf, { buf = b1, start_row = 2, end_row = 4 })
    groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(2, #groups[3].slices)
    eq(1, groups[3].slices[1].src_start)
    eq(2, groups[3].slices[1].src_end)
    eq(4, groups[3].slices[2].src_start)
    eq(5, groups[3].slices[2].src_end)

    -- Delete mode 2: { row = r } removes a single slice interval
    local row_in_g2_slice0 = groups[3].slices[1].slice_start
    api.nvim_buf_del_slice(mbuf, { row = row_in_g2_slice0 })
    groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(1, #groups[3].slices)
    eq(4, groups[3].slices[1].src_start)

    -- Delete mode 3: { id = 'g2' }
    api.nvim_buf_del_slice(mbuf, { id = 'g2' })
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {}))

    -- Delete mode 4: { group = 0 } removes virtual group
    api.nvim_buf_del_slice(mbuf, { group = 0 })
    eq(1, #api.nvim_buf_get_mbuf(mbuf, {}))
    eq('g1', api.nvim_buf_get_mbuf(mbuf, {})[1].id)

    -- Delete mode 5: { start_row, end_row } mbuf range removes overlapping slices
    api.nvim_buf_del_slice(mbuf, { start_row = 0, end_row = 1 })
    groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(1, #groups)
    eq(1, #groups[1].slices)
    eq(4, groups[1].slices[1].src_start)

    -- Delete mode 6: { buf = b1 } removes remaining group -> persistent empty mbuf
    api.nvim_buf_del_slice(mbuf, { buf = b1 })
    eq({}, api.nvim_buf_get_mbuf(mbuf, {}))
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq(1, api.nvim_buf_line_count(mbuf))
  end)

  it('resizes slices atomically, preserves multi-window cursors, and merges/removes cleanly', function()
    local b1 = make_buf({ 'L0', 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7', 'L8', 'L9' })
    local b2 = make_buf({ 'R0', 'R1', 'R2' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 2, 4 }, { 6, 8 } } },
        { buf = b2, slices = { { 0, 2 } } },
      },
    })

    local w1 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w1, mbuf)
    command('vsplit')
    local w2 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w2, mbuf)

    -- Put w1 on 'L3' (row 1 -> 1-based line 2) and w2 on 'R1' (row 5 -> 1-based line 6)
    api.nvim_win_set_cursor(w1, { 2, 0 })
    api.nvim_win_set_cursor(w2, { 6, 0 })

    -- Expand slice 0 upward by 2 (clamps to 0) and downward by 2 -> reaches 6, merges with [6, 8)!
    api.nvim_buf_resize_slice(mbuf, 0, -5, 2, {})
    local groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(1, #groups[1].slices)
    eq(0, groups[1].slices[1].src_start)
    eq(8, groups[1].slices[1].src_end)

    -- Both cursors stay anchored on exact same source lines ('L3' -> line 4, 'R1' -> line 10)
    local l_w1 = api.nvim_win_get_cursor(w1)[1]
    local l_w2 = api.nvim_win_get_cursor(w2)[1]
    eq('L3', api.nvim_buf_get_lines(mbuf, l_w1 - 1, l_w1, false)[1])
    eq('R1', api.nvim_buf_get_lines(mbuf, l_w2 - 1, l_w2, false)[1])

    -- Overflow-safe INT64 bounds in resize_slice do not crash or wrap
    api.nvim_buf_resize_slice(mbuf, 0, -9007199254740991, 9007199254740991, {})
    eq(0, api.nvim_buf_get_mbuf(mbuf, {})[1].slices[1].src_start)
    eq(10, api.nvim_buf_get_mbuf(mbuf, {})[1].slices[1].src_end)

    -- Virtual slice resize rejected
    api.nvim_buf_add_slice(mbuf, { 'V0', 'V1' }, 0, -1, {})
    matches(
      'Cannot resize a virtual or unloaded slice',
      pcall_err(api.nvim_buf_resize_slice, mbuf, api.nvim_buf_line_count(mbuf) - 1, 0, 1, {})
    )
  end)

  it('enforces FUNC_API_TEXTLOCK and strict validation / overflow guards', function()
    local b1 = make_buf({ 'A', 'B', 'C' })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 0, 2 } } } },
    })

    -- Self-slicing & mbuf-as-source
    matches(
      'Cannot use buffer as its own slice',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, { { buf = mbuf, slices = { { 0, 1 } } } }, {})
    )
    local mbuf_other = api.nvim_create_mbuf({})
    matches(
      'Cannot use a multibuffer as a slice source',
      pcall_err(api.nvim_buf_add_slice, mbuf_other, mbuf, 0, 1, {})
    )

    -- Converting active slice source, file-backed, quickfix, help, prompt buffers rejected
    matches(
      'Cannot convert an active slice source buffer',
      pcall_err(api.nvim_buf_set_mbuf, b1, {}, {})
    )
    local fb = make_file_buf({ 'disk' })
    matches(
      'Cannot convert a file%-backed buffer',
      pcall_err(api.nvim_buf_set_mbuf, fb, {}, {})
    )
    local pb = make_buf({ 'p' })
    api.nvim_set_option_value('buftype', 'prompt', { buf = pb })
    matches('Cannot convert a prompt buffer', pcall_err(api.nvim_buf_set_mbuf, pb, {}, {}))

    -- Validation errors preserve existing mbuf state
    matches(
      "Invalid group key: 'bogus'",
      pcall_err(api.nvim_buf_set_mbuf, mbuf, { { buf = b1, slices = { { 0, 1 } }, bogus = 1 } }, {})
    )
    matches(
      'Virtual%-only keys',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, { { buf = b1, slices = { { 0, 1 } }, path = 'x' } }, {})
    )
    matches(
      'Live group requires non%-empty',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, { { buf = b1 } }, {})
    )
    matches(
      'Virtual group requires exactly one',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, { { lines = { 'x' }, slices = { { lines = { 'y' } } } } }, {})
    )
    matches(
      'Slice line range is empty or invalid',
      pcall_err(api.nvim_buf_add_slice, mbuf, b1, 2, 1, {})
    )
    matches(
      "'replace_group' cannot be combined with 'merge'",
      pcall_err(api.nvim_buf_add_slice, mbuf, b1, 0, 1, { replace_group = 0, merge = true })
    )
    matches(
      "'replace_group' index out of bounds",
      pcall_err(api.nvim_buf_add_slice, mbuf, b1, 0, 1, { replace_group = 99 })
    )
    matches(
      "'end_row' must be %-1 or start_row %+ #lines",
      pcall_err(api.nvim_buf_add_slice, mbuf, { 'x', 'y' }, 5, 6, {})
    )
    matches(
      "Virtual slice 'lines' must be non%-empty",
      pcall_err(api.nvim_buf_add_slice, mbuf, {}, 0, -1, {})
    )
    matches(
      "Virtual slice 'start_row' out of bounds",
      pcall_err(api.nvim_buf_add_slice, mbuf, { 'x' }, -1, -1, {})
    )
    matches(
      "Must specify exactly one",
      pcall_err(api.nvim_buf_del_slice, mbuf, { row = 0, group = 0 })
    )
    matches(
      "'src_buf' is required when 'reverse' is true",
      pcall_err(api.nvim_buf_map_pos, mbuf, { 0, 0 }, { reverse = true })
    )
    matches(
      'Row index out of bounds',
      pcall_err(api.nvim_buf_map_pos, mbuf, { -1, 0 }, {})
    )
    matches(
      "'row' out of bounds",
      pcall_err(api.nvim_buf_get_slice_info, mbuf, 99, {})
    )
    -- Original state intact after all failed validations
    eq({ 'A', 'B' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- FUNC_API_TEXTLOCK: calling mutators inside decoration provider / statuscolumn eval errors safely
    api.nvim_win_set_buf(0, mbuf)
    local errs = exec_lua(function(m, src)
      local caught = {}
      local ns = vim.api.nvim_create_namespace('test_textlock')
      vim.api.nvim_set_decoration_provider(ns, {
        on_win = function(_, _, buf)
          if buf ~= m then
            return false
          end
          local calls = {
            create = function()
              vim.api.nvim_create_mbuf({})
            end,
            set = function()
              vim.api.nvim_buf_set_mbuf(m, {}, {})
            end,
            add = function()
              vim.api.nvim_buf_add_slice(m, src, 0, 1, {})
            end,
            del = function()
              vim.api.nvim_buf_del_slice(m, { row = 0 })
            end,
            resize = function()
              vim.api.nvim_buf_resize_slice(m, 0, 0, 1, {})
            end,
          }
          for name, fn_call in pairs(calls) do
            local ok_c, e = pcall(fn_call)
            caught[name] = ok_c and 'UNEXPECTED_OK' or tostring(e)
          end
          vim.api.nvim_set_decoration_provider(ns, {})
          return false
        end,
      })
      vim.cmd('redraw!')
      return caught
    end, mbuf, b1)

    for _, name in ipairs({ 'create', 'set', 'add', 'del', 'resize' }) do
      matches('E565', errs[name])
    end
    assert_alive()
    eq({ 'A', 'B' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('computes line2byte, byte2line, and nvim_buf_get_offset for unix and dos formats', function()
    local b1 = make_buf({ 'abc', 'defgh', 'ij' }) -- lens 3, 5, 2
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } }, -- 'abc' (3), 'defgh' (5)
        { lines = { 'xy', 'z' }, start_row = 0 }, -- 'xy' (2), 'z' (1)
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- Unix (LF = 1 byte):
    -- line 1 ('abc\n'): offset 0, len 4 -> line2byte(1)=1
    -- line 2 ('defgh\n'): offset 4, len 6 -> line2byte(2)=5
    -- line 3 ('xy\n'): offset 10, len 3 -> line2byte(3)=11
    -- line 4 ('z\n'): offset 13, len 2 -> line2byte(4)=14
    -- EOF (index 4): offset 15
    api.nvim_set_option_value('fileformat', 'unix', { buf = mbuf })
    eq(0, api.nvim_buf_get_offset(mbuf, 0))
    eq(4, api.nvim_buf_get_offset(mbuf, 1))
    eq(10, api.nvim_buf_get_offset(mbuf, 2))
    eq(13, api.nvim_buf_get_offset(mbuf, 3))
    eq(15, api.nvim_buf_get_offset(mbuf, 4))
    eq(1, fn.line2byte(1))
    eq(5, fn.line2byte(2))
    eq(11, fn.line2byte(3))
    eq(14, fn.line2byte(4))
    eq(1, fn.byte2line(1))
    eq(1, fn.byte2line(4))
    eq(2, fn.byte2line(5))
    eq(2, fn.byte2line(10))
    eq(3, fn.byte2line(11))
    eq(4, fn.byte2line(14))

    -- DOS (CRLF = 2 bytes):
    -- nvim_buf_get_offset() always uses LF (no_ff=true), while line2byte/byte2line respect fileformat=dos!
    api.nvim_set_option_value('fileformat', 'dos', { buf = mbuf })
    eq(0, api.nvim_buf_get_offset(mbuf, 0))
    eq(4, api.nvim_buf_get_offset(mbuf, 1))
    eq(10, api.nvim_buf_get_offset(mbuf, 2))
    eq(13, api.nvim_buf_get_offset(mbuf, 3))
    eq(15, api.nvim_buf_get_offset(mbuf, 4))
    eq(1, fn.line2byte(1))
    eq(6, fn.line2byte(2))
    eq(13, fn.line2byte(3))
    eq(17, fn.line2byte(4))
    eq(1, fn.byte2line(5))
    eq(2, fn.byte2line(6))
    eq(3, fn.byte2line(13))
    eq(4, fn.byte2line(17))

    -- Empty mbuf offsets
    api.nvim_buf_set_mbuf(mbuf, {}, {})
    api.nvim_set_option_value('fileformat', 'unix', { buf = mbuf })
    eq(0, api.nvim_buf_get_offset(mbuf, 0))
    eq(1, api.nvim_buf_get_offset(mbuf, 1))
  end)

  it('reloads unloaded named mbuf cleanly without reading disk and handles source bunload/bdelete/bwipeout', function()
    local disk_path = make_temp_file({ 'SHOULD_NOT_LOAD_FROM_DISK' })
    local mbuf = api.nvim_create_mbuf({})
    api.nvim_buf_set_name(mbuf, disk_path)

    local b1, p1 = make_file_buf({ 'file1_a', 'file1_b', 'file1_c' }, '.lua')
    local b2, _ = make_file_buf({ 'file2_a', 'file2_b' }, '.c')
    local b3, _ = make_file_buf({ 'file3_a', 'file3_b' }, '.txt')

    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 0, 2 } } },
    }, {})

    -- Unload the named mbuf, then reload it via bufload / nvim_buf_add_slice
    command('bunload! ' .. mbuf)
    eq(false, api.nvim_buf_is_loaded(mbuf))
    fn.bufload(mbuf)
    eq(true, api.nvim_buf_is_loaded(mbuf))
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    -- Must NOT have read disk_path's contents because bt_mbuf => bt_nofileread
    eq({ '' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({}, api.nvim_buf_get_mbuf(mbuf, {}))

    -- Re-populate with 3 file-backed sources and display in window
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 0, 2 } } },
      { buf = b2, slices = { { 0, 2 } } },
      { buf = b3, slices = { { 0, 2 } } },
    }, {})
    api.nvim_win_set_buf(0, mbuf)
    command('syntax on')

    -- Attach a decoration provider to ensure unloading a source doesn't crash redraws
    exec_lua(function()
      local ns = vim.api.nvim_create_namespace('unload_safety')
      vim.api.nvim_set_decoration_provider(ns, {
        on_win = function()
          return true
        end,
        on_line = function() end,
      })
    end)

    -- 1. :bunload! on b1 prunes b1's group cleanly
    command('bunload! ' .. b1)
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {}))
    eq({ 'file2_a', 'file2_b', 'file3_a', 'file3_b' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    command('redraw!')
    eq(b2, api.nvim_buf_get_slice_info(mbuf, 0, {}).buf)
    eq(b2, api.nvim_buf_map_pos(mbuf, { 0, 0 }, {}).buf)
    feed('u')
    assert_alive()

    -- 2. :bdelete! on b2 prunes b2's group cleanly
    command('bdelete! ' .. b2)
    eq(1, #api.nvim_buf_get_mbuf(mbuf, {}))
    eq({ 'file3_a', 'file3_b' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    command('redraw!')
    api.nvim_buf_resize_slice(mbuf, 0, 0, -1, {})
    eq({ 'file3_a' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- 3. :bwipeout! on b3 leaves empty persistent mbuf, safe to redraw & :w!
    command('bwipeout! ' .. b3)
    eq({}, api.nvim_buf_get_mbuf(mbuf, {}))
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    command('redraw!')
    assert_alive()
    -- Ensure p1 on disk still untouched
    eq({ 'file1_a', 'file1_b', 'file1_c' }, fn.readfile(p1))
  end)
end)

describe('multibuffer (mbuf) crash vectors and memory safety', function()
  before_each(clear)
  after_each(cleanup_temp_files)

  it('handles Insert <Tab><Tab> (smarttab/noet/sw=4/sts=4) and fo+=aw <BS> + :bwipeout! without ML_LINE_DIRTY crash', function()
    local b1 = make_buf({ 'hello world', 'second line' })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 0, 2 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)

    command('set smarttab noexpandtab shiftwidth=4 softtabstop=4 tabstop=8')
    command('setlocal formatoptions+=aw')

    -- Insert <Tab><Tab> at start of line 1, then type text with trailing space and <BS>
    feed('I<Tab><Tab><Esc>')
    eq('\thello world', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    eq('\thello world', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])

    -- Second <Tab><Tab> + <BS> with fo+=aw (previously triggered invalid xfree on ML_LINE_DIRTY)
    feed('I<Tab><Tab><BS><BS><Esc>')
    feed('A foo <BS><BS><Esc>')
    assert_alive()

    -- Wipeout mbuf (ml_close must not free borrowed DataBlock pointer)
    command('bwipeout! ' .. mbuf)
    assert_alive()
    eq(true, api.nvim_buf_is_valid(b1))
  end)

  it('handles :retab and :retab! safely without stale ml_line_ptr UAF and blocks cross-boundary :retab', function()
    local b1 = make_buf({
      '\t\talpha\t\tbeta',
      '        gamma    delta',
    })
    local b2 = make_buf({ '\tepsilon' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } },
        { buf = b2, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set expandtab tabstop=4')

    -- Within-slice :1,2retab (with expandtab) expands all tabs safely without UAF
    command('1,2retab')
    eq('        alpha       beta', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    eq('        gamma    delta', api.nvim_buf_get_lines(b1, 1, 2, false)[1])

    -- With noexpandtab, :retab leaves pure-space runs alone, while :retab! converts them to tabs
    command('set noexpandtab tabstop=4')
    command('1,2retab')
    eq('        gamma    delta', api.nvim_buf_get_lines(b1, 1, 2, false)[1])
    command('1,2retab!')
    eq('\t\tgamma\t delta', api.nvim_buf_get_lines(b1, 1, 2, false)[1])
    assert_alive()

    -- Cross-boundary :%retab must be rejected
    matches('Cannot operate across slice boundaries', pcall_err(command, '%retab'))
    eq('\tepsilon', api.nvim_buf_get_lines(b2, 0, 1, false)[1])
  end)

  it('runs :global and :vglobal safely on a >1050-line multi-slice mbuf', function()
    local lines1 = {}
    local lines2 = {}
    for i = 1, 600 do
      lines1[i] = (i % 10 == 0) and ('DEL_A_' .. i) or ('KEEP_A_' .. i)
      lines2[i] = (i % 10 == 0) and ('DEL_B_' .. i) or ('KEEP_B_' .. i)
    end
    local b1 = make_buf(lines1)
    local b2 = make_buf(lines2)
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 600 } } },
        { buf = b2, slices = { { 0, 600 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    eq(1200, api.nvim_buf_line_count(mbuf))

    -- :g/DEL_/d removes 60 lines from b1 and 60 lines from b2 -> 1080 total
    command('g/DEL_/d')
    eq(1080, api.nvim_buf_line_count(mbuf))
    eq(540, api.nvim_buf_line_count(b1))
    eq(540, api.nvim_buf_line_count(b2))

    -- :g/KEEP_A_1$/s/KEEP/MOD/
    command('g/KEEP_A_1$/s/KEEP/MOD/')
    eq('MOD_A_1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- :v/MOD_A_1$\|KEEP_B_1$/d keeps only 2 lines across the 1080-line mbuf
    command('v/^MOD_A_1$\\|^KEEP_B_1$/d')
    eq({ 'MOD_A_1', 'KEEP_B_1' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    assert_alive()
  end)

  it('safely guards normal! ~ and gU$ on virtual, empty, and nomodifiable slices', function()
    local b_ro = make_buf({ 'hello world' })
    api.nvim_set_option_value('modifiable', false, { buf = b_ro })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { lines = { 'virtual text' }, start_row = 0 },
        { buf = b_ro, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- On virtual slice (row 0)
    api.nvim_win_set_cursor(0, { 1, 0 })
    pcall(command, 'normal! ~')
    pcall(command, 'normal! gU$')
    pcall(command, 'normal! rX')
    eq('virtual text', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])

    -- On nomodifiable live slice (row 1)
    api.nvim_win_set_cursor(0, { 2, 0 })
    pcall(command, 'normal! ~')
    pcall(command, 'normal! gU$')
    pcall(command, 'normal! rX')
    eq('hello world', api.nvim_buf_get_lines(b_ro, 0, 1, false)[1])

    -- On empty 0-slice mbuf
    api.nvim_buf_set_mbuf(mbuf, {}, {})
    api.nvim_win_set_cursor(0, { 1, 0 })
    pcall(command, 'normal! ~')
    pcall(command, 'normal! gU$')
    eq({ '' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    assert_alive()
  end)

  it('handles nvim_buf_resize_slice shrinking group 0 sole slice to 0 while another group remains', function()
    local b1 = make_buf({ 'A0', 'A1' })
    local b2 = make_buf({ 'B0', 'B1', 'B2' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } },
        { buf = b2, slices = { { 0, 3 } } },
      },
    })
    local w1 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w1, mbuf)
    api.nvim_win_set_cursor(w1, { 1, 0 }) -- cursor inside group 0

    command('vsplit')
    local w2 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w2, mbuf)
    api.nvim_win_set_cursor(w2, { 4, 0 }) -- cursor on 'B1' inside group 1

    -- Shrink group 0's sole slice to 0 lines -> group 0 disappears, group 1 shifts to index 0
    api.nvim_buf_resize_slice(mbuf, 0, 2, 0, {})
    assert_alive()

    local groups = api.nvim_buf_get_mbuf(mbuf, {})
    eq(1, #groups)
    eq(b2, groups[1].buf)
    eq({ 'B0', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    -- w2 cursor stays anchored on 'B1' (now line 2)
    eq(2, api.nvim_win_get_cursor(w2)[1])
    -- w1 cursor is clamped validly inside remaining lines
    ok(api.nvim_win_get_cursor(w1)[1] >= 1 and api.nvim_win_get_cursor(w1)[1] <= 3)

    -- Now shrink the last remaining group to 0 -> persistent empty mbuf
    api.nvim_buf_resize_slice(mbuf, 0, 3, 0, {})
    assert_alive()
    eq({}, api.nvim_buf_get_mbuf(mbuf, {}))
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
  end)
end)

describe('multibuffer (mbuf) editing, slice boundaries, undo, and file I/O', function()
  before_each(clear)
  after_each(cleanup_temp_files)

  it('routes O, linewise P, :insert, :s/x/a\\rb/, :read, :m, :t, and nvim_buf_set_lines on line 1 of slice 2 into b2 (not b1)', function()
    local function setup_two_slices()
      local b1 = make_buf({ 'B1_0', 'B1_1', 'B1_2' })
      local b2 = make_buf({ 'B2_0', 'B2_1_x', 'B2_2', 'B2_3' })
      local mbuf = api.nvim_create_mbuf({
        groups = {
          { buf = b1, slices = { { 0, 2 } } }, -- mbuf rows 0..1 (1-based 1..2): B1_0, B1_1
          { buf = b2, slices = { { 1, 3 } } }, -- mbuf rows 2..3 (1-based 3..4): B2_1_x, B2_2
        },
      })
      api.nvim_win_set_buf(0, mbuf)
      return b1, b2, mbuf
    end

    -- 1. O on line 1 of slice 2 (1-based line 3)
    do
      local b1, b2, mbuf = setup_two_slices()
      api.nvim_win_set_cursor(0, { 3, 0 })
      feed('OFROM_O<Esc>')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'FROM_O', 'B2_1_x', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
      eq({ 'B1_0', 'B1_1', 'FROM_O', 'B2_1_x', 'B2_2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    end

    -- 2. Linewise P on line 1 of slice 2
    do
      local b1, b2, _ = setup_two_slices()
      fn.setreg('a', 'FROM_P\n', 'l')
      api.nvim_win_set_cursor(0, { 3, 0 })
      feed('"aP')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'FROM_P', 'B2_1_x', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end

    -- 3. :3insert before line 1 of slice 2
    do
      local b1, b2, _ = setup_two_slices()
      command('3insert\nFROM_INS\n.')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'FROM_INS', 'B2_1_x', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end

    -- 4. :3s/x/a\rb/ splitting line 1 of slice 2
    do
      local b1, b2, _ = setup_two_slices()
      command('3s/x/a\\rb/')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'B2_1_a', 'b', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end

    -- 5. :read on line 1 of slice 2 (and :0read on line 1 of slice 1)
    do
      local b1, b2, _ = setup_two_slices()
      local rfile = make_temp_file({ 'READ_LINE' })
      command('0read ' .. fn.fnameescape(rfile))
      eq({ 'READ_LINE', 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      -- Slice 2 now starts at 1-based line 4; `:4read` appends after line 4 inside b2
      command('4read ' .. fn.fnameescape(rfile))
      eq({ 'B2_0', 'B2_1_x', 'READ_LINE', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end

    -- 6. :m and :t targeting top of slice 2 (dest = slice2_start - 1 = 2)
    do
      local b1, b2, _ = setup_two_slices()
      -- Move line 4 (B2_2) before line 3 (B2_1_x) -> :4m2
      command('4m2')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'B2_2', 'B2_1_x', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
      -- Copy line 4 (B2_1_x) before line 3 (B2_2) -> :4t2
      command('4t2')
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'B2_1_x', 'B2_2', 'B2_1_x', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end

    -- 7. nvim_buf_set_lines(mbuf, 2, 2, false, {'FROM_API'}) on line 1 of slice 2
    do
      local b1, b2, mbuf = setup_two_slices()
      api.nvim_buf_set_lines(mbuf, 2, 2, false, { 'FROM_API' })
      eq({ 'B1_0', 'B1_1', 'B1_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
      eq({ 'B2_0', 'FROM_API', 'B2_1_x', 'B2_2', 'B2_3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    end
  end)

  it('blocks <BS> at col 0 of slice 2 in Insert mode without merging into slice 1', function()
    local b1 = make_buf({ 'first_slice' })
    local b2 = make_buf({ 'second_slice' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 1 } } },
        { buf = b2, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set backspace=indent,eol,start')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('i<BS>Z<Esc>')

    eq({ 'first_slice' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'Zsecond_slice' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    eq(2, api.nvim_win_get_cursor(0)[1])
  end)

  it('blocks all cross-boundary editing bypasses while preserving source buffers', function()
    local b1 = make_buf({ 'aaa', 'bbb' })
    local b2 = make_buf({ 'bbb', 'ccc' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } },
        { buf = b2, slices = { { 0, 2 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    local orig_b1 = { 'aaa', 'bbb' }
    local orig_b2 = { 'bbb', 'ccc' }

    -- Multi-line :s/\n never crosses slice boundaries:
    -- 1. Cross-boundary pattern matching only the boundary newline skips the match and leaves both buffers untouched
    command('2,3s/bbb\\nbbb/MERGED/')
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))
    -- 2. :%s/\n/ /g may join lines within each slice, but MUST skip the cross-slice boundary!
    command('%s/\\n/ /g')
    eq({ 'aaa bbb' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'bbb ccc ' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    eq({ 'aaa bbb', 'bbb ccc ' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    -- Restore original lines for remaining bypass checks
    api.nvim_buf_set_lines(b1, 0, -1, false, orig_b1)
    api.nvim_buf_set_lines(b2, 0, -1, false, orig_b2)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 0, 2 } } },
      { buf = b2, slices = { { 0, 2 } } },
    }, {})

    -- :%> and :%<
    matches('Cannot operate across slice boundaries', pcall_err(command, '%>'))
    matches('Cannot operate across slice boundaries', pcall_err(command, '%<'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- :2,3c (cross-boundary :change)
    matches('Cannot operate across slice boundaries', pcall_err(command, '2,3change\nREPL\n.'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- :%uniq
    matches('Cannot operate across slice boundaries', pcall_err(command, '%uniq'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- :%! (filter across boundary)
    matches('Cannot operate across slice boundaries', pcall_err(command, '%!echo x'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- Visual line p / P across boundary
    fn.setreg('"', 'PASTE\n', 'l')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('Vjp')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- Blockwise <C-v> p / P and <C-v>jI across boundary
    fn.setreg('b', 'XX\nYY', 'b')
    command('let v:errmsg = ""')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('<C-v>j"bp')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    command('let v:errmsg = ""')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('<C-v>j"bP')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    command('let v:errmsg = ""')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('<C-v>jI')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq('n', fn.mode())
    command('let v:errmsg = ""')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('<C-v>jA')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq('n', fn.mode())
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- setline() / deletebufline() across boundary
    matches(
      'Cannot operate across slice boundaries',
      pcall_err(fn.setline, 2, { 'X1', 'X2' })
    )
    matches(
      'Cannot operate across slice boundaries',
      pcall_err(fn.deletebufline, mbuf, 2, 3)
    )
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- dp / do (:diffthis) across boundary
    command('diffthis')
    command('vnew')
    local other = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(other, 0, -1, false, { 'aaa', 'DIFF1', 'DIFF2', 'ccc' })
    command('diffthis')
    command('wincmd p') -- back to mbuf
    api.nvim_win_set_cursor(0, { 2, 0 })
    command('let v:errmsg = ""')
    feed('do')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))
    command('wincmd p')
    api.nvim_win_set_cursor(0, { 2, 0 })
    command('let v:errmsg = ""')
    feed('dp')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq(orig_b1, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(orig_b2, api.nvim_buf_get_lines(b2, 0, -1, false))
    command('diffoff!')
  end)

  it('deletes all lines of a 1-line slice and a 1-line backing buffer cleanly', function()
    local b1 = make_buf({ 'ONLY_LINE' })
    local b2 = make_buf({ 'KEEP_0', 'KEEP_1' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 1 } } },
        { buf = b2, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- dd on 1-line backing buffer empties b1 to { '' } (ML_EMPTY) without crashing
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('dd')
    eq({ '' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'KEEP_0', 'KEEP_1' }, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- Deleting the sole line of slice 2 via nvim_buf_set_lines removes that slice cleanly
    local row_b2 = api.nvim_buf_line_count(mbuf) - 1
    api.nvim_buf_set_lines(mbuf, row_b2, row_b2 + 1, false, {})
    eq({ 'KEEP_1' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    assert_alive()
  end)

  it('clamps textobjects (ip, ap, i{, %) to slice bounds and supports symmetric folds', function()
    local b1 = make_buf({ 'para1_a', 'para1_b', 'function f() {' })
    local b2 = make_buf({ 'para2_a', '  body', '}' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 3 } } },
        { buf = b2, slices = { { 0, 3 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- ip inside slice 1 stops at slice 1 end (lines 1..3), does NOT include slice 2
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('"ayip')
    eq('para1_a\npara1_b\nfunction f() {\n', fn.getreg('a'))

    -- ap inside slice 1 also stops at slice 1 end
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('"byap')
    eq('para1_a\npara1_b\nfunction f() {\n', fn.getreg('b'))

    -- % on '{' on line 3 does NOT jump across slice boundary to '}' on line 6
    api.nvim_win_set_cursor(0, { 3, 13 })
    feed('%')
    eq(3, api.nvim_win_get_cursor(0)[1])

    -- i{ inside slice 2 does NOT match '{' from slice 1
    api.nvim_win_set_cursor(0, { 5, 2 })
    fn.setreg('c', 'UNCHANGED')
    feed('"cyi{')
    eq('UNCHANGED', fn.getreg('c'))

    -- Symmetric manual folds work across slices, while dd on closed cross-slice fold is blocked
    command('setlocal foldmethod=manual')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('zf2j') -- fold lines 2..4 spanning slice 1 -> slice 2
    eq(2, fn.foldclosed(2))
    eq(4, fn.foldclosedend(2))

    command('let v:errmsg = ""')
    feed('dd')
    matches('Cannot operate across slice boundaries', eval('v:errmsg'))
    eq(6, api.nvim_buf_line_count(mbuf))

    -- Open, close, and delete the cross-slice fold symmetrically
    feed('zo')
    eq(-1, fn.foldclosed(2))
    feed('zc')
    eq(2, fn.foldclosed(2))
    feed('zd')
    eq(-1, fn.foldclosed(2))
    eq(0, fn.foldlevel(2))
  end)

  it('enforces modifiable=false, readonly (FileChangedRO), and terminal backing guards', function()
    -- 1. modifiable=false
    local b_nomod = make_buf({ 'locked_line' })
    api.nvim_set_option_value('modifiable', false, { buf = b_nomod })

    -- 2. readonly=true with FileChangedRO autocmd
    local b_ro, _ = make_file_buf({ 'ro_line' })
    api.nvim_set_option_value('readonly', true, { buf = b_ro })

    -- 3. Live terminal buffer
    local b_term = api.nvim_create_buf(false, true)
    local chan = api.nvim_open_term(b_term, {})
    api.nvim_chan_send(chan, 'term_line_1\r\nterm_line_2\r\n')
    retry(nil, nil, function()
      eq('term_line_1', api.nvim_buf_get_lines(b_term, 0, 1, false)[1])
    end)

    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b_nomod, slices = { { 0, 1 } } },
        { buf = b_ro, slices = { { 0, 1 } } },
        { buf = b_term, slices = { { 0, 2 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- Editing nomodifiable slice rejected (API + Ex + Normal)
    matches(
      "Buffer is not 'modifiable'",
      pcall_err(api.nvim_buf_set_lines, mbuf, 0, 1, false, { 'HACKED' })
    )
    matches('E21', pcall_err(command, '1delete'))
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('dd')
    eq({ 'locked_line' }, api.nvim_buf_get_lines(b_nomod, 0, -1, false))

    -- Editing terminal slice rejected (API + Normal), while live terminal output still updates safely
    matches(
      'terminal',
      pcall_err(api.nvim_buf_set_lines, mbuf, 2, 3, false, { 'HACKED' })
    )
    api.nvim_win_set_cursor(0, { 3, 0 })
    feed('dd')
    eq('term_line_1', api.nvim_buf_get_lines(b_term, 0, 1, false)[1])
    api.nvim_chan_send(chan, 'term_line_3\r\n')
    assert_alive()

    -- FileChangedRO fires on readonly backing buffer when editing through mbuf
    local fired_ro = exec_lua(function(m, ro_buf)
      local seen_buf = nil
      vim.api.nvim_create_autocmd('FileChangedRO', {
        callback = function(ev)
          seen_buf = ev.buf
        end,
      })
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      vim.cmd('normal! x')
      return seen_buf == ro_buf
    end, mbuf, b_ro)
    eq(true, fired_ro)
  end)

  it('forwards extmark_splice, on_bytes, mark_adjust, and in-place r/~ mutations to backing source buffers', function()
    local b1 = make_buf({ 'hello world', 'alpha beta', 'gamma delta' })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 0, 3 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)

    local ns = api.nvim_create_namespace('fwd_test')
    local m_id = api.nvim_buf_set_extmark(b1, ns, 1, 6, {}) -- at 'beta' on row 1
    api.nvim_buf_set_mark(b1, 'a', 3, 0, {}) -- mark 'a on line 3 ('gamma delta')

    local events = exec_lua(function(src)
      _G._src_events = { bytes = 0, lines = 0 }
      vim.api.nvim_buf_attach(src, false, {
        on_bytes = function()
          _G._src_events.bytes = _G._src_events.bytes + 1
        end,
        on_lines = function()
          _G._src_events.lines = _G._src_events.lines + 1
        end,
      })
      return true
    end, b1)
    eq(true, events)

    -- Insert line at top of mbuf -> shifts b1 extmark from row 1 to row 2 and mark 'a from 3 to 4
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('OINSERTED<Esc>')
    eq({ 2, 6 }, api.nvim_buf_get_extmark_by_id(b1, ns, m_id, {}))
    eq({ 4, 0 }, api.nvim_buf_get_mark(b1, 'a'))

    -- Edit inline before extmark on row 2 (1-based line 3) -> shifts extmark column right by 3
    api.nvim_win_set_cursor(0, { 3, 0 })
    feed('iXXX<Esc>')
    eq({ 2, 9 }, api.nvim_buf_get_extmark_by_id(b1, ns, m_id, {}))

    -- In-place r and ~ forward changedtick and on_lines to b1
    local tick_before = api.nvim_buf_get_changedtick(b1)
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('rH')
    ok(api.nvim_buf_get_changedtick(b1) > tick_before)
    eq('Hello world', api.nvim_buf_get_lines(b1, 1, 2, false)[1])

    local tick_before2 = api.nvim_buf_get_changedtick(b1)
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('~')
    ok(api.nvim_buf_get_changedtick(b1) > tick_before2)
    eq('hello world', api.nvim_buf_get_lines(b1, 1, 2, false)[1])

    local ev_counts = exec_lua('return _G._src_events')
    ok(ev_counts.bytes > 0)
    ok(ev_counts.lines > 0)
  end)

  it('handles background full-slice replacement, gap-deletion normalization, in-place xtra=0 sync, Visual/fold shrink, and overlapping mbufs', function()
    local b1 = make_buf({ 'L0', 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7', 'L8', 'L9' })
    local mbuf1 = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 1, 3 }, { 4, 7 } } } },
    })
    local mbuf2 = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 2, 6 } } } },
    })
    local mbuf3 = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 3, 8 } } } },
    })
    api.nvim_win_set_buf(0, mbuf1)

    -- 1. Full-slice replacement of [4, 7) (3 lines) with 5 lines updates slice to [4, 9), does NOT vanish!
    api.nvim_buf_set_lines(b1, 4, 7, false, { 'N0', 'N1', 'N2', 'N3', 'N4' })
    local g = api.nvim_buf_get_mbuf(mbuf1, {})[1]
    eq(2, #g.slices)
    eq({ src_start = 4, src_end = 9, slice_start = 2, slice_end = 7 }, g.slices[2])
    eq({ 'L1', 'L2', 'N0', 'N1', 'N2', 'N3', 'N4' }, api.nvim_buf_get_lines(mbuf1, 0, -1, false))
    -- Overlapping mbuf2 ([2, 6) overlapped at end by [4, 7)) stays bounded to [2, 6)
    eq({ 'L2', 'L3', 'N0', 'N1' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))
    -- Overlapping mbuf3 ([3, 8) strictly containing [4, 7)) expands cleanly to [3, 10)
    eq({ 'L3', 'N0', 'N1', 'N2', 'N3', 'N4', 'L7' }, api.nvim_buf_get_lines(mbuf3, 0, -1, false))

    -- 2. Deleting the 1-line gap at row 3 ('L3') merges [1, 3) and [4, 9) into one contiguous interval [1, 8)!
    api.nvim_buf_set_lines(b1, 3, 4, false, {})
    g = api.nvim_buf_get_mbuf(mbuf1, {})[1]
    eq(1, #g.slices)
    eq(1, g.slices[1].src_start)
    eq(8, g.slices[1].src_end)

    -- 3. In-place (xtra == 0) edit on b1 bumps mbuf1 changedtick and fires mbuf1 on_lines
    local on_lines_fired = exec_lua(function(m, src)
      local fired = 0
      vim.api.nvim_buf_attach(m, false, {
        on_lines = function()
          fired = fired + 1
        end,
      })
      local t0 = vim.api.nvim_buf_get_changedtick(m)
      vim.api.nvim_buf_set_lines(src, 1, 2, false, { 'L1_INPLACE' })
      local t1 = vim.api.nvim_buf_get_changedtick(m)
      return { fired = fired, ticked = t1 > t0 }
    end, mbuf1, b1)
    ok(on_lines_fired.fired >= 1)
    eq(true, on_lines_fired.ticked)

    -- 4. Background deletion shrinking mbuf1 while mbuf1 is in Visual mode and has a fold
    command('setlocal foldmethod=manual')
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('zf2j')
    api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(mbuf1), 0 })
    feed('V') -- enter Visual line mode on final line
    api.nvim_buf_set_lines(b1, 4, 8, false, {}) -- shrink heavily while in Visual mode
    feed('<Esc>')
    assert_alive()
    eq({ 'L1_INPLACE', 'L2', 'N0' }, api.nvim_buf_get_lines(mbuf1, 0, -1, false))
  end)

  it('rolls back interactive inccommand=nosplit and split previews cleanly on <Esc> (including 2-slice destructive/expanding and U-line safety)', function()
    local screen = Screen.new(40, 12)
    screen:set_default_attr_ids({
      [1] = { reverse = true }, -- Substitute / StatusLine
      [2] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
      [3] = { bold = true, reverse = true }, -- StatusLine active
    })

    local b1g, _ = make_file_buf({ 'apple one', 'GAP', 'apple two', 'X_mark' })
    local b2, _ = make_file_buf({ 'apple three', 'keep two' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1g, slices = { { 0, 1 }, { 2, 4 } } },
        { buf = b2, slices = { { 0, 2 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber noshowmode noruler laststatus=0')
    command('hi! Substitute gui=reverse')

    -- 1. inccommand=nosplit multi-file :%s/apple/kiwi/g: verify live preview mutates screen before <Esc>
    command('set inccommand=nosplit')
    feed(':%s/apple/kiwi/g')
    screen:expect([[
      {1:kiwi} one                                |
      {1:kiwi} two                                |
      X_mark                                  |
      {1:kiwi} three                              |
      keep two                                |
      {2:~                                       }|*6
      :%s/apple/kiwi/g^                        |
    ]])
    feed('<Esc>')
    screen:expect([[
      ^apple one                               |
      apple two                               |
      X_mark                                  |
      apple three                             |
      keep two                                |
      {2:~                                       }|*6
                                              |
    ]])
    eq({ 'apple one', 'GAP', 'apple two', 'X_mark' }, api.nvim_buf_get_lines(b1g, 0, -1, false))
    eq({ 'apple three', 'keep two' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    eq(false, api.nvim_get_option_value('modified', { buf = b1g }))
    eq(false, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- 2. inccommand=split expanding preview (:%s/apple/apple\rEXTRA/g): verify EXTRA + split before <Esc>
    command('set inccommand=split')
    feed(':%s/apple/apple\\rEXTRA/g')
    screen:expect({
      any = 'EXTRA',
      condition = function()
        return #api.nvim_list_wins() >= 2
      end,
    })
    feed('<Esc>')
    screen:expect([[
      ^apple one                               |
      apple two                               |
      X_mark                                  |
      apple three                             |
      keep two                                |
      {2:~                                       }|*6
                                              |
    ]])
    eq(1, #api.nvim_list_wins())
    eq({ 'apple one', 'GAP', 'apple two', 'X_mark' }, api.nvim_buf_get_lines(b1g, 0, -1, false))
    eq({ 'apple three', 'keep two' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)

    -- 3. 2-slice destructive preview deleting slice 0: verify preview callback ran AND slice 0 vanished before <Esc>
    command('set inccommand=nosplit')
    exec_lua(function()
      _G._preview_ran = 0
      vim.api.nvim_create_user_command('TestDelSlice0', function()
        vim.cmd('1delete')
      end, {
        preview = function()
          _G._preview_ran = _G._preview_ran + 1
          vim.cmd('1delete')
          return 1
        end,
      })
    end)
    feed(':TestDelSlice0')
    screen:expect([[
      apple two                               |
      X_mark                                  |
      apple three                             |
      keep two                                |
      {2:~                                       }|*7
      :TestDelSlice0^                          |
    ]])
    ok(exec_lua('return _G._preview_ran') >= 1)
    feed('<Esc>')
    screen:expect([[
      ^apple one                               |
      apple two                               |
      X_mark                                  |
      apple three                             |
      keep two                                |
      {2:~                                       }|*6
                                              |
    ]])
    eq({ 'apple one', 'GAP', 'apple two', 'X_mark' }, api.nvim_buf_get_lines(b1g, 0, -1, false))
    eq({ 'apple one', 'apple two', 'X_mark', 'apple three', 'keep two' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)

    -- 4. U-line safety after edit + live inccommand preview + <Esc> rollback
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('rA') -- modifies line 1 ('Apple one'), sets U line cache
    feed(':%s/apple/banana/g')
    screen:expect([[
      Apple one                               |
      {1:banana} two                              |
      X_mark                                  |
      {1:banana} three                            |
      keep two                                |
      {2:~                                       }|*6
      :%s/apple/banana/g^                      |
    ]])
    feed('<Esc>')
    screen:expect([[
      ^Apple one                               |
      apple two                               |
      X_mark                                  |
      apple three                             |
      keep two                                |
      {2:~                                       }|*6
                                              |
    ]])
    feed('U') -- must safely restore without UAF
    assert_alive()
    eq('apple one', api.nvim_buf_get_lines(b1g, 0, 1, false)[1])
  end)

  it('supports atomic multi-file undo/redo, 2-slice 3dd restoration, and undo history commands', function()
    local b1 = make_buf({ 'apple 1', 'GAP1', 'apple 2', 'apple 3', 'tail1' })
    local b2 = make_buf({ 'apple 4', 'apple 5' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 1 }, { 2, 4 } } }, -- 3 lines: apple 1 | apple 2, apple 3
        { buf = b2, slices = { { 0, 2 } } }, -- 2 lines: apple 4, apple 5
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- 1. Multi-file :%s///g + single u + <C-r>
    command('%s/apple/kiwi/g')
    eq({ 'kiwi 1', 'GAP1', 'kiwi 2', 'kiwi 3', 'tail1' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'kiwi 4', 'kiwi 5' }, api.nvim_buf_get_lines(b2, 0, -1, false))

    feed('u')
    eq({ 'apple 1', 'GAP1', 'apple 2', 'apple 3', 'tail1' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'apple 4', 'apple 5' }, api.nvim_buf_get_lines(b2, 0, -1, false))

    feed('<C-r>')
    eq({ 'kiwi 1', 'GAP1', 'kiwi 2', 'kiwi 3', 'tail1' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'kiwi 4', 'kiwi 5' }, api.nvim_buf_get_lines(b2, 0, -1, false))

    -- 2. 2-slice same-group deletion (deleting slice 1's 2 lines with 2dd) + u + <C-r> + u
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('2dd')
    eq(1, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)
    eq({ 'kiwi 1', 'kiwi 4', 'kiwi 5' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    feed('u')
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)
    eq({ 'kiwi 1', 'kiwi 2', 'kiwi 3', 'kiwi 4', 'kiwi 5' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    feed('<C-r>')
    eq(1, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)
    feed('u')
    eq(2, #api.nvim_buf_get_mbuf(mbuf, {})[1].slices)

    -- 3. g- / g+ / :earlier / :later / :undojoin / undotree()
    local ut = fn.undotree()
    ok(ut.seq_cur > 0)
    ok(ut.seq_last >= ut.seq_cur)
    ok(type(ut.entries) == 'table' and #ut.entries >= 1)

    feed('g-')
    eq('apple 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    feed('g+')
    eq('kiwi 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    command('earlier 1')
    eq('apple 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    command('later 1')
    eq('kiwi 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- :undojoin merges next edit into current transaction
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('A_one<Esc>')
    command('undojoin | 4s/kiwi/pear/')
    eq('kiwi 1_one', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    eq('pear 4', api.nvim_buf_get_lines(b2, 0, 1, false)[1])
    feed('u')
    -- Single undo reverts both joined edits!
    eq('kiwi 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    eq('kiwi 4', api.nvim_buf_get_lines(b2, 0, 1, false)[1])

    -- 4. 2 separate id==nil groups of same src_buf: 3dd + u + <C-r>
    local b3 = make_buf({ 'G0_a', 'G0_b', 'G0_c', 'G1_a', 'G1_b' })
    local mbuf2 = api.nvim_create_mbuf({
      groups = {
        { buf = b3, slices = { { 0, 3 } } },
        { buf = b3, slices = { { 3, 5 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf2)
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('3dd')
    eq(1, #api.nvim_buf_get_mbuf(mbuf2, {}))
    eq({ 'G1_a', 'G1_b' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))
    feed('u')
    eq(2, #api.nvim_buf_get_mbuf(mbuf2, {}))
    eq({ 'G0_a', 'G0_b', 'G0_c', 'G1_a', 'G1_b' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))
    feed('<C-r>')
    eq(1, #api.nvim_buf_get_mbuf(mbuf2, {}))
  end)

  it('handles :w batch save, readonly/nowrite/:w>>/partial/:saveas rejections, :w export, :wa/:wqa, :q nohidden, :e!, and OptionSet modified', function()
    local b1, p1 = make_file_buf({ 'f1_a', 'f1_b' })
    local b2, p2 = make_file_buf({ 'f2_a', 'f2_b' })
    local b_ro, p_ro = make_file_buf({ 'ro_a' })
    api.nvim_set_option_value('readonly', true, { buf = b_ro })
    local b_nofile = make_buf({ 'scratch_a' })
    api.nvim_set_option_value('buftype', 'nofile', { buf = b_nofile })

    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } },
        { buf = b2, slices = { { 0, 2 } } },
        { buf = b_nofile, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    -- Track OptionSet modified on mbuf (fired via changed_internal / unchanged)
    exec_lua(function(m)
      _G._mod_events = {}
      vim.api.nvim_create_autocmd('OptionSet', {
        pattern = 'modified',
        callback = function()
          if vim.api.nvim_get_current_buf() == m or vim.bo[m].buftype == 'mbuf' then
            table.insert(_G._mod_events, vim.bo[m].modified)
          end
        end,
      })
    end, mbuf)

    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Edit b1 and b2 through mbuf
    command('%s/_a/_A/')
    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))
    ok(vim.tbl_contains(exec_lua('return _G._mod_events'), true))

    -- Reject :w>>, partial :1,2w, and :saveas
    local export_path = reserve_temp_path('.export')
    matches('Cannot append%-write a multibuffer', pcall_err(command, 'w>>'))
    matches('Cannot write partial multibuffer', pcall_err(command, '1,2w'))
    matches('Cannot', pcall_err(command, 'saveas ' .. fn.fnameescape(export_path)))

    -- :w <file> is a pure export: writes mbuf lines without renaming mbuf or clearing modified
    command('w ' .. fn.fnameescape(export_path))
    eq({ 'f1_A', 'f1_b', 'f2_A', 'f2_b', 'scratch_A' }, fn.readfile(export_path))
    eq('', api.nvim_buf_get_name(mbuf))
    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- :w batch-saves b1 and b2, skips nofile cleanly, clears modified on sources + mbuf
    command('w')
    eq({ 'f1_A', 'f1_b' }, fn.readfile(p1))
    eq({ 'f2_A', 'f2_b' }, fn.readfile(p2))
    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(false, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))
    ok(vim.tbl_contains(exec_lua('return _G._mod_events'), false))

    -- Readonly source rejection on :w (and override via :w!)
    api.nvim_buf_add_slice(mbuf, b_ro, 0, 1, {})
    api.nvim_buf_set_lines(b_ro, 0, 1, false, { 'ro_MOD' })
    matches('E45', pcall_err(command, 'w'))
    eq({ 'ro_a' }, fn.readfile(p_ro))
    command('w!')
    eq({ 'ro_MOD' }, fn.readfile(p_ro))

    -- :e! reloads file-backed sources from disk in place without pruning groups
    t.write_file(p1, 'f1_DISK_1\nf1_DISK_2\n')
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'DIRTY_LOCAL' })
    command('e! +2')
    eq({ 'f1_DISK_1', 'f1_DISK_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(4, #api.nvim_buf_get_mbuf(mbuf, {}))
    eq(2, api.nvim_win_get_cursor(0)[1])
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- :wa skips mbuf and writes underlying dirty sources without error
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'f1_WA' })
    command('wa')
    eq({ 'f1_WA', 'f1_DISK_2' }, fn.readfile(p1))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- :q with set nohidden succeeds on modified mbuf (virtual view semantics; source keeps edit!)
    command('set nohidden')
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'UNSAVED_IN_SOURCE' })
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))
    command('split') -- keep one window alive so :q closes only the mbuf window
    command('wincmd p')
    command('q')
    eq({ 'UNSAVED_IN_SOURCE', 'f1_DISK_2' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))

    -- :wqa writes underlying dirty source and exits cleanly without failing on mbuf
    api.nvim_win_set_buf(0, mbuf)
    eq(true, pcall(function()
      -- Verify :wa works cleanly even when mbuf is current; test :wqa in a separate sub-check
      command('wa')
    end))
    eq({ 'UNSAVED_IN_SOURCE', 'f1_DISK_2' }, fn.readfile(p1))
  end)

  it('allows :wqa to save modified sources and exit cleanly with an open mbuf', function()
    -- Use runner-owned t.tmpname() so child nvim exiting on :wqa does not remove its vim_tempdir file
    local p1 = t.tmpname() .. '.txt'
    t.write_file(p1, 'before_wqa\n')
    table.insert(temp_files, p1)
    local b1 = fn.bufadd(p1)
    fn.bufload(b1)
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 0, 1 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'after_wqa' })
    -- Execute :wqa; verify file was written to disk before exit
    pcall(command, 'wqa')
    eq('after_wqa\n', t.read_file(p1))
    clear()
  end)
end)

describe('multibuffer (mbuf) rendering, Treesitter, syntax, providers, diagnostics, LSP, and multibyte', function()
  local screen --- @type test.functional.ui.screen

  before_each(function()
    clear()
  end)
  after_each(cleanup_temp_files)

  it('renders number, relativenumber, statuscolumn, show_lnum=false, and number_width accurately with non-digit text', function()
    screen = Screen.new(36, 9)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Brown }, -- LineNr
      [2] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })

    local b1 = make_buf({
      'zero',
      'one',
      'two',
      'three',
      'four',
      'alpha', -- 1-based line 6
      'beta', -- 1-based line 7
      'gamma', -- 1-based line 8
    })
    -- Pad b2 to >100 lines so number_width adapts to 3-digit source line numbers!
    local b2_lines = {}
    for i = 1, 105 do
      b2_lines[i] = 'pad'
    end
    b2_lines[102] = 'delta' -- 1-based line 102
    b2_lines[103] = 'epsilon' -- 1-based line 103
    local b2 = make_buf(b2_lines)

    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 5, 8 } } }, -- src lines 6, 7, 8
        { lines = { 'novirt' }, start_row = 50, show_lnum = false }, -- gutter suppressed
        { buf = b2, slices = { { 101, 103 } } }, -- src lines 102, 103
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set number norelativenumber numberwidth=4')
    api.nvim_win_set_cursor(0, { 2, 0 })

    screen:expect([[
      {1:  6 }alpha                           |
      {1:  7 }^beta                            |
      {1:  8 }gamma                           |
      {1:    }novirt                          |
      {1:102 }delta                           |
      {1:103 }epsilon                         |
      {2:~                                   }|*2
                                          |
    ]])

    -- Hybrid number + relativenumber: cursor on line 2 ('beta', src line 7)
    -- Line 1: rel 1; Line 2: abs src 7; Line 3: rel 1; Line 4: suppressed; Line 5: rel 3; Line 6: rel 4
    command('set number relativenumber')
    screen:expect([[
      {1:  1 }alpha                           |
      {1:7   }^beta                            |
      {1:  1 }gamma                           |
      {1:    }novirt                          |
      {1:  3 }delta                           |
      {1:  4 }epsilon                         |
      {2:~                                   }|*2
                                          |
    ]])

    -- statuscolumn: v:lnum stays consistent (1-based mbuf row) while %l formats source lnum (suppressed when show_lnum=false)
    command('set number norelativenumber')
    command([[setlocal statuscolumn=%{v:lnum}:%l\|]])
    screen:expect([[
      {1:1:    6|}alpha                       |
      {1:2:    7|}^beta                        |
      {1:3:    8|}gamma                       |
      {1:4:|     }novirt                      |
      {1:5:  102|}delta                       |
      {1:6:  103|}epsilon                     |
      {2:~                                   }|*2
                                          |
    ]])
  end)

  it('aggregates signcolumn=auto, priority-merges source and mbuf signs, and keeps sign_getplaced buffer-local', function()
    screen = Screen.new(30, 6)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.DarkBlue, background = Screen.colors.Gray }, -- SignColumn
      [2] = { foreground = Screen.colors.Red, background = Screen.colors.Gray }, -- HighSign
      [3] = { foreground = Screen.colors.Blue, background = Screen.colors.Gray }, -- LowSign
      [4] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })

    command('hi HighSign guifg=Red guibg=Gray')
    command('hi LowSign guifg=Blue guibg=Gray')

    local b1 = make_buf({ 'pad', 'alpha', 'beta' })
    local b2 = make_buf({ 'gamma' })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 1, 3 } } },
        { buf = b2, slices = { { 0, 1 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber signcolumn=auto')

    local ns_src = api.nvim_create_namespace('src_signs')
    local ns_mbuf = api.nvim_create_namespace('mbuf_signs')

    -- Source sign on b1 row 1 ('alpha', priority 20) and row 2 ('beta', priority 10)
    api.nvim_buf_set_extmark(b1, ns_src, 1, 0, {
      sign_text = 'S1',
      sign_hl_group = 'HighSign',
      priority = 20,
    })
    api.nvim_buf_set_extmark(b1, ns_src, 2, 0, {
      sign_text = 'S2',
      sign_hl_group = 'LowSign',
      priority = 10,
    })
    -- Mbuf-local sign on row 0 (lower priority 10 -> S1 wins) and row 1 (higher priority 30 -> M2 wins)
    api.nvim_buf_set_extmark(mbuf, ns_mbuf, 0, 0, {
      sign_text = 'M1',
      sign_hl_group = 'LowSign',
      priority = 10,
    })
    api.nvim_buf_set_extmark(mbuf, ns_mbuf, 1, 0, {
      sign_text = 'M2',
      sign_hl_group = 'HighSign',
      priority = 30,
    })

    screen:expect([[
      {2:S1}^alpha                       |
      {2:M2}beta                        |
      {1:  }gamma                       |
      {4:~                             }|*2
                                    |
    ]])

    -- sign_getplaced stays strictly buffer-local: mbuf only reports its own 2 signs (M1, M2),
    -- NEVER the 2 signs from b1 or the legacy sign placed on b2!
    fn.sign_define('LegacySrc', { text = 'LS' })
    fn.sign_place(1, 'g', 'LegacySrc', b2, { lnum = 1 })
    eq(1, #fn.sign_getplaced(b2, { group = '*' })[1].signs)
    eq(2, #fn.sign_getplaced(b1, { group = '*' })[1].signs)
    eq(2, #fn.sign_getplaced(mbuf, { group = '*' })[1].signs)
  end)

  it('orders virt_lines strictly (above/below/EOF sentinel/apply_folds/owning tabstop)', function()
    screen = Screen.new(36, 10)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Brown }, -- Comment / virt
      [2] = { foreground = Screen.colors.DarkBlue, background = Screen.colors.LightGrey }, -- Folded
      [3] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })
    command('hi VirtHl guifg=Brown')

    local b1 = make_buf({ 'first', 'second' })
    api.nvim_set_option_value('tabstop', 4, { buf = b1 })
    local b2 = make_buf({ 'third', 'fourth' })
    api.nvim_set_option_value('tabstop', 8, { buf = b2 })

    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 0, 2 } } },
        { buf = b2, slices = { { 0, 2 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber foldmethod=manual tabstop=8')

    local ns = api.nvim_create_namespace('vl_test')
    -- Above virt_line on b1 row 0, below virt_line with leading tab on b1 row 0 (uses b1's owning tabstop=4!),
    -- above virt_line on b1 row 1 (verifying strict below-before-above ordering!), and below virt_line at EOF (b2 row 1)
    api.nvim_buf_set_extmark(b1, ns, 0, 0, {
      virt_lines = { { { 'ABOVE_ZERO', 'VirtHl' } } },
      virt_lines_above = true,
    })
    api.nvim_buf_set_extmark(b1, ns, 0, 0, {
      virt_lines = { { { '\tBELOW_ZERO', 'VirtHl' } } },
      virt_lines_above = false,
    })
    api.nvim_buf_set_extmark(b1, ns, 1, 0, {
      virt_lines = { { { 'ABOVE_ONE', 'VirtHl' } } },
      virt_lines_above = true,
    })
    api.nvim_buf_set_extmark(b2, ns, 1, 0, {
      virt_lines = { { { 'BELOW_EOF', 'VirtHl' } } },
      virt_lines_above = false,
    })

    -- Scroll up 1 virtual line to reveal ABOVE_ZERO above topline
    feed('<C-y>')
    -- Verify owning buffer tabstop=4 on b1's BELOW_ZERO ('    BELOW_ZERO'), strict below-before-above order, and EOF virt_line
    screen:expect([[
      {1:ABOVE_ZERO}                          |
      ^first                               |
      {1:    BELOW_ZERO}                      |
      {1:ABOVE_ONE}                           |
      second                              |
      third                               |
      fourth                              |
      {1:BELOW_EOF}                           |
      {3:~                                   }|
                                          |
    ]])

    -- Folding lines 1..2 hides virt_lines attached to folded lines (apply_folds) while keeping EOF virt_line visible
    command('1,2fold')
    screen:expect([[
      {2:^+--  2 lines: first·················}|
      third                               |
      fourth                              |
      {1:BELOW_EOF}                           |
      {3:~                                   }|*5
                                          |
    ]])
  end)

  it('computes conceal + wrap + inline virt_text (inlay hints) geometry and screenpos()', function()
    screen = Screen.new(20, 7)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Brown },
      [2] = { bold = true, foreground = Screen.colors.Blue },
    })
    command('hi InlayHl guifg=Brown')

    -- 10 'a' + 6 concealed 'HIDDEN' + 10 'b' + 6 inline ': type' = 26 visible cells -> wraps to 2 rows at width 20!
    local b1 = make_buf({ ('a'):rep(10) .. 'HIDDEN' .. ('b'):rep(10) })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 0, 1 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber wrap conceallevel=2 concealcursor=nvic')

    local ns = api.nvim_create_namespace('conceal_inlay')
    api.nvim_buf_set_extmark(b1, ns, 0, 10, {
      end_col = 16,
      conceal = '',
    })
    api.nvim_buf_set_extmark(b1, ns, 0, 26, {
      virt_text = { { ': type', 'InlayHl' } },
      virt_text_pos = 'inline',
    })

    screen:expect([[
      ^aaaaaaaaaabbbbbbbbbb|
      {1:: type}              |
      {2:~                   }|*4
                          |
    ]])

    -- Verify screenpos() accounts for concealed bytes (1-based col 17 = first 'b' -> screen col 11!)
    eq({ row = 1, col = 11, curscol = 11, endcol = 11 }, fn.screenpos(0, 1, 17))
    eq(2, api.nvim_win_text_height(0, {}).all)
  end)

  it('clamps persistent and ephemeral multiline extmarks (clipped-top virt_text stripped, (last_row+1,0) no bleed, cross-slice fold)', function()
    screen = Screen.new(30, 8)
    screen:set_default_attr_ids({
      [1] = { background = Screen.colors.Yellow }, -- SpanHl
      [2] = { foreground = Screen.colors.Red }, -- VirtHl
      [3] = { foreground = Screen.colors.DarkBlue, background = Screen.colors.LightGrey }, -- Folded
      [4] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })
    command('hi SpanHl guibg=Yellow')
    command('hi VirtHl guifg=Red')

    local b1 = make_buf({
      'clipped_top_src', -- row 0 (hidden above slice!)
      'vis_first', -- row 1 (mbuf row 0)
      'vis_last', -- row 2 (mbuf row 1)
      'clipped_bot_src', -- row 3 (hidden below slice!)
    })
    local b2 = make_buf({
      'next_slice_a', -- mbuf row 2
      'next_slice_b', -- mbuf row 3
      'next_slice_c', -- mbuf row 4
    })
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 1, 3 } } },
        { buf = b2, slices = { { 0, 3 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber foldmethod=manual')

    local ns = api.nvim_create_namespace('clamp_test')
    -- 1. Persistent multiline mark starting ABOVE slice (row 0) with virt_text:
    --    virt_text MUST be stripped on clipped_top, while highlight covers visible row 1 ('vis_first')!
    api.nvim_buf_set_extmark(b1, ns, 0, 0, {
      end_row = 1,
      end_col = 3,
      hl_group = 'SpanHl',
      virt_text = { { 'SHOULD_NOT_SHOW', 'VirtHl' } },
      virt_text_pos = 'eol',
    })

    -- 2. Ephemeral mark covering (last_row, 0) -> (last_row + 1, 0) on b1:
    --    MUST highlight 'vis_last' WITHOUT bleeding onto 'next_slice_a'!
    local ns_eph = api.nvim_create_namespace('clamp_eph')
    exec_lua(function(nsid, src)
      vim.api.nvim_set_decoration_provider(nsid, {
        on_win = function(_, _, buf)
          if buf == src then
            vim.api.nvim_buf_set_extmark(src, nsid, 2, 0, {
              end_row = 3,
              end_col = 0,
              hl_group = 'SpanHl',
              ephemeral = true,
            })
          end
          return false
        end,
      })
    end, ns_eph, b1)

    screen:expect([[
      {1:^vis}_first                     |
      {1:vis_last}                      |
      next_slice_a                  |
      next_slice_b                  |
      next_slice_c                  |
      {4:~                             }|*2
                                    |
    ]])

    -- 3. Cross-slice overlapping fold (lines 2..4 spanning b1 -> b2):
    --    Add a multiline extmark on b2 spanning rows 0..2 (into the fold and out onto next_slice_c)
    --    and verify post-fold next_slice_c STILL receives its overlapping highlight!
    api.nvim_buf_set_extmark(b2, ns, 0, 0, {
      end_row = 2,
      end_col = 12,
      hl_group = 'SpanHl',
    })
    command('2,4fold')
    screen:expect([[
      {1:^vis}_first                     |
      {3:+--  3 lines: vis_last········}|
      {1:next_slice_c}                  |
      {4:~                             }|*4
                                    |
    ]])
  end)

  it('runs real vim.treesitter.start across mixed Lua + C + 2 disjoint Lua slices with get_node, get_captures_at_cursor, and foldexpr', function()
    screen = Screen.new(44, 10)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Magenta }, -- @keyword
      [2] = { foreground = Screen.colors.Green }, -- @string
      [3] = { foreground = Screen.colors.Cyan }, -- @type
      [4] = { foreground = Screen.colors.Brown }, -- @comment
      [5] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })

    -- Ensure Treesitter parsers built into bin/nvim/parser (Windows zig build) are on rtp
    command('set runtimepath^=' .. fn.fnameescape(t.paths.test_build_dir .. '/bin/nvim'))

    -- Set deterministic highlight links and minimal queries for lua and c
    exec_lua(function()
      vim.api.nvim_set_hl(0, '@keyword', { foreground = 'Magenta' })
      vim.api.nvim_set_hl(0, '@string', { foreground = 'Green' })
      vim.api.nvim_set_hl(0, '@type', { foreground = 'Cyan' })
      vim.api.nvim_set_hl(0, '@comment', { foreground = 'Brown' })

      vim.treesitter.query.set('lua', 'highlights', [[
        "local" @keyword
        "function" @keyword
        "return" @keyword
        "end" @keyword
        (string) @string
        (comment) @comment
      ]])
      vim.treesitter.query.set('c', 'highlights', [[
        (primitive_type) @type
        "return" @keyword
        (comment) @comment
      ]])
      vim.treesitter.query.set('lua', 'folds', [[
        (function_declaration) @fold
      ]])
    end)

    local b_lua = make_buf({
      'local function greet()',
      '  local msg = "hi"',
      '  return msg',
      'end',
      '-- hidden gap comment',
      'local second = "ok"',
    })
    api.nvim_set_option_value('filetype', 'lua', { buf = b_lua })

    local b_c = make_buf({
      '/* c header */',
      'int add(int a) {',
      '  return a;',
      '}',
    })
    api.nvim_set_option_value('filetype', 'c', { buf = b_c })

    -- Start REAL Treesitter on both source buffers (NEVER commented out!)
    exec_lua(function(bl, bc)
      vim.treesitter.start(bl, 'lua')
      vim.treesitter.start(bc, 'c')
    end, b_lua, b_c)

    -- Build mbuf with 2 disjoint Lua slices + 1 C slice
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b_lua, slices = { { 0, 4 }, { 5, 6 } } },
        { buf = b_c, slices = { { 1, 3 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber')

    screen:expect([[
      {1:^local} {1:function} greet()                      |
        {1:local} msg = {2:"hi"}                          |
        {1:return} msg                                |
      {1:end}                                         |
      {1:local} second = {2:"ok"}                         |
      {3:int} add({3:int} a) {                            |
        {1:return} a;                                 |
      {5:~                                           }|*2
                                                  |
    ]])

    -- vim.treesitter.get_node() & get_captures_at_cursor() map through mbuf cleanly
    -- Row 1 col 14 -> '"hi"' string in Lua slice 0
    api.nvim_win_set_cursor(0, { 2, 15 })
    eq(
      'string_content',
      exec_lua('return vim.treesitter.get_node():type()')
    )
    ok(vim.tbl_contains(exec_lua('return vim.treesitter.get_captures_at_cursor(0)'), 'string'))

    -- Row 4 col 0 -> 'local' in disjoint Lua slice 1
    api.nvim_win_set_cursor(0, { 5, 0 })
    ok(vim.tbl_contains(exec_lua('return vim.treesitter.get_captures_at_cursor(0)'), 'keyword'))

    -- Row 5 col 0 -> 'int' in C slice
    api.nvim_win_set_cursor(0, { 6, 0 })
    eq(
      'primitive_type',
      exec_lua('return vim.treesitter.get_node():type()')
    )
    ok(vim.tbl_contains(exec_lua('return vim.treesitter.get_captures_at_cursor(0)'), 'type'))

    -- vim.treesitter.foldexpr() maps lnum through mbuf -> function_declaration starts fold at line 1
    eq('>1', exec_lua('return vim.treesitter.foldexpr(1)'))
    eq('1', exec_lua('return vim.treesitter.foldexpr(2)'))
  end)

  it('runs real :syntax on across mixed Lua and C slices with :ownsyntax safety', function()
    screen = Screen.new(40, 8)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Magenta }, -- Statement / Type
      [2] = { foreground = Screen.colors.Brown }, -- Comment
      [3] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })

    command('syntax on')
    command('hi! link Statement SynKw')
    command('hi! link Type SynKw')
    command('hi! link Comment SynCmt')
    command('hi! link Constant Normal')
    command('hi SynKw guifg=Magenta')
    command('hi SynCmt guifg=Brown')

    local b_lua = make_buf({
      '-- lua comment',
      'local x = y',
    })
    api.nvim_win_set_buf(0, b_lua)
    command('setlocal syntax=lua')

    local b_c = make_buf({
      '/* c comment */',
      'int y = z;',
    })
    api.nvim_win_set_buf(0, b_c)
    command('setlocal syntax=c')

    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b_lua, slices = { { 0, 2 } } },
        { buf = b_c, slices = { { 0, 2 } } },
      },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber')

    -- Both Lua '--' comment/keyword/operator and C '/* */' comment/type highlight cleanly with zero cross-slice bleed
    screen:expect([[
      {2:^-- lua comment}                          |
      {1:local} x {1:=} y                             |
      {2:/* c comment */}                         |
      {1:int} y = z;                              |
      {3:~                                       }|*3
                                              |
    ]])

    -- Verify :ownsyntax on mbuf window does not corrupt or crash source syntax blocks
    command('ownsyntax vim')
    command('redraw!')
    assert_alive()
    -- Source buffers still retain their independent syntax settings
    eq('lua', api.nvim_get_option_value('syntax', { buf = b_lua }))
    eq('c', api.nvim_get_option_value('syntax', { buf = b_c }))
  end)

  it('supports coexisting mbuf-targeted and src_buf-targeted decoration providers', function()
    screen = Screen.new(30, 6)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Red }, -- SrcHl
      [2] = { background = Screen.colors.Yellow }, -- MbufHl
      [3] = { foreground = Screen.colors.Red, background = Screen.colors.Yellow }, -- Combined
      [4] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })
    command('hi SrcHl guifg=Red')
    command('hi MbufHl guibg=Yellow')

    local b1 = make_buf({ 'pad', 'alpha_src', 'beta_src' })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 1, 3 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber')

    exec_lua(function(m, src)
      _G._prov_log = { mbuf_lines = 0, src_lines = 0 }
      local ns_m = vim.api.nvim_create_namespace('coexist_mbuf')
      local ns_s = vim.api.nvim_create_namespace('coexist_src')

      vim.api.nvim_set_decoration_provider(ns_m, {
        on_win = function(_, _, buf)
          return buf == m
        end,
        on_line = function(_, _, buf, row)
          if buf == m then
            _G._prov_log.mbuf_lines = _G._prov_log.mbuf_lines + 1
            vim.api.nvim_buf_set_extmark(buf, ns_m, row, 0, {
              end_col = 5,
              hl_group = 'MbufHl',
              ephemeral = true,
            })
          end
        end,
      })

      vim.api.nvim_set_decoration_provider(ns_s, {
        on_win = function(_, _, buf)
          return buf == src
        end,
        on_line = function(_, _, buf, row)
          if buf == src then
            _G._prov_log.src_lines = _G._prov_log.src_lines + 1
            vim.api.nvim_buf_set_extmark(buf, ns_s, row, 0, {
              end_col = 3,
              hl_group = 'SrcHl',
              ephemeral = true,
            })
          end
        end,
      })
    end, mbuf, b1)

    screen:expect([[
      {3:^alp}{2:ha}_src                     |
      {3:bet}{2:a_}src                      |
      {4:~                             }|*3
                                    |
    ]])

    local log = exec_lua('return _G._prov_log')
    ok(log.mbuf_lines >= 2)
    ok(log.src_lines >= 2)
  end)

  it('projects real vim.diagnostic (get, live get_logical_pos, clamping, is_enabled, DiagnosticChanged, virtual_text, virtual_lines, current_line)', function()
    screen = Screen.new(44, 9)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Red }, -- DiagnosticVirtualTextError / DiagnosticVirtualLinesError
      [2] = { foreground = Screen.colors.Brown }, -- DiagnosticVirtualTextWarn / DiagnosticVirtualLinesWarn
      [3] = { foreground = Screen.colors.DarkBlue, background = Screen.colors.LightGrey }, -- Folded
      [4] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
    })
    command('hi DiagnosticVirtualTextError guifg=Red')
    command('hi DiagnosticVirtualLinesError guifg=Red')
    command('hi DiagnosticVirtualTextWarn guifg=Brown')
    command('hi DiagnosticVirtualLinesWarn guifg=Brown')

    local b1 = make_buf({
      'before_slice', -- row 0
      'alpha_line', -- row 1 (mbuf row 0)
      'beta_line', -- row 2 (mbuf row 1)
      'after_slice', -- row 3
    })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 1, 3 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber foldmethod=manual')

    -- Track DiagnosticChanged on mbuf
    local ns = exec_lua(function(m)
      _G._diag_changed = 0
      vim.api.nvim_create_autocmd('DiagnosticChanged', {
        buffer = m,
        callback = function()
          _G._diag_changed = _G._diag_changed + 1
        end,
      })
      return vim.api.nvim_create_namespace('mbuf_diag_test')
    end, mbuf)

    -- Set diagnostics on b1:
    -- 1. Multiline diagnostic starting before slice (row 0) and ending inside slice (row 1) -> clamped to mbuf row 0
    -- 2. Single-line error on row 2 ('beta_line') -> mbuf row 1
    exec_lua(function(nsid, src)
      vim.diagnostic.config({
        signs = false,
        underline = false,
        virtual_text = true,
        virtual_lines = false,
      })
      vim.diagnostic.set(nsid, src, {
        {
          lnum = 0,
          col = 4,
          end_lnum = 1,
          end_col = 5,
          severity = vim.diagnostic.severity.WARN,
          message = 'Clamped warn',
        },
        {
          lnum = 2,
          col = 0,
          end_lnum = 2,
          end_col = 4,
          severity = vim.diagnostic.severity.ERROR,
          message = 'Beta error',
        },
      })
    end, ns, b1)

    ok(exec_lua('return _G._diag_changed') >= 1)

    -- vim.diagnostic.get(mbuf) returns clamped & mapped mbuf coordinates
    local diags = exec_lua(function(m, nsid)
      return vim.diagnostic.get(m, { namespace = nsid })
    end, mbuf, ns)
    eq(2, #diags)
    eq(mbuf, diags[1].bufnr)
    eq(0, diags[1].lnum)
    eq(0, diags[1].col) -- clamped from start above slice
    eq(0, diags[1].end_lnum)
    eq(1, diags[2].lnum)

    -- Verify initial virtual_text renders cleanly on screen before live edit
    api.nvim_win_set_cursor(0, { 1, 0 })
    screen:expect([[
      ^alpha_line                                  |
      beta_line     {1:■ Beta error}                  |
      {4:~                                           }|*6
                                                  |
    ]])

    -- Live get_logical_pos after editing b1 above row 2: insert a line at row 1 (mbuf row 0)
    api.nvim_buf_set_lines(mbuf, 0, 0, false, { 'inserted_top' })
    local diags_after = exec_lua(function(m, nsid)
      return vim.diagnostic.get(m, { namespace = nsid })
    end, mbuf, ns)
    -- 'Beta error' moved from mbuf row 1 -> mbuf row 2 via live extmark logical pos!
    local found_beta_lnum = nil
    for _, d in ipairs(diags_after) do
      if d.message == 'Beta error' then
        found_beta_lnum = d.lnum
      end
    end
    eq(2, found_beta_lnum)

    screen:expect([[
      inserted_top                                |
      ^alpha_line                                  |
      beta_line     {1:■ Beta error}                  |
      {4:~                                           }|*5
                                                  |
    ]])

    -- Remove inserted line and verify virtual_text returns to row 1
    api.nvim_buf_set_lines(mbuf, 0, 1, false, {})
    api.nvim_win_set_cursor(0, { 1, 0 })
    screen:expect([[
      ^alpha_line                                  |
      beta_line     {1:■ Beta error}                  |
      {4:~                                           }|*6
                                                  |
    ]])

    -- Test virtual_lines = { current_line = true } with CursorMoved + CursorHold forwarding!
    command('set updatetime=20')
    exec_lua(function(nsid, src)
      vim.diagnostic.config({
        virtual_text = false,
        virtual_lines = { current_line = true },
      })
      vim.diagnostic.show(nsid, src)
    end, ns, b1)

    -- Cursor on row 0 ('alpha_line'): clamped row-0 warning shows below line 1, while row-1 Beta error is hidden!
    screen:expect([[
      ^alpha_line                                  |
          {2:└──── Clamped warn}                      |
      beta_line                                   |
      {4:~                                           }|*5
                                                  |
    ]])

    -- Move cursor to row 1 ('beta_line') -> CursorMoved hides Clamped warn and CursorHold shows Beta error BELOW line 2!
    feed('j')
    screen:expect([[
      alpha_line                                  |
      ^beta_line                                   |
      {1:└──── Beta error}                            |
      {4:~                                           }|*5
                                                  |
    ]])

    -- Disable diagnostics on source or mbuf and verify vim.diagnostic.get(..., { enabled = ... }) respects is_enabled
    local en_res = exec_lua(function(m, src, nsid)
      vim.diagnostic.enable(false, { bufnr = src, ns_id = nsid })
      local en_when_src_off = #vim.diagnostic.get(m, { namespace = nsid, enabled = true })
      local dis_when_src_off = #vim.diagnostic.get(m, { namespace = nsid, enabled = false })
      vim.diagnostic.enable(true, { bufnr = src, ns_id = nsid })

      vim.diagnostic.enable(false, { bufnr = m, ns_id = nsid })
      local en_when_mbuf_off = #vim.diagnostic.get(m, { namespace = nsid, enabled = true })
      vim.diagnostic.enable(true, { bufnr = m, ns_id = nsid })
      local en_restored = #vim.diagnostic.get(m, { namespace = nsid, enabled = true })
      return {
        en_when_src_off = en_when_src_off,
        dis_when_src_off = dis_when_src_off,
        en_when_mbuf_off = en_when_mbuf_off,
        en_restored = en_restored,
      }
    end, mbuf, b1, ns)
    eq({
      en_when_src_off = 0,
      dis_when_src_off = 2,
      en_when_mbuf_off = 0,
      en_restored = 2,
    }, en_res)
  end)

  it('routes real vim.lsp params, get_clients, buf_request_all, hover/ctx_is_valid, and rename through mbuf', function()
    local b1, p1 = make_file_buf({ 'pad0', 'local foo = 1', 'return foo' }, '.lua')
    local b2, p2 = make_file_buf({ 'local bar = 2' }, '.lua')
    local mbuf = api.nvim_create_mbuf({
      groups = {
        { buf = b1, slices = { { 1, 3 } } }, -- mbuf rows 0..1 -> b1 rows 1..2
        { buf = b2, slices = { { 0, 1 } } }, -- mbuf row 2 -> b2 row 0
      },
    })
    api.nvim_win_set_buf(0, mbuf)

    local res = exec_lua(function(m, s1, s2, path1, path2)
      local uri1 = vim.uri_from_fname(path1)
      local uri2 = vim.uri_from_fname(path2)

      -- 1. make_position_params & make_range_params on b1 (mbuf line 1 col 6 -> b1 row 1 col 6)
      vim.api.nvim_win_set_cursor(0, { 1, 6 })
      local pos_p1 = vim.lsp.util.make_position_params(0, 'utf-16')
      local rng_p1 = vim.lsp.util.make_range_params(0, 'utf-16')

      -- On b2 (mbuf line 3 col 6 -> b2 row 0 col 6)
      vim.api.nvim_win_set_cursor(0, { 3, 6 })
      local pos_p2 = vim.lsp.util.make_position_params(0, 'utf-16')

      -- 2. make_given_range_params within slice & cross-slice clamping
      local gr_same = vim.lsp.util.make_given_range_params({ 1, 0 }, { 2, 6 }, m, 'utf-16')
      local gr_cross = vim.lsp.util.make_given_range_params({ 1, 0 }, { 3, 5 }, m, 'utf-16')

      -- 3. Start an in-process mock LSP server attached to s1 (NOT mbuf!)
      local received = {}
      local client_id = vim.lsp.start({
        name = 'mock_mbuf_lsp',
        cmd = function(dispatchers)
          local closing = false
          return {
            request = function(method, params, callback)
              table.insert(received, { method = method, params = params })
              if method == 'initialize' then
                callback(nil, {
                  capabilities = {
                    hoverProvider = true,
                    renameProvider = true,
                  },
                })
              elseif method == 'textDocument/hover' then
                callback(nil, {
                  contents = { kind = 'markdown', value = 'HOVER_FOO_DOC' },
                })
              elseif method == 'textDocument/rename' then
                callback(nil, {
                  changes = {
                    [uri1] = {
                      {
                        range = {
                          start = { line = 1, character = 6 },
                          ['end'] = { line = 1, character = 9 },
                        },
                        newText = 'baz',
                      },
                      {
                        range = {
                          start = { line = 2, character = 7 },
                          ['end'] = { line = 2, character = 10 },
                        },
                        newText = 'baz',
                      },
                    },
                  },
                })
              else
                callback(nil, nil)
              end
              return true, 1
            end,
            notify = function() end,
            is_closing = function()
              return closing
            end,
            terminate = function()
              closing = true
              dispatchers.on_exit(0, 0)
            end,
          }
        end,
      }, { bufnr = s1 })

      vim.wait(2000, function()
        local c = vim.lsp.get_client_by_id(client_id)
        return c ~= nil and c.initialized
      end)

      -- Cursor back on s1 slice in mbuf (row 1, col 6 -> 'foo')
      vim.api.nvim_win_set_cursor(0, { 1, 6 })

      -- get_clients({ bufnr = m }) resolves mbuf -> s1!
      local clients_on_s1 = vim.lsp.get_clients({ bufnr = m })
      -- Cursor on s2 slice (no client attached to s2)
      vim.api.nvim_win_set_cursor(0, { 3, 6 })
      local clients_on_s2 = vim.lsp.get_clients({ bufnr = m })

      -- Back on s1 slice: test buf_request_all, hover (ctx_is_valid), and rename
      vim.api.nvim_win_set_cursor(0, { 1, 6 })
      local req_all_done = false
      local req_all_res = nil
      vim.lsp.buf_request_all(
        m,
        'textDocument/hover',
        vim.lsp.util.make_position_params(0, 'utf-16'),
        function(results)
          req_all_res = results[client_id] and results[client_id].result
          req_all_done = true
        end
      )
      vim.wait(2000, function()
        return req_all_done
      end)

      -- vim.lsp.buf.hover exercises ctx_is_valid() on mbuf and opens a floating window
      local wins_before = #vim.api.nvim_list_wins()
      vim.lsp.buf.hover()
      vim.wait(2000, function()
        return #vim.api.nvim_list_wins() > wins_before
      end)
      local hover_opened = #vim.api.nvim_list_wins() > wins_before
      -- Close hover float
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= '' then
          vim.api.nvim_win_close(w, true)
        end
      end

      -- vim.lsp.buf.rename renames 'foo' -> 'baz' in s1 via mbuf!
      vim.lsp.buf.rename('baz')
      vim.wait(2000, function()
        return vim.api.nvim_buf_get_lines(s1, 1, 2, false)[1] == 'local baz = 1'
      end)

      local s1_lines = vim.api.nvim_buf_get_lines(s1, 0, -1, false)
      local mbuf_lines = vim.api.nvim_buf_get_lines(m, 0, -1, false)
      vim.lsp.stop_client(client_id, true)

      return {
        uri1 = uri1,
        uri2 = uri2,
        pos_p1 = pos_p1,
        rng_p1 = rng_p1,
        pos_p2 = pos_p2,
        gr_same = gr_same,
        gr_cross = gr_cross,
        n_clients_s1 = #clients_on_s1,
        n_clients_s2 = #clients_on_s2,
        req_all_val = req_all_res and req_all_res.contents.value,
        hover_opened = hover_opened,
        s1_lines = s1_lines,
        mbuf_lines = mbuf_lines,
      }
    end, mbuf, b1, b2, p1, p2)

    eq(res.uri1, res.pos_p1.textDocument.uri)
    eq({ line = 1, character = 6 }, res.pos_p1.position)
    eq(res.uri1, res.rng_p1.textDocument.uri)
    eq({ line = 1, character = 6 }, res.rng_p1.range.start)
    eq(res.uri2, res.pos_p2.textDocument.uri)
    eq({ line = 0, character = 6 }, res.pos_p2.position)

    -- Within-slice range maps to b1 rows 1..2
    eq(res.uri1, res.gr_same.textDocument.uri)
    eq(1, res.gr_same.range.start.line)
    eq(2, res.gr_same.range['end'].line)
    -- Cross-slice range clamps end to end of slice 1 (b1 row 2)
    eq(res.uri1, res.gr_cross.textDocument.uri)
    eq(1, res.gr_cross.range.start.line)
    eq(2, res.gr_cross.range['end'].line)

    eq(1, res.n_clients_s1)
    eq(0, res.n_clients_s2)
    eq('HOVER_FOO_DOC', res.req_all_val)
    eq(true, res.hover_opened)
    eq({ 'pad0', 'local baz = 1', 'return baz' }, res.s1_lines)
    eq({ 'local baz = 1', 'return baz', 'local bar = 2' }, res.mbuf_lines)
  end)

  it('handles multibyte/UTF-8 editing, wrapping, extmarks, and nvim_buf_map_pos', function()
    screen = Screen.new(16, 6)
    screen:set_default_attr_ids({
      [1] = { foreground = Screen.colors.Red },
      [2] = { bold = true, foreground = Screen.colors.Blue },
    })
    command('hi MbHl guifg=Red')

    -- Wide CJK + emoji + combining accent (e + U+0301)
    local b1 = make_buf({ 'pad', '日本語テスト🎉e\xcc\x81abc' })
    local mbuf = api.nvim_create_mbuf({
      groups = { { buf = b1, slices = { { 1, 2 } } } },
    })
    api.nvim_win_set_buf(0, mbuf)
    command('set nonumber wrap')

    local ns = api.nvim_create_namespace('utf8_test')
    -- Highlight '🎉' (starts after 6 CJK chars = 18 bytes, length 4 bytes)
    api.nvim_buf_set_extmark(b1, ns, 1, 18, {
      end_col = 22,
      hl_group = 'MbHl',
    })

    -- 6 CJK chars (12 cells) + 🎉 (2 cells) + é (1 cell) + a (1 cell) = 16 cells on row 1, 'bc' wraps to row 2
    screen:expect([[
      ^日本語テスト{1:🎉}éa|
      bc              |
      {2:~               }|*3
                      |
    ]])

    -- nvim_buf_map_pos preserves UTF-8 byte column accurately
    eq({
      buf = b1,
      row = 1,
      col = 18,
      is_virtual = false,
      group_idx = 0,
      slice_idx = 0,
    }, api.nvim_buf_map_pos(mbuf, { 0, 18 }, {}))

    -- nvim_buf_set_text replaces 'テスト' (bytes 9..18) with '漢字' and updates b1 + extmark byte col
    api.nvim_buf_set_text(mbuf, 0, 9, 0, 18, { '漢字' })
    eq('日本語漢字🎉e\xcc\x81abc', api.nvim_buf_get_lines(b1, 1, 2, false)[1])
    eq({ 1, 15 }, api.nvim_buf_get_extmark_by_id(b1, ns, 1, {}))

    -- Multibyte `r` replacement on CJK char forwards cleanly to b1
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed('ré')
    eq('é本語漢字🎉e\xcc\x81abc', api.nvim_buf_get_lines(b1, 1, 2, false)[1])
  end)
end)
