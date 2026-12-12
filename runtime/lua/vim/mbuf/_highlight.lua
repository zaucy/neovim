local api = vim.api
local reader = require('vim.mbuf._reader')

local M = {}

local MAX_SPAN_CACHE = 2048
local MAX_STRING_TREES = 256
local HUGE_FILE_LINES = 2000
local CONTEXT_BEFORE = 80
local CONTEXT_AFTER = 20

-- ---------------------------------------------------------------------------
-- Filetype, Language, Query & Capture Caches
-- ---------------------------------------------------------------------------

--- @type table<string, string|false>
local ft_by_ext = {
  lua = 'lua',
  c = 'c',
  h = 'c',
  cpp = 'cpp',
  cc = 'cpp',
  cxx = 'cpp',
  hpp = 'cpp',
  rs = 'rust',
  py = 'python',
  js = 'javascript',
  mjs = 'javascript',
  cjs = 'javascript',
  ts = 'typescript',
  tsx = 'typescriptreact',
  jsx = 'javascriptreact',
  go = 'go',
  json = 'json',
  toml = 'toml',
  yaml = 'yaml',
  yml = 'yaml',
  md = 'markdown',
  vim = 'vim',
  sh = 'sh',
  bash = 'bash',
  zsh = 'zsh',
  css = 'css',
  html = 'html',
  zig = 'zig',
  cs = 'cs',
  java = 'java',
  txt = 'text',
}

--- @type table<string, string|false>
local ft_by_basename = {}
--- @type table<string, string|false>
local lang_by_ft = {}
--- @type table<string, boolean>
local lang_ready = {}
--- @type table<string, vim.treesitter.Query|false>
local query_by_lang = {}
--- @type table<string, (string|false)[]>
local capture_hl_by_lang = {}

--- Resolve filetype from file path using cached extension/basename lookup (`vim.filetype.match`).
--- @param path string?
--- @return string?
function M.get_filetype(path)
  if not path or path == '' then
    return nil
  end
  local basename = path:match('[^/\\]+$') or path
  local stem, ext = basename:match('^([^.]+)%.([%w_%+-]+)$')
  if stem and ext and stem ~= '' then
    local low_ext = ext:lower()
    local cached = ft_by_ext[low_ext]
    if cached ~= nil then
      return cached or nil
    end
    local ok, ft = pcall(vim.filetype.match, { filename = 'x.' .. low_ext })
    local val = (ok and ft and ft ~= '') and ft or false
    ft_by_ext[low_ext] = val
    return val or nil
  end

  local cached_base = ft_by_basename[basename]
  if cached_base ~= nil then
    return cached_base or nil
  end
  local ok, ft = pcall(vim.filetype.match, { filename = basename })
  local val = (ok and ft and ft ~= '') and ft or false
  ft_by_basename[basename] = val
  return val or nil
end

--- Resolve an available Treesitter language for a filetype.
--- @param ft string?
--- @return string?
local function get_ready_lang(ft)
  if not ft or ft == '' then
    return nil
  end
  local lang = lang_by_ft[ft]
  if lang == nil then
    lang = vim.treesitter.language.get_lang(ft) or ft
    lang_by_ft[ft] = lang or false
  end
  if not lang then
    return nil
  end
  local ready = lang_ready[lang]
  if ready == nil then
    local ok, added = pcall(vim.treesitter.language.add, lang)
    ready = (ok and added ~= false) and true or false
    lang_ready[lang] = ready
  end
  if not ready then
    return nil
  end
  return lang
end

--- Resolve cached highlights query and precomputed `@capture.lang` highlight group names.
--- @param tlang string
--- @return vim.treesitter.Query?, (string|false)[]?
local function get_highlights_query(tlang)
  local q = query_by_lang[tlang]
  if q == nil then
    local ok, res = pcall(vim.treesitter.query.get, tlang, 'highlights')
    if ok and res then
      q = res
      local caps = {} --- @type (string|false)[]
      for id, cap in ipairs(res.captures) do
        if vim.startswith(cap, '_') then
          caps[id] = false
        else
          caps[id] = '@' .. cap .. '.' .. tlang
        end
      end
      capture_hl_by_lang[tlang] = caps
    else
      q = false
    end
    query_by_lang[tlang] = q
  end
  if not q then
    return nil, nil
  end
  return q, capture_hl_by_lang[tlang]
