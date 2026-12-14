local api = vim.api
local uv = vim.uv
local highlight = require('vim.mbuf._highlight')
local reader = require('vim.mbuf._reader')
local ui = require('vim.mbuf._ui')

local M = {}

local DEFAULT_SYNC_BUDGET_MS = 4.0
local MIN_SYNC_SLICES = 12

--- @class vim.mbuf.SetupOpts : vim.mbuf.UIOpts
--- @field auto_ui? boolean Automatically attach lazy UI chrome on create/open (default: true)
--- @field auto_promote? boolean Automatically promote virtual slices on InsertEnter (default: false)
--- @field sync_budget_ms? number Synchronous cold-read budget in ms for `open()` (default: 4)
--- @field context? integer Default context lines for quickfix/LSP items (default: 0)

--- @class vim.mbuf.CreateOpts
--- @field listed? boolean Set `'buflisted'` on the new multibuffer (default: false)
--- @field groups? table[] Initial group specifications (see |nvim_buf_set_mbuf()|)
--- @field clamp? boolean Clamp out-of-bounds live slice ranges (default: false)
--- @field name? string Optional buffer name
--- @field filetype? string|false Filetype to assign (default: `'multibuffer'`; `false` to skip)
--- @field ui? boolean|vim.mbuf.UIOpts UI chrome options (`false` to disable)
--- @field auto_promote? boolean Enable auto-promote on `InsertEnter`

--- @class vim.mbuf.OpenItem
--- @field buf? integer Live buffer handle
--- @field bufnr? integer Quickfix-style buffer handle
--- @field path? string File path (zero-`bufload` virtual fast path when unloaded)
--- @field filename? string Quickfix-style file path
--- @field uri? string LSP Location URI (`file://...`)
--- @field targetUri? string LSP LocationLink target URI
--- @field range? table LSP Range `{ start = { line, character }, ['end'] = { line, character } }`
--- @field targetRange? table LSP LocationLink targetRange
--- @field targetSelectionRange? table LSP LocationLink targetSelectionRange
--- @field start_row? integer 0-indexed start row
--- @field end_row? integer 0-indexed exclusive end row (`-1` = EOF)
--- @field lnum? integer 1-indexed quickfix start line
--- @field end_lnum? integer 1-indexed quickfix end line
--- @field slices? ([integer, integer]|{ start_row: integer, end_row: integer })[]
--- @field lines? string[] Pre-populated virtual lines
--- @field total_lines? integer Optional virtual total line count
--- @field filetype? string Optional virtual filetype
--- @field show_lnum? boolean Show gutter line numbers (default: true)
--- @field id? string Optional group identifier

--- @class vim.mbuf.OpenOpts : vim.mbuf.CreateOpts
--- @field buf? integer Existing multibuffer handle to reuse instead of creating a new one
--- @field win? integer|false Target window handle (`0` = current, `false` = do not display)
--- @field split? 'horizontal'|'vertical'|'tab'|'above'|'below'|'left'|'right' Open in a split/tab
--- @field context? integer Context lines around quickfix/LSP matches (default: 0)
--- @field group? boolean Merge items belonging to the same file/id into one group (default: true)
--- @field prefer_live? boolean Use already-loaded Neovim buffer when opening a path (default: true)
--- @field load_buffers? boolean Force `bufload` for unloaded `buf` items instead of virtual reads (default: false)
--- @field sync? boolean Synchronously read all unloaded files before returning (default: false)
--- @field sync_budget_ms? number Synchronous cold-read budget in ms (default: 4)
--- @field priority_key? integer|string Prioritize loading around matching bufnr, path, or group id
--- @field on_loaded? fun(buf: integer) Callback invoked when all async virtual reads complete

--- @class vim.mbuf.FromQflistOpts : vim.mbuf.OpenOpts
--- @field loclist? boolean Read location list instead of quickfix list (default: false)
--- @field loclist_win? integer Window handle for location list (default: 0)
--- @field items? table[] Explicit quickfix/loclist items array override

--- @class vim.mbuf.JumpOpts
--- @field win? integer Specific target window handle
--- @field split? 'horizontal'|'vertical'|'tab'|'above'|'below'|'left'|'right' Open target in a split/tab
--- @field reuse_win? boolean Reuse an existing window in the current tab already displaying the source buffer

--- @type vim.mbuf.SetupOpts
local config = {
  auto_ui = true,
  auto_promote = false,
  sync_budget_ms = DEFAULT_SYNC_BUDGET_MS,
  context = 0,
}

--- @class vim.mbuf.PendingVirtualGroup
--- @field group_idx integer 0-indexed group index at creation time
--- @field path string Normalized path
--- @field id? string Optional user group id
--- @field filetype? string
--- @field show_lnum boolean
--- @field intervals { start_row: integer, end_row: integer }[]
--- @field max_end_row? integer 0-indexed inclusive max row needed (nil = full file)
--- @field loaded boolean

--- @class vim.mbuf.RuntimeState
--- @field generation integer
--- @field loading_count integer
--- @field active_jobs integer
--- @field async_job? { cancel: fun() }
--- @field pending_by_path table<string, vim.mbuf.PendingVirtualGroup[]>
--- @field on_loaded? fun(buf: integer)

--- @type table<integer, vim.mbuf.RuntimeState>
local states = {}

--- @type table<integer, boolean>
local auto_promote_bufs = {}

local core_augroup = nil --- @type integer?

