local api = vim.api
local highlight = require('vim.mbuf._highlight')
local reader = require('vim.mbuf._reader')

local M = {}

-- Single shared private namespace for all multibuffer UI chrome and ephemeral shading.
-- Zero per-window namespaces, zero `b:mbuf_*` source buffer vars, zero Vimscript statusline eval.
local ui_ns = api.nvim_create_namespace('vim.mbuf.ui')
M.ns = ui_ns

local VIEWPORT_PAD = 8
local CHROME_PRIORITY = 20001

--- @class vim.mbuf.RenderContext
--- @field buf integer Multibuffer handle
--- @field win integer Window handle (or 0 if headless/detached)
--- @field width integer Window width in screen cells
--- @field textoff integer Gutter/left-column offset in screen cells
--- @field opts vim.mbuf.UIOpts Resolved UI options

--- @class vim.mbuf.SliceRenderInfo
--- @field buf integer Source buffer handle (0 for virtual slices)
--- @field id? string Optional group id
--- @field path? string Optional file path
--- @field filetype? string Optional filetype
--- @field is_virtual boolean
--- @field show_lnum boolean
--- @field src_row integer
--- @field src_start integer
--- @field src_end integer
--- @field slice_start integer
--- @field slice_end integer
--- @field group_idx integer
--- @field slice_idx integer
--- @field total_lines integer
--- @field hidden_above integer
--- @field hidden_below integer
--- @field prev_src_end integer
--- @field next_src_start integer
--- @field is_last_slice boolean True if this is the final slice of its group
--- @field modified boolean True if backing live buffer is modified
--- @field display_name string Formatted filename / label for display

--- @class vim.mbuf.DividerRenderInfo : vim.mbuf.SliceRenderInfo
--- @field direction 'above'|'below'|'both'
--- @field count integer Number of hidden lines in this gap
--- @field gap_start integer 0-indexed source start row of the hidden gap

--- @alias vim.mbuf.HlTransformResult { hl_fn?: (fun(hl_group: string): string?), base_hl?: string? }
--- @alias vim.mbuf.HlTransformFn fun(info: vim.mbuf.SliceRenderInfo): vim.mbuf.HlTransformResult?

--- @class vim.mbuf.UIOpts
--- @field headers? boolean Render group headers above each group's first slice (default: true)
--- @field dividers? boolean Render top-of-file and inter-slice hidden-line dividers (default: true)
--- @field bottom_indicator? boolean Render bottom-of-file hidden-line indicator (default: true)
--- @field region_shading? boolean Alternating even/odd ephemeral slice backgrounds (default: true)
--- @field region_hl_even? string Highlight group for even slices (default: 'MultibufRegionEven')
--- @field region_hl_odd? string Highlight group for odd slices (default: 'MultibufRegionOdd')
--- @field region_hl_odd_adjust? integer RGB contrast step for default odd bg (default: 12)
--- @field expander_max_lines? integer Show dimmed gap preview when hidden lines <= N (default: 0)
--- @field expander_signs? { above: string, below: string, both: string }
--- @field virtual_treesitter? boolean Enable Treesitter highlighting on virtual slices (default: true)
--- @field render_header? fun(info: vim.mbuf.SliceRenderInfo, ctx: vim.mbuf.RenderContext): table|string|nil
--- @field render_divider? fun(info: vim.mbuf.DividerRenderInfo, ctx: vim.mbuf.RenderContext): table|string|nil

--- @type vim.mbuf.UIOpts
M.defaults = {
  headers = true,
  dividers = true,
  bottom_indicator = true,
  region_shading = true,
  region_hl_even = 'MultibufRegionEven',
  region_hl_odd = 'MultibufRegionOdd',
  region_hl_odd_adjust = 12,
  expander_max_lines = 0,
  expander_signs = {
    above = '↑',
    below = '↓',
    both = '↕',
  },
  virtual_treesitter = true,
  render_header = nil,
  render_divider = nil,
}

--- @class vim.mbuf.UIState
--- @field opts vim.mbuf.UIOpts
--- @field user_opts vim.mbuf.UIOpts
--- @field hl_transform? vim.mbuf.HlTransformFn
--- @field marks table<integer, { above_id?: integer, above_sig?: string, above_count?: integer, below_id?: integer, below_sig?: string }>
--- @field win_ranges table<integer, { top: integer, bot: integer, width: integer }>
--- @field topfill_revealed table<integer, integer>
--- @field topfill_restore table<integer, integer>
--- @field topfill_scheduled table<integer, boolean>
--- @field last_tick integer
--- @field meta_version integer

--- @type table<integer, vim.mbuf.UIState>
local attached = {}