end

-- ---------------------------------------------------------------------------
-- String Parser Tree LRU Cache (Unloaded Files <= 2,000 lines)
-- ---------------------------------------------------------------------------

--- @class vim.mbuf.StringTreeEntry
--- @field path string
--- @field version integer
--- @field lang string
--- @field source_str string
--- @field parser vim.treesitter.LanguageTree
--- @field prev? vim.mbuf.StringTreeEntry
--- @field next? vim.mbuf.StringTreeEntry

--- @type table<string, vim.mbuf.StringTreeEntry>
local string_tree_map = {}
--- @type vim.mbuf.StringTreeEntry?
local st_head = nil
--- @type vim.mbuf.StringTreeEntry?
local st_tail = nil
local st_count = 0

--- @param e vim.mbuf.StringTreeEntry
local function st_remove(e)
  if e.prev then
    e.prev.next = e.next
  else
    st_head = e.next
  end
  if e.next then
    e.next.prev = e.prev
  else
    st_tail = e.prev
  end
  e.prev = nil
  e.next = nil
end

--- @param e vim.mbuf.StringTreeEntry
local function st_push_front(e)
  e.prev = nil
  e.next = st_head
  if st_head then
    st_head.prev = e
  else
    st_tail = e
  end
  st_head = e
end

--- @param norm_path string
--- @param version integer
--- @param lang string
--- @param lines string[]
--- @return vim.treesitter.LanguageTree?, string?
local function get_or_parse_string_tree(norm_path, version, lang, lines)
  local existing = string_tree_map[norm_path]
  if existing and existing.version == version and existing.lang == lang then
    if st_head ~= existing then
      st_remove(existing)
      st_push_front(existing)
    end
    return existing.parser, existing.source_str
  end
  if existing then
    st_remove(existing)
    string_tree_map[norm_path] = nil
    st_count = st_count - 1
  end

  local source_str = table.concat(lines, '\n')
  local ok, parser = pcall(vim.treesitter.get_string_parser, source_str, lang, { error = false })
  if not ok or not parser then
    return nil, nil
  end
  local pok = pcall(function()
    parser:parse(true)
  end)
  if not pok then
    return nil, nil
  end

  while st_count >= MAX_STRING_TREES and st_tail do
    local victim = st_tail
    st_remove(victim)
    string_tree_map[victim.path] = nil
    st_count = st_count - 1
  end

  local entry = {
    path = norm_path,
    version = version,
    lang = lang,
    source_str = source_str,
    parser = parser,
  }
  string_tree_map[norm_path] = entry
  st_count = st_count + 1
  st_push_front(entry)
  return parser, source_str
end

-- ---------------------------------------------------------------------------
-- Extracted Highlight Span LRU Cache
-- ---------------------------------------------------------------------------

--- @class vim.mbuf.SpanCacheEntry
--- @field key string
--- @field source_key string
--- @field n integer
--- @field rel_sr integer[]
--- @field sc integer[]
--- @field rel_er integer[]
--- @field ec integer[]
--- @field hl string[]
--- @field prio integer[]
--- @field prev? vim.mbuf.SpanCacheEntry
--- @field next? vim.mbuf.SpanCacheEntry

--- @type table<string, vim.mbuf.SpanCacheEntry>
local span_map = {}
--- @type vim.mbuf.SpanCacheEntry?
local sp_head = nil
--- @type vim.mbuf.SpanCacheEntry?
local sp_tail = nil
local sp_count = 0

--- @param e vim.mbuf.SpanCacheEntry
local function sp_remove(e)
  if e.prev then
    e.prev.next = e.next
  else
    sp_head = e.next
  end
  if e.next then
    e.next.prev = e.prev
  else
    sp_tail = e.prev
  end
  e.prev = nil
  e.next = nil
end

