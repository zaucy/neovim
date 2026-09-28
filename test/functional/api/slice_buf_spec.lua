local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local clear = n.clear
local eq = t.eq
local ok = t.ok
local api = n.api
local fn = n.fn
local command = n.command
local feed = n.feed
local exec_lua = n.exec_lua
local pcall_err = t.pcall_err

describe('multibuffer (mbuf) grouped slices', function()
  before_each(clear)

  it('sets and gets mbuf groups correctly', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3', 'A4', 'A5' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2', 'B3' })

    local mbuf = api.nvim_create_buf(false, true)
    local res = api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 2, 4 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(2, #groups)
    eq(b1, groups[1].buf)
    eq(1, groups[1].group_slice_start)
    eq(3, groups[1].group_slice_end)
    eq(1, #groups[1].slices)
    eq(2, groups[1].slices[1].src_start)
    eq(4, groups[1].slices[1].src_end)
    eq(1, groups[1].slices[1].slice_start)
    eq(3, groups[1].slices[1].slice_end)

    eq(b2, groups[2].buf)
    eq(4, groups[2].group_slice_start)
    eq(5, groups[2].group_slice_end)
    eq(1, #groups[2].slices)
    eq(1, groups[2].slices[1].src_start)
    eq(2, groups[2].slices[1].src_end)
    eq(4, groups[2].slices[1].slice_start)
    eq(5, groups[2].slices[1].slice_end)

    -- Clearing mbuf
    api.nvim_buf_set_mbuf(mbuf, {})
    eq({}, api.nvim_buf_get_mbuf(mbuf))
    eq(1, api.nvim_buf_line_count(mbuf))
    eq('', api.nvim_get_option_value('buftype', { buf = mbuf }))

    -- Clearing mbuf on a non-slice buffer does not alter its line count or contents
    api.nvim_buf_set_mbuf(b1, {})
    eq(5, api.nvim_buf_line_count(b1))
    eq({ 'A1', 'A2', 'A3', 'A4', 'A5' }, api.nvim_buf_get_lines(b1, 0, -1, false))
  end)

  it('validates mbuf group parameters and rejects invalid input', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3' })
    local mbuf = api.nvim_create_buf(false, true)

    -- Self-slicing rejected
    eq(
      'Cannot use buffer as its own slice',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, {
        { buf = mbuf, slices = { { 1, 2 } } },
      })
    )

    -- Missing buf
    eq(
      "Group dictionary missing 'buf'",
      pcall_err(api.nvim_buf_set_mbuf, mbuf, {
        { slices = { { 1, 2 } } },
      })
    )

    -- Missing slices
    eq(
      "Group dictionary missing 'slices'",
      pcall_err(api.nvim_buf_set_mbuf, mbuf, {
        { buf = b1 },
      })
    )

    -- Out of bounds slice
    eq(
      'Slice line range out of bounds',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, {
        { buf = b1, slices = { { 1, 10 } } },
      })
    )

    -- start_line > end_line
    eq(
      'Slice line range out of bounds',
      pcall_err(api.nvim_buf_set_mbuf, mbuf, {
        { buf = b1, slices = { { 3, 2 } } },
      })
    )

    -- When validation fails on a buffer with existing slices, existing slices are preserved
    local mbuf2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf2, {
      { buf = b1, slices = { { 1, 2 } } },
    })
    eq(1, #api.nvim_buf_get_mbuf(mbuf2))
    eq(
      "Group dictionary missing 'buf'",
      pcall_err(api.nvim_buf_set_mbuf, mbuf2, {
        { slices = { { 1, 2 } } },
      })
    )
    eq(1, #api.nvim_buf_get_mbuf(mbuf2))
    eq({ 'A1', 'A2' }, api.nvim_buf_get_lines(mbuf2, 0, -1, false))
  end)

  it('auto-sorts and merges overlapping and contiguous intervals', function()
    local b = api.nvim_create_buf(false, true)
    local lines = {}
    for i = 1, 50 do
      table.insert(lines, 'Line ' .. i)
    end
    api.nvim_buf_set_lines(b, 0, -1, false, lines)

    local mbuf = api.nvim_create_buf(false, true)
    -- Scrambled: [30..40], [10..20], [15..25]
    -- [10..20] and [15..25] overlap -> merge into [10..25] (16 lines)
    -- [30..40] is disjoint (11 lines)
    -- Total lines = 16 + 11 = 27 lines
    local res = api.nvim_buf_set_mbuf(mbuf, {
      {
        buf = b,
        slices = {
          { 30, 40 },
          { 10, 20 },
          { 15, 25 },
        },
      },
    })
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups)
    local g = groups[1]
    eq(2, #g.slices)

    -- First canonical interval: 10..25 (lines 1..16 in mbuf)
    eq(10, g.slices[1].src_start)
    eq(25, g.slices[1].src_end)
    eq(1, g.slices[1].slice_start)
    eq(16, g.slices[1].slice_end)

    -- Second canonical interval: 30..40 (lines 17..27 in mbuf)
    eq(30, g.slices[2].src_start)
    eq(40, g.slices[2].src_end)
    eq(17, g.slices[2].slice_start)
    eq(27, g.slices[2].slice_end)

    eq(27, api.nvim_buf_line_count(mbuf))
    eq('Line 10', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
    eq('Line 25', api.nvim_buf_get_lines(mbuf, 15, 16, false)[1])
    eq('Line 30', api.nvim_buf_get_lines(mbuf, 16, 17, false)[1])
    eq('Line 40', api.nvim_buf_get_lines(mbuf, 26, 27, false)[1])

    -- Check divider extmark: placed above line 17 (0-indexed: line 16)
    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    local found_divider = false
    for _, mark in ipairs(marks) do
      local row = mark[2]
      local details = mark[4]
      if row == 16 and details.virt_lines then
        for _, vl in ipairs(details.virt_lines) do
          for _, chunk in ipairs(vl) do
            if chunk[1]:find('─') then
              found_divider = true
            end
          end
        end
      end
    end
    eq(true, found_divider)
  end)

  it('evaluates default mbufheader with Title highlight', function()
    local f = fn.tempname() .. '.lua'
    fn.writefile({ 'print("hello")', 'print("world")' }, f)
    local b = fn.bufadd(f)
    fn.bufload(b)

    local mbuf = api.nvim_create_mbuf({
      { buf = b, slices = { { 1, 2 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    ok(#marks >= 1)

    local header_mark = marks[1]
    eq(0, header_mark[2]) -- attached to line 0 (1-indexed line 1)
    local details = header_mark[4]
    ok(details.virt_lines ~= nil)

    local header_text = ''
    local has_title_hl = false
    for _, vl in ipairs(details.virt_lines) do
      for _, chunk in ipairs(vl) do
        header_text = header_text .. chunk[1]
        if chunk[2] == 'Title' then
          has_title_hl = true
        end
      end
    end

    -- Filename should appear in header text and have Title highlight
    ok(header_text:find(fn.fnamemodify(f, ':t')) ~= nil)
    eq(true, has_title_hl)

    os.remove(f)
  end)

  it('supports custom mbufheader string and updates on buffer modification', function()
    local f = fn.tempname() .. '.txt'
    fn.writefile({ 'Row 1', 'Row 2' }, f)
    local b = fn.bufadd(f)
    fn.bufload(b)

    local mbuf = api.nvim_create_mbuf({
      { buf = b, slices = { { 1, 2 } } },
    }, {
      header = '=== %t %m===',
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local function get_header_str()
      local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
      local text = ''
      for _, vl in ipairs(marks[1][4].virt_lines) do
        for _, chunk in ipairs(vl) do
          text = text .. chunk[1]
        end
      end
      return text
    end

    local basename = fn.fnamemodify(f, ':t')
    eq('=== ' .. basename .. ' ===', get_header_str())

    -- Modifying line 1 in mbuf marks buffer modified and header updates to include [+]
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'Row 1 MODIFIED' })
    eq('=== ' .. basename .. ' [+]===', get_header_str())

    -- Setting option vim.bo[mbuf].mbufheader updates header dynamically
    exec_lua('vim.bo[...].mbufheader = "### %t ###"', mbuf)
    eq('### ' .. basename .. ' ###', get_header_str())

    os.remove(f)
  end)

  it('supports dynamic Lua statusline expression in mbufheader', function()
    local b = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b, 0, -1, false, { 'First', 'Second' })

    exec_lua([[
      _G.my_test_hdr = function()
        return "DYNAMIC_HEADER_123"
      end
    ]])

    local mbuf = api.nvim_create_mbuf({
      { buf = b, slices = { { 1, 2 } } },
    }, {
      header = '%{%v:lua.my_test_hdr()%}',
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    local header_text = ''
    for _, vl in ipairs(marks[1][4].virt_lines) do
      for _, chunk in ipairs(vl) do
        header_text = header_text .. chunk[1]
      end
    end

    eq('DYNAMIC_HEADER_123', header_text)
  end)

  it('supports group-specific custom header override', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, header = 'HDR_ONE', slices = { { 1, 2 } } },
      { buf = b2, header = 'HDR_TWO', slices = { { 1, 2 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    eq(2, #marks)

    local function extract_text(mark)
      local s = ''
      for _, vl in ipairs(mark[4].virt_lines) do
        for _, chunk in ipairs(vl) do
          s = s .. chunk[1]
        end
      end
      return s
    end

    eq('HDR_ONE', extract_text(marks[1]))
    eq('HDR_TWO', extract_text(marks[2]))
  end)

  it('delegates line reads without text duplication', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Line A1', 'Line A2', 'Line A3', 'Line A4' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'Line B1', 'Line B2', 'Line B3' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 2, 3 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    eq(4, api.nvim_buf_line_count(mbuf))
    eq({ 'Line A2', 'Line A3', 'Line B1', 'Line B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({ 'Line A3', 'Line B1' }, api.nvim_buf_get_lines(mbuf, 1, 3, false))
  end)

  it('translates mbuf positions to source buffer positions (nvim_buf_get_source_pos)', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'First', 'Second', 'Third' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'Foo', 'Bar', 'Baz' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 2, 3 } } }, -- slice lines 1..2 (b1 lines 2..3)
      { buf = b2, slices = { { 1, 2 } } }, -- slice lines 3..4 (b2 lines 1..2)
    })

    -- Row 1 in mbuf -> b1 row 2
    eq({ buf = b1, row = 2, col = 3 }, api.nvim_buf_get_source_pos(mbuf, { 1, 3 }))
    -- Row 2 in mbuf -> b1 row 3
    eq({ buf = b1, row = 3, col = 0 }, api.nvim_buf_get_source_pos(mbuf, { 2, 0 }))
    -- Row 3 in mbuf -> b2 row 1
    eq({ buf = b2, row = 1, col = 2 }, api.nvim_buf_get_source_pos(mbuf, { 3, 2 }))
    -- Row 4 in mbuf -> b2 row 2
    eq({ buf = b2, row = 2, col = 1 }, api.nvim_buf_get_source_pos(mbuf, { 4, 1 }))
  end)

  it('delegates in-place mutations directly to source buffer', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3', 'A4' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2', 'B3' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 2, 3 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    -- Mutate slice line 1 (A2 in b1)
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'A2_MODIFIED' })
    eq({ 'A1', 'A2_MODIFIED', 'A3', 'A4' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'A2_MODIFIED', 'A3', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Mutate slice line 3 (B1 in b2) via normal mode command
    api.nvim_set_current_buf(mbuf)
    api.nvim_win_set_cursor(0, { 3, 0 })
    feed('ccB1_NORMAL<Esc>')
    eq({ 'B1_NORMAL', 'B2', 'B3' }, api.nvim_buf_get_lines(b2, 0, -1, false))
    eq({ 'A2_MODIFIED', 'A3', 'B1_NORMAL', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('renders source buffer line numbers in gutter and statuscolumn', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3', 'A4', 'A5' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B10', 'B11', 'B12' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 3, 5 } } }, -- source lines 3..5 (slice 1..3)
      { buf = b2, slices = { { 2, 3 } } }, -- source lines 2..3 (slice 4..5)
    })
    api.nvim_set_current_buf(mbuf)

    -- Statuscolumn v:lnum evaluation
    command('set statuscolumn=%{v:lnum}')
    command('redraw')

    local screen_rows = {}
    for r = 1, 8 do
      local line_str = ''
      for c = 1, 10 do
        line_str = line_str .. fn.screenstring(r, c)
      end
      table.insert(screen_rows, line_str)
    end

    -- Gutter displays original source lines (ignoring virtual text header lines)
    local row_text = table.concat(screen_rows, '\n')
    ok(row_text:find('3A3') ~= nil)
    ok(row_text:find('4A4') ~= nil)
    ok(row_text:find('5A5') ~= nil)
    ok(row_text:find('2B11') ~= nil)
    ok(row_text:find('3B12') ~= nil)
  end)

  it('prevents cross-slice operations at boundaries', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2', 'B3' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } }, -- slice 1..2
      { buf = b2, slices = { { 1, 2 } } }, -- slice 3..4
    })
    api.nvim_set_current_buf(mbuf)

    -- Cursor on line 2 (end of slice 1), joining line 2 and line 3 (slice 2)
    api.nvim_win_set_cursor(0, { 2, 0 })
    local err = pcall_err(command, 'normal! J')
    ok(err:find('Cannot join across slice boundaries') ~= nil)
    -- Lines unchanged
    eq({ 'A1', 'A2', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Multiline delete crossing boundary
    api.nvim_win_set_cursor(0, { 2, 0 })
    err = pcall_err(command, 'normal! 2dd')
    ok(err:find('Cannot operate across slice boundaries') ~= nil)
    -- Lines unchanged
    eq({ 'A1', 'A2', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Join within slice succeeds
    api.nvim_win_set_cursor(0, { 1, 0 })
    command('normal! J')
    eq({ 'A1 A2', 'B1', 'B2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({ 'A1 A2', 'A3' }, api.nvim_buf_get_lines(b1, 0, -1, false))
  end)

  it('batch writes all modified source buffers on :w', function()
    local f1 = fn.tempname()
    local f2 = fn.tempname()
    fn.writefile({ 'Line1', 'Line2', 'Line3' }, f1)
    fn.writefile({ 'LineA', 'LineB', 'LineC' }, f2)

    local b1 = fn.bufadd(f1)
    local b2 = fn.bufadd(f2)
    fn.bufload(b1)
    fn.bufload(b2)

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 2, 3 } } },
    })
    api.nvim_set_current_buf(mbuf)

    -- Modify both slices
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'Line1_EDITED' })
    api.nvim_buf_set_lines(mbuf, 2, 3, false, { 'LineB_EDITED' })

    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = b2 }))

    -- Save in mbuf
    command('write')

    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(false, api.nvim_get_option_value('modified', { buf = b2 }))

    -- Files on disk should have updated contents
    eq({ 'Line1_EDITED', 'Line2', 'Line3' }, fn.readfile(f1))
    eq({ 'LineA', 'LineB_EDITED', 'LineC' }, fn.readfile(f2))

    os.remove(f1)
    os.remove(f2)
  end)

  it('adjusts subsequent slices from the same buffer when inserting or deleting lines', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7' })

    local mbuf = api.nvim_create_buf(false, true)
    -- Group with disjoint slices: lines 1..2 and lines 5..6
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 }, { 5, 6 } } },
    })

    eq({ 'L1', 'L2', 'L5', 'L6' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Delete line 1 (L1) from slice 1
    api.nvim_set_current_buf(mbuf)
    api.nvim_win_set_cursor(0, { 1, 0 })
    command('normal! dd')

    -- In b1, L1 is gone, so L5 was originally at 5, now at 4!
    -- Slice 2 should have adjusted its src_start and src_end from 5..6 to 4..5
    eq({ 'L2', 'L3', 'L4', 'L5', 'L6', 'L7' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'L2', 'L5', 'L6' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, groups[1].slices[1].src_start)
    eq(1, groups[1].slices[1].src_end)
    eq(4, groups[1].slices[2].src_start)
    eq(5, groups[1].slices[2].src_end)
  end)

  it('safely handles source buffer wipeout without crashing', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    -- Wipeout b1
    command('bwipeout! ' .. b1)

    -- Reading lines should safely return empty lines for the wiped buffer and B1, B2 for the intact buffer
    local lines = api.nvim_buf_get_lines(mbuf, 0, -1, false)
    eq('', lines[1])
    eq('', lines[2])
    eq('B1', lines[3])
    eq('B2', lines[4])
  end)

  it('handles 1-line slices', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'OnlyLine' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 1 } } },
    })

    eq(1, api.nvim_buf_line_count(mbuf))
    eq({ 'OnlyLine' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Mutate the single line
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'ChangedLine' })
    eq({ 'ChangedLine' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'ChangedLine' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('writes slice contents to another file with :w <filename>', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Line 1', 'Line 2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'Line 3', 'Line 4' })
    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })
    api.nvim_set_current_buf(mbuf)

    local outfile = fn.tempname()
    command('write ' .. outfile)
    eq({ 'Line 1', 'Line 2', 'Line 3', 'Line 4' }, fn.readfile(outfile))
    os.remove(outfile)
  end)

  it('renders relative line numbers correctly across slice boundaries', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3', 'A4', 'A5' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B100', 'B101', 'B102' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 4, 5 } } },
      { buf = b2, slices = { { 2, 3 } } },
    })
    api.nvim_set_current_buf(mbuf)

    api.nvim_win_set_cursor(0, { 2, 0 })
    command('set number relativenumber')
    command('redraw')

    local screen_rows = {}
    for r = 1, 8 do
      local line_str = ''
      for c = 1, 10 do
        line_str = line_str .. fn.screenstring(r, c)
      end
      table.insert(screen_rows, line_str)
    end
    local combined = table.concat(screen_rows, '\n')
    ok(combined:find('1') ~= nil)
    ok(combined:find('5') ~= nil)
    ok(combined:find('2') ~= nil)
  end)

  it('rejects nested multibuffers as slice sources', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2' })
    local mbuf1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf1, {
      { buf = b1, slices = { { 1, 2 } } },
    })

    local mbuf2 = api.nvim_create_buf(false, true)
    eq(
      'Cannot use a slice buffer as a slice source',
      pcall_err(api.nvim_buf_set_mbuf, mbuf2, {
        { buf = mbuf1, slices = { { 1, 2 } } },
      })
    )
  end)

  it('prevents boundary-crossing modifications via API', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    eq(
      'Cannot operate across slice boundaries',
      pcall_err(api.nvim_buf_set_lines, mbuf, 0, 3, false, { 'X' })
    )

    eq(
      'Cannot operate across slice boundaries',
      pcall_err(api.nvim_buf_set_text, mbuf, 1, 0, 2, 1, { 'X' })
    )
  end)

  it('validates positions strictly in nvim_buf_get_source_pos', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
    })

    eq(
      'Row index out of bounds',
      pcall_err(api.nvim_buf_get_source_pos, mbuf, { 0, 0 })
    )

    eq(
      'Row index out of bounds',
      pcall_err(api.nvim_buf_get_source_pos, mbuf, { 999, 0 })
    )

    eq(
      'Column index out of bounds',
      pcall_err(api.nvim_buf_get_source_pos, mbuf, { 1, -1 })
    )

    -- Row bounds validation applies to regular buffers as well
    eq(
      'Row index out of bounds',
      pcall_err(api.nvim_buf_get_source_pos, b1, { 999, 0 })
    )
  end)

  it('handles source buffer deletion (:bdelete) safely without crashing', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    command('bdelete! ' .. b1)

    local lines = api.nvim_buf_get_lines(mbuf, 0, -1, false)
    eq('', lines[1])
    eq('', lines[2])
    eq('B1', lines[3])
    eq('B2', lines[4])
  end)

  it('locks buftype to mbuf for slice buffers and rejects manual modification', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Line 1', 'Line 2' })
    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
    })
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq('mbuf', exec_lua('return vim.bo[...].buftype', mbuf))

    local err = pcall_err(command, 'setlocal buftype=mbuf')
    ok(err:find('E474: Invalid argument') ~= nil)

    -- Setting buftype=mbuf on normal buffer via vim.bo or nvim_set_option_value is rejected
    err = pcall_err(exec_lua, 'vim.bo[...].buftype = "mbuf"', b1)
    ok(err:find('E474: Invalid argument') ~= nil)
    err = pcall_err(api.nvim_set_option_value, 'buftype', 'mbuf', { buf = b1 })
    ok(err:find('E474: Invalid argument') ~= nil)

    api.nvim_set_current_buf(mbuf)
    err = pcall_err(command, 'setlocal buftype=nofile')
    ok(err:find('E474: Invalid argument') ~= nil)

    err = pcall_err(command, 'setlocal buftype=')
    ok(err:find('E474: Invalid argument') ~= nil)

    -- Changing buftype on mbuf via vim.bo or nvim_set_option_value is rejected
    err = pcall_err(exec_lua, 'vim.bo[...].buftype = "nofile"', mbuf)
    ok(err:find('E474: Invalid argument') ~= nil)
    err = pcall_err(api.nvim_set_option_value, 'buftype', 'nofile', { buf = mbuf })
    ok(err:find('E474: Invalid argument') ~= nil)

    -- Clearing slices resets buftype back to ''
    api.nvim_buf_set_mbuf(mbuf, {})
    eq('', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq('', exec_lua('return vim.bo[...].buftype', mbuf))

    -- After clearing slices, changing buftype is allowed again
    command('setlocal buftype=nofile')
    eq('nofile', api.nvim_get_option_value('buftype', { buf = mbuf }))
  end)

  it('creates multibuffer using nvim_create_mbuf constructor API', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Row 1', 'Row 2', 'Row 3' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 3 } } },
    }, {
      header = '=== %f ===',
    })
    ok(mbuf > 0)
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq('mbuf', exec_lua('return vim.bo[...].buftype', mbuf))
    eq('=== %f ===', api.nvim_get_option_value('mbufheader', { buf = mbuf }))
    eq(2, api.nvim_buf_line_count(mbuf))
    eq({ 'Row 2', 'Row 3' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Rejects empty slices in constructor and wipes temporary buffer
    local bufs_before = api.nvim_list_bufs()
    local err = pcall_err(api.nvim_create_mbuf, {})
    eq('Cannot create multibuffer without groups', err)
    eq(bufs_before, api.nvim_list_bufs())

    -- Rejects invalid slices in constructor and wipes temporary buffer
    bufs_before = api.nvim_list_bufs()
    err = pcall_err(api.nvim_create_mbuf, {
      { buf = b1, slices = { { 1, 100 } } },
    })
    eq('Slice line range out of bounds', err)
    eq(bufs_before, api.nvim_list_bufs())
  end)

  it('rejects calling nvim_buf_set_mbuf on a loaded file buffer', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A', 'B' })

    local f = fn.tempname()
    fn.writefile({ 'file content' }, f)
    local fbuf = fn.bufadd(f)
    fn.bufload(fbuf)

    local err = pcall_err(api.nvim_buf_set_mbuf, fbuf, {
      { buf = b1, slices = { { 1, 2 } } },
    })
    eq('Cannot turn loaded file buffer into a slice buffer', err)

    -- Empty slices on a loaded file buffer is also rejected
    err = pcall_err(api.nvim_buf_set_mbuf, fbuf, {})
    eq('Cannot turn loaded file buffer into a slice buffer', err)

    -- Unloaded file buffer is also rejected
    local unf = fn.tempname()
    local unfbuf = fn.bufadd(unf)
    err = pcall_err(api.nvim_buf_set_mbuf, unfbuf, {
      { buf = b1, slices = { { 1, 2 } } },
    })
    eq('Cannot turn loaded file buffer into a slice buffer', err)

    os.remove(f)
  end)

  it('calculates gutter width correctly for large source line numbers', function()
    local b = api.nvim_create_buf(false, true)
    local lines = {}
    for i = 1, 10005 do
      table.insert(lines, 'L' .. i)
    end
    api.nvim_buf_set_lines(b, 0, -1, false, lines)

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b, slices = { { 9999, 10002 } } },
    })
    api.nvim_set_current_buf(mbuf)
    command('set number norelativenumber')
    command('redraw')

    local screen_rows = {}
    for r = 1, 6 do
      local line_str = ''
      for c = 1, 12 do
        line_str = line_str .. fn.screenstring(r, c)
      end
      table.insert(screen_rows, line_str)
    end
    local combined = table.concat(screen_rows, '\n')
    -- Should render 5-digit number without truncation
    ok(combined:find('10000 L10000') ~= nil)
  end)

  it('supports explicitly empty header string to omit group header while preserving dividers', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { '1', '2', '3', '4', '5' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'A', 'B' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, header = '', slices = { { 1, 2 }, { 4, 5 } } },
      { buf = b2, header = 'HDR2', slices = { { 1, 2 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    -- Exactly 2 marks: the divider inside group 1 and the header for group 2
    eq(2, #marks)

    local divider_mark = marks[1]
    eq(2, divider_mark[2]) -- above line 3 (index 2)
    local div_text = divider_mark[4].virt_lines[1][1][1]
    ok(div_text:find('─') ~= nil)

    local hdr2_mark = marks[2]
    eq(4, hdr2_mark[2]) -- above line 5 (index 4)
    local hdr2_text = hdr2_mark[4].virt_lines[1][1][1]
    ok(hdr2_text:find('HDR2') ~= nil)
  end)

  it('respects global vs local mbufheader scoping', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'L3', 'L4' })

    local mbuf_local = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
    }, {
      header = 'LOCAL_HDR',
    })

    local mbuf_global = api.nvim_create_mbuf({
      { buf = b2, slices = { { 1, 2 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local function get_first_header(buf)
      local marks = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
      return marks[1][4].virt_lines[1][1][1]
    end

    eq('LOCAL_HDR', get_first_header(mbuf_local))

    -- Set global mbufheader
    command('setglobal mbufheader=NEW_GLOBAL')

    -- mbuf_local preserves its local header, while mbuf_global updates
    eq('LOCAL_HDR', get_first_header(mbuf_local))
    eq('NEW_GLOBAL', get_first_header(mbuf_global))

    -- Resetting global option back to default
    command('setglobal mbufheader<')
  end)

  it('supports custom mbufseparator string and updates live on option change', function()
    local b = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b, 0, -1, false, {
      'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7', 'L8',
    })

    local mbuf = api.nvim_create_mbuf({
      { buf = b, slices = { { 1, 2 }, { 5, 6 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    eq(2, #marks)
    local div_chunk = marks[2][4].virt_lines[1][1]
    ok(div_chunk[1]:find('─') ~= nil)
    eq('NonText', div_chunk[2])

    -- Update mbufseparator locally
    api.nvim_set_option_value('mbufseparator', '%#Comment#┄┄┄%*', { buf = mbuf })
    marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    eq(2, #marks)
    div_chunk = marks[2][4].virt_lines[1][1]
    eq('┄┄┄', div_chunk[1])
    eq('Comment', div_chunk[2])

    -- Disable separator with empty string
    api.nvim_set_option_value('mbufseparator', '', { buf = mbuf })
    marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    eq(1, #marks)
    eq(0, marks[1][2])
  end)

  it('supports dynamic Lua statusline expression in mbufseparator', function()
    local b = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b, 0, -1, false, { 'A', 'B', 'C', 'D', 'E', 'F' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b, slices = { { 1, 1 }, { 4, 4 } } },
    })

    exec_lua([=[
      _G._test_mbs_count = 0
      _G._test_mbs_fn = function()
        _G._test_mbs_count = _G._test_mbs_count + 1
        return "=== SEP " .. _G._test_mbs_count .. " ==="
      end
    ]=])

    api.nvim_set_option_value('mbufseparator', '%{%v:lua._test_mbs_fn()%}', { buf = mbuf })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
    eq(2, #marks)
    local div_chunk = marks[2][4].virt_lines[1][1]
    ok(div_chunk[1]:find('=== SEP') ~= nil)
  end)

  it('respects global vs local mbufseparator scoping', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5', 'L6' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5', 'L6' })

    local mbuf_local = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 }, { 5, 6 } } },
    })
    api.nvim_set_option_value('mbufseparator', 'LOCAL_SEP', { buf = mbuf_local })

    local mbuf_global = api.nvim_create_mbuf({
      { buf = b2, slices = { { 1, 2 }, { 5, 6 } } },
    })

    local ns = api.nvim_create_namespace('nvim.mbuf_headers')
    local function get_divider(buf)
      local marks = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
      return marks[2][4].virt_lines[1][1][1]
    end

    eq('LOCAL_SEP', get_divider(mbuf_local))

    -- Set global mbufseparator
    command('setglobal mbufseparator=GLOBAL_SEP')

    -- mbuf_local preserves local separator, mbuf_global inherits global
    eq('LOCAL_SEP', get_divider(mbuf_local))
    eq('GLOBAL_SEP', get_divider(mbuf_global))

    -- Reset global option back to default
    command('setglobal mbufseparator<')
  end)

  it('blocks visual block deletion and visual replace across slice boundaries', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Row 1', 'Row 2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'Row 3', 'Row 4' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })
    api.nvim_set_current_buf(mbuf)

    -- Visual block spanning from line 2 to line 3
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('<C-v>jd')
    -- Boundary check prevents deletion
    eq({ 'Row 1', 'Row 2', 'Row 3', 'Row 4' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Visual replace across line 2 and line 3
    api.nvim_win_set_cursor(0, { 2, 0 })
    feed('VjrX')
    eq({ 'Row 1', 'Row 2', 'Row 3', 'Row 4' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('performs buffer-wide substitutions across multiple groups and intervals', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'apple 1', 'banana 1', 'apple 2', 'pear 1' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'apple 3', 'orange 1', 'apple 4' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 }, { 3, 3 } } },
      { buf = b2, slices = { { 1, 1 }, { 3, 3 } } },
    })
    api.nvim_set_current_buf(mbuf)

    command('%s/apple/kiwi/g')

    eq({ 'kiwi 1', 'banana 1', 'kiwi 2', 'kiwi 3', 'kiwi 4' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({ 'kiwi 1', 'banana 1', 'kiwi 2', 'pear 1' }, api.nvim_buf_get_lines(b1, 0, -1, false))
    eq({ 'kiwi 3', 'orange 1', 'kiwi 4' }, api.nvim_buf_get_lines(b2, 0, -1, false))
  end)

  it('adds a slice to an existing group and automatically merges and sorts without creating a new group', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7', 'L8', 'L9', 'L10' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 3 } } },
    })

    eq({ 'L1', 'L2', 'L3' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Add a disjoint slice to existing group
    local res = api.nvim_buf_add_slice(mbuf, b1, { 7, 9 })
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups) -- Exactly 1 group!
    eq(2, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(3, groups[1].slices[1].src_end)
    eq(7, groups[1].slices[2].src_start)
    eq(9, groups[1].slices[2].src_end)
    eq({ 'L1', 'L2', 'L3', 'L7', 'L8', 'L9' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Add an overlapping/connecting slice: { 3, 5 } connects with { 1, 3 } -> { 1, 5 }
    api.nvim_buf_add_slice(mbuf, b1, { 3, 5 })
    groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups)
    eq(2, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(5, groups[1].slices[1].src_end)
    eq(7, groups[1].slices[2].src_start)
    eq(9, groups[1].slices[2].src_end)
    eq({ 'L1', 'L2', 'L3', 'L4', 'L5', 'L7', 'L8', 'L9' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('adds a slice for a new buffer and creates a new group with optional custom header', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2', 'A3' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2', 'B3', 'B4' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
    })

    -- Add slice from b2 with a custom header
    api.nvim_buf_add_slice(mbuf, b2, { 2, 4 }, { header = '=== B2 HEADER ===' })

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(2, #groups)
    eq(b1, groups[1].buf)
    eq(b2, groups[2].buf)
    eq('=== B2 HEADER ===', groups[2].header)
    eq({ 'A1', 'A2', 'B2', 'B3', 'B4' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Adding another slice to b2 merges into group 2
    api.nvim_buf_add_slice(mbuf, b2, { 1, 2 })
    groups = api.nvim_buf_get_mbuf(mbuf)
    eq(2, #groups)
    eq(1, groups[2].slices[1].src_start)
    eq(4, groups[2].slices[1].src_end)
  end)

  it('removes slice by multibuffer line number (target is integer)', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5', 'L6', 'L7', 'L8' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 3 }, { 6, 8 } } },
    })
    eq({ 'L1', 'L2', 'L3', 'L6', 'L7', 'L8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Line 5 in mbuf is L7 (part of slice {6, 8})
    local res = api.nvim_buf_del_slice(mbuf, 5)
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups)
    eq(1, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(3, groups[1].slices[1].src_end)
    eq({ 'L1', 'L2', 'L3' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('removes entire buffer group (target is dict with buf)', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A1', 'A2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'B1', 'B2' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    -- Delete entire b2 group
    local res = api.nvim_buf_del_slice(mbuf, { buf = b2 })
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups)
    eq(b1, groups[1].buf)
    eq({ 'A1', 'A2' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('subtracts/trims interval from group (target is dict with buf and slice)', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { '1', '2', '3', '4', '5', '6', '7', '8', '9', '10' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 10 } } },
    })

    -- Subtract lines 4..6 from [1..10] -> splits into [1..3] and [7..10]
    local res = api.nvim_buf_del_slice(mbuf, { buf = b1, slice = { 4, 6 } })
    eq(true, res)

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups)
    eq(2, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(3, groups[1].slices[1].src_end)
    eq(7, groups[1].slices[2].src_start)
    eq(10, groups[1].slices[2].src_end)
    eq({ '1', '2', '3', '7', '8', '9', '10' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Subtract left portion [1..2] from [1..3] -> leaves [3..3] and [7..10]
    api.nvim_buf_del_slice(mbuf, { buf = b1, slice = { 1, 2 } })
    groups = api.nvim_buf_get_mbuf(mbuf)
    eq(3, groups[1].slices[1].src_start)
    eq(3, groups[1].slices[1].src_end)
    eq(7, groups[1].slices[2].src_start)
    eq(10, groups[1].slices[2].src_end)
    eq({ '3', '7', '8', '9', '10' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('removes slice range by array [start_lnum, end_lnum]', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 }, { 5, 6 }, { 9, 10 } } },
    })
    eq(6, api.nvim_buf_line_count(mbuf))

    -- Delete slices overlapping lines 1..2 (which is the {1, 2} slice)
    api.nvim_buf_del_slice(mbuf, { 1, 2 })
    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(2, #groups[1].slices)
    eq(5, groups[1].slices[1].src_start)
    eq(6, groups[1].slices[1].src_end)
    eq(9, groups[1].slices[2].src_start)
    eq(10, groups[1].slices[2].src_end)
    eq({ 'E', 'F', 'I', 'J' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('deleting all slices resets buftype to empty string and clears buffer', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'X1', 'X2' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
    })
    eq('mbuf', api.nvim_get_option_value('buftype', { buf = mbuf }))

    -- Delete the only slice
    api.nvim_buf_del_slice(mbuf, 1)

    -- Buffer is no longer an mbuf
    eq('', api.nvim_get_option_value('buftype', { buf = mbuf }))
    eq(1, api.nvim_buf_line_count(mbuf))
    eq({}, api.nvim_buf_get_mbuf(mbuf))
  end)

  it('validates arguments and rejects invalid add_slice / del_slice calls', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Line 1', 'Line 2' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'Line 3', 'Line 4' })

    local normal_buf = api.nvim_create_buf(false, true)
    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
    })

    -- Cannot add_slice to normal buffer
    local ok, err = pcall(api.nvim_buf_add_slice, normal_buf, b1, { 1, 2 })
    eq(false, ok)
    assert(err:match('Buffer is not a multibuffer'))

    -- Cannot use mbuf as its own source
    ok, err = pcall(api.nvim_buf_add_slice, mbuf, mbuf, { 1, 2 })
    eq(false, ok)
    assert(err:match('Cannot use buffer as its own slice'))

    -- Out of bounds slice
    ok, err = pcall(api.nvim_buf_add_slice, mbuf, b1, { 1, 50 })
    eq(false, ok)
    assert(err:match('Slice line range out of bounds'))

    -- Cannot del_slice on normal buffer
    ok, err = pcall(api.nvim_buf_del_slice, normal_buf, 1)
    eq(false, ok)
    assert(err:match('Buffer is not a multibuffer'))

    -- Line out of bounds
    ok, err = pcall(api.nvim_buf_del_slice, mbuf, 999)
    eq(false, ok)
    assert(err:match('Line number out of bounds'))

    -- Buffer not found in multibuffer
    ok, err = pcall(api.nvim_buf_del_slice, mbuf, { buf = b2 })
    eq(false, ok)
    assert(err:match('Buffer not found in multibuffer'))
  end)

  it('nvim_buf_set_mbuf merges groups if same buffer is specified multiple times', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A', 'B', 'C', 'D', 'E', 'F' })

    local mbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b1, slices = { { 5, 6 } } },
    })

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups) -- Exactly 1 group!
    eq(2, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(2, groups[1].slices[1].src_end)
    eq(5, groups[1].slices[2].src_start)
    eq(6, groups[1].slices[2].src_end)
    eq({ 'A', 'B', 'E', 'F' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('nvim_buf_get_slice returns exact slice metadata in O(1)', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2', 'L3', 'L4', 'L5' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'R1', 'R2', 'R3' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 4 } }, header = '=== B1 ===' },
      { buf = b2, slices = { { 1, 2 } } },
    })

    -- Query line 2 in mbuf (which is in b1's slice)
    local info = api.nvim_buf_get_slice(mbuf, 2)
    eq(b1, info.buf)
    eq(2, info.src_start)
    eq(4, info.src_end)
    eq(1, info.slice_start)
    eq(3, info.slice_end)
    eq(1, info.group_slice_start)
    eq(3, info.group_slice_end)
    eq('=== B1 ===', info.header)

    -- Query line 4 in mbuf (which is in b2's slice)
    info = api.nvim_buf_get_slice(mbuf, 4)
    eq(b2, info.buf)
    eq(1, info.src_start)
    eq(2, info.src_end)
    eq(4, info.slice_start)
    eq(5, info.slice_end)

    -- Query with lnum == 0 uses current cursor line
    api.nvim_set_current_buf(mbuf)
    api.nvim_win_set_cursor(0, { 5, 0 })
    info = api.nvim_buf_get_slice(mbuf, 0)
    eq(b2, info.buf)
    eq(4, info.slice_start)

    -- Rejects invalid line
    local ok, err = pcall(api.nvim_buf_get_slice, mbuf, 999)
    eq(false, ok)
    assert(err:match('Line number out of bounds'))
  end)

  it('nvim_buf_resize_slice expands slice up and down with bounds clamping', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { '1', '2', '3', '4', '5', '6', '7', '8', '9', '10' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 4, 6 } } },
    })
    eq({ '4', '5', '6' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Expand 2 lines up: delta_start = -2 -> [2..6]
    local res = api.nvim_buf_resize_slice(mbuf, 1, -2, 0, {})
    eq(true, res)
    eq({ '2', '3', '4', '5', '6' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Expand 3 lines down: delta_end = 3 -> [2..9]
    res = api.nvim_buf_resize_slice(mbuf, 1, 0, 3, {})
    eq(true, res)
    eq({ '2', '3', '4', '5', '6', '7', '8', '9' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Clamping: expanding up past line 1 clamps to 1
    api.nvim_buf_resize_slice(mbuf, 1, -50, 0, {})
    local slice = api.nvim_buf_get_slice(mbuf, 1)
    eq(1, slice.src_start)

    -- Clamping: expanding down past end of buffer clamps to line_count (10)
    api.nvim_buf_resize_slice(mbuf, 1, 0, 50, {})
    slice = api.nvim_buf_get_slice(mbuf, 1)
    eq(10, slice.src_end)
    eq(10, api.nvim_buf_line_count(mbuf))
  end)

  it('nvim_buf_resize_slice shrinks slice from top and bottom', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { '1', '2', '3', '4', '5', '6', '7', '8', '9', '10' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 10 } } },
    })

    -- Shrink top by 3 lines: delta_start = 3 -> [4..10]
    local res = api.nvim_buf_resize_slice(mbuf, 1, 3, 0, {})
    eq(true, res)
    local slice = api.nvim_buf_get_slice(mbuf, 1)
    eq(4, slice.src_start)
    eq(10, slice.src_end)
    eq({ '4', '5', '6', '7', '8', '9', '10' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Shrink bottom by 2 lines: delta_end = -2 -> [4..8]
    res = api.nvim_buf_resize_slice(mbuf, 1, 0, -2, {})
    eq(true, res)
    slice = api.nvim_buf_get_slice(mbuf, 1)
    eq(4, slice.src_start)
    eq(8, slice.src_end)
    eq({ '4', '5', '6', '7', '8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('nvim_buf_resize_slice merges with adjacent intervals when expanded into them', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { '1', '2', '3', '4', '5', '6', '7', '8', '9', '10' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 3 }, { 6, 8 } } },
    })
    eq(2, #api.nvim_buf_get_mbuf(mbuf)[1].slices)

    -- Slice 1 is lines [1..3] in mbuf lines 1..3.
    -- Slice 2 is lines [6..8] in mbuf lines 4..6.
    -- Expand slice 1 downwards by 3 lines: delta_end = 3 -> [1..6]
    -- Because [1..6] overlaps [6..8], they automatically merge into [1..8]!
    api.nvim_buf_resize_slice(mbuf, 1, 0, 3, {})

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups[1].slices)
    eq(1, groups[1].slices[1].src_start)
    eq(8, groups[1].slices[1].src_end)
    eq({ '1', '2', '3', '4', '5', '6', '7', '8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('nvim_buf_resize_slice shrinks slice to zero lines and removes it', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'A', 'B', 'C', 'D', 'E', 'F' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 }, { 5, 6 } } },
    })
    eq(2, #api.nvim_buf_get_mbuf(mbuf)[1].slices)

    -- Shrink slice 1 (lines 1..2) past zero: delta_start = 5 -> src_start (6) > src_end (2)
    api.nvim_buf_resize_slice(mbuf, 1, 5, 0, {})

    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(1, #groups[1].slices)
    eq(5, groups[1].slices[1].src_start)
    eq(6, groups[1].slices[1].src_end)
    eq({ 'E', 'F' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('nvim_buf_resize_slice preserves cursor on the same source line across expansions', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Line 1', 'Line 2', 'Line 3', 'Line 4', 'Line 5' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 3, 5 } } },
    })
    api.nvim_set_current_buf(mbuf)

    -- Cursor is at mbuf line 1 (which is source line 3: 'Line 3')
    api.nvim_win_set_cursor(0, { 1, 0 })

    -- Expand slice 2 lines UP: delta_start = -2 (reveals Line 1 and Line 2 above)
    -- Using lnum = 0 to target current cursor line
    api.nvim_buf_resize_slice(0, 0, -2, 0, {})

    -- Buffer now has 5 lines: Line 1, Line 2, Line 3, Line 4, Line 5
    eq(5, api.nvim_buf_line_count(mbuf))

    -- Cursor has automatically shifted to mbuf line 3, still pointing to 'Line 3'!
    local cursor = api.nvim_win_set_cursor and api.nvim_win_get_cursor(0)
    eq(3, cursor[1])
    eq('Line 3', api.nvim_get_current_line())
  end)

  it('blocks :sort, :move, :copy, and multi-line operators across slice boundaries', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'zebra', 'apple' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'mango', 'banana' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })
    api.nvim_set_current_buf(mbuf)

    -- :sort across all 4 lines (spans b1 and b2) is blocked
    local err = pcall_err(command, 'sort')
    ok(err:find('Cannot sort across slice boundaries') ~= nil)

    -- :sort within a single slice (lines 1, 2 of b1) succeeds!
    command('1,2sort')
    eq({ 'apple', 'zebra', 'mango', 'banana' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
    eq({ 'apple', 'zebra' }, api.nvim_buf_get_lines(b1, 0, -1, false))

    -- :move across slice boundaries is blocked
    err = pcall_err(command, '1move 4')
    ok(err:find('Cannot move across slice boundaries') ~= nil)

    -- :copy across slice boundaries is blocked
    err = pcall_err(command, '1copy 4')
    ok(err:find('Cannot copy across slice boundaries') ~= nil)

    -- Linewise shift '>' across slice boundaries via normal mode
    api.nvim_win_set_cursor(0, { 2, 0 })
    err = pcall_err(command, 'normal! Vj>')
    ok(err:find('Cannot operate across slice boundaries') ~= nil)
    -- lines 2 and 3 should NOT be shifted because crossing slice boundary
    eq('zebra', api.nvim_buf_get_lines(mbuf, 1, 2, false)[1])
  end)

  it('synchronizes undo operations between mbuf and backing buffers', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'initial line 1', 'initial line 2' })
    -- Clear initial buffer creation change from undo history so baseline state is established
    api.nvim_set_option_value('undolevels', -1, { buf = b1 })
    api.nvim_set_option_value('undolevels', 1000, { buf = b1 })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
    })
    api.nvim_set_current_buf(mbuf)

    -- Make an edit in mbuf: replace line 1
    api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'modified line 1' })
    eq('modified line 1', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
    eq('modified line 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- Undo in mbuf
    command('undo')
    eq('initial line 1', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
    eq('initial line 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- Redo in mbuf
    command('redo')
    eq('modified line 1', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
    eq('modified line 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- Switch to backing buffer directly and undo there
    api.nvim_set_current_buf(b1)
    command('undo')
    eq('initial line 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])
    eq('initial line 1', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
  end)

  it('inherits filetype and syntax when backing buffers share the same filetype', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_set_option_value('filetype', 'lua', { buf = b1 })
    api.nvim_set_option_value('filetype', 'lua', { buf = b2 })
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'local x = 1' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'local y = 2' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 1 } } },
      { buf = b2, slices = { { 1, 1 } } },
    })

    eq('lua', api.nvim_get_option_value('filetype', { buf = mbuf }))
    eq('lua', api.nvim_get_option_value('syntax', { buf = mbuf }))

    -- When filetypes differ, mbuf does NOT inherit a mismatched filetype
    local b3 = api.nvim_create_buf(false, true)
    api.nvim_set_option_value('filetype', 'c', { buf = b3 })
    api.nvim_buf_set_lines(b3, 0, -1, false, { 'int z = 3;' })

    local mbuf2 = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 1 } } },
      { buf = b3, slices = { { 1, 1 } } },
    })

    eq('', api.nvim_get_option_value('filetype', { buf = mbuf2 }))
  end)

  it('updates backing buffer window in realtime and fires on_lines on mbuf edit', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'line 1', 'line 2', 'line 3' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 3 } } },
    })

    -- Open b1 in window 1, mbuf in window 2 (split)
    api.nvim_set_current_buf(b1)
    command('split')
    api.nvim_set_current_buf(mbuf)

    -- Attach to b1 to verify change events are delivered in realtime
    exec_lua([=[
      local b = ...
      _G.b1_events = {}
      vim.api.nvim_buf_attach(b, false, {
        on_lines = function(...)
          table.insert(_G.b1_events, { ... })
        end,
      })
    ]=], b1)

    -- Edit in mbuf (while focused in mbuf window)
    feed('ccnew line 1<Esc>')
    eq('new line 1', api.nvim_buf_get_lines(mbuf, 0, 1, false)[1])
    eq('new line 1', api.nvim_buf_get_lines(b1, 0, 1, false)[1])

    -- Verify b1 received real-time change event
    local count = exec_lua('return #_G.b1_events')
    ok(count > 0)
  end)

  it('protects multibuffer from destruction on :edit and runs BufReadCmd if set', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'alpha', 'beta', 'gamma' })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 3 } } },
    })
    api.nvim_buf_set_name(mbuf, 'mbuf://test')
    api.nvim_set_current_buf(mbuf)

    -- Running :edit without BufReadCmd should safely reload/refresh without wiping out slices
    command('edit')
    eq(3, api.nvim_buf_line_count(mbuf))
    eq({ 'alpha', 'beta', 'gamma' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Running :edit with BufReadCmd should trigger the custom handler
    exec_lua([=[
      _G.reloaded = false
      vim.api.nvim_create_autocmd('BufReadCmd', {
        pattern = 'mbuf://test',
        callback = function()
          _G.reloaded = true
        end,
      })
    ]=])

    command('edit')
    eq(true, exec_lua('return _G.reloaded'))
    eq(3, api.nvim_buf_line_count(mbuf))
    eq({ 'alpha', 'beta', 'gamma' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('synchronizes modified state two-way when backing buffer is edited or saved', function()
    local f1 = fn.tempname()
    local f2 = fn.tempname()
    fn.writefile({ 'hello world', 'line 2' }, f1)
    fn.writefile({ 'foo bar', 'line 2' }, f2)

    command('edit ' .. f1)
    local b1 = api.nvim_get_current_buf()
    command('edit ' .. f2)
    local b2 = api.nvim_get_current_buf()

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })

    -- Initially clean
    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(false, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Modify b1 directly
    api.nvim_set_current_buf(b1)
    feed('cwnew<Esc>')
    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Save b1 directly
    command('write')
    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Modify both b1 and b2
    api.nvim_set_current_buf(b1)
    feed('cwanother<Esc>')
    api.nvim_set_current_buf(b2)
    feed('cwchanged<Esc>')
    eq(true, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Save b1: mbuf should remain modified because b2 is still dirty
    api.nvim_set_current_buf(b1)
    command('write')
    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(true, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Save b2: now all backing buffers are clean, mbuf must be clean
    api.nvim_set_current_buf(b2)
    command('write')
    eq(false, api.nvim_get_option_value('modified', { buf = b2 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Modify b1 and undo to restore clean state
    api.nvim_set_current_buf(b1)
    feed('cwx<Esc>')
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))
    command('undo')
    eq(false, api.nvim_get_option_value('modified', { buf = b1 }))
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    os.remove(f1)
    os.remove(f2)
  end)

  it('shifts slice intervals and updates multibuffer when lines are inserted or deleted in backing buffer', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, {
      'line 1', 'line 2', 'line 3', 'line 4', 'line 5',
      'line 6', 'line 7', 'line 8', 'line 9', 'line 10',
    })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 5, 8 } } },
    })

    eq({ 'line 5', 'line 6', 'line 7', 'line 8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Insert 2 lines before line 5 in b1 (at line 2)
    api.nvim_buf_set_lines(b1, 1, 1, false, { 'inserted A', 'inserted B' })

    -- Slice bounds must automatically shift to { 7, 10 }
    local groups = api.nvim_buf_get_mbuf(mbuf)
    eq(7, groups[1].slices[1].src_start)
    eq(10, groups[1].slices[1].src_end)
    -- Content in mbuf remains line 5 .. line 8
    eq({ 'line 5', 'line 6', 'line 7', 'line 8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Delete line 1 from b1
    api.nvim_buf_set_lines(b1, 0, 1, false, {})
    groups = api.nvim_buf_get_mbuf(mbuf)
    eq(6, groups[1].slices[1].src_start)
    eq(9, groups[1].slices[1].src_end)
    eq({ 'line 5', 'line 6', 'line 7', 'line 8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))

    -- Insert line inside the slice in b1 (between line 6 and 7)
    api.nvim_buf_set_lines(b1, 6, 6, false, { 'inside slice' })
    groups = api.nvim_buf_get_mbuf(mbuf)
    eq(6, groups[1].slices[1].src_start)
    eq(10, groups[1].slices[1].src_end)
    eq({ 'line 5', 'inside slice', 'line 6', 'line 7', 'line 8' }, api.nvim_buf_get_lines(mbuf, 0, -1, false))
  end)

  it('ignores prompt and nofile scratch buffers for multibuffer modified state', function()
    local f = fn.tempname()
    fn.writefile({ 'content 1', 'content 2' }, f)

    command('edit ' .. f)
    local file_buf = api.nvim_get_current_buf()

    local prompt_buf = api.nvim_create_buf(false, true)
    api.nvim_set_option_value('buftype', 'prompt', { buf = prompt_buf })
    api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { 'search query' })

    local mbuf = api.nvim_create_mbuf({
      { buf = prompt_buf, slices = { { 1, 1 } } },
      { buf = file_buf, slices = { { 1, 2 } } },
    })

    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Modify prompt buffer
    api.nvim_buf_set_lines(prompt_buf, 0, 1, false, { 'new query' })
    -- Multibuffer should NOT be marked modified by changes to prompt buffer
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Modify file buffer
    api.nvim_set_current_buf(file_buf)
    feed('cwmodified<Esc>')
    eq(true, api.nvim_get_option_value('modified', { buf = mbuf }))

    -- Save file buffer
    command('write')
    eq(false, api.nvim_get_option_value('modified', { buf = mbuf }))

    os.remove(f)
  end)

  it('inherits filetype and triggers FileType autocmd when prompt buffer is present', function()
    local res = exec_lua(function()
      local ft_fired = {}
      vim.api.nvim_create_autocmd('FileType', {
        callback = function(ev)
          table.insert(ft_fired, { buf = ev.buf, match = ev.match })
        end,
      })

      local prompt_buf = vim.api.nvim_create_buf(false, true)
      vim.bo[prompt_buf].buftype = 'prompt'
      vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { 'query' })

      local file_buf1 = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(file_buf1, 0, -1, false, { 'local a = 1' })
      vim.bo[file_buf1].filetype = 'lua'

      local file_buf2 = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(file_buf2, 0, -1, false, { 'local b = 2' })
      vim.bo[file_buf2].filetype = 'lua'

      local mbuf = vim.api.nvim_create_mbuf({
        { buf = prompt_buf, slices = { { 1, 1 } } },
        { buf = file_buf1, slices = { { 1, 1 } } },
        { buf = file_buf2, slices = { { 1, 1 } } },
      }, {})

      local mbuf_ft = vim.bo[mbuf].filetype
      local mbuf_syn = vim.bo[mbuf].syntax

      local mbuf_fired = false
      for _, item in ipairs(ft_fired) do
        if item.buf == mbuf and item.match == 'lua' then
          mbuf_fired = true
          break
        end
      end

      local tick1 = vim.b[mbuf].changedtick

      vim.api.nvim_buf_set_mbuf(mbuf, {
        { buf = prompt_buf, slices = { { 1, 1 } } },
        { buf = file_buf1, slices = { { 1, 1 } } },
      }, {})

      local tick2 = vim.b[mbuf].changedtick

      return {
        ft = mbuf_ft,
        syn = mbuf_syn,
        fired = mbuf_fired,
        tick_incremented = (tick2 > tick1),
      }
    end)

    eq('lua', res.ft)
    eq('lua', res.syn)
    eq(true, res.fired)
    eq(true, res.tick_incremented)
  end)

  it('directly maps persistent extmarks (highlights, virtual text) from backing buffer to mbuf', function()
    local Screen = require('test.functional.ui.screen')
    local screen = Screen.new(30, 6)

    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'first line', 'target line here', 'third line' })

    local ns = api.nvim_create_namespace('test_decor')
    -- Place a highlight and virtual text on line 2 (0-indexed 1) of b1
    api.nvim_buf_set_extmark(b1, ns, 1, 0, {
      end_row = 1,
      end_col = 6,
      hl_group = 'ErrorMsg',
      virt_text = { { '[VT]', 'Special' } },
    })

    -- Create mbuf with slice of b1 line 2..3 (header = "")
    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 3 } } },
    }, { header = '' })

    api.nvim_set_current_buf(mbuf)
    screen:expect([[
      {9:^target} line here {16:[VT]}         |
      third line                    |
      {1:~                             }|*3
                                    |
    ]])
    screen:detach()
  end)

  it('directly maps diagnostics (underlines, virtual text, signs) from backing buffer', function()
    local Screen = require('test.functional.ui.screen')
    local screen = Screen.new(40, 6)

    command('set signcolumn=yes')

    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'local x = 1', 'local y = err', 'print(x)' })

    exec_lua([=[
      local b = ...
      local ns = vim.api.nvim_create_namespace('test_diag')
      vim.diagnostic.set(ns, b, {
        {
          lnum = 1,
          col = 10,
          end_lnum = 1,
          end_col = 13,
          severity = vim.diagnostic.severity.ERROR,
          message = "undefined variable 'err'",
        }
      })
    ]=], b1)

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 3 } } },
    }, { header = '' })

    api.nvim_set_current_buf(mbuf)
    screen:add_extra_attr_ids({
      [101] = { background = Screen.colors.WebGrey, foreground = Screen.colors.Red },
      [102] = { special = Screen.colors.Red, underline = true },
    })

    -- Verify that sign column shows diagnostic sign 'E' and line shows diagnostic underline
    screen:expect([[
      {101:E }^local y = {102:err}                         |
      {7:  }print(x)                              |
      {1:~                                       }|*3
                                              |
    ]])
    screen:detach()
  end)

  it('directly maps ephemeral decorations from decoration providers (Treesitter pattern)', function()
    local Screen = require('test.functional.ui.screen')
    local screen = Screen.new(30, 6)

    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'func hello()', 'var count = 42', 'return count' })

    -- Register a decoration provider on b1 that places an ephemeral extmark in on_range
    exec_lua([=[
      local b1 = ...
      local ns = vim.api.nvim_create_namespace('test_treesitter_mock')
      _G.provider_calls = { win = 0, range = 0 }
      vim.api.nvim_set_decoration_provider(ns, {
        on_win = function(_, win, buf, topline, botline)
          if buf == b1 then
            _G.provider_calls.win = _G.provider_calls.win + 1
            return true
          end
          return false
        end,
        on_range = function(_, win, buf, start_row, start_col, end_row, end_col)
          if buf == b1 and start_row == 1 then
            _G.provider_calls.range = _G.provider_calls.range + 1
            vim.api.nvim_buf_set_extmark(buf, ns, 1, 4, {
              end_row = 1,
              end_col = 9,
              hl_group = 'ErrorMsg',
              ephemeral = true,
            })
          end
        end,
      })
    ]=], b1)

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 3 } } },
    }, { header = '' })

    api.nvim_set_current_buf(mbuf)
    screen:expect([[
      ^var {9:count} = 42                |
      return count                  |
      {1:~                             }|*3
                                    |
    ]])

    local calls = exec_lua('return _G.provider_calls')
    eq(true, calls.win > 0)
    eq(true, calls.range > 0)
    screen:detach()
  end)

  it('vim.diagnostic.get queries real diagnostics from backing buffers mapped to mbuf rows', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'L1', 'L2 with err', 'L3', 'L4 with warn', 'L5' })

    exec_lua([=[
      local b = ...
      local ns = vim.api.nvim_create_namespace('test_diag_get')
      vim.diagnostic.set(ns, b, {
        {
          lnum = 1, -- line 2 in b1
          col = 8,
          end_lnum = 1,
          end_col = 11,
          severity = vim.diagnostic.severity.ERROR,
          message = "Error in line 2",
        },
        {
          lnum = 3, -- line 4 in b1
          col = 8,
          end_lnum = 3,
          end_col = 12,
          severity = vim.diagnostic.severity.WARN,
          message = "Warning in line 4",
        },
      })
    ]=], b1)

    -- Slices: only include lines 2..4 of b1
    -- mbuf line 1 is b1 line 2
    -- mbuf line 2 is b1 line 3
    -- mbuf line 3 is b1 line 4
    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 2, 4 } } },
    }, { header = '' })

    local diags = exec_lua([=[
      local m = ...
      return vim.diagnostic.get(m)
    ]=], mbuf)

    eq(2, #diags)
    -- First diagnostic should map to mbuf row 0 (line 1)
    eq(0, diags[1].lnum)
    eq('Error in line 2', diags[1].message)
    eq(mbuf, diags[1].bufnr)

    -- Second diagnostic should map to mbuf row 2 (line 3)
    eq(2, diags[2].lnum)
    eq('Warning in line 4', diags[2].message)
    eq(mbuf, diags[2].bufnr)

    -- Filter by lnum
    local line1_diags = exec_lua([=[
      local m = ...
      return vim.diagnostic.get(m, { lnum = 0 })
    ]=], mbuf)
    eq(1, #line1_diags)
    eq('Error in line 2', line1_diags[1].message)
  end)

  it('reproduces demo screen redraw with prompt slice, syntax, and diagnostics', function()
    local Screen = require('test.functional.ui.screen')
    local screen = Screen.new(60, 10)

    command('filetype plugin indent on')
    command('syntax on')
    command('set termguicolors')
    command('set number')
    command('set signcolumn=yes')

    local prompt_buf = api.nvim_create_buf(false, true)
    api.nvim_set_option_value('buftype', 'prompt', { buf = prompt_buf })
    api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { 'connect' })

    local file_buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(file_buf, 0, -1, false, {
      'local Server = {}',
      'function Server:start()',
      '  print("Connecting...")',
      'end',
      'return Server',
    })
    api.nvim_set_option_value('filetype', 'lua', { buf = file_buf })

    exec_lua([=[
      local b = ...
      local ns = vim.api.nvim_create_namespace('test_demo_diag')
      vim.diagnostic.set(ns, b, {
        {
          lnum = 2,
          col = 8,
          end_lnum = 2,
          end_col = 22,
          severity = vim.diagnostic.severity.WARN,
          message = "test warning",
        },
      })
      -- pcall(vim.treesitter.start, b)
    ]=], file_buf)

    local mbuf = api.nvim_create_mbuf({
      { buf = prompt_buf, slices = { { 1, 1 } } },
      { buf = file_buf, slices = { { 2, 4 } } },
    })

    api.nvim_set_current_buf(mbuf)
    screen:detach()
  end)

  it('exits cleanly on :qa when multibuffer is active', function()
    local b1 = api.nvim_create_buf(false, true)
    local b2 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, { 'Prompt query' })
    api.nvim_buf_set_lines(b2, 0, -1, false, { 'File line 1', 'File line 2' })
    api.nvim_set_option_value('buftype', 'nofile', { buf = b1 })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 1 } } },
      { buf = b2, slices = { { 1, 2 } } },
    })
    api.nvim_set_current_buf(mbuf)
    n.expect_exit(command, 'qa')
  end)

  it('exposes directional indicators (mbuf_arrows, has_above, has_below, hidden_lines) and supports separator opt', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, {
      'line 1', 'line 2', 'line 3', 'line 4', 'line 5',
      'line 6', 'line 7', 'line 8', 'line 9', 'line 10',
    })

    -- Case 1: Middle excerpt (lines 3..5) in 10-line file has stuff above -> "↑"
    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 3, 5 } } },
    }, {
      header = '%#Title#%f %{get(b:,"mbuf_arrows","")}%*',
      separator = '%#NonText#── %{get(b:,"mbuf_arrows","")} ──%*',
    })

    -- Check b_vars on b1
    eq('↑', api.nvim_buf_get_var(b1, 'mbuf_arrows'))
    eq('↑', api.nvim_buf_get_var(b1, 'mbuf_direction'))
    eq(true, api.nvim_buf_get_var(b1, 'mbuf_has_above'))
    eq(true, api.nvim_buf_get_var(b1, 'mbuf_has_below'))
    eq(0, api.nvim_buf_get_var(b1, 'mbuf_hidden_lines'))

    -- Case 2: Excerpt starting at line 1 and ending at line 5 -> starts at line 1 -> no arrow ("")
    api.nvim_buf_resize_slice(mbuf, 1, -2, 0, {})
    eq('', api.nvim_buf_get_var(b1, 'mbuf_arrows'))
    eq(false, api.nvim_buf_get_var(b1, 'mbuf_has_above'))
    eq(true, api.nvim_buf_get_var(b1, 'mbuf_has_below'))

    -- Case 3: Excerpt starting at line 6 and ending at EOF (line 10) -> stuff above only ("↑")
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 6, 10 } } },
    }, {})
    eq('↑', api.nvim_buf_get_var(b1, 'mbuf_arrows'))
    eq(true, api.nvim_buf_get_var(b1, 'mbuf_has_above'))
    eq(false, api.nvim_buf_get_var(b1, 'mbuf_has_below'))

    -- Case 4: Excerpt covering entire file (lines 1..10) -> neither ("")
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 10 } } },
    }, {})
    eq('', api.nvim_buf_get_var(b1, 'mbuf_arrows'))
    eq(false, api.nvim_buf_get_var(b1, 'mbuf_has_above'))
    eq(false, api.nvim_buf_get_var(b1, 'mbuf_has_below'))

    -- Case 5: Disjoint intervals expose separator hidden_lines and "↕"
    api.nvim_buf_set_mbuf(mbuf, {
      { buf = b1, slices = { { 1, 3 }, { 7, 9 } } },
    }, {})
    -- Separator sits between line 3 and line 7, hidden lines: 4, 5, 6 (3 lines)
    eq(3, api.nvim_buf_get_var(b1, 'mbuf_hidden_lines'))
    eq('↕', api.nvim_buf_get_var(b1, 'mbuf_arrows'))

    -- Verify mbufseparator local option was configured from opts.separator
    eq('%#NonText#── %{get(b:,"mbuf_arrows","")} ──%*', api.nvim_get_option_value('mbufseparator', { buf = mbuf }))
  end)

  it('dynamically recalculates slice separator width and keeps it centered on window resize and split', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, {
      'line 1', 'line 2', 'line 3', 'line 4', 'line 5',
      'line 6', 'line 7', 'line 8', 'line 9', 'line 10',
    })

    api.nvim_set_option_value('columns', 80, {})
    command('redraw')

    local sep_fmt = '%#NonText#%{repeat("─", winwidth(0))}%*'
    local mbuf = api.nvim_create_mbuf({
      {
        buf = b1,
        slices = { { 1, 2 }, { 8, 10 } },
      },
    }, {
      separator = sep_fmt,
    })

    api.nvim_set_current_buf(mbuf)
    command('redraw')

    local ns_id = api.nvim_create_namespace('nvim.mbuf_headers')

    local function get_sep_width()
      local marks = api.nvim_buf_get_extmarks(mbuf, ns_id, 0, -1, { details = true })
      for _, m in ipairs(marks) do
        if m[4] and m[4].virt_lines then
          for _, vl in ipairs(m[4].virt_lines) do
            for _, chunk in ipairs(vl) do
              if chunk[1]:find('─') then
                return fn.strdisplaywidth(chunk[1])
              end
            end
          end
        end
      end
      return nil
    end

    -- Initial width is 80
    eq(80, api.nvim_win_get_width(0))
    eq(80, get_sep_width())
    eq(80, api.nvim_buf_get_var(b1, 'mbuf_width'))

    -- Resize terminal columns to 120
    api.nvim_set_option_value('columns', 120, {})
    command('redraw')
    eq(120, api.nvim_win_get_width(0))
    eq(120, get_sep_width())
    eq(120, api.nvim_buf_get_var(b1, 'mbuf_width'))

    -- Now test centered separator pattern (like mbuf-search)
    local centered_sep = '%#NonText#%{v:lua.test_centered_sep()}%*'
    exec_lua([=[
      function _G.test_centered_sep()
        local width = vim.b.mbuf_width or vim.api.nvim_win_get_width(0)
        local sym = " ↕ 5 lines hidden "
        local sym_len = vim.fn.strdisplaywidth(sym)
        local left_len = math.floor((width - sym_len) / 2)
        local right_len = width - sym_len - left_len
        return string.rep("─", left_len) .. sym .. string.rep("─", right_len)
      end
    ]=])
    api.nvim_set_option_value('mbufseparator', centered_sep, { buf = mbuf })
    command('redraw')

    local function get_sep_string()
      local marks = api.nvim_buf_get_extmarks(mbuf, ns_id, 0, -1, { details = true })
      for _, m in ipairs(marks) do
        if m[4] and m[4].virt_lines then
          for _, vl in ipairs(m[4].virt_lines) do
            for _, chunk in ipairs(vl) do
              if chunk[1]:find('hidden') then
                return chunk[1]
              end
            end
          end
        end
      end
      return ''
    end

    local str120 = get_sep_string()
    eq(120, fn.strdisplaywidth(str120))
    -- At 120 cols: sym is 18 chars, remaining 102 chars: 51 left, 51 right
    local sym = " ↕ 5 lines hidden "
    local idx120 = str120:find(sym, 1, true)
    assert(idx120 ~= nil)
    local left120 = str120:sub(1, idx120 - 1)
    local right120 = str120:sub(idx120 + #sym)
    eq(51, fn.strdisplaywidth(left120))
    eq(51, fn.strdisplaywidth(right120))

    -- Resize back to 80 cols
    api.nvim_set_option_value('columns', 80, {})
    command('redraw')
    local str80 = get_sep_string()
    eq(80, fn.strdisplaywidth(str80))
    -- At 80 cols: sym is 18 chars, remaining 62 chars: 31 left, 31 right
    local idx80 = str80:find(sym, 1, true)
    assert(idx80 ~= nil)
    local left80 = str80:sub(1, idx80 - 1)
    local right80 = str80:sub(idx80 + #sym)
    eq(31, fn.strdisplaywidth(left80))
    eq(31, fn.strdisplaywidth(right80))
  end)

  it('supports multiple windows with independent window-scoped namespaces and separators', function()
    local b1 = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(b1, 0, -1, false, {
      'Line 1', 'Line 2', 'Line 3', 'Line 4', 'Line 5',
      'Line 6', 'Line 7', 'Line 8', 'Line 9', 'Line 10',
    })

    local mbuf = api.nvim_create_mbuf({
      { buf = b1, slices = { { 1, 2 }, { 8, 9 } } },
    }, {})

    api.nvim_win_set_buf(0, mbuf)
    api.nvim_set_option_value('columns', 120, {})
    command('redraw')

    local centered_sep = '%{%v:lua._test_win_sep()%}'
    exec_lua([=[
      _test_win_sep = function()
        local w = vim.b.mbuf_width or 80
        local hidden = vim.b.mbuf_hidden_lines or 0
        local sym = string.format(" ↕ %d lines hidden ", hidden)
        local sym_len = vim.fn.strdisplaywidth(sym)
        local remaining = math.max(0, w - sym_len)
        local left_len = math.floor(remaining / 2)
        local right_len = remaining - left_len
        return string.rep("─", left_len) .. sym .. string.rep("─", right_len)
      end
    ]=])
    api.nvim_set_option_value('mbufseparator', centered_sep, { buf = mbuf })
    command('redraw')

    local win1 = api.nvim_get_current_win()

    -- Split vertically into win2
    command('vsplit')
    local win2 = api.nvim_get_current_win()
    assert(win1 ~= win2)

    -- Explicitly set widths
    api.nvim_win_set_width(win1, 40)
    command('redraw')

    local w1_width = api.nvim_win_get_width(win1)
    local w2_width = api.nvim_win_get_width(win2)
    eq(40, w1_width)
    -- Total columns 120, minus 1 for vertical separator column = 79
    eq(79, w2_width)

    local ns1_id = api.nvim_create_namespace('nvim.mbuf_headers')
    local ns2_id = api.nvim_create_namespace(string.format('nvim.mbuf_headers.w%d', win2))

    local function get_sep_from_ns(ns)
      local marks = api.nvim_buf_get_extmarks(mbuf, ns, 0, -1, { details = true })
      for _, m in ipairs(marks) do
        if m[4] and m[4].virt_lines then
          for _, vl in ipairs(m[4].virt_lines) do
            for _, chunk in ipairs(vl) do
              if chunk[1]:find('hidden') then
                return chunk[1]
              end
            end
          end
        end
      end
      return ''
    end

    local str_w1 = get_sep_from_ns(ns1_id)
    local str_w2 = get_sep_from_ns(ns2_id)

    eq(40, fn.strdisplaywidth(str_w1))
    eq(79, fn.strdisplaywidth(str_w2))

    -- Verify that both sets of marks coexist on the buffer at the same time
    ok(#str_w1 > 0)
    ok(#str_w2 > 0)

    -- Resize win1 to 50
    api.nvim_win_set_width(win1, 50)
    command('redraw')
    eq(50, api.nvim_win_get_width(win1))
    eq(69, api.nvim_win_get_width(win2))

    local str_w1_resized = get_sep_from_ns(ns1_id)
    local str_w2_resized = get_sep_from_ns(ns2_id)
    eq(50, fn.strdisplaywidth(str_w1_resized))
    eq(69, fn.strdisplaywidth(str_w2_resized))

    -- Close win2: should revert to single-window mode, clearing win2's namespace marks
    api.nvim_win_close(win2, true)
    command('redraw')

    local str_w2_after_close = get_sep_from_ns(ns2_id)
    eq('', str_w2_after_close) -- win2's marks are completely removed

    -- win1 expanded to full width (120) and uses base namespace
    local str_w1_after_close = get_sep_from_ns(ns1_id)
    eq(120, fn.strdisplaywidth(str_w1_after_close))
  end)
end)