local provider_registered = false
local highlights_initialized = false

-- ---------------------------------------------------------------------------
-- Highlight Groups
-- ---------------------------------------------------------------------------

--- @param color integer
--- @param amount integer
--- @return integer
local function adjust_color(color, amount)
  local r = math.floor(color / 0x10000)
  local g = math.floor((color % 0x10000) / 0x100)
  local b = color % 0x100
  r = math.min(255, math.max(0, r + amount))
  g = math.min(255, math.max(0, g + amount))
  b = math.min(255, math.max(0, b + amount))
  return r * 0x10000 + g * 0x100 + b
end

--- Define default highlight groups (`default = true` so colorschemes/users always win).
function M.setup_highlights()
  api.nvim_set_hl(0, 'MultibufHeader', { link = 'TabLine', default = true })
  api.nvim_set_hl(0, 'MultibufHeaderModified', { link = 'WarningMsg', default = true })
  api.nvim_set_hl(0, 'MultibufDivider', { link = 'Folded', default = true })
  api.nvim_set_hl(0, 'MultibufGapPreview', { link = 'Comment', default = true })
  api.nvim_set_hl(0, 'MultibufRegionEven', { link = 'Normal', default = true })

  local normal = api.nvim_get_hl(0, { name = 'Normal', link = false })
  if normal.bg then
    local step = M.defaults.region_hl_odd_adjust or 12
    local amount = -step
    if vim.o.background == 'dark' and normal.bg < 0x101010 then
      amount = math.abs(step)
    end
    api.nvim_set_hl(
      0,
      'MultibufRegionOdd',
      { bg = adjust_color(normal.bg, amount), default = true }
    )
  else
    api.nvim_set_hl(0, 'MultibufRegionOdd', { link = 'CursorLine', default = true })
  end
  highlights_initialized = true
end

-- ---------------------------------------------------------------------------
-- Formatting & Default Renderers
-- ---------------------------------------------------------------------------