--- @param e vim.mbuf.SpanCacheEntry
local function sp_push_front(e)
  e.prev = nil
  e.next = sp_head
  if sp_head then
    sp_head.prev = e
  else
    sp_tail = e
  end
  sp_head = e
end

--- @param e vim.mbuf.SpanCacheEntry
local function sp_put(e)
  local old = span_map[e.key]
  if old then
    sp_remove(old)
  else
    while sp_count >= MAX_SPAN_CACHE and sp_tail do
      local victim = sp_tail
      sp_remove(victim)
      span_map[victim.key] = nil
      sp_count = sp_count - 1
    end
    sp_count = sp_count + 1
  end
  span_map[e.key] = e
  sp_push_front(e)
end

--- @param source_key string
--- @param cache_key string
--- @return vim.mbuf.SpanCacheEntry
local function put_empty_spans(source_key, cache_key)
  local empty = {
    key = cache_key,
    source_key = source_key,
    n = 0,
    rel_sr = {},
    sc = {},
    rel_er = {},
    ec = {},
    hl = {},
    prio = {},
  }
  sp_put(empty)
  return empty
end

--- Invalidate cached string trees and highlight spans for a normalized path (or all if nil).
--- @param norm_path string?
function M.invalidate_cache(norm_path)
  if norm_path == nil then
    string_tree_map = {}
    st_head = nil
    st_tail = nil
    st_count = 0
    span_map = {}
    sp_head = nil
    sp_tail = nil
    sp_count = 0
    return
  end
  local st_e = string_tree_map[norm_path]
  if st_e then
    st_remove(st_e)
    string_tree_map[norm_path] = nil
    st_count = st_count - 1
  end
  local target_src = 'p:' .. norm_path
  local node = sp_head
  while node do
    local nxt = node.next
    if node.source_key == target_src then
      sp_remove(node)
      span_map[node.key] = nil
      sp_count = sp_count - 1
    end
    node = nxt
  end
end

reader.on_invalidate(M.invalidate_cache)

--- Extract clamped Treesitter highlight spans for `[s_start, s_end)` from a parsed `LanguageTree`.
--- @param parser vim.treesitter.LanguageTree
--- @param query_source string
--- @param q_start integer 0-indexed start row in parser coordinate space
--- @param q_end integer 0-indexed exclusive end row in parser coordinate space
--- @param row_offset integer Added to capture rows to map into source coordinate space
--- @param s_start integer 0-indexed start row in source
--- @param s_end integer 0-indexed exclusive end row in source
--- @param line_lens integer[] 1-indexed byte lengths of `[s_start .. s_end - 1]`
--- @param source_key string
--- @param cache_key string
--- @return vim.mbuf.SpanCacheEntry
local function extract_spans_from_parser(
  parser,
  query_source,
  q_start,
  q_end,
  row_offset,
  s_start,
  s_end,
  line_lens,
  source_key,
  cache_key
)
  local rel_sr = {} --- @type integer[]
  local sc_arr = {} --- @type integer[]
  local rel_er = {} --- @type integer[]
  local ec_arr = {} --- @type integer[]
  local hl_arr = {} --- @type string[]
  local prio_arr = {} --- @type integer[]
  local n = 0
  local slice_len = s_end - s_start
  local default_prio = vim.hl.priorities.treesitter or 100

  pcall(function()
    parser:for_each_tree(function(tstree, ltree)
      local tlang = ltree:lang()
      local query, cap_hls = get_highlights_query(tlang)
      if not query or not cap_hls then
        return
      end
      for id, node, metadata in query:iter_captures(tstree:root(), query_source, q_start, q_end) do
        local hlg = cap_hls[id]
        if hlg then
          local sr, sc, er, ec = node:range()
          sr = sr + row_offset
          er = er + row_offset

          if er > s_start or (er == s_start and ec > 0) then
            if sr < s_end then
              if sr < s_start then
                sr = s_start
                sc = 0
              end
              local r_sr = sr - s_start
              local r_er = er - s_start
              if r_er >= slice_len then
                r_er = slice_len - 1
                ec = line_lens[slice_len] or 0
              end

              local start_max = line_lens[r_sr + 1] or 0
              local safe_sc = sc < start_max and sc or start_max
              local end_max = line_lens[r_er + 1] or 0
              local safe_ec = ec < end_max and ec or end_max

              if r_er > r_sr or (r_er == r_sr and safe_ec > safe_sc) then
                local prio = tonumber(
                  metadata and (metadata.priority or (metadata[id] and metadata[id].priority))
                ) or default_prio
                n = n + 1
                rel_sr[n] = r_sr
                sc_arr[n] = safe_sc
                rel_er[n] = r_er
                ec_arr[n] = safe_ec
                hl_arr[n] = hlg
                prio_arr[n] = prio
              end
            end
          end
        end
      end
    end)
  end)

  local entry = {
    key = cache_key,
    source_key = source_key,
    n = n,
    rel_sr = rel_sr,
    sc = sc_arr,
    rel_er = rel_er,
    ec = ec_arr,
    hl = hl_arr,
    prio = prio_arr,
  }
  sp_put(entry)
  return entry
