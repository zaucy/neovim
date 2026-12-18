local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local eq = t.eq
local ok = t.ok
local matches = t.matches
local api = n.api
local fn = n.fn
local command = n.command
local feed = n.feed
local exec_lua = n.exec_lua
local pcall_err = t.pcall_err
local assert_alive = n.assert_alive

local temp_files = {} --- @type string[]

--- @param lines string[]
--- @param ext? string
--- @param sep? string
--- @return string
local function make_temp_file(lines, ext, sep)
  local path = fn.tempname() .. (ext or '.txt')
  t.write_file(path, table.concat(lines, sep or '\n') .. (sep or '\n'))
  table.insert(temp_files, path)
  return path
end

local function cleanup_temp_files()
  for i = #temp_files, 1, -1 do
    os.remove(temp_files[i])
    temp_files[i] = nil
  end
end

describe('vim.mbuf Lua stdlib', function()
  before_each(clear)
  after_each(cleanup_temp_files)

  describe('setup, create, open, async reader, and >64 KB partial prefix reads', function()
    it('loads lazily via vim.mbuf and respects setup/create options', function()
      local res = exec_lua(function()
        vim.mbuf.setup({
          auto_ui = true,
          auto_promote = false,
          sync_budget_ms = 2,
          context = 1,
          headers = true,
          dividers = true,
        })

        local b1 = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(b1, 0, -1, false, { 'alpha', 'beta', 'gamma' })

        local m1 = vim.mbuf.create({
          listed = true,
          name = 'mbuf://custom-view',
          groups = { { buf = b1, slices = { { 0, 2 } } } },
        })

        local m2 = vim.mbuf.create({
          filetype = false,
          ui = false,
        })

        return {
          m1_bt = vim.bo[m1].buftype,
          m1_ft = vim.bo[m1].filetype,
          m1_listed = vim.bo[m1].buflisted,
          m1_name = vim.api.nvim_buf_get_name(m1),
          m1_lines = vim.api.nvim_buf_get_lines(m1, 0, -1, false),
          m2_bt = vim.bo[m2].buftype,
          m2_ft = vim.bo[m2].filetype,
        }
      end)

      eq('mbuf', res.m1_bt)
      eq('multibuffer', res.m1_ft)
      eq(true, res.m1_listed)
      ok(res.m1_name:find('custom%-view') ~= nil)
      eq({ 'alpha', 'beta' }, res.m1_lines)
      eq('mbuf', res.m2_bt)
      eq('', res.m2_ft)
    end)

    it('opens live buffers, raw virtual lines, and unloaded files asynchronously via vim.uv with zero bufload and on_loaded', function()
      local p1 = make_temp_file({ 'one_0', 'one_1', 'one_2', 'one_3', 'one_4' }, '.lua')
      local p2 = make_temp_file({ 'two_0', 'two_1', 'two_2' }, '.c')
      local p_crlf = make_temp_file({ 'crlf_a', 'crlf_b' }, '.txt', '\r\n')
      local p_empty = fn.tempname() .. '.txt'
      t.write_file(p_empty, '')
      table.insert(temp_files, p_empty)
      local p_missing = fn.tempname() .. '_does_not_exist.txt'

      local res = exec_lua(function(f1, f2, fcrlf, fempty, fmissing)
        local live = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(live, 0, -1, false, { 'live_0', 'live_1', 'live_2' })

        local loaded_cb_buf = nil
        local mbuf = vim.mbuf.open({
          { buf = live, start_row = 1, end_row = 3 },
          { path = f1, slices = { { 0, 2 }, { 3, 5 } } },
          { path = f2, start_row = 1, end_row = 3 },
          { path = fcrlf, start_row = 0, end_row = -1 },
          { path = fempty, start_row = 0, end_row = -1 },
          { path = fmissing, start_row = 0, end_row = 1 },
          { lines = { 'raw_virt_0' }, start_row = 5, id = 'raw' },
        }, {
          sync_budget_ms = 0, -- force async vim.uv path for all disk files
          on_loaded = function(b)
            loaded_cb_buf = b
          end,
        })

        local was_loading = vim.mbuf.is_loading(mbuf)
        local waited = vim.mbuf.wait(mbuf, 5000)
        -- Allow scheduled on_loaded callback to fire if needed
        vim.wait(1000, function()
          return loaded_cb_buf ~= nil
        end)

        local lines = vim.api.nvim_buf_get_lines(mbuf, 0, -1, false)
        local groups = vim.api.nvim_buf_get_mbuf(mbuf, {})

        -- Verify ZERO bufload happened for any of the unloaded disk files!
        local f1_loaded = vim.fn.bufloaded(f1)
        local f2_loaded = vim.fn.bufloaded(f2)
        local fcrlf_loaded = vim.fn.bufloaded(fcrlf)

        -- Verify reuse via opts.buf and validation of invalid opts.buf
        local reused = vim.mbuf.open({}, { buf = mbuf, win = false })
        local ok_bad, bad_err = pcall(vim.mbuf.open, {}, { buf = live, win = false })

        -- Verify empty open({})
        local empty_mbuf = vim.mbuf.open({}, { win = false })

        return {
          mbuf = mbuf,
          was_loading = was_loading,
          waited = waited,
          still_loading = vim.mbuf.is_loading(mbuf),
          cb_matched = loaded_cb_buf == mbuf,
          lines = lines,
          ngroups = #groups,
          f1_virtual = groups[2].is_virtual,
          f1_total = groups[2].total_lines,
          f1_loaded = f1_loaded,
          f2_loaded = f2_loaded,
          fcrlf_loaded = fcrlf_loaded,
          reused_same = reused == mbuf,
          reused_groups = #vim.api.nvim_buf_get_mbuf(reused, {}),
          ok_bad = ok_bad,
          bad_err = tostring(bad_err),
          empty_bt = vim.bo[empty_mbuf].buftype,
        }
      end, p1, p2, p_crlf, p_empty, p_missing)

      eq(true, res.was_loading)
      eq(true, res.waited)
      eq(false, res.still_loading)
      eq(true, res.cb_matched)
      eq(7, res.ngroups)
      eq(true, res.f1_virtual)
      eq(5, res.f1_total)
      eq(0, res.f1_loaded)
      eq(0, res.f2_loaded)
      eq(0, res.fcrlf_loaded)
      eq({
        'live_1',
        'live_2',
        'one_0',
        'one_1',
        'one_3',
        'one_4',
        'two_1',
        'two_2',
        'crlf_a',
        'crlf_b',
        '',
        '',
        'raw_virt_0',
      }, res.lines)
      eq(true, res.reused_same)
      eq(0, res.reused_groups)
      eq(false, res.ok_bad)
      matches('not a valid multibuffer', res.bad_err)
      eq('mbuf', res.empty_bt)
    end)

    it('performs >64 KB partial prefix reads and upgrades cleanly when accessing deeper lines', function()
      -- Create a ~160 KB file (3500 lines x ~46 bytes each)
      local big_lines = {}
      local pad = ('x'):rep(36)
      for i = 1, 3500 do
        big_lines[i] = string.format('L%04d_%s', i, pad)
      end
      local big_path = make_temp_file(big_lines, '.txt')

      local res = exec_lua(function(path)
        vim.mbuf.clear_cache(path)
        local reader = require('vim.mbuf._reader')

        -- Open only top slice [0, 5): triggers partial prefix read on >64 KB file!
        local mbuf = vim.mbuf.open({
          { path = path, start_row = 0, end_row = 5 },
        }, { sync_budget_ms = 0, win = false })
        vim.mbuf.wait(mbuf, 5000)

        local norm = reader.normalize_path(path)
        local cached_partial = reader.get_cached(norm, 4)
        local is_partial = cached_partial and cached_partial.partial
        local top_lines = vim.api.nvim_buf_get_lines(mbuf, 0, -1, false)
        local loaded_after_partial = vim.fn.bufloaded(path)

        -- Now open a deep slice [3200, 3203): upgrades the cached file transparently
        local mbuf2 = vim.mbuf.open({
          { path = path, start_row = 3200, end_row = 3203 },
        }, { sync = true, win = false })
        local deep_lines = vim.api.nvim_buf_get_lines(mbuf2, 0, -1, false)
        local loaded_after_deep = vim.fn.bufloaded(path)

        return {
          is_partial = is_partial,
          top0 = top_lines[1],
          top4 = top_lines[5],
          deep0 = deep_lines[1],
          deep2 = deep_lines[3],
          loaded_after_partial = loaded_after_partial,
          loaded_after_deep = loaded_after_deep,
        }
      end, big_path)

      eq(true, res.is_partial)
      eq(big_lines[1], res.top0)
      eq(big_lines[5], res.top4)
      eq(big_lines[3201], res.deep0)
      eq(big_lines[3203], res.deep2)
      eq(0, res.loaded_after_partial)
      eq(0, res.loaded_after_deep)
    end)
  end)

  describe('lazy viewport UI chrome (Screen:expect)', function()
    local screen --- @type test.functional.ui.screen

    it('renders headers, [+] modified badge, centered dividers, bottom indicator, and alternating region shading', function()
      screen = Screen.new(64, 14)
      screen:set_default_attr_ids({
        [1] = { foreground = Screen.colors.White, background = Screen.colors.DarkBlue }, -- MultibufHeader
        [2] = { foreground = Screen.colors.Yellow, background = Screen.colors.DarkBlue }, -- MultibufHeaderModified
        [3] = { foreground = Screen.colors.DarkCyan }, -- MultibufDivider
        [4] = { background = Screen.colors.Gray90 }, -- MultibufRegionOdd
        [5] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
      })

      command('set nonumber noshowmode noruler laststatus=0')
      command('hi MultibufHeader guifg=White guibg=DarkBlue')
      command('hi MultibufHeaderModified guifg=Yellow guibg=DarkBlue')
      command('hi MultibufDivider guifg=DarkCyan')
      command('hi MultibufRegionEven NONE')
      command('hi MultibufRegionOdd guibg=Gray90')

      local p1 = 'Xtest_mbuf_hdr.txt'
      t.write_file(
        p1,
        table.concat({
          'top_hidden',
          'alpha_one',
          'alpha_two',
          'mid_hidden_a',
          'mid_hidden_b',
          'mid_hidden_c',
          'alpha_three',
          'bot_hidden_a',
          'bot_hidden_b',
        }, '\n') .. '\n',
        true
      )
      table.insert(temp_files, p1)
      local b1 = fn.bufadd(p1)
      fn.bufload(b1)
      local base = fn.fnamemodify(p1, ':~:.')

      -- Open slice 0 = [1, 3) (1 line hidden above) and slice 1 = [6, 7) (3 hidden between, 2 hidden below)
      local mbuf = exec_lua(function(src)
        return vim.mbuf.open({
          { buf = src, slices = { { 1, 3 }, { 6, 7 } } },
        }, { win = 0 })
      end, b1)

      -- Verify single shared namespace and ZERO b:mbuf_* source vars
      local meta = exec_lua(function(src)
        local has_mbuf_var = false
        for k in pairs(vim.b[src]) do
          if vim.startswith(k, 'mbuf_') then
            has_mbuf_var = true
          end
        end
        return {
          ns_exists = vim.api.nvim_get_namespaces()['vim.mbuf.ui'] ~= nil,
          has_mbuf_var = has_mbuf_var,
        }
      end, b1)
      eq(true, meta.ns_exists)
      eq(false, meta.has_mbuf_var)

      local W = 64
      local function pad_hdr(txt)
        return txt .. (' '):rep(math.max(0, W - #txt))
      end
      local hdr_unmod = pad_hdr(' ' .. base .. ' ')
      -- Width 64: ' ↑ 1 line above ' = 16 -> left=24, right=24
      local div_above = ('─'):rep(24) .. ' ↑ 1 line above ' .. ('─'):rep(24)
      -- ' ↕ 3 lines ' = 11 -> left=26, right=27
      local div_mid = ('─'):rep(26) .. ' ↕ 3 lines ' .. ('─'):rep(27)
      -- ' ↓ 2 lines below ' = 17 -> left=23, right=24
      local div_below = ('─'):rep(23) .. ' ↓ 2 lines below ' .. ('─'):rep(24)

      -- Row 0 is cursor row (region shading skips cursor row); slice 1 (row 2) is odd -> MultibufRegionOdd ({4:})
      screen:expect(([[
        {1:%s}|
        {3:%s}|
        ^alpha_one                                                       |
        alpha_two                                                       |
        {3:%s}|
        {4:alpha_three                                                     }|
        {3:%s}|
        {5:~                                                               }|*6
                                                                        |
      ]]):format(hdr_unmod, div_above, div_mid, div_below))

      -- Modify line 1 -> header dynamically shows [+] badge in MultibufHeaderModified!
      api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'alpha_ONE' })
      local hdr_tail_len = math.max(0, W - (#base + 2) - 4)
      local hdr_tail = hdr_tail_len > 0 and ('{1:' .. (' '):rep(hdr_tail_len) .. '}') or ''
      screen:expect(([[
        {1: %s }{2:[+] }%s|
        {3:%s}|
        ^alpha_ONE                                                       |
        alpha_two                                                       |
        {3:%s}|
        {4:alpha_three                                                     }|
        {3:%s}|
        {5:~                                                               }|*6
                                                                        |
      ]]):format(base, hdr_tail, div_above, div_mid, div_below))

      -- :w clears [+] modified badge back to clean header
      command('silent write')
      screen:expect(([[
        {1:%s}|
        {3:%s}|
        ^alpha_ONE                                                       |
        alpha_two                                                       |
        {3:%s}|
        {4:alpha_three                                                     }|
        {3:%s}|
        {5:~                                                               }|*6
                                                                        |
      ]]):format(hdr_unmod, div_above, div_mid, div_below))

      -- <C-e> scrolls down normally past row-0 header/divider without snapping back
      eq(2, fn.winsaveview().topfill)
      feed('<C-e>')
      screen:expect(([[
        {3:%s}|
        ^alpha_ONE                                                       |
        alpha_two                                                       |
        {3:%s}|
        {4:alpha_three                                                     }|
        {3:%s}|
        {5:~                                                               }|*7
                                                                        |
      ]]):format(div_above, div_mid, div_below))
      eq(1, fn.winsaveview().topfill)

      feed('<C-e>')
      command('doautocmd WinScrolled | redraw!')
      eq(0, fn.winsaveview().topfill)
      screen:expect(([[
        ^alpha_ONE                                                       |
        alpha_two                                                       |
        {3:%s}|
        {4:alpha_three                                                     }|
        {3:%s}|
        {5:~                                                               }|*8
                                                                        |
      ]]):format(div_mid, div_below))

      -- Editing row 0 while intentionally scrolled to topfill=0 does NOT snap back
      api.nvim_buf_set_lines(mbuf, 0, 1, false, { 'alpha_ONE' })
      command('redraw!')
      eq(0, fn.winsaveview().topfill)

      -- detach_ui removes all vim.mbuf.ui extmarks cleanly
      exec_lua(function(m)
        vim.mbuf.detach_ui(m)
      end, mbuf)
      screen:expect([[
        ^alpha_ONE                                                       |
        alpha_two                                                       |
        alpha_three                                                     |
        {5:~                                                               }|*10
                                                                        |
      ]])
    end)

    it('renders expander_max_lines dimmed gap preview, custom render_header/render_divider, and hl_transform', function()
      screen = Screen.new(36, 11)
      screen:set_default_attr_ids({
        [1] = { foreground = Screen.colors.Green }, -- CustomHdr / MultibufHeader
        [2] = { foreground = Screen.colors.Brown }, -- MultibufGapPreview
        [3] = { foreground = Screen.colors.DarkCyan }, -- CustomDiv / MultibufDivider
        [4] = { background = Screen.colors.Yellow }, -- PickerFocus
        [5] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
      })

      command('set nonumber noshowmode noruler laststatus=0')
      command('set runtimepath^=' .. fn.fnameescape(t.paths.test_build_dir .. '/bin/nvim'))
      command('hi MultibufHeader guifg=Green')
      command('hi MultibufGapPreview guifg=Brown')
      command('hi MultibufDivider guifg=DarkCyan')
      command('hi PickerFocus guibg=Yellow')

      local b1 = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(b1, 0, -1, false, {
        'line_zero',
        'gap_one',
        'gap_two',
        'line_three',
        'tail_1',
        'tail_2',
        'tail_3',
        'tail_4',
      })

      exec_lua(function(src)
        local mbuf = vim.mbuf.open({
          { buf = src, slices = { { 0, 1 }, { 3, 4 } }, id = 'demo' },
        }, {
          win = 0,
          ui = {
            region_shading = false,
            expander_max_lines = 2, -- 2-line gap previews inline; 4-line bottom gap uses custom render_divider!
            render_header = function(info)
              return 'HDR:' .. info.id
            end,
            render_divider = function(info)
              return string.format('DIV:%s:%d', info.direction, info.count)
            end,
          },
        })
        -- Set hl_transform applying PickerFocus base_hl to slice 1 (slice_idx == 1)
        vim.mbuf.set_hl_transform(mbuf, function(info)
          if info.slice_idx == 1 then
            return { base_hl = 'PickerFocus' }
          end
          return nil
        end)
      end, b1)

      screen:expect([[
        {1:HDR:demo}                            |
        ^line_zero                           |
        {2:gap_one}                             |
        {2:gap_two}                             |
        {4:line_three                          }|
        {3:DIV:below:4}                         |
        {5:~                                   }|*4
                                            |
      ]])
    end)

    it('keeps multi-mbuf and multi-window chrome independent and prunes off-screen marks lazily', function()
      screen = Screen.new(41, 10)
      screen:set_default_attr_ids({
        [1] = { foreground = Screen.colors.White, background = Screen.colors.DarkBlue }, -- MultibufHeader
        [2] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
        [3] = { reverse = true }, -- VertSplit / WinSeparator
      })

      command('set nonumber noshowmode noruler laststatus=0')
      command('set runtimepath^=' .. fn.fnameescape(t.paths.test_build_dir .. '/bin/nvim'))
      command('hi MultibufHeader guifg=White guibg=DarkBlue')
      command('hi WinSeparator gui=reverse')

      local b1 = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(b1, 0, -1, false, { 'left_alpha' })
      local b2 = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(b2, 0, -1, false, { 'right_beta' })

      -- Two distinct mbufs side-by-side in vertical split: zero missing or duplicate headers!
      exec_lua(function(s1, s2)
        vim.mbuf.open({ { buf = s1, start_row = 0, end_row = 1, id = 'LEFT' } }, {
          win = 0,
          ui = { region_shading = false },
        })
        vim.mbuf.open({ { buf = s2, start_row = 0, end_row = 1, id = 'RIGHT' } }, {
          split = 'vertical',
          ui = { region_shading = false },
        })
      end, b1, b2)

      screen:expect([[
        {1: RIGHT              }{3:│}{1: LEFT               }|
        ^right_beta          {3:│}left_alpha          |
        {2:~                   }{3:│}{2:~                   }|*7
                                                 |
      ]])

      -- Lazy viewport pruning + multi-window independence on a 120-slice mbuf
      local pruning = exec_lua(function()
        vim.cmd('only')
        local items = {}
        for i = 1, 120 do
          items[i] = { lines = { 'slice_' .. i }, start_row = 0, id = 'S' .. i }
        end
        local mbuf = vim.mbuf.open(items, { win = 0, ui = { region_shading = false } })
        vim.cmd('redraw!')
        local ui_ns = vim.api.nvim_get_namespaces()['vim.mbuf.ui']
        local marks_top = #vim.api.nvim_buf_get_extmarks(mbuf, ui_ns, 0, -1, {})

        -- Open second window viewing the bottom of the same mbuf
        vim.cmd('vsplit')
        vim.api.nvim_win_set_cursor(0, { 120, 0 })
        vim.cmd('redraw!')
        local marks_two_wins = #vim.api.nvim_buf_get_extmarks(mbuf, ui_ns, 0, -1, {})

        -- Close first window so only bottom viewport remains -> top marks must be pruned!
        vim.cmd('only')
        vim.cmd('redraw!')
        local marks_bot_only = #vim.api.nvim_buf_get_extmarks(mbuf, ui_ns, 0, -1, {})
        local top_row_marks = #vim.api.nvim_buf_get_extmarks(mbuf, ui_ns, { 0, 0 }, { 5, 0 }, {})

        return {
          marks_top = marks_top,
          marks_two_wins = marks_two_wins,
          marks_bot_only = marks_bot_only,
          top_row_marks = top_row_marks,
        }
      end)

      -- Must materialize only a small viewport-windowed subset, never all 120!
      ok(pruning.marks_top > 0 and pruning.marks_top < 35)
      ok(pruning.marks_two_wins > pruning.marks_top and pruning.marks_two_wins < 70)
      ok(pruning.marks_bot_only < pruning.marks_two_wins)
      eq(0, pruning.top_row_marks)
    end)
  end)

  describe('virtual-slice Treesitter highlighting (Screen:expect)', function()
    local screen --- @type test.functional.ui.screen

    it('highlights normal unloaded Lua files, >2000-line huge Lua files, and in-memory virtual slices with zero bufload', function()
      screen = Screen.new(40, 10)
      screen:set_default_attr_ids({
        [1] = { foreground = Screen.colors.Magenta }, -- @keyword.lua
        [2] = { foreground = Screen.colors.Green }, -- @string.lua
        [3] = { foreground = Screen.colors.Brown }, -- @comment.lua
        [4] = { foreground = Screen.colors.Cyan }, -- Remapped hl_fn
        [5] = { bold = true, foreground = Screen.colors.Blue }, -- EndOfBuffer
      })

      command('set nonumber noshowmode noruler laststatus=0')
      command('set runtimepath^=' .. fn.fnameescape(t.paths.test_build_dir .. '/bin/nvim'))
      exec_lua(function()
        vim.api.nvim_set_hl(0, '@keyword.lua', { foreground = 'Magenta' })
        vim.api.nvim_set_hl(0, '@string.lua', { foreground = 'Green' })
        vim.api.nvim_set_hl(0, '@comment.lua', { foreground = 'Brown' })
        vim.api.nvim_set_hl(0, 'RemappedHl', { foreground = 'Cyan' })
        vim.treesitter.query.set('lua', 'highlights', [[
          "local" @keyword
          "return" @keyword
          (string) @string
          (comment) @comment
        ]])
      end)

      -- 1. Normal unloaded Lua file (<= 2000 lines)
      local normal_lua = make_temp_file({
        '-- header comment',
        'local greet = "hello"',
        'return greet',
      }, '.lua')

      -- 2. Huge unloaded Lua file (> 2000 lines) testing bounded [start-80, end+20] context window
      local huge_lines = {}
      for i = 1, 2150 do
        huge_lines[i] = string.format('local v_%d = %d', i, i)
      end
      huge_lines[2100] = '-- deep huge comment'
      huge_lines[2101] = 'local huge_s = "deep"'
      huge_lines[2102] = 'return huge_s'
      local huge_lua = make_temp_file(huge_lines, '.lua')

      local mbuf = exec_lua(function(f_norm, f_huge)
        vim.mbuf.clear_cache()
        local b = vim.mbuf.open({
          { path = f_norm, start_row = 0, end_row = 3 },
          { path = f_huge, start_row = 2099, end_row = 2102 },
          { lines = { 'local mem = "virt"' }, filetype = 'lua', start_row = 0 },
        }, {
          win = 0,
          sync = true,
          ui = {
            headers = false,
            dividers = false,
            bottom_indicator = false,
            region_shading = false,
            virtual_treesitter = true,
          },
        })
        return b
      end, normal_lua, huge_lua)

      screen:expect([[
        {3:^-- header comment}                       |
        {1:local} greet = {2:"hello"}                   |
        {1:return} greet                            |
        {3:-- deep huge comment}                    |
        {1:local} huge_s = {2:"deep"}                   |
        {1:return} huge_s                           |
        {1:local} mem = {2:"virt"}                      |
        {5:~                                       }|*2
                                                |
      ]])

      -- Verify ZERO bufload occurred for either file!
      eq(0, fn.bufloaded(normal_lua))
      eq(0, fn.bufloaded(huge_lua))

      -- Verify hl_transform.hl_fn remaps virtual TS highlight groups on slice 2 (in-memory)
      exec_lua(function(m)
        vim.mbuf.set_hl_transform(m, function(info)
          if info.group_idx == 2 then
            return {
              hl_fn = function()
                return 'RemappedHl'
              end,
            }
          end
          return nil
        end)
      end, mbuf)

      screen:expect([[
        {3:^-- header comment}                       |
        {1:local} greet = {2:"hello"}                   |
        {1:return} greet                            |
        {3:-- deep huge comment}                    |
        {1:local} huge_s = {2:"deep"}                   |
        {1:return} huge_s                           |
        {4:local} mem = {4:"virt"}                      |
        {5:~                                       }|*2
                                                |
      ]])
    end)
  end)

  describe('promote, enable_auto_promote, expand/shrink, and regressions (#35/#38)', function()
    it('promotes virtual groups atomically (single, multi-slice, merge_conflict, multi-window cursor preservation) and auto-promotes on InsertEnter', function()
      local p1 = make_temp_file({ 'p1_0', 'p1_1', 'p1_2', 'p1_3', 'p1_4', 'p1_5' }, '.txt')
      local p2 = make_temp_file({ 'p2_0', 'p2_1', 'p2_2' }, '.txt')

      local res = exec_lua(function(f1, f2)
        -- Multi-slice virtual group for f1 + second virtual group for f2
        local mbuf = vim.mbuf.open({
          { path = f1, slices = { { 0, 2 }, { 4, 6 } } },
          { path = f2, start_row = 0, end_row = 2 },
        }, { win = 0, sync = true, ui = false })

        local w1 = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_cursor(w1, { 4, 2 }) -- row 3 ('p1_5')
        vim.cmd('vsplit')
        local w2 = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_cursor(w2, { 6, 1 }) -- row 5 ('p2_1')

        local before_loaded = vim.fn.bufloaded(f1)
        local sbuf1 = vim.mbuf.promote(mbuf, 3)
        local after_loaded = vim.fn.bufloaded(f1)
        local g0 = vim.api.nvim_buf_get_mbuf(mbuf, {})[1]

        -- Cursors preserved in both windows!
        local c1 = vim.api.nvim_win_get_cursor(w1)
        local c2 = vim.api.nvim_win_get_cursor(w2)

        -- Now add a second ungrouped multi-slice virtual group for SAME f1 (exercises merge_conflict path!)
        local mbuf2 = vim.mbuf.open({
          { buf = sbuf1, start_row = 0, end_row = 1 },
          { path = f1, slices = { { 2, 3 }, { 4, 5 } } },
        }, { win = false, sync = true, prefer_live = false, group = false, ui = false })
        -- Force group 0 to be live sbuf1 and group 1 to be virtual multi-slice for f1
        vim.api.nvim_buf_set_mbuf(mbuf2, {
          { buf = sbuf1, slices = { { 0, 1 } } },
          {
            slices = {
              { lines = { 'p1_2' }, start_row = 2 },
              { lines = { 'p1_4' }, start_row = 4 },
            },
            path = f1,
            total_lines = 6,
          },
        }, {})
        vim.mbuf.promote(mbuf2, 1)
        local m2_groups = vim.api.nvim_buf_get_mbuf(mbuf2, {})

        -- Close split and enable_auto_promote on mbuf for group 1 (f2, still virtual!)
        vim.cmd('only')
        vim.mbuf.enable_auto_promote(mbuf)
        vim.api.nvim_win_set_cursor(0, { 5, 0 }) -- row 4 ('p2_0', virtual)
        local f2_loaded_before = vim.fn.bufloaded(f2)

        return {
          mbuf = mbuf,
          before_loaded = before_loaded,
          after_loaded = after_loaded,
          sbuf1 = sbuf1,
          g0_virtual = g0.is_virtual,
          g0_buf = g0.buf,
          g0_nslices = #g0.slices,
          c1 = c1,
          c2 = c2,
          m2_ngroups = #m2_groups,
          m2_g1_virtual = m2_groups[2].is_virtual,
          m2_g1_nslices = #m2_groups[2].slices,
          f2_loaded_before = f2_loaded_before,
        }
      end, p1, p2)

      eq(0, res.before_loaded)
      eq(1, res.after_loaded)
      eq(false, res.g0_virtual)
      eq(res.sbuf1, res.g0_buf)
      eq(2, res.g0_nslices)
      eq({ 4, 2 }, res.c1)
      eq({ 6, 1 }, res.c2)
      -- merge_conflict preserved distinct 2 groups with both slices intact!
      eq(2, res.m2_ngroups)
      eq(false, res.m2_g1_virtual)
      eq(2, res.m2_g1_nslices)
      eq(0, res.f2_loaded_before)

      -- Enter Insert mode on virtual group 1 (f2) -> InsertEnter auto-promotes and allows editing!
      feed('iAUTO_<Esc>')
      eq(1, fn.bufloaded(p2))
      local b2 = fn.bufnr(p2)
      eq('AUTO_p2_0', api.nvim_buf_get_lines(b2, 0, 1, false)[1])
      eq(false, api.nvim_buf_get_slice_info(res.mbuf, 4, {}).is_virtual)
    end)

    it('supports expand and shrink on live, disk-backed virtual (zero bufload), and in-memory virtual slices', function()
      local p1 = make_temp_file({
        'v0',
        'v1',
        'v2',
        'v3',
        'v4',
        'v5',
        'v6',
        'v7',
        'v8',
        'v9',
      }, '.txt')

      local res = exec_lua(function(path)
        local live = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(live, 0, -1, false, {
          'l0',
          'l1',
          'l2',
          'l3',
          'l4',
          'l5',
          'l6',
          'l7',
        })

        local mbuf = vim.mbuf.open({
          { buf = live, start_row = 3, end_row = 5 }, -- l3, l4
          { path = path, start_row = 4, end_row = 6 }, -- v4, v5
          { lines = { 'm0', 'm1', 'm2', 'm3' }, start_row = 10 }, -- in-memory virtual
        }, { win = 0, sync = true, ui = false })

        -- 1. Live expand (asymmetric 1 above, 2 below) -> [2, 7)
        vim.mbuf.expand(mbuf, 0, 1, 2)
        local live_after_exp = vim.api.nvim_buf_get_mbuf(mbuf, {})[1].slices[1]
        -- Live shrink (symmetric 1) -> [3, 6)
        vim.mbuf.shrink(mbuf, 0, 1)
        local live_after_shr = vim.api.nvim_buf_get_mbuf(mbuf, {})[1].slices[1]

        -- 2. Disk-backed virtual expand/shrink with ZERO bufload
        local v_row = vim.api.nvim_buf_get_mbuf(mbuf, {})[2].slice_start
        vim.mbuf.expand(mbuf, v_row, 2, 2) -- [2, 8)
        local v_after_exp = vim.api.nvim_buf_get_mbuf(mbuf, {})[2].slices[1]
        vim.mbuf.shrink(mbuf, v_row, 1, 2) -- [3, 6)
        local v_after_shr = vim.api.nvim_buf_get_mbuf(mbuf, {})[2].slices[1]
        local v_loaded = vim.fn.bufloaded(path)

        -- 3. In-memory virtual: expand returns false; shrink trims; shrink to 0 deletes slice
        local m_row = vim.api.nvim_buf_get_mbuf(mbuf, {})[3].slice_start
        local mem_exp_ok = vim.mbuf.expand(mbuf, m_row, 1, 1)
        local mem_shr_ok = vim.mbuf.shrink(mbuf, m_row, 1, 1) -- leaves m1, m2
        local mem_lines_mid = vim.api.nvim_buf_get_lines(
          mbuf,
          vim.api.nvim_buf_get_mbuf(mbuf, {})[3].slice_start,
          vim.api.nvim_buf_get_mbuf(mbuf, {})[3].slice_end,
          false
        )
        vim.mbuf.shrink(mbuf, vim.api.nvim_buf_get_mbuf(mbuf, {})[3].slice_start, 5, 5) -- deletes group 2
        local final_ngroups = #vim.api.nvim_buf_get_mbuf(mbuf, {})

        return {
          live_after_exp = live_after_exp,
          live_after_shr = live_after_shr,
          v_after_exp = v_after_exp,
          v_after_shr = v_after_shr,
          v_loaded = v_loaded,
          mem_exp_ok = mem_exp_ok,
          mem_shr_ok = mem_shr_ok,
          mem_lines_mid = mem_lines_mid,
          final_ngroups = final_ngroups,
        }
      end, p1)

      eq(2, res.live_after_exp.src_start)
      eq(7, res.live_after_exp.src_end)
      eq(3, res.live_after_shr.src_start)
      eq(6, res.live_after_shr.src_end)
      eq(2, res.v_after_exp.src_start)
      eq(8, res.v_after_exp.src_end)
      eq(3, res.v_after_shr.src_start)
      eq(6, res.v_after_shr.src_end)
      eq(0, res.v_loaded)
      eq(false, res.mem_exp_ok)
      eq(true, res.mem_shr_ok)
      eq({ 'm1', 'm2' }, res.mem_lines_mid)
      eq(2, res.final_ngroups)
    end)

    it('regression (#35): virtual multi-slice expand on >64 KB file preserves distant slices after cache eviction', function()
      local lines = {}
      local pad = ('p'):rep(24)
      for i = 1, 4000 do
        lines[i] = string.format('line_%04d_%s', i, pad)
      end
      local big_path = make_temp_file(lines, '.txt')

      local res = exec_lua(function(path)
        local mbuf = vim.mbuf.open({
          { path = path, slices = { { 0, 5 }, { 3500, 3505 } } },
        }, { sync = true, win = false, ui = false })

        -- Evict cache so resize_slice must re-read from disk
        vim.mbuf.clear_cache(path)
        vim.mbuf.expand(mbuf, 0, 0, 2) -- slice 0 becomes [0, 7); slice 1 MUST remain [3500, 3505)!

        local groups = vim.api.nvim_buf_get_mbuf(mbuf, {})
        return {
          total_lines = vim.api.nvim_buf_line_count(mbuf),
          slices = groups[1].slices,
          all_lines = vim.api.nvim_buf_get_lines(mbuf, 0, -1, false),
          loaded = vim.fn.bufloaded(path),
        }
      end, big_path)

      eq(12, res.total_lines)
      eq(2, #res.slices)
      eq(0, res.slices[1].src_start)
      eq(7, res.slices[1].src_end)
      eq(3500, res.slices[2].src_start)
      eq(3505, res.slices[2].src_end)
      eq(lines[1], res.all_lines[1])
      eq(lines[7], res.all_lines[7])
      eq(lines[3501], res.all_lines[8])
      eq(lines[3505], res.all_lines[12])
      eq(0, res.loaded)
    end)

    it('regression (#35 & #38): ungrouped id==nil promote and mid-flight deletion never cancel or hijack sibling async groups', function()
      local p1 = make_temp_file({
        'dup_1',
        'dup_2',
        'dup_3',
        'dup_4',
        'dup_5',
        'dup_6',
        'dup_7',
        'dup_8',
        'dup_9',
      }, '.txt')
      local p2 = make_temp_file({
        'd1',
        'd2',
        'd3',
        'd4',
        'd5',
        'd6',
        'd7',
        'd8',
        'd9',
      }, '.txt')

      local res = exec_lua(function(f1, f2)
        vim.mbuf.clear_cache()

        -- Case A (#35): 2 ungrouped id==nil items for same unloaded file; promote group 0 before async finishes
        local m_promo = vim.mbuf.open({
          { path = f1, start_row = 0, end_row = 2 },
          { path = f1, start_row = 4, end_row = 6 },
        }, { group = false, sync_budget_ms = 0, win = false, ui = false })
        vim.mbuf.promote(m_promo, 0)
        vim.mbuf.wait(m_promo, 5000)
        local promo_lines = vim.api.nvim_buf_get_lines(m_promo, 0, -1, false)

        -- Case B (#38): 3 ungrouped id==nil pending groups (0..2, 3..5, 6..8); delete group 0 before async finishes
        local m_del = vim.mbuf.open({
          { path = f2, start_row = 0, end_row = 2 },
          { path = f2, start_row = 3, end_row = 5 },
          { path = f2, start_row = 6, end_row = 8 },
        }, { group = false, sync_budget_ms = 0, win = false, ui = false })
        vim.api.nvim_buf_del_slice(m_del, { group = 0 })
        vim.mbuf.wait(m_del, 5000)
        local del_lines = vim.api.nvim_buf_get_lines(m_del, 0, -1, false)
        local del_groups = vim.api.nvim_buf_get_mbuf(m_del, {})

        return {
          promo_lines = promo_lines,
          del_lines = del_lines,
          del_ngroups = #del_groups,
          del_g0_start = del_groups[1].slices[1].src_start,
          del_g1_start = del_groups[2].slices[1].src_start,
        }
      end, p1, p2)

      -- Group 1 must NOT be left stuck as blank placeholders!
      eq({ 'dup_1', 'dup_2', 'dup_5', 'dup_6' }, res.promo_lines)

      -- Surviving groups must keep exact 3..5 ('d4','d5') and 6..8 ('d7','d8'), never hijacked by deleted 0..2!
      eq(2, res.del_ngroups)
      eq(3, res.del_g0_start)
      eq(6, res.del_g1_start)
      eq({ 'd4', 'd5', 'd7', 'd8' }, res.del_lines)
    end)
  end)

  describe('jump_to_source, from_qflist, LSP Locations, and ftplugin/multibuffer.lua', function()
    it('jumps to live and unloaded virtual sources with exact (lnum, col) and jumplist <C-o> return', function()
      local p1 = make_temp_file({ 'line_0', 'line_1', 'target_abcdef', 'line_3' }, '.lua')

      local mbuf = exec_lua(function(path)
        local m = vim.mbuf.open({
          { path = path, start_row = 1, end_row = 4 },
        }, { win = 0, sync = true, ui = false })
        -- Row 1 in mbuf = line 2 ('target_abcdef', 1-based line 3 in source), col 7 ('a')
        vim.api.nvim_win_set_cursor(0, { 2, 7 })
        return m
      end, p1)

      eq(0, fn.bufloaded(p1))
      local jumped = exec_lua('return vim.mbuf.jump_to_source(0)')
      eq(true, jumped)
      eq(1, fn.bufloaded(p1))
      eq(fn.bufnr(p1), api.nvim_get_current_buf())
      eq({ 3, 7 }, api.nvim_win_get_cursor(0))

      -- <C-o> jumps back to the multibuffer via jumplist entry
      feed('<C-o>')
      eq(mbuf, api.nvim_get_current_buf())

      -- jump_to_source with split and reuse_win
      local reused_win = exec_lua(function()
        vim.mbuf.jump_to_source(0, { split = 'vertical' })
        local src_win = vim.api.nvim_get_current_win()
        vim.cmd('wincmd p') -- back to mbuf win
        local mbuf_win = vim.api.nvim_get_current_win()
        vim.mbuf.jump_to_source(mbuf_win, { reuse_win = true })
        return vim.api.nvim_get_current_win() == src_win
      end)
      eq(true, reused_win)
    end)

    it('opens quickfix lists, location lists, and LSP Location/LocationLink arrays with context', function()
      local p1 = make_temp_file({ 'q0', 'q1', 'q2', 'q3_MATCH', 'q4', 'q5', 'q6' }, '.lua')
      local p2 = make_temp_file({ 'r0', 'r1_DEF', 'r2', 'r3', 'r4_LINK', 'r5' }, '.lua')

      local res = exec_lua(function(f1, f2)
        -- 1. Quickfix list (default context = 2 around lnum 4 -> rows [1, 6))
        vim.fn.setqflist({
          { filename = f1, lnum = 4, text = 'match' },
        })
        local m_qf = vim.mbuf.from_qflist({ win = false, sync = true, ui = false })
        local qf_lines = vim.api.nvim_buf_get_lines(m_qf, 0, -1, false)

        -- 2. Location list (loclist = true, explicit context = 1 around lnum 2 -> rows [0, 3))
        vim.fn.setloclist(0, {
          { filename = f2, lnum = 2, text = 'loc' },
        })
        local m_loc = vim.mbuf.from_qflist({
          loclist = true,
          context = 1,
          win = false,
          sync = true,
          ui = false,
        })
        local loc_lines = vim.api.nvim_buf_get_lines(m_loc, 0, -1, false)

        -- 3. LSP Location & LocationLink with context = 1
        local uri1 = vim.uri_from_fname(f1)
        local uri2 = vim.uri_from_fname(f2)
        local m_lsp = vim.mbuf.open({
          {
            uri = uri1,
            range = {
              start = { line = 3, character = 0 },
              ['end'] = { line = 3, character = 8 },
            },
          },
          {
            targetUri = uri2,
            targetRange = {
              start = { line = 0, character = 0 },
              ['end'] = { line = 5, character = 2 },
            },
            targetSelectionRange = {
              start = { line = 4, character = 0 },
              ['end'] = { line = 4, character = 7 },
            },
          },
        }, { context = 1, win = false, sync = true, ui = false })
        local lsp_lines = vim.api.nvim_buf_get_lines(m_lsp, 0, -1, false)

        return {
          qf_lines = qf_lines,
          loc_lines = loc_lines,
          lsp_lines = lsp_lines,
        }
      end, p1, p2)

      eq({ 'q1', 'q2', 'q3_MATCH', 'q4', 'q5' }, res.qf_lines)
      eq({ 'r0', 'r1_DEF', 'r2' }, res.loc_lines)
      eq({ 'q2', 'q3_MATCH', 'q4', 'r3', 'r4_LINK', 'r5' }, res.lsp_lines)
    end)

    it('installs ftplugin/multibuffer.lua mappings (<CR>, ]], [[) and cleans up via b:undo_ftplugin', function()
      local p1 = make_temp_file({ 'g1_0', 'g1_1', 'g1_2', 'g1_3', 'g1_4' }, '.txt')
      local p2 = make_temp_file({ 'g2_0', 'g2_1' }, '.txt')
      local p3 = make_temp_file({ 'g3_0', 'g3_1' }, '.txt')

      command('filetype plugin on')

      local mbuf = exec_lua(function(f1, f2, f3)
        return vim.mbuf.open({
          { path = f1, slices = { { 0, 2 }, { 3, 5 } } }, -- group 0: rows 0..3 (1-based 1..4)
          { path = f2, start_row = 0, end_row = 2 }, -- group 1: rows 4..5 (1-based 5..6)
          { path = f3, start_row = 0, end_row = 2 }, -- group 2: rows 6..7 (1-based 7..8)
        }, { win = 0, sync = true, ui = false })
      end, p1, p2, p3)

      eq('multibuffer', api.nvim_get_option_value('filetype', { buf = mbuf }))

      -- ]] jumps across multi-slice group 0 straight to start of group 1 (line 5), then group 2 (line 7)
      api.nvim_win_set_cursor(0, { 1, 0 })
      feed(']]')
      eq(5, api.nvim_win_get_cursor(0)[1])
      feed(']]')
      eq(7, api.nvim_win_get_cursor(0)[1])

      -- [[ from middle of group 2 (line 8) jumps first to start of group 2 (line 7), then group 1 (line 5), then group 0 (line 1)
      api.nvim_win_set_cursor(0, { 8, 0 })
      feed('[[')
      eq(7, api.nvim_win_get_cursor(0)[1])
      feed('2[[')
      eq(1, api.nvim_win_get_cursor(0)[1])

      -- Visual mode ]] motion works
      feed('V]]<Esc>')
      eq(5, api.nvim_win_get_cursor(0)[1])

      -- <CR> jumps to source file p2 line 1!
      feed('<CR>')
      eq(fn.bufnr(p2), api.nvim_get_current_buf())
      eq(1, api.nvim_win_get_cursor(0)[1])

      -- Return to mbuf and verify b:undo_ftplugin cleanly unmaps <CR>, ]], [[ when changing filetype
      api.nvim_win_set_buf(0, mbuf)
      ok(fn.maparg('<CR>', 'n', false, true).buffer == 1)
      ok(fn.maparg(']]', 'n', false, true).buffer == 1)
      ok(fn.maparg('[[', 'n', false, true).buffer == 1)

      command('setfiletype text')
      eq({}, fn.maparg('<CR>', 'n', false, true))
      eq({}, fn.maparg(']]', 'n', false, true))
      eq({}, fn.maparg('[[', 'n', false, true))
      eq({}, fn.maparg(']]', 'x', false, true))
      eq({}, fn.maparg('[[', 'x', false, true))

      -- Respects g:no_multibuffer_maps = 1
      command('let g:no_multibuffer_maps = 1')
      local m_nomap = exec_lua('return vim.mbuf.create({ ui = false })')
      api.nvim_win_set_buf(0, m_nomap)
      eq({}, fn.maparg('<CR>', 'n', false, true))
      eq({}, fn.maparg(']]', 'n', false, true))
      assert_alive()
    end)

    it('supports priority_key, targeted ensure_loaded, refresh_ui, and large multi-slice async batches', function()
      local paths = {}
      local items = {}
      for i = 1, 30 do
        local p = make_temp_file({
          ('f%d_0'):format(i),
          ('f%d_1'):format(i),
          ('f%d_2'):format(i),
          ('f%d_3'):format(i),
        }, '.txt')
        paths[i] = p
        items[i] = {
          path = p,
          id = 'grp_' .. i,
          slices = { { 0, 1 }, { 2, 4 } },
        }
      end

      local res = exec_lua(function(all_items, deep_path, target_path)
        vim.mbuf.clear_cache()

        -- 1. With sync_budget_ms = 0.01 and priority_key pointing at deep file #25,
        -- file #25 is read synchronously BEFORE waiting while file #1 stays queued.
        local m1 = vim.mbuf.open(all_items, {
          win = false,
          sync_budget_ms = 0.01,
          priority_key = deep_path,
          ui = false,
        })
        local deep_row = vim.api.nvim_buf_get_mbuf(m1, {})[25].slices[1].slice_start
        local deep_line_immediate = vim.api.nvim_buf_get_lines(m1, deep_row, deep_row + 1, false)[1]

        -- 2. Targeted ensure_loaded loads ONLY target_path immediately with 0 bufload
        vim.mbuf.ensure_loaded(m1, target_path)
        local tgt_row = vim.api.nvim_buf_get_mbuf(m1, {})[18].slices[2].slice_start
        local tgt_line_immediate = vim.api.nvim_buf_get_lines(m1, tgt_row, tgt_row + 1, false)[1]
        local still_loading_other = vim.mbuf.is_loading(m1)

        -- 3. Large (>20) multi-slice async batch completes cleanly
        local done_cb = false
        local m2 = vim.mbuf.open(all_items, {
          win = false,
          sync_budget_ms = 0,
          ui = false,
          on_loaded = function()
            done_cb = true
          end,
        })
        -- Ensure wait() completes and invokes on_loaded cleanly
        local ok_wait = vim.mbuf.wait(m2, 5000) and vim.mbuf.wait(m1, 5000)
        local m2_last = vim.api.nvim_buf_get_lines(m2, -2, -1, false)[1]

        -- 4. refresh_ui re-evaluates custom render_header in place without resetting hl_transform
        local hdr_label = 'HDR_V1'
        local m3 = vim.mbuf.create({
          groups = {
            { lines = { 'alpha', 'beta' }, path = 'a.txt' },
          },
          ui = {
            render_header = function()
              return { { { hdr_label, 'MultibufHeader' } } }
            end,
          },
        })
        vim.api.nvim_win_set_buf(0, m3)
        vim.cmd('redraw!')
        local xform_hits = 0
        vim.mbuf.set_hl_transform(m3, function()
          xform_hits = xform_hits + 1
          return nil
        end)
        local hits_before = xform_hits
        hdr_label = 'HDR_V2'
        vim.mbuf.refresh_ui(m3, true)
        vim.cmd('redraw!')

        local ns_ui = vim.api.nvim_get_namespaces()['vim.mbuf.ui']
        local marks = vim.api.nvim_buf_get_extmarks(m3, ns_ui, 0, -1, { details = true })
        local saw_v2 = false
        for _, m in ipairs(marks) do
          local vl = m[4] and m[4].virt_lines
          if vl and vl[1] and vl[1][1] and vl[1][1][1] == 'HDR_V2' then
            saw_v2 = true
          end
        end

        return {
          deep_line = deep_line_immediate,
          tgt_line = tgt_line_immediate,
          still_loading_other = still_loading_other,
          ok_wait = ok_wait,
          done_cb = done_cb,
          m2_last = m2_last,
          saw_v2 = saw_v2,
          xform_preserved = xform_hits > hits_before,
        }
      end, items, paths[25], paths[18])

      eq('f25_0', res.deep_line)
      eq('f18_2', res.tgt_line)
      eq(true, res.still_loading_other)
      eq(true, res.ok_wait)
      eq(true, res.done_cb)
      eq('f30_3', res.m2_last)
      eq(true, res.saw_v2)
      eq(true, res.xform_preserved)
    end)
  end)
end)