--- @param s string
--- @param tabstop integer
--- @return string
local function expand_tabs(s, tabstop)
  if not s:find('\t', 1, true) then
    return s
  end
  local out = {} --- @type string[]
  local col = 0
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == '\t' then
      local spaces = tabstop - (col % tabstop)
      out[#out + 1] = string.rep(' ', spaces)
      col = col + spaces
    else
      out[#out + 1] = c
      col = col + 1
    end
  end
  return table.concat(out)
end

--- @param info table
--- @return string display_name, boolean modified
local function resolve_display_info(info)
  local modified = false
  local raw_name --- @type string?

  if not info.is_virtual and info.buf and info.buf > 0 and api.nvim_buf_is_valid(info.buf) then
    modified = vim.bo[info.buf].modified == true
    local bname = api.nvim_buf_get_name(info.buf)
    if bname ~= '' then
      raw_name = bname
    end
  elseif info.path and info.path ~= '' then
    raw_name = info.path
  end

  if raw_name and raw_name ~= '' then
    local ok, short = pcall(vim.fn.fnamemodify, raw_name, ':~:.')
    local display = (ok and type(short) == 'string' and short ~= '') and short or raw_name
    return display, modified
  end

  if info.id and info.id ~= '' then
    return info.id, modified
  end

  return info.is_virtual and '[Virtual]' or '[No Name]', modified
end

--- Normalize a custom callback result into a valid `virt_lines` array.
--- @param res any
--- @param default_hl string
--- @return table[]
local function normalize_virt_lines(res, default_hl)
  if type(res) == 'string' then
    if res == '' then
      return {}
    end
    return { { { res, default_hl } } }
  end
  if type(res) ~= 'table' or #res == 0 then
    return {}
  end
  if type(res[1]) == 'string' then
    local lines = {} --- @type table[]
    for i = 1, #res do
      lines[i] = { { res[i], default_hl } }
    end
    return lines
  end
  return res
end

--- Default group header renderer (filename + `[+]` modified badge).
--- @param info vim.mbuf.SliceRenderInfo
--- @param _ctx vim.mbuf.RenderContext
--- @return table[]
function M.default_render_header(info, _ctx)
  if info.is_virtual and not info.show_lnum and not info.path and not info.id then
    return {}
  end
  local chunks = {
    { ' ' .. info.display_name .. ' ', 'MultibufHeader' },
  }
  if info.modified then
    chunks[#chunks + 1] = { '[+] ', 'MultibufHeaderModified' }
  end
  -- Empty trailing chunk extends MultibufHeader background across the full window width.
  chunks[#chunks + 1] = { '', 'MultibufHeader' }
  return { chunks }
end

--- Default centered hidden-line divider (`↑` / `↓` / `↕` adapting cleanly to window width).
--- @param info vim.mbuf.DividerRenderInfo
--- @param ctx vim.mbuf.RenderContext
--- @return table[]
function M.default_render_divider(info, ctx)
  if info.count <= 0 then
    return {}
  end
  local signs = ctx.opts.expander_signs or M.defaults.expander_signs
  local unit = info.count == 1 and 'line' or 'lines'
  local label --- @type string
  if info.direction == 'above' then
    label = string.format(' %s %d %s above ', signs.above or '↑', info.count, unit)
  elseif info.direction == 'below' then
    label = string.format(' %s %d %s below ', signs.below or '↓', info.count, unit)
  else
    label = string.format(' %s %d %s ', signs.both or '↕', info.count, unit)
  end

  local width = math.max(1, ctx.width or 80)
  local label_w = vim.fn.strdisplaywidth(label)
  local rem = width - label_w
  if rem <= 0 then
    return { { { label, 'MultibufDivider' } } }
  end
  local left_w = math.floor(rem / 2)
  local right_w = rem - left_w
  local line_text = string.rep('─', left_w) .. label .. string.rep('─', right_w)
  return { { { line_text, 'MultibufDivider' } } }
end

--- Render dimmed preview lines for a small hidden gap (`count <= expander_max_lines`).
--- Never invokes `bufload`: reads live loaded buffer or `_reader` cache directly.
--- @param info vim.mbuf.DividerRenderInfo
--- @param ctx vim.mbuf.RenderContext
--- @return table[]?
local function render_gap_preview(info, ctx)
  local lines --- @type string[]?
  local gap_start = info.gap_start
  local gap_end = gap_start + info.count

  if
    not info.is_virtual
    and info.buf
    and info.buf > 0
    and api.nvim_buf_is_valid(info.buf)
    and api.nvim_buf_is_loaded(info.buf)
  then
    lines = api.nvim_buf_get_lines(info.buf, gap_start, gap_end, false)
  elseif info.path and info.path ~= '' then
    lines = reader.get_lines_range(info.path, gap_start, gap_end)
  end

  if not lines or #lines == 0 then
    return nil
  end

  local ts = api.nvim_buf_is_valid(ctx.buf)
      and api.nvim_get_option_value('tabstop', { buf = ctx.buf })
    or 8
  local pad = ctx.textoff > 0 and string.rep(' ', ctx.textoff) or nil
  local out = {} --- @type table[]
  for i = 1, #lines do
    local chunks = {}
    if pad then
      chunks[#chunks + 1] = { pad, 'LineNr' }
    end
    chunks[#chunks + 1] = { expand_tabs(lines[i], ts), 'MultibufGapPreview' }
    out[i] = chunks
  end
  return out
end

--- Build divider or dimmed preview `virt_lines` for a gap.
--- @param info vim.mbuf.DividerRenderInfo
--- @param ctx vim.mbuf.RenderContext
--- @return table[]
local function build_gap_virt_lines(info, ctx)
  if info.count <= 0 then
    return {}
  end

  local max_preview = ctx.opts.expander_max_lines or 0
  if max_preview > 0 and info.count <= max_preview then
    local preview = render_gap_preview(info, ctx)
    if preview and #preview > 0 then
      return preview
    end
  end

  if ctx.opts.render_divider then
    local ok, res = pcall(ctx.opts.render_divider, info, ctx)
    if ok then
      return normalize_virt_lines(res, 'MultibufDivider')
    end
    vim.notify('vim.mbuf render_divider error: ' .. tostring(res), vim.log.levels.ERROR)
  end
  return M.default_render_divider(info, ctx)
end

-- ---------------------------------------------------------------------------
-- Viewport Chrome & Ephemeral Decoration Engine
-- ---------------------------------------------------------------------------

-- Reusable ephemeral extmark option table for region background shading
local region_ext_opts = {
  end_row = 0,
  hl_group = '',
  hl_eol = true,
  ephemeral = true,
  priority = 0,
}

--- Compute window textoff (gutter width) safely when needed.
--- @param win integer
--- @return integer
local function get_win_textoff(win)
  if not win or win == 0 or not api.nvim_win_is_valid(win) then
    return 0
  end
  local ok, winfo = pcall(vim.fn.getwininfo, win)
  if ok and winfo and winfo[1] then
    return winfo[1].textoff or 0
  end
  return 0
end

--- Check whether `row` is covered by any active window displaying `buf`.
--- @param state vim.mbuf.UIState
--- @param row integer
--- @return boolean
local function row_covered_by_any_win(state, row)
  for _, wr in pairs(state.win_ranges) do
    if row >= wr.top and row <= wr.bot then
      return true
    end
  end
  return false
end

--- Remove stale persistent chrome marks for rows no longer in any active viewport.
--- @param buf integer
--- @param state vim.mbuf.UIState
--- @param cur_win integer
--- @param p_top integer
--- @param p_bot integer
--- @param touched_rows table<integer, boolean>
local function prune_stale_marks(buf, state, cur_win, p_top, p_bot, touched_rows)
  -- Drop closed or repurposed windows from win_ranges and topfill tracking
  for w in pairs(state.win_ranges) do
    if w ~= cur_win and (not api.nvim_win_is_valid(w) or api.nvim_win_get_buf(w) ~= buf) then
      state.win_ranges[w] = nil
      state.topfill_revealed[w] = nil
      state.topfill_restore[w] = nil
      state.topfill_scheduled[w] = nil
    end
  end
  for w in pairs(state.topfill_revealed) do
    if w ~= cur_win and (not api.nvim_win_is_valid(w) or api.nvim_win_get_buf(w) ~= buf) then
      state.topfill_revealed[w] = nil
      state.topfill_restore[w] = nil
      state.topfill_scheduled[w] = nil
    end
  end
  for w in pairs(state.topfill_restore) do
    if w ~= cur_win and (not api.nvim_win_is_valid(w) or api.nvim_win_get_buf(w) ~= buf) then
      state.topfill_restore[w] = nil
      state.topfill_scheduled[w] = nil
    end
  end

  local del_extmark = api.nvim_buf_del_extmark
  for row, entry in pairs(state.marks) do
    local in_cur_range = row >= p_top and row <= p_bot
    local stale = (in_cur_range and not touched_rows[row])
      or (not in_cur_range and not row_covered_by_any_win(state, row))
    if stale then
      if entry.above_id then
        pcall(del_extmark, buf, ui_ns, entry.above_id)
      end
      if entry.below_id then
        pcall(del_extmark, buf, ui_ns, entry.below_id)
      end
      state.marks[row] = nil
    end
  end
end

--- Reveal row-0 `virt_lines_above` chrome (group header + top hidden-line divider)
--- by adjusting `w_topfill` on `win` when at `topline == 1`.
--- MUST NEVER be invoked synchronously inside `on_win`.
--- @param win integer
--- @param buf integer
--- @param force? boolean
local function maybe_reveal_row0_topfill(win, buf, force)
  local state = attached[buf]
  if not state or not api.nvim_buf_is_valid(buf) then
    return
  end
  if not win or win == 0 or not api.nvim_win_is_valid(win) then
    return
  end
  if api.nvim_win_get_buf(win) ~= buf then
    return
  end

  local restore_target = state.topfill_restore[win]
  local above_count = state.marks[0] and state.marks[0].above_count or 0
  if above_count <= 0 then
    state.topfill_restore[win] = nil
    return
  end

  local max_fill = math.max(0, api.nvim_win_get_height(win) - 1)
  local target_fill = math.min(above_count, max_fill)
  local prev = state.topfill_revealed[win]
  if not force and restore_target == nil and prev ~= nil and above_count <= prev then
    return
  end
  state.topfill_restore[win] = nil
  if target_fill <= 0 then
    return
  end

  local applied = false
  local clamped_fill = 0
  local desired = 0
  local view_topline = 0
  local view_topfill = 0

  api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    view_topline = view.topline
    view_topfill = view.topfill
    local ok_th, th = pcall(api.nvim_win_text_height, win, { start_row = 0, end_row = 0 })
    if not ok_th or type(th) ~= 'table' then
      return
    end
    local actual_fill = math.max(0, tonumber(th.fill) or 0)
    clamped_fill = math.min(target_fill, actual_fill)
    if clamped_fill <= 0 then
      return
    end

    local should_apply = false
    if force then
      desired = clamped_fill
      should_apply = (view.topline == 1 and view.topfill < desired)
    elseif restore_target ~= nil then
      desired = math.min(restore_target, clamped_fill)
      should_apply = (view.topline == 1 and view.topfill == 0 and desired > 0)
    elseif prev == nil then
      desired = clamped_fill
      should_apply = (view.topline == 1 and view.topfill == 0 and desired > 0)
    elseif above_count > prev then
      desired = clamped_fill
      should_apply = (view.topline == 1 and view.topfill == prev and desired > prev)
    end

    if should_apply then
      vim.fn.winrestview({ topline = 1, topfill = desired })
      applied = true
    end
  end)

  if clamped_fill > 0 then
    if applied then
      state.topfill_revealed[win] = desired
    elseif prev == nil then
      state.topfill_revealed[win] = (view_topline == 1) and view_topfill or 0
    elseif force and view_topline == 1 then
      state.topfill_revealed[win] = math.max(view_topfill, clamped_fill)
    elseif restore_target ~= nil and view_topline == 1 then
      state.topfill_revealed[win] = view_topfill
    end
  end
end

--- Materialize lazy `virt_lines` chrome (headers, inter-slice dividers, bottom indicators,
--- dimmed gap previews) for visible slices in `[topline, botline]`, and optionally emit
--- ephemeral highlights (alternating shading, `hl_transform`, virtual Treesitter spans).
--- @param win integer
--- @param buf integer
--- @param topline integer 0-indexed inclusive
--- @param botline integer 0-indexed inclusive
--- @param emit_ephemeral boolean True only when invoked inside `on_win`
local function render_viewport(win, buf, topline, botline, emit_ephemeral)
  local state = attached[buf]
  if not state or not api.nvim_buf_is_valid(buf) then
    return
  end
  if vim.bo[buf].buftype ~= 'mbuf' then
    return
  end

  local line_count = api.nvim_buf_line_count(buf)
  if line_count <= 0 then
    return
  end

  local tick = api.nvim_buf_get_changedtick(buf)
  if state.last_tick ~= tick then
    for w, desired in pairs(state.topfill_revealed) do
      if desired and desired > 0 then
        state.topfill_restore[w] = desired
      end
    end
    api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
    state.marks = {}
    state.last_tick = tick
  end

  local v_top = math.max(0, math.min(topline, line_count - 1))
  local v_bot = math.max(v_top, math.min(botline, line_count - 1))
  local p_top = math.max(0, v_top - VIEWPORT_PAD)
  local p_bot = math.min(line_count - 1, v_bot + VIEWPORT_PAD)

  local win_valid = win ~= nil and win ~= 0 and api.nvim_win_is_valid(win)
  local width = win_valid and api.nvim_win_get_width(win) or 80
  local opts = state.opts
  local textoff = ((opts.expander_max_lines or 0) > 0 or opts.render_header or opts.render_divider)
      and get_win_textoff(win)
    or 0

  if win_valid then
    state.win_ranges[win] = { top = p_top, bot = p_bot, width = width }
  end

  --- @type vim.mbuf.RenderContext
  local ctx = {
    buf = buf,
    win = win_valid and win or 0,
    width = width,
    textoff = textoff,
    opts = opts,
  }

  local cursor_row = -1
  if emit_ephemeral and win_valid then
    cursor_row = api.nvim_win_get_cursor(win)[1] - 1
  end

  local get_slice_info = api.nvim_buf_get_slice_info
  local set_extmark = api.nvim_buf_set_extmark
  local del_extmark = api.nvim_buf_del_extmark

  local touched_rows = {} --- @type table<integer, boolean>
  local meta_ver = state.meta_version
  local hl_transform = state.hl_transform
  local hl_even = opts.region_hl_even or 'MultibufRegionEven'
  local hl_odd = opts.region_hl_odd or 'MultibufRegionOdd'

  -- Step across visible slice boundaries in O(log S) per visible slice.
  local row = p_top
  local ok_cur, cur_info = pcall(get_slice_info, buf, row, {})
  if not ok_cur or not cur_info or cur_info.slice_start == nil then
    -- Empty 0-slice multibuffer: ensure any stale chrome is cleared.
    if next(state.marks) ~= nil then
      api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
      state.marks = {}
    end
    state.topfill_revealed = {}
    state.topfill_restore = {}
    state.topfill_scheduled = {}
    return
  end

  while cur_info and cur_info.slice_start ~= nil do
    local s_start = cur_info.slice_start
    local s_end = cur_info.slice_end
    if s_start > p_bot then
      break
    end

    -- Peek next slice once (also reused as the next loop iteration!).
    local next_info = nil --- @type table?
    if s_end < line_count then
      local ok_next, ni = pcall(get_slice_info, buf, s_end, {})
      if ok_next and ni and ni.slice_start ~= nil then
        next_info = ni
      end
    end

    local is_last_slice = (next_info == nil) or (next_info.group_idx ~= cur_info.group_idx)
    local display_name, modified = resolve_display_info(cur_info)

    cur_info.is_last_slice = is_last_slice
    cur_info.modified = modified
    cur_info.display_name = display_name

    -- 1. Persistent viewport-windowed `virt_lines` ABOVE `s_start` (group header + top/inter-slice divider)
    if s_start >= p_top and s_start <= p_bot then
      local want_header = opts.headers ~= false and cur_info.slice_idx == 0
      local want_above_div = opts.dividers ~= false and (cur_info.hidden_above or 0) > 0

      if want_header or want_above_div then
        touched_rows[s_start] = true
        local sig = string.format(
          '%d:%d:%d:%d:%d:%d:%d:%s:%d',
          tick,
          meta_ver,
          width,
          cur_info.group_idx,
          cur_info.slice_idx,
          cur_info.hidden_above or 0,
          cur_info.src_start,
          display_name,
          modified and 1 or 0
        )
        local mark = state.marks[s_start]
        if not mark or mark.above_sig ~= sig then
          local combined = {} --- @type table[]
          if want_header then
            local hdr --- @type table[]
            if opts.render_header then
              local hok, hres = pcall(opts.render_header, cur_info, ctx)
              if hok then
                hdr = normalize_virt_lines(hres, 'MultibufHeader')
              else
                vim.notify(
                  'vim.mbuf render_header error: ' .. tostring(hres),
                  vim.log.levels.ERROR
                )
                hdr = M.default_render_header(cur_info, ctx)
              end
            else
              hdr = M.default_render_header(cur_info, ctx)
            end
            for i = 1, #hdr do
              combined[#combined + 1] = hdr[i]
            end
          end

          if want_above_div then
            local div_info = vim.tbl_extend('force', cur_info, {
              direction = cur_info.slice_idx == 0 and 'above' or 'both',
              count = cur_info.hidden_above,
              gap_start = cur_info.prev_src_end,
            })
            local div = build_gap_virt_lines(div_info, ctx)
            for i = 1, #div do
              combined[#combined + 1] = div[i]
            end
          end

          mark = mark or {}
          state.marks[s_start] = mark
          if #combined > 0 then
            mark.above_id = set_extmark(buf, ui_ns, s_start, 0, {
              id = mark.above_id,
              virt_lines = combined,
              virt_lines_above = true,
              virt_lines_leftcol = true,
              virt_lines_overflow = 'trunc',
              right_gravity = false,
              priority = CHROME_PRIORITY,
            })
            mark.above_sig = sig
            mark.above_count = #combined
          else
            if mark.above_id then
              pcall(del_extmark, buf, ui_ns, mark.above_id)
              mark.above_id = nil
            end
            mark.above_sig = sig
            mark.above_count = 0
          end
        end
      else
        local mark = state.marks[s_start]
        if mark then
          if mark.above_id then
            pcall(del_extmark, buf, ui_ns, mark.above_id)
            mark.above_id = nil
          end
          mark.above_sig = nil
          mark.above_count = 0
        end
      end
    end

    -- 2. Persistent viewport-windowed `virt_lines` BELOW `s_end - 1` (bottom-of-file hidden indicator)
    local last_row = s_end - 1
    if
      is_last_slice
      and opts.bottom_indicator ~= false
      and (cur_info.hidden_below or 0) > 0
      and last_row >= p_top
      and last_row <= p_bot
    then
      touched_rows[last_row] = true
      local bsig = string.format(
        '%d:%d:%d:%d:%d:%d:%d',
        tick,
        meta_ver,
        width,
        cur_info.group_idx,
        cur_info.slice_idx,
        cur_info.hidden_below,
        cur_info.src_end
      )
      local mark = state.marks[last_row]
      if not mark or mark.below_sig ~= bsig then
        local div_info = vim.tbl_extend('force', cur_info, {
          direction = 'below',
          count = cur_info.hidden_below,
          gap_start = cur_info.src_end,
        })
        local div = build_gap_virt_lines(div_info, ctx)
        mark = mark or {}
        state.marks[last_row] = mark
        if #div > 0 then
          mark.below_id = set_extmark(buf, ui_ns, last_row, 0, {
            id = mark.below_id,
            virt_lines = div,
            virt_lines_above = false,
            virt_lines_leftcol = true,
            virt_lines_overflow = 'trunc',
            priority = CHROME_PRIORITY,
          })
          mark.below_sig = bsig
        else
          if mark.below_id then
            pcall(del_extmark, buf, ui_ns, mark.below_id)
            mark.below_id = nil
          end
          mark.below_sig = bsig
        end
      end
    end

    -- 3. Ephemeral highlights inside the actual visible `[v_top, v_bot]` window
    if emit_ephemeral then
      local vis_start = math.max(v_top, s_start)
      local vis_end = math.min(v_bot + 1, s_end)
      if vis_start < vis_end then
        local xform = nil --- @type vim.mbuf.HlTransformResult?
        if hl_transform then
          local xok, xres = pcall(hl_transform, cur_info)
          if xok and type(xres) == 'table' then
            xform = xres
          end
        end
        local hl_fn = xform and xform.hl_fn or nil
        local base_hl = xform and xform.base_hl or nil

        -- 3a. Alternating slice background shading (or picker `base_hl` override), skipping cursor row
        local region_hl = base_hl
        if not region_hl and opts.region_shading ~= false then
          local is_odd = ((cur_info.group_idx + cur_info.slice_idx) % 2) ~= 0
          region_hl = is_odd and hl_odd or hl_even
        end
        if region_hl and region_hl ~= '' then
          local function emit_bg(s, e)
            if s < e then
              region_ext_opts.end_row = e
              region_ext_opts.hl_group = region_hl
              set_extmark(buf, ui_ns, s, 0, region_ext_opts)
            end
          end
          if cursor_row >= vis_start and cursor_row < vis_end then
            emit_bg(vis_start, cursor_row)
            emit_bg(cursor_row + 1, vis_end)
          else
            emit_bg(vis_start, vis_end)
          end
        end

        -- 3b. Virtual-slice Treesitter highlighting (string parser + bounded context + LRU cache)
        if cur_info.is_virtual and opts.virtual_treesitter ~= false then
          highlight.highlight_virtual_slice(buf, ui_ns, cur_info, vis_start, vis_end, hl_fn)
        end
      end
    end

    cur_info = next_info
  end

  prune_stale_marks(buf, state, win, p_top, p_bot, touched_rows)

  if
    emit_ephemeral
    and win_valid
    and (state.topfill_revealed[win] == nil or state.topfill_restore[win] ~= nil)
    and not state.topfill_scheduled[win]
    and state.marks[0]
    and (state.marks[0].above_count or 0) > 0
    and api.nvim_win_get_height(win) > 1
  then
    state.topfill_scheduled[win] = true
    vim.schedule(function()
      local cur = attached[buf]
      if cur then
        cur.topfill_scheduled[win] = nil
      end
      maybe_reveal_row0_topfill(win, buf, false)
    end)
  end
end

-- ---------------------------------------------------------------------------
-- Provider & Autocmd Registration
-- ---------------------------------------------------------------------------

--- Refresh chrome for all windows currently showing `buf` (or rows 0..40 if headless/hidden).
--- @param buf integer
--- @param force? boolean Force re-rendering cached signatures
function M.refresh(buf, force)
  local state = attached[buf]
  if not state or not api.nvim_buf_is_valid(buf) then
    return
  end
  if force then
    state.meta_version = state.meta_version + 1
  end

  local found_win = false
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      found_win = true
      local top = math.max(0, vim.fn.line('w0', win) - 1)
      local bot = math.max(top, vim.fn.line('w$', win) - 1)
      render_viewport(win, buf, top, bot, false)
      maybe_reveal_row0_topfill(win, buf, false)
    end
  end

  if not found_win then
    local lc = api.nvim_buf_line_count(buf)
    if lc > 0 then
      render_viewport(0, buf, 0, math.min(lc - 1, 50), false)
    end
  end
end

local function ensure_provider()
  if not highlights_initialized then
    M.setup_highlights()
  end
  if provider_registered then
    return
  end
  provider_registered = true

  -- Single shared decoration provider using `on_win` viewport pass (safe both standalone
  -- and with source-buffer decoration dispatch).
  api.nvim_set_decoration_provider(ui_ns, {
    on_win = function(_, win, buf, topline, botline)
      if not attached[buf] then
        return false
      end
      render_viewport(win, buf, topline, botline, true)
      return false
    end,
  })

  local augroup = api.nvim_create_augroup('vim.mbuf.ui', { clear = true })

  api.nvim_create_autocmd({ 'ColorScheme', 'OptionSet' }, {
    group = augroup,
    callback = function(args)
      if args.event == 'OptionSet' and args.match ~= 'background' then
        return
      end
      M.setup_highlights()
    end,
  })

  -- WinScrolled / WinResized / BufWinEnter fallback ensures viewport `virt_lines` are
  -- materialized promptly on scroll/resize (and before `w_topfill` settles).
  api.nvim_create_autocmd({ 'WinScrolled', 'WinResized', 'BufWinEnter' }, {
    group = augroup,
    callback = function(args)
      if next(attached) == nil then
        return
      end
      local is_buf_win_enter = args.event == 'BufWinEnter'
      local is_win_scrolled = args.event == 'WinScrolled'
      local enter_buf = is_buf_win_enter and args.buf or nil
      local enter_win = is_buf_win_enter and api.nvim_get_current_win() or nil
      for _, win in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_is_valid(win) then
          local buf = api.nvim_win_get_buf(win)
          local state = attached[buf]
          if state then
            if is_buf_win_enter and buf == enter_buf and win == enter_win then
              state.topfill_revealed[win] = nil
              state.topfill_restore[win] = nil
            elseif is_win_scrolled then
              local tick_changed = api.nvim_buf_get_changedtick(buf) ~= state.last_tick
              if
                not tick_changed
                and state.topfill_restore[win] == nil
                and not state.topfill_scheduled[win]
              then
                local view = api.nvim_win_call(win, vim.fn.winsaveview)
                if view and view.topline == 1 then
                  state.topfill_revealed[win] = view.topfill
                end
              end
            end
            local top = math.max(0, vim.fn.line('w0', win) - 1)
            local bot = math.max(top, vim.fn.line('w$', win) - 1)
            render_viewport(win, buf, top, bot, false)
            if (is_buf_win_enter and buf == enter_buf) or state.topfill_restore[win] ~= nil then
              maybe_reveal_row0_topfill(win, buf, false)
            end
          end
        end
      end
    end,
  })

  -- Update `[+]` modified badges on visible group headers when any source buffer changes state.
  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufWritePost', 'OptionSet' }, {
    group = augroup,
    callback = function(args)
      if next(attached) == nil then
        return
      end
      if args.event == 'OptionSet' and args.match ~= 'modified' then
        return
      end
      for _, win in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_is_valid(win) then
          local buf = api.nvim_win_get_buf(win)
          if attached[buf] then
            local top = math.max(0, vim.fn.line('w0', win) - 1)
            local bot = math.max(top, vim.fn.line('w$', win) - 1)
            render_viewport(win, buf, top, bot, false)
            if attached[buf] and attached[buf].topfill_restore[win] ~= nil then
              maybe_reveal_row0_topfill(win, buf, false)
            end
          end
        end
      end
    end,
  })

  api.nvim_create_autocmd('BufWipeout', {
    group = augroup,
    callback = function(args)
      if attached[args.buf] then
        attached[args.buf] = nil
      end
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Public Internal Interface (called by `vim.mbuf`)
-- ---------------------------------------------------------------------------

--- Update default UI options.
--- @param opts vim.mbuf.UIOpts?
function M.configure(opts)
  if opts then
    M.defaults = vim.tbl_deep_extend('force', M.defaults, opts)
  end
  M.setup_highlights()
  for buf, state in pairs(attached) do
    if api.nvim_buf_is_valid(buf) then
      state.opts = vim.tbl_deep_extend('force', M.defaults, state.user_opts)
      M.refresh(buf, true)
    else
      attached[buf] = nil
    end
  end
end

--- Attach lazy viewport chrome UI to a multibuffer.
--- @param buf integer
--- @param opts vim.mbuf.UIOpts?
function M.attach(buf, opts)
  ensure_provider()
  local user_opts = opts and vim.deepcopy(opts) or {}
  local resolved = vim.tbl_deep_extend('force', M.defaults, user_opts)
  local prev = attached[buf]
  attached[buf] = {
    opts = resolved,
    user_opts = user_opts,
    hl_transform = prev and prev.hl_transform or nil,
    marks = {},
    win_ranges = {},
    topfill_revealed = {},
    topfill_restore = {},
    topfill_scheduled = {},
    last_tick = -1,
    meta_version = (prev and prev.meta_version or 0) + 1,
  }
  api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
  M.refresh(buf, true)
end

--- Detach lazy viewport chrome UI from a multibuffer and clear its extmarks.
--- @param buf integer
function M.detach(buf)
  attached[buf] = nil
  if api.nvim_buf_is_valid(buf) then
    api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
  end
end

--- Check whether lazy UI chrome is currently attached to `buf`.
--- @param buf integer
--- @return boolean
function M.is_attached(buf)
  return attached[buf] ~= nil
end

--- Reveal row-0 `virt_lines_above` chrome via `w_topfill` on `win` if applicable.
--- @param win integer
--- @param buf integer
--- @param force? boolean
function M.reveal_topfill(win, buf, force)
  maybe_reveal_row0_topfill(win, buf, force == true)
end

--- Set or clear the per-multibuffer `hl_transform` callback.
--- @param buf integer
--- @param fn? vim.mbuf.HlTransformFn
function M.set_hl_transform(buf, fn)
  if not attached[buf] then
    M.attach(buf)
  end
  local state = attached[buf]
  if state then
    state.hl_transform = fn
    if api.nvim_buf_is_valid(buf) then
      pcall(api.nvim__redraw, { buf = buf, valid = false })
    end
  end
end

return M