end

--- Compute or fetch cached Treesitter spans for a virtual slice visible window `[v_start, v_end)`.
--- Uses full-file string parser (files <= 2,000 lines), bounded context window (huge files),
--- or direct in-memory slice parsing for standalone virtual slices without a disk entry.
--- @param mbuf integer
--- @param info table Result from `nvim_buf_get_slice_info`
--- @param v_start integer 0-indexed inclusive visible mbuf start row
--- @param v_end integer 0-indexed exclusive visible mbuf end row
--- @return vim.mbuf.SpanCacheEntry?
function M.get_virtual_spans(mbuf, info, v_start, v_end)
  if v_end <= v_start then
    return nil
  end

  local ft = info.filetype
  if not ft or ft == '' then
    ft = M.get_filetype(info.path)
  end
  local lang = get_ready_lang(ft)
  if not lang then
    return nil
  end

  local s_start = info.src_start + (v_start - info.slice_start)
  local s_end = s_start + (v_end - v_start)

  -- Fast path: disk-backed file entry in `_reader` cache (gives full-file / 80-line context!)
  local norm_path = info.path and reader.normalize_path(info.path) or nil
  local fentry = norm_path and reader.get_cached(norm_path, math.max(0, s_end - 1)) or nil
  if fentry and not fentry.missing and not fentry.from_buf then
    local version = fentry.version
    local source_key = 'p:' .. norm_path
    local cache_key = source_key .. ':' .. version .. ':' .. lang .. ':' .. s_start .. ':' .. s_end
    local hit = span_map[cache_key]
    if hit then
      if sp_head ~= hit then
        sp_remove(hit)
        sp_push_front(hit)
      end
      return hit
    end

    local mb_lines = api.nvim_buf_get_lines(mbuf, v_start, v_end, false)
    local line_lens = {} --- @type integer[]
    for i = 1, #mb_lines do
      line_lens[i] = #mb_lines[i]
    end

    local lines = fentry.lines
    local total_lines = #lines
    if total_lines == 0 then
      return put_empty_spans(source_key, cache_key)
    end

    if total_lines <= HUGE_FILE_LINES then
      local parser, source_str = get_or_parse_string_tree(norm_path, version, lang, lines)
      if not parser or not source_str then
        return put_empty_spans(source_key, cache_key)
      end
      local safe_s = math.max(0, math.min(s_start, total_lines - 1))
      local safe_e = math.max(safe_s, math.min(s_end, total_lines))
      return extract_spans_from_parser(
        parser,
        source_str,
        safe_s,
        safe_e,
        0,
        s_start,
        s_end,
        line_lens,
        source_key,
        cache_key
      )
    else
      -- Bounded context window [max(0, s_start - 80), min(total, s_end + 20)] for huge files
      local win_start = math.max(0, s_start - CONTEXT_BEFORE)
      local win_end = math.min(total_lines, s_end + CONTEXT_AFTER)
      if win_end <= win_start then
        return put_empty_spans(source_key, cache_key)
      end
      local sub_str = table.concat(lines, '\n', win_start + 1, win_end)
      local ok, parser = pcall(vim.treesitter.get_string_parser, sub_str, lang, { error = false })
      if not ok or not parser then
        return put_empty_spans(source_key, cache_key)
      end
      pcall(function()
        parser:parse(true)
      end)
      local q_start = math.max(0, s_start - win_start)
      local q_end = math.max(q_start, math.min(win_end - win_start, s_end - win_start))
      return extract_spans_from_parser(
        parser,
        sub_str,
        q_start,
        q_end,
        win_start,
        s_start,
        s_end,
        line_lens,
        source_key,
        cache_key
      )
    end
  end

  -- Fallback: standalone / in-memory virtual slice (bounded context within the slice itself)
  local tick = api.nvim_buf_get_changedtick(mbuf)
  local source_key = 'm:' .. mbuf
  local cache_key = source_key .. ':' .. tick .. ':' .. lang .. ':' .. v_start .. ':' .. v_end
  local hit = span_map[cache_key]
  if hit then
    if sp_head ~= hit then
      sp_remove(hit)
      sp_push_front(hit)
    end
    return hit
  end

  local ctx_start = math.max(info.slice_start, v_start - CONTEXT_BEFORE)
  local ctx_end = math.min(info.slice_end, v_end + CONTEXT_AFTER)
  local ctx_lines = api.nvim_buf_get_lines(mbuf, ctx_start, ctx_end, false)
  if #ctx_lines == 0 then
    return put_empty_spans(source_key, cache_key)
  end

  local rel_offset = v_start - ctx_start
  local line_lens = {} --- @type integer[]
  for i = 1, v_end - v_start do
    line_lens[i] = #(ctx_lines[rel_offset + i] or '')
  end

  local sub_str = table.concat(ctx_lines, '\n')
  local ok, parser = pcall(vim.treesitter.get_string_parser, sub_str, lang, { error = false })
  if not ok or not parser then
    return put_empty_spans(source_key, cache_key)
  end
  pcall(function()
    parser:parse(true)
  end)

  return extract_spans_from_parser(
    parser,
    sub_str,
    rel_offset,
    rel_offset + (v_end - v_start),
    ctx_start,
    v_start,
    v_end,
    line_lens,
    source_key,
    cache_key
  )