local function ensure_core_autocmds()
  if core_augroup then
    return
  end
  core_augroup = api.nvim_create_augroup('vim.mbuf.core', { clear = true })
  api.nvim_create_autocmd('BufWipeout', {
    group = core_augroup,
    callback = function(args)
      local st = states[args.buf]
      if st then
        st.generation = st.generation + 1
        if st.async_job then
          st.async_job.cancel()
          st.async_job = nil
        end
        states[args.buf] = nil
      end
      auto_promote_bufs[args.buf] = nil
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Internal Helpers
-- ---------------------------------------------------------------------------

--- @param buf? integer
--- @return integer
local function resolve_buf(buf)
  if buf == nil or buf == 0 then
    return api.nvim_get_current_buf()
  end
  return buf
end

--- @param buf integer
--- @return boolean
local function is_valid_mbuf(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'mbuf'
end

--- Find a window currently displaying `buf` (preferring the current window).
--- @param buf integer
--- @return integer?
local function find_win_for_buf(buf)
  local cur_win = api.nvim_get_current_win()
  if api.nvim_win_is_valid(cur_win) and api.nvim_win_get_buf(cur_win) == buf then
    return cur_win
  end
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

--- Resolve 0-indexed row defaulting to the cursor row of a window showing `buf`.
--- @param buf integer
--- @param row? integer
--- @return integer
local function resolve_row(buf, row)
  if row ~= nil then
    return row
  end
  local win = find_win_for_buf(buf)
  if win then
    return api.nvim_win_get_cursor(win)[1] - 1
  end
  return 0
end

--- @class vim.mbuf.SavedCursor
--- @field win integer
--- @field group_idx integer
--- @field src_row integer
--- @field col integer

--- Snapshot cursor positions (group_idx, src_row, col) across all windows displaying `buf`.
--- @param buf integer
--- @return vim.mbuf.SavedCursor[]
local function save_cursors(buf)
  local saved = {} --- @type vim.mbuf.SavedCursor[]
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      local pos = api.nvim_win_get_cursor(win)
      local ok, info = pcall(api.nvim_buf_get_slice_info, buf, pos[1] - 1, {})
      if ok and info and info.slice_start ~= nil then
        saved[#saved + 1] = {
          win = win,
          group_idx = info.group_idx,
          src_row = info.src_row,
          col = pos[2],
        }
      end
    end
  end
  return saved
end

--- Restore previously saved cursors onto matching `(group_idx, src_row, col)` rows.
--- @param buf integer
--- @param saved vim.mbuf.SavedCursor[]
local function restore_cursors(buf, saved)
  if #saved == 0 or not api.nvim_buf_is_valid(buf) then
    return
  end
  local groups = api.nvim_buf_get_mbuf(buf, {})
  local lc = api.nvim_buf_line_count(buf)
  if lc <= 0 then
    return
  end

  for i = 1, #saved do
    local sc = saved[i]
    if api.nvim_win_is_valid(sc.win) and api.nvim_win_get_buf(sc.win) == buf then
      local g = groups[sc.group_idx + 1]
      local target_row = nil --- @type integer?
      if g and g.slices and #g.slices > 0 then
        local best_row = g.slices[1].slice_start
        local best_dist = math.huge
        for j = 1, #g.slices do
          local sl = g.slices[j]
          if sc.src_row >= sl.src_start and sc.src_row < sl.src_end then
            target_row = sl.slice_start + (sc.src_row - sl.src_start)
            break
          end
          local clamped = math.max(sl.src_start, math.min(sc.src_row, sl.src_end - 1))
          local dist = math.abs(sc.src_row - clamped)
          if dist < best_dist then
            best_dist = dist
            best_row = sl.slice_start + (clamped - sl.src_start)
          end
        end
        if target_row == nil then
          target_row = best_row
        end
      end
      if target_row ~= nil then
        local lnum = math.max(1, math.min(target_row + 1, lc))
        pcall(api.nvim_win_set_cursor, sc.win, { lnum, sc.col })
      end
    end
  end
end

--- Sort and merge overlapping/adjacent 0-indexed half-open intervals `{ start_row, end_row }`.
--- Preserves `end_row == -1` (EOF).
--- @param intervals { start_row: integer, end_row: integer }[]
--- @return { start_row: integer, end_row: integer }[]
local function merge_intervals(intervals)
  if #intervals <= 1 then
    return intervals
  end
  table.sort(intervals, function(a, b)
    if a.start_row ~= b.start_row then
      return a.start_row < b.start_row
    end
    if a.end_row == -1 then
      return false
    end
    if b.end_row == -1 then
      return true
    end
    return a.end_row < b.end_row
  end)

  local out = { { start_row = intervals[1].start_row, end_row = intervals[1].end_row } }
  for i = 2, #intervals do
    local prev = out[#out]
    local cur = intervals[i]
    if prev.end_row == -1 then
      -- Already covers to EOF
    elseif cur.start_row <= prev.end_row then
      if cur.end_row == -1 or cur.end_row > prev.end_row then
        prev.end_row = cur.end_row
      end
    else
      out[#out + 1] = { start_row = cur.start_row, end_row = cur.end_row }
    end
  end
  return out
end

--- Compute the 0-indexed inclusive max row needed from disk (`nil` if EOF `-1` requested).
--- @param intervals { start_row: integer, end_row: integer }[]
--- @return integer?
local function compute_max_end_row(intervals)
  local max_r = 0
  for i = 1, #intervals do
    local iv = intervals[i]
    if iv.end_row == -1 then
      return nil
    end
    local r = math.max(0, iv.end_row - 1)
    if r > max_r then
      max_r = r
    end
  end
  return max_r
end

--- Slice `lines` (1-indexed full file lines) according to 0-indexed half-open `intervals`,
--- clamping safely and merging any overlapping clamped ranges.
--- @param flines string[]
--- @param intervals { start_row: integer, end_row: integer }[]
--- @return { lines: string[], start_row: integer }[]
local function build_virtual_slices_from_lines(flines, intervals)
  local lc = math.max(1, #flines)
  local clamped = {} --- @type { start_row: integer, end_row: integer }[]
  for i = 1, #intervals do
    local iv = intervals[i]
    local s = math.max(0, math.min(iv.start_row, lc - 1))
    local e = iv.end_row == -1 and lc or math.max(s + 1, math.min(iv.end_row, lc))
    clamped[#clamped + 1] = { start_row = s, end_row = e }
  end
  local merged = merge_intervals(clamped)
  local vslices = {} --- @type { lines: string[], start_row: integer }[]
  for i = 1, #merged do
    local iv = merged[i]
    local chunk = {} --- @type string[]
    for row = iv.start_row + 1, iv.end_row do
      chunk[#chunk + 1] = flines[row] or ''
    end
    if #chunk == 0 then
      chunk[1] = ''
    end
    vslices[#vslices + 1] = {
      lines = chunk,
      start_row = iv.start_row,
    }
  end
  return vslices
end

--- Build empty placeholder virtual slices for an unloaded file pending async `vim.uv` read.
--- @param intervals { start_row: integer, end_row: integer }[]
--- @return { lines: string[], start_row: integer }[], integer est_total
local function build_placeholder_slices(intervals)
  local vslices = {} --- @type { lines: string[], start_row: integer }[]
  local max_end = 1
  for i = 1, #intervals do
    local iv = intervals[i]
    local s = math.max(0, iv.start_row)
    local count = (iv.end_row == -1) and 1 or math.max(1, iv.end_row - s)
    -- Cap placeholder height to avoid huge empty regions before disk lines arrive.
    count = math.min(count, 200)
    local chunk = {} --- @type string[]
    for k = 1, count do
      chunk[k] = ''
    end
    vslices[#vslices + 1] = {
      lines = chunk,
      start_row = s,
    }
    if s + count > max_end then
      max_end = s + count
    end
  end
  return vslices, max_end
end

--- Convert `nvim_buf_get_mbuf()` group list back into `nvim_buf_set_mbuf()` specs,
--- optionally substituting group `replace_idx` (0-indexed) with `replacement_spec`.
--- @param buf integer
--- @param groups table[]
--- @param replace_idx integer?
--- @param replacement_spec table?
--- @return table[]
local function serialize_groups_for_set(buf, groups, replace_idx, replacement_spec)
  local specs = {} --- @type table[]
  for gi = 1, #groups do
    if replace_idx ~= nil and (gi - 1) == replace_idx then
      if replacement_spec ~= nil then
        specs[#specs + 1] = replacement_spec
      end
    else
      local g = groups[gi]
      if not g.is_virtual then
        local sls = {} --- @type [integer, integer][]
        for si = 1, #g.slices do
          local s = g.slices[si]
          sls[si] = { s.src_start, s.src_end }
        end
        specs[#specs + 1] = {
          buf = g.buf,
          slices = sls,
          id = g.id,
          show_lnum = g.show_lnum,
        }
      else
        local vsls = {} --- @type { lines: string[], start_row: integer }[]
        for si = 1, #g.slices do
          local s = g.slices[si]
          local lines = api.nvim_buf_get_lines(buf, s.slice_start, s.slice_end, false)
          if #lines == 0 then
            lines = { '' }
          end
          vsls[si] = {
            lines = lines,
            start_row = s.src_start,
          }
        end
        specs[#specs + 1] = {
          slices = vsls,
          path = g.path,
          filetype = g.filetype,
          total_lines = g.total_lines,
          show_lnum = g.show_lnum,
          id = g.id,
        }
      end
    end
  end
  return specs
end

--- Check whether `gid` is unique among virtual groups in `groups`.
--- @param groups table[]
--- @param gid string?
--- @param target_idx integer 0-indexed
--- @return boolean
local function is_unique_virtual_id(groups, gid, target_idx)
  if not gid or gid == '' then
    return false
  end
  for i = 1, #groups do
    local g = groups[i]
    if (i - 1) ~= target_idx and g.is_virtual and g.id == gid then
      return false
    end
  end
  return true
end

--- Replace virtual group `group_idx` (0-indexed) with new virtual slices `vslices`.
--- Uses atomic `nvim_buf_add_slice(..., { replace_group = ... })` whenever possible.
--- @param buf integer
--- @param groups table[] Current `nvim_buf_get_mbuf(buf, {})` snapshot
--- @param group_idx integer 0-indexed
--- @param vslices { lines: string[], start_row: integer }[]
--- @param meta { path?: string, filetype?: string, total_lines: integer, show_lnum: boolean, id?: string }
local function replace_virtual_group(buf, groups, group_idx, vslices, meta)
  if #vslices == 0 then
    api.nvim_buf_del_slice(buf, { group = group_idx })
    return
  end

  if #vslices == 1 then
    local sl = vslices[1]
    api.nvim_buf_add_slice(buf, sl.lines, sl.start_row, -1, {
      replace_group = group_idx,
      id = meta.id,
      path = meta.path,
      filetype = meta.filetype,
      total_lines = meta.total_lines,
      show_lnum = meta.show_lnum,
    })
    return
  end

  if is_unique_virtual_id(groups, meta.id, group_idx) then
    local first = vslices[1]
    api.nvim_buf_add_slice(buf, first.lines, first.start_row, -1, {
      replace_group = group_idx,
      id = meta.id,
      path = meta.path,
      filetype = meta.filetype,
      total_lines = meta.total_lines,
      show_lnum = meta.show_lnum,
    })
    for i = 2, #vslices do
      local sl = vslices[i]
      api.nvim_buf_add_slice(buf, sl.lines, sl.start_row, -1, {
        merge = true,
        id = meta.id,
        path = meta.path,
        filetype = meta.filetype,
        total_lines = meta.total_lines,
        show_lnum = meta.show_lnum,
      })
    end
    return
  end

  local replacement = {
    slices = vslices,
    path = meta.path,
    filetype = meta.filetype,
    total_lines = meta.total_lines,
    show_lnum = meta.show_lnum,
    id = meta.id,
  }
  local specs = serialize_groups_for_set(buf, groups, group_idx, replacement)
  api.nvim_buf_set_mbuf(buf, specs, { clamp = true })
end

--- Open a target window according to `opts.split` or `opts.win`, returning the chosen winid.
--- @param opts table?
--- @param fallback_win? integer
--- @return integer?
local function open_target_win(opts, fallback_win)
  opts = opts or {}
  if opts.win == false then
    return nil
  end
  if type(opts.win) == 'number' then
    local w = opts.win == 0 and api.nvim_get_current_win() or opts.win
    if api.nvim_win_is_valid(w) then
      return w
    end
  end

  local sp = opts.split
  if sp then
    if sp == 'tab' then
      vim.cmd('tabnew')
    elseif sp == 'vertical' or sp == 'vsplit' or sp == 'right' then
      vim.cmd('vsplit')
    elseif sp == 'left' then
      vim.cmd('leftabove vsplit')
    elseif sp == 'above' then
      vim.cmd('leftabove split')
    else
      vim.cmd('split')
    end
    return api.nvim_get_current_win()
  end

  if fallback_win and api.nvim_win_is_valid(fallback_win) then
    return fallback_win
  end
  return api.nvim_get_current_win()
end

-- ---------------------------------------------------------------------------
-- Public API: Setup & UI Management
-- ---------------------------------------------------------------------------

--- Configure global `vim.mbuf` defaults and UI chrome options.
--- @param opts? vim.mbuf.SetupOpts
function M.setup(opts)
  if opts then
    vim.validate('opts', opts, 'table')
    for _, k in ipairs({ 'auto_ui', 'auto_promote', 'sync_budget_ms', 'context' }) do
      if opts[k] ~= nil then
        config[k] = opts[k]
      end
    end
  end

  local ui_opts = {}
  if opts then
    for k, v in pairs(opts) do
      if k ~= 'auto_ui' and k ~= 'auto_promote' and k ~= 'sync_budget_ms' and k ~= 'context' then
        ui_opts[k] = v
      end
    end
  end
  ui.configure(ui_opts)
end

--- Attach lazy viewport chrome UI to a multibuffer (`buftype=mbuf`).
--- Uses a single shared private namespace `vim.mbuf.ui` with O(log S) visible-slice lookup.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param opts? vim.mbuf.UIOpts Optional per-buffer UI chrome overrides
function M.attach_ui(buf, opts)
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    error('vim.mbuf.attach_ui: buffer is not a multibuffer (buftype=mbuf)', 2)
  end
  ui.attach(target, opts)
end

--- Detach lazy viewport chrome UI from a multibuffer and clear its UI extmarks.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
function M.detach_ui(buf)
  local target = resolve_buf(buf)
  ui.detach(target)
end

--- Refresh lazy viewport chrome UI for a multibuffer without tearing down state or transforms.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param force? boolean Force re-rendering cached header/divider signatures
function M.refresh_ui(buf, force)
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    error('vim.mbuf.refresh_ui: buffer is not a multibuffer (buftype=mbuf)', 2)
  end
  if ui.is_attached(target) then
    ui.refresh(target, force == true)
  end
end

--- Set or clear the per-multibuffer highlight transform callback for pickers/dimming.
--- `fn(info)` may return `{ hl_fn = fun(hl_group): string?, base_hl = string? }`.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param fn? vim.mbuf.HlTransformFn Pass `nil` to clear
function M.set_hl_transform(buf, fn)
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    error('vim.mbuf.set_hl_transform: buffer is not a multibuffer (buftype=mbuf)', 2)
  end
  vim.validate('fn', fn, 'callable', true)
  ui.set_hl_transform(target, fn)
end

--- Enable automatic load-on-edit promotion when entering Insert mode on a virtual slice.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
function M.enable_auto_promote(buf)
  ensure_core_autocmds()
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    error('vim.mbuf.enable_auto_promote: buffer is not a multibuffer (buftype=mbuf)', 2)
  end
  if auto_promote_bufs[target] then
    return
  end
  auto_promote_bufs[target] = true
  api.nvim_create_autocmd('InsertEnter', {
    group = core_augroup,
    buffer = target,
    callback = function()
      if not is_valid_mbuf(target) then
        return
      end
      local win = api.nvim_get_current_win()
      if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= target then
        return
      end
      local row = api.nvim_win_get_cursor(win)[1] - 1
      local ok, info = pcall(api.nvim_buf_get_slice_info, target, row, {})
      if ok and info and info.is_virtual and info.path then
        pcall(M.promote, target, row)
      end
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Public API: Creation & Zero-bufload Async Opening
-- ---------------------------------------------------------------------------

--- Create a new native multibuffer (`buftype=mbuf`), optionally with initial groups and UI chrome.
--- @param opts? vim.mbuf.CreateOpts
--- @return integer bufnr
function M.create(opts)
  ensure_core_autocmds()
  opts = opts or {}
  vim.validate('opts', opts, 'table')

  local c_opts = {}
  if opts.listed ~= nil then
    c_opts.listed = opts.listed
  end
  if opts.groups ~= nil then
    c_opts.groups = opts.groups
  end
  if opts.clamp ~= nil then
    c_opts.clamp = opts.clamp
  end

  local buf = api.nvim_create_mbuf(c_opts)

  if opts.name and opts.name ~= '' then
    pcall(api.nvim_buf_set_name, buf, opts.name)
  end

  if opts.filetype ~= false then
    vim.bo[buf].filetype = type(opts.filetype) == 'string' and opts.filetype or 'multibuffer'
  end

  local want_ui = opts.ui ~= false and (opts.ui ~= nil or config.auto_ui ~= false)
  if want_ui then
    ui.attach(buf, type(opts.ui) == 'table' and opts.ui or nil)
  end

  if opts.auto_promote or (opts.auto_promote == nil and config.auto_promote) then
    M.enable_auto_promote(buf)
  end

  return buf
end

--- Parse a single user item (explicit slice, path, virtual lines, quickfix, or LSP Location).
--- @param item vim.mbuf.OpenItem
--- @param default_ctx integer
--- @param prefer_live boolean
--- @param load_buffers boolean
--- @return table?
local function normalize_open_item(item, default_ctx, prefer_live, load_buffers)
  if type(item) ~= 'table' then
    return nil
  end

  -- 1. Pre-populated virtual lines group
  if item.lines ~= nil then
    local lines = #item.lines > 0 and item.lines or { '' }
    local start_row = math.max(0, item.start_row or 0)
    local path = item.path and reader.normalize_path(item.path) or nil
    local ft = item.filetype or (path and highlight.get_filetype(path) or nil)
    return {
      kind = 'raw_virtual',
      lines = lines,
      start_row = start_row,
      path = path,
      filetype = ft,
      total_lines = item.total_lines or (start_row + #lines),
      show_lnum = item.show_lnum ~= false,
      id = item.id,
    }
  end

  -- 2. Resolve source buffer or file path
  local src_buf = nil --- @type integer?
  local norm_path = nil --- @type string?

  if item.buf and item.buf > 0 and api.nvim_buf_is_valid(item.buf) then
    if api.nvim_buf_is_loaded(item.buf) or load_buffers then
      src_buf = item.buf
    else
      local bname = api.nvim_buf_get_name(item.buf)
      if bname ~= '' then
        norm_path = reader.normalize_path(bname)
      else
        src_buf = item.buf
      end
    end
  elseif item.bufnr and item.bufnr > 0 and api.nvim_buf_is_valid(item.bufnr) then
    if api.nvim_buf_is_loaded(item.bufnr) or load_buffers then
      src_buf = item.bufnr
    else
      local bname = api.nvim_buf_get_name(item.bufnr)
      if bname ~= '' then
        norm_path = reader.normalize_path(bname)
      else
        src_buf = item.bufnr
      end
    end
  end

  if not src_buf and not norm_path then
    local raw_path = item.path or item.filename
    if not raw_path and (item.uri or item.targetUri) then
      local uri = item.uri or item.targetUri
      raw_path = vim.uri_to_fname(uri)
    end
    if raw_path and raw_path ~= '' then
      norm_path = reader.normalize_path(raw_path)
    end
  end

  if not src_buf and norm_path and prefer_live then
    local lbuf = reader.get_loaded_buf(norm_path)
    if lbuf then
      src_buf = lbuf
    end
  end

  if not src_buf and not norm_path then
    return nil
  end

  -- 3. Resolve intervals (0-indexed half-open `[start_row, end_row)`)
  local intervals = {} --- @type { start_row: integer, end_row: integer }[]
  if item.slices and #item.slices > 0 then
    for i = 1, #item.slices do
      local sl = item.slices[i]
      local sr = sl.start_row or sl[1] or 0
      local er = sl.end_row or sl[2] or -1
      intervals[#intervals + 1] = { start_row = math.max(0, sr), end_row = er }
    end
  elseif item.start_row ~= nil or item.end_row ~= nil then
    local sr = math.max(0, item.start_row or 0)
    local er = item.end_row ~= nil and item.end_row or -1
    intervals[1] = { start_row = sr, end_row = er }
  elseif item.range or item.targetSelectionRange or item.targetRange then
    local r = item.range or item.targetSelectionRange or item.targetRange
    local sr = math.max(0, (r.start and r.start.line or 0) - default_ctx)
    local er_base = (r['end'] and r['end'].line or sr) + 1
    local er = math.max(sr + 1, er_base + default_ctx)
    intervals[1] = { start_row = sr, end_row = er }
  elseif item.lnum ~= nil then
    local lnum = math.max(1, item.lnum)
    local end_lnum = (item.end_lnum and item.end_lnum >= lnum) and item.end_lnum or lnum
    local sr = math.max(0, lnum - 1 - default_ctx)
    local er = math.max(sr + 1, end_lnum + default_ctx)
    intervals[1] = { start_row = sr, end_row = er }
  else
    intervals[1] = { start_row = 0, end_row = -1 }
  end

  if src_buf then
    return {
      kind = 'live',
      buf = src_buf,
      intervals = merge_intervals(intervals),
      show_lnum = item.show_lnum ~= false,
      id = item.id,
    }
  end

  local ft = item.filetype or highlight.get_filetype(norm_path)
  return {
    kind = 'file',
    path = norm_path,
    filetype = ft,
    intervals = merge_intervals(intervals),
    show_lnum = item.show_lnum ~= false,
    id = item.id,
  }
end

--- Patch a batch of newly read files from `_reader.read_async` into `buf`.
--- @param buf integer
--- @param st vim.mbuf.RuntimeState
--- @param ready_paths string[]
local function apply_async_batch(buf, st, ready_paths)
  if not is_valid_mbuf(buf) then
    return
  end

  local to_apply = {} --- @type { pending: vim.mbuf.PendingVirtualGroup, fentry: vim.mbuf.FileCacheEntry }[]
  local seen = {} --- @type table<string, boolean>
  for i = 1, #ready_paths do
    local np = ready_paths[i]
    if not seen[np] then
      seen[np] = true
      local list = st.pending_by_path[np]
      if list then
        for j = 1, #list do
          local p = list[j]
          if not p.loaded then
            local fentry = reader.get_cached(np, p.max_end_row)
              or reader.read_sync(np, p.max_end_row, true)
            p.loaded = true
            st.loading_count = math.max(0, st.loading_count - 1)
            to_apply[#to_apply + 1] = { pending = p, fentry = fentry }
          end
        end
        st.pending_by_path[np] = nil
      end
    end
  end

  if #to_apply == 0 then
    return
  end

  local saved = save_cursors(buf)
  local cur_groups = api.nvim_buf_get_mbuf(buf, {})

  -- Match each pending item to its current group index in `cur_groups` (skipping any promoted/deleted group).
  local matched = {} --- @type { group_idx: integer, pending: vim.mbuf.PendingVirtualGroup, fentry: vim.mbuf.FileCacheEntry }[]
  local used_idx = {} --- @type table<integer, boolean>
  local can_patch_in_place = true
  for i = 1, #to_apply do
    local entry = to_apply[i]
    local p = entry.pending
    local target_idx = nil --- @type integer?
    local want_start = p.intervals[1] and p.intervals[1].start_row or nil
    local cand = cur_groups[p.group_idx + 1]
    if
      not used_idx[p.group_idx]
      and cand
      and cand.is_virtual
      and cand.path == p.path
      and cand.id == p.id
      and (
        p.id ~= nil
        or want_start == nil
        or (cand.slices and cand.slices[1] and cand.slices[1].src_start == want_start)
      )
    then
      target_idx = p.group_idx
    else
      local fallback_idx = nil --- @type integer?
      for gi = 1, #cur_groups do
        local idx0 = gi - 1
        local g = cur_groups[gi]
        if not used_idx[idx0] and g.is_virtual and g.path == p.path and g.id == p.id then
          if want_start ~= nil and g.slices and g.slices[1] and g.slices[1].src_start == want_start then
            target_idx = idx0
            break
          elseif fallback_idx == nil and (p.id ~= nil or want_start == nil) then
            fallback_idx = idx0
          end
        end
      end
      if target_idx == nil then
        target_idx = fallback_idx
      end
    end
    if target_idx ~= nil then
      used_idx[target_idx] = true
      if #p.intervals > 1 and p.id == nil then
        can_patch_in_place = false
      end
      matched[#matched + 1] = {
        group_idx = target_idx,
        pending = p,
        fentry = entry.fentry,
      }
    end
  end

  if #matched == 0 then
    return
  end

  if can_patch_in_place then
    for i = 1, #matched do
      local m = matched[i]
      local p = m.pending
      local vslices = build_virtual_slices_from_lines(m.fentry.lines, p.intervals)
      local first = vslices[1]
      if first then
        pcall(api.nvim_buf_add_slice, buf, first.lines, first.start_row, -1, {
          replace_group = m.group_idx,
          id = p.id,
          path = p.path,
          filetype = p.filetype,
          total_lines = m.fentry.total_lines,
          show_lnum = p.show_lnum,
        })
        for si = 2, #vslices do
          local sl = vslices[si]
          pcall(api.nvim_buf_add_slice, buf, sl.lines, sl.start_row, -1, {
            merge = true,
            id = p.id,
            path = p.path,
            filetype = p.filetype,
            total_lines = m.fentry.total_lines,
            show_lnum = p.show_lnum,
          })
        end
      end
    end
  else
    -- Fallback only when a matched batch contains multi-slice groups without `id`
    local by_idx = {} --- @type table<integer, table>
    for i = 1, #matched do
      local m = matched[i]
      local p = m.pending
      local vslices = build_virtual_slices_from_lines(m.fentry.lines, p.intervals)
      by_idx[m.group_idx] = {
        slices = vslices,
        path = p.path,
        filetype = p.filetype,
        total_lines = m.fentry.total_lines,
        show_lnum = p.show_lnum,
        id = p.id,
      }
    end
    local specs = {} --- @type table[]
    for gi = 1, #cur_groups do
      local repl = by_idx[gi - 1]
      if repl then
        specs[#specs + 1] = repl
      else
        local one = serialize_groups_for_set(buf, { cur_groups[gi] })
        specs[#specs + 1] = one[1]
      end
    end
    pcall(api.nvim_buf_set_mbuf, buf, specs, { clamp = true })
  end

  restore_cursors(buf, saved)
  ui.refresh(buf, false)
end

--- Open a list of items (buffers, file paths, virtual lines, quickfix entries, or LSP locations)
--- in a multibuffer. Unloaded file paths stream via zero-`bufload` async `vim.uv` reads into
--- virtual slices so 500-1,000+ results open instantaneously.
--- @param items vim.mbuf.OpenItem[]
--- @param opts? vim.mbuf.OpenOpts
--- @return integer bufnr
function M.open(items, opts)
  ensure_core_autocmds()
  vim.validate('items', items, 'table')
  opts = opts or {}
  vim.validate('opts', opts, 'table')

  local reuse_buf = nil --- @type integer?
  if opts.buf ~= nil then
    vim.validate('opts.buf', opts.buf, 'number')
    reuse_buf = resolve_buf(opts.buf)
    if not is_valid_mbuf(reuse_buf) then
      error('vim.mbuf.open: opts.buf is not a valid multibuffer (buftype=mbuf)', 2)
    end
  end

  local default_ctx = opts.context ~= nil and opts.context or (config.context or 0)
  local prefer_live = opts.prefer_live ~= false
  local load_buffers = opts.load_buffers == true
  local do_group = opts.group ~= false

  -- Normalize and optionally group entries sharing the same live buffer or file path + id.
  local normalized = {} --- @type table[]
  local group_lookup = {} --- @type table<string, table>

  for i = 1, #items do
    local entry = normalize_open_item(items[i], default_ctx, prefer_live, load_buffers)
    if entry then
      if do_group and entry.kind ~= 'raw_virtual' then
        local key = entry.kind == 'live'
            and ('b:' .. tostring(entry.buf) .. ':' .. tostring(entry.id or ''))
          or ('p:' .. entry.path .. ':' .. tostring(entry.id or ''))
        local existing = group_lookup[key]
        if existing then
          for j = 1, #entry.intervals do
            existing.intervals[#existing.intervals + 1] = entry.intervals[j]
          end
        else
          group_lookup[key] = entry
          normalized[#normalized + 1] = entry
        end
      else
        normalized[#normalized + 1] = entry
      end
    end
  end

  for i = 1, #normalized do
    if normalized[i].intervals then
      normalized[i].intervals = merge_intervals(normalized[i].intervals)
      normalized[i].max_end_row = compute_max_end_row(normalized[i].intervals)
    end
  end

  -- Build priority traversal order radiating outward from `opts.priority_key` (if any)
  local prio_idx = nil --- @type integer?
  local pk = opts.priority_key
  if pk ~= nil then
    local pk_path = nil --- @type string?
    if type(pk) == 'string' and pk ~= '' then
      pk_path = reader.normalize_path(pk)
    elseif type(pk) == 'number' and pk > 0 and api.nvim_buf_is_valid(pk) then
      local bname = api.nvim_buf_get_name(pk)
      if bname ~= '' then
        pk_path = reader.normalize_path(bname)
      end
    end
    for i = 1, #normalized do
      local e = normalized[i]
      if
        (type(pk) == 'number' and e.kind == 'live' and e.buf == pk)
        or (pk_path ~= nil and e.path == pk_path)
        or (type(pk) == 'string' and e.id == pk)
      then
        prio_idx = i
        break
      end
    end
  end

  local visit_order = {} --- @type integer[]
  if prio_idx then
    visit_order[1] = prio_idx
    local total = #normalized
    for offset = 1, total - 1 do
      if prio_idx + offset <= total then
        visit_order[#visit_order + 1] = prio_idx + offset
      end
      if prio_idx - offset >= 1 then
        visit_order[#visit_order + 1] = prio_idx - offset
      end
    end
  else
    for i = 1, #normalized do
      visit_order[i] = i
    end
  end

  -- Pass 1: Grab already-cached file entries (zero I/O)
  local resolved_fentries = {} --- @type table<integer, vim.mbuf.FileCacheEntry>
  for i = 1, #normalized do
    local e = normalized[i]
    if e.kind == 'file' then
      local hit = reader.get_cached(e.path, e.max_end_row)
      if hit then
        resolved_fentries[i] = hit
      end
    end
  end

  -- Pass 2: Read cold files synchronously up to `sync_budget_ms` (or all if `opts.sync == true`)
  local sync_all = opts.sync == true
  local budget_ms = sync_all and math.huge
    or (opts.sync_budget_ms ~= nil and opts.sync_budget_ms or config.sync_budget_ms or DEFAULT_SYNC_BUDGET_MS)

  if budget_ms > 0 then
    local min_slices = sync_all and math.huge
      or (
        opts.sync_budget_ms == nil and MIN_SYNC_SLICES
        or math.min(MIN_SYNC_SLICES, math.max(1, math.floor(budget_ms * 4)))
      )
    local deadline = sync_all and math.huge or (uv.hrtime() + budget_ms * 1e6)
    local resolved_slices = 0

    for _, i in ipairs(visit_order) do
      local e = normalized[i]
      if e.kind ~= 'file' or resolved_fentries[i] then
        resolved_slices = resolved_slices + (e.intervals and #e.intervals or 1)
      else
        if not sync_all and resolved_slices >= min_slices and uv.hrtime() >= deadline then
          break
        end
        resolved_fentries[i] = reader.read_sync(e.path, e.max_end_row, true)
        resolved_slices = resolved_slices + #e.intervals
      end
    end
  end

  -- Assemble C group specifications (live + ready virtual + placeholder virtual)
  local c_groups = {} --- @type table[]
  local pending_by_path = {} --- @type table<string, vim.mbuf.PendingVirtualGroup[]>
  local unloaded_reqs = {} --- @type table<integer, { path: string, max_end_row: integer? }>
  local loading_count = 0

  for i = 1, #normalized do
    local e = normalized[i]
    local g_idx = #c_groups -- 0-indexed
    if e.kind == 'live' then
      local sls = {} --- @type [integer, integer][]
      for j = 1, #e.intervals do
        sls[j] = { e.intervals[j].start_row, e.intervals[j].end_row }
      end
      c_groups[#c_groups + 1] = {
        buf = e.buf,
        slices = sls,
        id = e.id,
        show_lnum = e.show_lnum,
      }
    elseif e.kind == 'raw_virtual' then
      c_groups[#c_groups + 1] = {
        lines = e.lines,
        start_row = e.start_row,
        path = e.path,
        filetype = e.filetype,
        total_lines = e.total_lines,
        show_lnum = e.show_lnum,
        id = e.id,
      }
    else
      local fentry = resolved_fentries[i]
      if fentry then
        if fentry.from_buf and prefer_live then
          local sls = {} --- @type [integer, integer][]
          for j = 1, #e.intervals do
            sls[j] = { e.intervals[j].start_row, e.intervals[j].end_row }
          end
          c_groups[#c_groups + 1] = {
            buf = fentry.from_buf,
            slices = sls,
            id = e.id,
            show_lnum = e.show_lnum,
          }
        else
          local vslices = build_virtual_slices_from_lines(fentry.lines, e.intervals)
          c_groups[#c_groups + 1] = {
            slices = vslices,
            path = e.path,
            filetype = e.filetype,
            total_lines = fentry.total_lines,
            show_lnum = e.show_lnum,
            id = e.id,
          }
        end
      else
        local placeholders, est_total = build_placeholder_slices(e.intervals)
        c_groups[#c_groups + 1] = {
          slices = placeholders,
          path = e.path,
          filetype = e.filetype,
          total_lines = est_total,
          show_lnum = e.show_lnum,
          id = e.id,
        }
        --- @type vim.mbuf.PendingVirtualGroup
        local pending = {
          group_idx = g_idx,
          path = e.path,
          id = e.id,
          filetype = e.filetype,
          show_lnum = e.show_lnum,
          intervals = e.intervals,
          max_end_row = e.max_end_row,
          loaded = false,
        }
        local plist = pending_by_path[e.path]
        if not plist then
          plist = {}
          pending_by_path[e.path] = plist
        end
        plist[#plist + 1] = pending
        unloaded_reqs[i] = { path = e.path, max_end_row = e.max_end_row }
        loading_count = loading_count + 1
      end
    end
  end

  local async_reqs = {} --- @type { path: string, max_end_row: integer? }[]
  for _, i in ipairs(visit_order) do
    if unloaded_reqs[i] then
      async_reqs[#async_reqs + 1] = unloaded_reqs[i]
    end
  end

  -- Create or reuse target multibuffer
  local buf --- @type integer
  if reuse_buf then
    buf = reuse_buf
    local old_st = states[buf]
    if old_st then
      old_st.generation = old_st.generation + 1
      if old_st.async_job then
        old_st.async_job.cancel()
        old_st.async_job = nil
      end
    end
    api.nvim_buf_set_mbuf(buf, c_groups, { clamp = opts.clamp ~= false })
    if opts.ui ~= false and not ui.is_attached(buf) and (opts.ui ~= nil or config.auto_ui ~= false) then
      ui.attach(buf, type(opts.ui) == 'table' and opts.ui or nil)
    elseif ui.is_attached(buf) then
      ui.refresh(buf, true)
    end
  else
    buf = M.create({
      listed = opts.listed,
      groups = c_groups,
      clamp = opts.clamp ~= false,
      name = opts.name,
      filetype = opts.filetype,
      ui = opts.ui,
      auto_promote = opts.auto_promote,
    })
  end

  local prev_gen = states[buf] and states[buf].generation or 0
  --- @type vim.mbuf.RuntimeState
  local st = {
    generation = prev_gen + 1,
    loading_count = loading_count,
    active_jobs = 0,
    async_job = nil,
    pending_by_path = pending_by_path,
    on_loaded = opts.on_loaded,
  }
  states[buf] = st

  -- Display in target window (unless opts.win == false)
  local target_win = open_target_win(opts)
  if target_win then
    api.nvim_win_set_buf(target_win, buf)
    ui.refresh(buf, false)
    ui.reveal_topfill(target_win, buf, true)
  end

  -- Kick off async `vim.uv` reads for remaining unloaded files
  if #async_reqs > 0 then
    local gen = st.generation
    st.active_jobs = 1
    st.async_job = reader.read_async(
      async_reqs,
      function(ready_paths)
        if states[buf] ~= st or st.generation ~= gen or not is_valid_mbuf(buf) then
          return
        end
        apply_async_batch(buf, st, ready_paths)
      end,
      function()
        if states[buf] ~= st or st.generation ~= gen then
          return
        end
        st.active_jobs = math.max(0, st.active_jobs - 1)
        st.async_job = nil
        -- Sweep any remaining unloaded entries
        if st.loading_count > 0 and is_valid_mbuf(buf) then
          local rem = {} --- @type string[]
          for np in pairs(st.pending_by_path) do
            rem[#rem + 1] = np
          end
          if #rem > 0 then
            apply_async_batch(buf, st, rem)
          end
          st.loading_count = 0
        end
        if st.on_loaded and is_valid_mbuf(buf) then
          local cb = st.on_loaded
          st.on_loaded = nil
          pcall(cb, buf)
        end
      end,
      function()
        return states[buf] ~= st or st.generation ~= gen
      end
    )
  elseif st.on_loaded then
    vim.schedule(function()
      if states[buf] == st and st.on_loaded and is_valid_mbuf(buf) then
        local cb = st.on_loaded
        st.on_loaded = nil
        pcall(cb, buf)
      end
    end)
  end

  return buf
end

--- Open the current quickfix list (or location list when `opts.loclist = true`) in a multibuffer.
--- @param opts? vim.mbuf.FromQflistOpts
--- @return integer bufnr
function M.from_qflist(opts)
  opts = opts or {}
  vim.validate('opts', opts, 'table')

  local qf_items = opts.items
  if not qf_items then
    if opts.loclist then
      qf_items = vim.fn.getloclist(opts.loclist_win or 0)
    else
      qf_items = vim.fn.getqflist()
    end
  end

  local items = {} --- @type vim.mbuf.OpenItem[]
  for i = 1, #qf_items do
    local q = qf_items[i]
    local has_source = (q.bufnr and q.bufnr > 0) or (q.filename and q.filename ~= '')
    if has_source and (q.valid == nil or q.valid ~= 0) then
      items[#items + 1] = {
        bufnr = q.bufnr,
        filename = q.filename,
        lnum = (q.lnum and q.lnum > 0) and q.lnum or 1,
        end_lnum = (q.end_lnum and q.end_lnum > 0) and q.end_lnum or nil,
      }
    end
  end

  local open_opts = vim.deepcopy(opts)
  open_opts.loclist = nil
  open_opts.loclist_win = nil
  open_opts.items = nil
  if open_opts.context == nil then
    open_opts.context = 2
  end

  return M.open(items, open_opts)
end

-- ---------------------------------------------------------------------------
-- Public API: Promotion, Resize (Expand/Shrink) & Navigation
-- ---------------------------------------------------------------------------

--- Promote a virtual read-only slice's group at 0-indexed `row` to a live editable buffer slice.
--- Runs `bufadd` + `bufload` and atomically replaces the virtual group while preserving cursors.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param row? integer 0-indexed row in multibuffer (defaults to cursor row)
--- @return integer? src_buf Live source buffer handle, or nil if no backing file/slice
function M.promote(buf, row)
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    error('vim.mbuf.promote: buffer is not a multibuffer (buftype=mbuf)', 2)
  end

  local r = resolve_row(target, row)
  local ok, info = pcall(api.nvim_buf_get_slice_info, target, r, {})
  if not ok or not info or info.slice_start == nil then
    return nil
  end

  if not info.is_virtual then
    return (info.buf and info.buf > 0 and api.nvim_buf_is_valid(info.buf)) and info.buf or nil
  end

  if not info.path or info.path == '' then
    return nil
  end

  local saved = save_cursors(target)
  local groups = api.nvim_buf_get_mbuf(target, {})
  local group = groups[info.group_idx + 1]
  if not group or not group.slices or #group.slices == 0 then
    return nil
  end

  -- Cancel any pending async virtual patch for this group so it cannot overwrite the live group.
  local st = states[target]
  if st and st.pending_by_path[info.path] then
    local plist = st.pending_by_path[info.path]
    for i = #plist, 1, -1 do
      if plist[i].group_idx == info.group_idx or (group.id ~= nil and plist[i].id == group.id) then
        if not plist[i].loaded then
          plist[i].loaded = true
          st.loading_count = math.max(0, st.loading_count - 1)
        end
        table.remove(plist, i)
      end
    end
    if #plist == 0 then
      st.pending_by_path[info.path] = nil
    end
  end

  local sbuf = vim.fn.bufadd(info.path)
  vim.fn.bufload(sbuf)

  local first = group.slices[1]
  if #group.slices == 1 then
    api.nvim_buf_add_slice(target, sbuf, first.src_start, first.src_end, {
      replace_group = info.group_idx,
      id = group.id,
      show_lnum = group.show_lnum,
      clamp = true,
    })
  else
    -- Check whether an earlier live group would intercept `merge = true`
    local merge_conflict = false
    for gi = 1, info.group_idx do
      local earlier = groups[gi]
      if
        not earlier.is_virtual
        and earlier.buf == sbuf
        and (group.id == nil or earlier.id == group.id)
      then
        merge_conflict = true
        break
      end
    end

    if not merge_conflict then
      api.nvim_buf_add_slice(target, sbuf, first.src_start, first.src_end, {
        replace_group = info.group_idx,
        id = group.id,
        show_lnum = group.show_lnum,
        clamp = true,
      })
      for i = 2, #group.slices do
        local sl = group.slices[i]
        api.nvim_buf_add_slice(target, sbuf, sl.src_start, sl.src_end, {
          merge = true,
          id = group.id,
          show_lnum = group.show_lnum,
          clamp = true,
        })
      end
    else
      local sls = {} --- @type [integer, integer][]
      for i = 1, #group.slices do
        sls[i] = { group.slices[i].src_start, group.slices[i].src_end }
      end
      local replacement = {
        buf = sbuf,
        slices = sls,
        id = group.id,
        show_lnum = group.show_lnum,
      }
      local specs = serialize_groups_for_set(target, groups, info.group_idx, replacement)
      api.nvim_buf_set_mbuf(target, specs, { clamp = true })
    end
  end

  restore_cursors(target, saved)
  ui.refresh(target, true)
  return sbuf
end

--- Internal shared resize implementation supporting both live and virtual slices.
--- `delta_start < 0` expands upward, `delta_start > 0` shrinks top.
--- `delta_end > 0` expands downward, `delta_end < 0` shrinks bottom.
--- @param buf integer
--- @param row? integer
--- @param delta_start integer
--- @param delta_end integer
--- @return boolean
local function resize_slice(buf, row, delta_start, delta_end)
  if not is_valid_mbuf(buf) then
    error('vim.mbuf: buffer is not a multibuffer (buftype=mbuf)', 3)
  end
  if delta_start == 0 and delta_end == 0 then
    return true
  end

  local r = resolve_row(buf, row)
  local ok, info = pcall(api.nvim_buf_get_slice_info, buf, r, {})
  if not ok or not info or info.slice_start == nil then
    return false
  end

  if not info.is_virtual then
    api.nvim_buf_resize_slice(buf, r, delta_start, delta_end, {})
    ui.refresh(buf, false)
    return true
  end

  -- Virtual slice resize (zero-`bufload` via `_reader` for disk-backed slices)
  local saved = save_cursors(buf)
  local groups = api.nvim_buf_get_mbuf(buf, {})
  local group = groups[info.group_idx + 1]
  if not group or not group.slices or #group.slices == 0 then
    return false
  end

  local raw_start = info.src_start + delta_start
  local raw_end = info.src_end + delta_end

  if info.path and info.path ~= '' then
    local want_end = math.max(info.src_end, raw_end) --- @type integer?
    for si = 1, #group.slices do
      local sl = group.slices[si]
      if sl.src_end == -1 then
        want_end = nil
        break
      elseif want_end ~= nil and sl.src_end > want_end then
        want_end = sl.src_end
      end
    end
    local max_row_req = want_end ~= nil and math.max(0, want_end - 1) or nil
    local fentry = reader.read_sync(info.path, max_row_req)
    local lc = math.max(1, #fentry.lines)
    local ns = math.max(0, raw_start)
    local ne = math.min(lc, raw_end)

    local intervals = {} --- @type { start_row: integer, end_row: integer }[]
    for si = 1, #group.slices do
      if (si - 1) == info.slice_idx then
        if raw_start < raw_end and ns < ne then
          intervals[#intervals + 1] = { start_row = ns, end_row = ne }
        end
      else
        local sl = group.slices[si]
        intervals[#intervals + 1] = { start_row = sl.src_start, end_row = sl.src_end }
      end
    end

    if #intervals == 0 then
      api.nvim_buf_del_slice(buf, { group = info.group_idx })
    else
      local vslices = build_virtual_slices_from_lines(fentry.lines, intervals)
      replace_virtual_group(buf, groups, info.group_idx, vslices, {
        path = group.path,
        filetype = group.filetype,
        total_lines = fentry.total_lines,
        show_lnum = group.show_lnum,
        id = group.id,
      })
    end
    restore_cursors(buf, saved)
    ui.refresh(buf, false)
    return true
  end

  -- Pure in-memory virtual slice without backing file: can only shrink (or delete).
  if delta_start < 0 or delta_end > 0 then
    return false
  end
  if raw_start >= raw_end then
    api.nvim_buf_del_slice(buf, { row = r })
    restore_cursors(buf, saved)
    ui.refresh(buf, false)
    return true
  end

  local cur_lines = api.nvim_buf_get_lines(buf, info.slice_start, info.slice_end, false)
  local trim_top = raw_start - info.src_start
  local trim_bot = info.src_end - raw_end
  local kept = {} --- @type string[]
  for i = trim_top + 1, #cur_lines - trim_bot do
    kept[#kept + 1] = cur_lines[i]
  end

  local vslices = {} --- @type { lines: string[], start_row: integer }[]
  for si = 1, #group.slices do
    local sl = group.slices[si]
    if (si - 1) == info.slice_idx then
      vslices[#vslices + 1] = { lines = kept, start_row = raw_start }
    else
      local sl_lines = api.nvim_buf_get_lines(buf, sl.slice_start, sl.slice_end, false)
      vslices[#vslices + 1] = { lines = sl_lines, start_row = sl.src_start }
    end
  end
  replace_virtual_group(buf, groups, info.group_idx, vslices, {
    path = group.path,
    filetype = group.filetype,
    total_lines = group.total_lines,
    show_lnum = group.show_lnum,
    id = group.id,
  })
  restore_cursors(buf, saved)
  ui.refresh(buf, false)
  return true
end

--- Expand the slice at 0-indexed `row` outward by `delta_above` and `delta_below` lines.
--- Works on both live slices and disk-backed virtual slices (without triggering `bufload`).
--- Defaults: if both deltas are nil, expands 5 lines above and below; if only `delta_above`
--- is given, expands symmetrically by `delta_above` on both sides.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param row? integer 0-indexed row (defaults to cursor row)
--- @param delta_above? integer Lines to expand upward (positive)
--- @param delta_below? integer Lines to expand downward (positive)
--- @return boolean
function M.expand(buf, row, delta_above, delta_below)
  local target = resolve_buf(buf)
  local da, db --- @type integer, integer
  if delta_above == nil and delta_below == nil then
    da, db = 5, 5
  elseif delta_above ~= nil and delta_below == nil then
    da, db = delta_above, delta_above
  elseif delta_above == nil and delta_below ~= nil then
    da, db = 0, delta_below
  else
    da, db = delta_above, delta_below
  end
  return resize_slice(target, row, -da, db)
end

--- Shrink the slice at 0-indexed `row` inward by `delta_above` and `delta_below` lines.
--- Shrinking a slice to 0 lines removes the slice cleanly.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param row? integer 0-indexed row (defaults to cursor row)
--- @param delta_above? integer Lines to trim from top (positive)
--- @param delta_below? integer Lines to trim from bottom (positive)
--- @return boolean
function M.shrink(buf, row, delta_above, delta_below)
  local target = resolve_buf(buf)
  local da, db --- @type integer, integer
  if delta_above == nil and delta_below == nil then
    da, db = 5, 5
  elseif delta_above ~= nil and delta_below == nil then
    da, db = delta_above, delta_above
  elseif delta_above == nil and delta_below ~= nil then
    da, db = 0, delta_below
  else
    da, db = delta_above, delta_below
  end
  return resize_slice(target, row, da, -db)
end

--- Jump from a multibuffer window to the source buffer and exact line/column at the cursor.
--- Loads unloaded virtual slices via `bufadd` + `bufload` on jump.
--- @param win? integer Multibuffer window handle, or 0/nil for current window
--- @param opts? vim.mbuf.JumpOpts
--- @return boolean
function M.jump_to_source(win, opts)
  opts = opts or {}
  local src_win = (win == nil or win == 0) and api.nvim_get_current_win() or win
  if not api.nvim_win_is_valid(src_win) then
    return false
  end

  local buf = api.nvim_win_get_buf(src_win)
  if not is_valid_mbuf(buf) then
    return false
  end

  local cursor = api.nvim_win_get_cursor(src_win)
  local ok, info = pcall(api.nvim_buf_get_slice_info, buf, cursor[1] - 1, {})
  if not ok or not info or info.slice_start == nil then
    return false
  end

  local target_buf = nil --- @type integer?
  if not info.is_virtual and info.buf and info.buf > 0 and api.nvim_buf_is_valid(info.buf) then
    target_buf = info.buf
  elseif info.path and info.path ~= '' then
    target_buf = vim.fn.bufadd(info.path)
    vim.fn.bufload(target_buf)
  else
    return false
  end

  local dest_win = nil --- @type integer?
  if opts.win and api.nvim_win_is_valid(opts.win) then
    dest_win = opts.win
  elseif opts.split then
    api.nvim_set_current_win(src_win)
    dest_win = open_target_win(opts)
  elseif opts.reuse_win then
    for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
      if w ~= src_win and api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == target_buf then
        dest_win = w
        break
      end
    end
  end

  if not dest_win then
    dest_win = src_win
    -- Record jumplist entry so `<C-o>` returns directly to the multibuffer.
    api.nvim_win_call(src_win, function()
      pcall(vim.cmd, "normal! m'")
    end)
  end

  api.nvim_win_set_buf(dest_win, target_buf)
  api.nvim_set_current_win(dest_win)

  local lc = math.max(1, api.nvim_buf_line_count(target_buf))
  local lnum = math.max(1, math.min(info.src_row + 1, lc))
  local line = api.nvim_buf_get_lines(target_buf, lnum - 1, lnum, false)[1] or ''
  local col = math.min(cursor[2], #line)
  api.nvim_win_set_cursor(dest_win, { lnum, col })
  return true
end

-- ---------------------------------------------------------------------------
-- Public API: Async Loading State & Cache Control
-- ---------------------------------------------------------------------------

--- Return whether `buf` still has pending asynchronous `vim.uv` virtual-slice reads.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @return boolean
function M.is_loading(buf)
  local target = resolve_buf(buf)
  local st = states[target]
  if not st then
    return false
  end
  return st.loading_count > 0 or st.active_jobs > 0
end

--- Synchronously resolve specific pending async virtual slices without disturbing unrelated
--- background async reads (and without triggering `bufload`).
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param target? integer|string|{ start_row: integer, end_row: integer } Target bufnr, path, 0-indexed row range, or nil for all
function M.ensure_loaded(buf, target)
  local target_buf = resolve_buf(buf)
  if not is_valid_mbuf(target_buf) then
    return
  end
  local st = states[target_buf]
  if not st or st.loading_count <= 0 or next(st.pending_by_path) == nil then
    return
  end

  local paths_to_load = {} --- @type string[]
  local seen = {} --- @type table<string, boolean>
  local function add_norm_path(np)
    if np and st.pending_by_path[np] and not seen[np] then
      seen[np] = true
      paths_to_load[#paths_to_load + 1] = np
    end
  end

  if target == nil then
    for np in pairs(st.pending_by_path) do
      add_norm_path(np)
    end
  elseif type(target) == 'string' then
    add_norm_path(reader.normalize_path(target))
  elseif type(target) == 'number' then
    if target > 0 and api.nvim_buf_is_valid(target) then
      local bname = api.nvim_buf_get_name(target)
      if bname ~= '' then
        add_norm_path(reader.normalize_path(bname))
      end
    end
  elseif type(target) == 'table' then
    local lc = api.nvim_buf_line_count(target_buf)
    if lc > 0 then
      local sr = math.max(0, target.start_row or 0)
      local er = math.min(lc - 1, target.end_row or sr)
      local row = sr
      while row <= er do
        local ok, info = pcall(api.nvim_buf_get_slice_info, target_buf, row, {})
        if not ok or not info or info.slice_end == nil then
          break
        end
        if info.is_virtual and info.path then
          add_norm_path(info.path)
        end
        row = math.max(row + 1, info.slice_end)
      end
    end
  end

  if #paths_to_load > 0 then
    apply_async_batch(target_buf, st, paths_to_load)
  end

  if st.loading_count <= 0 then
    if st.async_job then
      st.async_job.cancel()
      st.async_job = nil
    end
    st.active_jobs = 0
    if st.on_loaded and is_valid_mbuf(target_buf) then
      local cb = st.on_loaded
      st.on_loaded = nil
      pcall(cb, target_buf)
    end
  end
end

--- Wait up to `timeout_ms` (default 5000ms) for all async virtual-slice reads in `buf` to finish.
--- @param buf? integer Multibuffer handle, or 0/nil for current buffer
--- @param timeout_ms? integer
--- @return boolean
function M.wait(buf, timeout_ms)
  local target = resolve_buf(buf)
  if not is_valid_mbuf(target) then
    return false
  end
  if not M.is_loading(target) then
    return true
  end
  vim.wait(timeout_ms or 5000, function()
    return not M.is_loading(target)
  end, 2)
  return not M.is_loading(target)
end

--- Clear cached disk file contents and virtual Treesitter highlight trees/spans.
--- @param path? string Optional file path to evict; clears all caches when omitted
function M.clear_cache(path)
  reader.clear_cache(path)
  if path ~= nil then
    highlight.invalidate_cache(reader.normalize_path(path))
  else
    highlight.invalidate_cache(nil)
  end
end

return M