end

-- Reusable ephemeral extmark option table (zero per-span table allocation in `on_win`)
local ts_ext_opts = {
  end_row = 0,
  end_col = 0,
  hl_group = '',
  priority = 100,
  ephemeral = true,
}

--- Emit ephemeral Treesitter highlight extmarks for a visible virtual slice range `[v_start, v_end)`.
--- @param mbuf integer
--- @param ns integer
--- @param info table Result from `nvim_buf_get_slice_info`
--- @param v_start integer 0-indexed inclusive visible mbuf start row
--- @param v_end integer 0-indexed exclusive visible mbuf end row
--- @param hl_fn? fun(hl_group: string): string? Optional highlight remap callback
--- @return integer count Number of ephemeral highlight spans emitted
function M.highlight_virtual_slice(mbuf, ns, info, v_start, v_end, hl_fn)
  local span_entry = M.get_virtual_spans(mbuf, info, v_start, v_end)
  if not span_entry or span_entry.n == 0 then
    return 0
  end

  local set_extmark = api.nvim_buf_set_extmark
  local rel_sr = span_entry.rel_sr
  local sc_arr = span_entry.sc
  local rel_er = span_entry.rel_er
  local ec_arr = span_entry.ec
  local hl_arr = span_entry.hl
  local prio_arr = span_entry.prio
  local emitted = 0

  for k = 1, span_entry.n do
    local hlg = hl_arr[k]
    if hl_fn then
      hlg = hl_fn(hlg) or hlg
    end
    if hlg and hlg ~= '' then
      ts_ext_opts.end_row = v_start + rel_er[k]
      ts_ext_opts.end_col = ec_arr[k]
      ts_ext_opts.hl_group = hlg
      ts_ext_opts.priority = prio_arr[k]
      set_extmark(mbuf, ns, v_start + rel_sr[k], sc_arr[k], ts_ext_opts)
      emitted = emitted + 1
    end
  end

  return emitted
end

return M
