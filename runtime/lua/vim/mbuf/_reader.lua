local api = vim.api
local uv = vim.uv

local M = {}

local is_windows = vim.fn.has('win32') == 1

local MAX_FILES = 1024
local MAX_BYTES = 32 * 1024 * 1024 -- 32 MB bounded LRU cache
local STAT_TTL_NS = 300 * 1e6 -- 300 ms stat freshness window
local PARTIAL_FILE_THRESHOLD = 65536 -- 64 KB partial prefix read threshold
local MAX_CONCURRENT_ASYNC = 24
local MAX_NORM_CACHE = 8192

--- @class vim.mbuf.FileCacheEntry
--- @field path string Normalized absolute file path
--- @field lines string[] Cached lines (LF/CRLF normalized, no trailing \r)
--- @field bytes integer Byte size of cached payload
--- @field file_size integer Disk file size in bytes
--- @field mtime_sec integer Disk mtime seconds
--- @field mtime_nsec integer Disk mtime nanoseconds
--- @field checked_hrtime integer Last stat timestamp from uv.hrtime()
--- @field partial boolean True if only prefix lines were read
--- @field partial_lines_count integer Number of complete lines read when partial
--- @field total_lines integer Exact or estimated total line count
--- @field version integer Monotonic content version for highlight cache invalidation
--- @field from_buf? integer Source buffer handle when satisfied from a loaded buffer
--- @field missing? boolean True if file could not be opened/read
--- @field prev? vim.mbuf.FileCacheEntry
--- @field next? vim.mbuf.FileCacheEntry

--- @type table<string, vim.mbuf.FileCacheEntry>
local cache_map = {}
--- @type vim.mbuf.FileCacheEntry?
local lru_head = nil
--- @type vim.mbuf.FileCacheEntry?
local lru_tail = nil
local cache_count = 0
local cache_bytes = 0
local version_seq = 0

--- @type table<string, string>
local norm_cache = {}
local norm_cache_count = 0
--- @type string?
local cached_cwd = nil

--- @type (fun(norm_path: string?))[]
local invalidate_cbs = {}

--- Register a callback invoked whenever cached file entries are invalidated.
--- @param fn fun(norm_path: string?)
function M.on_invalidate(fn)
  for i = 1, #invalidate_cbs do
    if invalidate_cbs[i] == fn then
      return
    end
  end
  invalidate_cbs[#invalidate_cbs + 1] = fn
end

--- @param norm_path string?
local function notify_invalidate(norm_path)
  for i = 1, #invalidate_cbs do
    pcall(invalidate_cbs[i], norm_path)
  end
end

--- @return string
local function get_cwd_slash()
  if not cached_cwd then
    local c = uv.cwd() or ''
    if c:find('\\', 1, true) then
      c = c:gsub('\\', '/')
    end
    if #c > 1 and c:sub(-1) == '/' and not c:match('^%a:/$') then
      c = c:gsub('/+$', '')
    end
    cached_cwd = c
  end
  return cached_cwd
end

--- Collapse `.` and `..` segments in a forward-slash path.
--- @param p string
--- @return string
local function collapse_dots(p)
  if not p:find('/.', 1, true) then
    return p
  end
  local prefix = ''
  local rest = p
  if is_windows then
    local drive = p:match('^(%a:)/')
    if drive then
      prefix = drive
      rest = p:sub(3)
    elseif p:sub(1, 2) == '//' then
      prefix = '//'
      rest = p:sub(3)
    end
  elseif p:sub(1, 1) == '/' then
    prefix = '/'
    rest = p:sub(2)
  end

  local parts = {} --- @type string[]
  local n = 0
  for seg in rest:gmatch('[^/]+') do
    if seg == '.' then
      -- skip
    elseif seg == '..' then
      if n > 0 and parts[n] ~= '..' then
        parts[n] = nil
        n = n - 1
      elseif prefix == '' then
        n = n + 1
        parts[n] = '..'
      end
    else
      n = n + 1
      parts[n] = seg
    end
  end
  if prefix ~= '' then
    if prefix == '//' then
      return '//' .. table.concat(parts, '/')
    elseif prefix == '/' then
      return '/' .. table.concat(parts, '/')
    else
      return prefix .. '/' .. table.concat(parts, '/')
    end
  end
  return table.concat(parts, '/')
end

--- Normalize file path consistently (`/` separators, absolute, lowercase drive letter on Windows).
--- @param path string?
--- @return string?
function M.normalize_path(path)
  if not path or path == '' then
    return nil
  end
  local hit = norm_cache[path]
  if hit then
    return hit
  end

  local p = path
  if p:find('://', 1, true) then
    if p:find('\\', 1, true) then
      p = p:gsub('\\', '/')
    end
    norm_cache[path] = p
    return p
  end

  if p:find('\\', 1, true) then
    p = p:gsub('\\', '/')
  end

  local is_abs = false
  if is_windows then
    local b1 = p:byte(1)
    local is_drive = p:byte(2) == 58
      and b1 ~= nil
      and ((b1 >= 65 and b1 <= 90) or (b1 >= 97 and b1 <= 122))
    is_abs = is_drive or p:sub(1, 2) == '//' or p:sub(1, 1) == '/'
    if p:sub(1, 1) == '/' and p:sub(2, 2) ~= '/' then
      local cwd = get_cwd_slash()
      local drive = cwd:match('^(%a:)')
      if drive then
        p = drive .. p
        is_abs = true
      end
    end
  else
    is_abs = p:byte(1) == 47
  end

  if not is_abs then
    local cwd = get_cwd_slash()
    if cwd ~= '' then
      p = cwd .. '/' .. p
    end
  end

  p = collapse_dots(p)

  if #p > 1 and p:byte(#p) == 47 then
    if not (is_windows and #p == 3 and p:byte(2) == 58) then
      p = p:gsub('/+$', '')
      if p == '' then
        p = '/'
      elseif is_windows and #p == 2 and p:byte(2) == 58 then
        p = p .. '/'
      end
    end
  end

  if is_windows and p:byte(2) == 58 then
    local b1 = p:byte(1)
    if b1 and b1 >= 65 and b1 <= 90 then
      p = string.char(b1 + 32) .. p:sub(2)
    end
  end

  if norm_cache_count >= MAX_NORM_CACHE then
    norm_cache = {}
    norm_cache_count = 0
  end
  norm_cache[path] = p
  norm_cache_count = norm_cache_count + 1
  return p
end

-- ---------------------------------------------------------------------------
-- Open / Loaded Neovim Buffer Tracking (O(1) lookup, zero bufload)
-- ---------------------------------------------------------------------------

--- @type table<string, integer>
local bufs_by_path = {}
--- @type table<integer, string>
local path_by_buf = {}
--- @type table<integer, boolean>
local unnamed_bufs = {}
local has_unnamed_bufs = false
local autocmds_initialized = false

--- @param buf integer?
local function track_buf(buf)
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  local old_p = path_by_buf[buf]
  local raw_name = api.nvim_buf_get_name(buf)
  if raw_name == '' then
    if old_p and bufs_by_path[old_p] == buf then
      bufs_by_path[old_p] = nil
    end
    path_by_buf[buf] = nil
    unnamed_bufs[buf] = true
    has_unnamed_bufs = true
    return
  end
  unnamed_bufs[buf] = nil
  local np = M.normalize_path(raw_name)
  if old_p and old_p ~= np and bufs_by_path[old_p] == buf then
    bufs_by_path[old_p] = nil
  end
  if np then
    path_by_buf[buf] = np
    local cur = bufs_by_path[np]
    if
      not cur
      or not api.nvim_buf_is_valid(cur)
      or api.nvim_buf_is_loaded(buf)
      or not api.nvim_buf_is_loaded(cur)
    then
      bufs_by_path[np] = buf
    end
  end
end

--- @param buf integer
local function untrack_buf(buf)
  unnamed_bufs[buf] = nil
  local old_p = path_by_buf[buf]
  path_by_buf[buf] = nil
  if old_p and bufs_by_path[old_p] == buf then
    bufs_by_path[old_p] = nil
  end
end

local function sweep_unnamed_bufs()
  if not has_unnamed_bufs then
    return
  end
  local still_any = false
  for b in pairs(unnamed_bufs) do
    if not api.nvim_buf_is_valid(b) then
      unnamed_bufs[b] = nil
    else
      local nm = api.nvim_buf_get_name(b)
      if nm ~= '' then
        unnamed_bufs[b] = nil
        track_buf(b)
      else
        still_any = true
      end
    end
  end
  has_unnamed_bufs = still_any
end

local evict_entry

local function ensure_autocmds()
  if autocmds_initialized then
    return
  end
  autocmds_initialized = true

  local augroup = api.nvim_create_augroup('vim.mbuf.reader', { clear = true })

  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(b) then
      track_buf(b)
    end
  end

  api.nvim_create_autocmd({ 'BufNew', 'BufAdd', 'BufReadPost', 'BufNewFile', 'BufFilePost' }, {
    group = augroup,
    callback = function(args)
      track_buf(args.buf)
    end,
  })

  api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
    group = augroup,
    callback = function(args)
      untrack_buf(args.buf)
    end,
  })

  api.nvim_create_autocmd('BufWritePost', {
    group = augroup,
    callback = function(args)
      track_buf(args.buf)
      local nm = api.nvim_buf_is_valid(args.buf) and api.nvim_buf_get_name(args.buf) or args.file
      if nm and nm ~= '' then
        local np = M.normalize_path(nm)
        if np then
          evict_entry(np)
          notify_invalidate(np)
        end
      end
    end,
  })

  api.nvim_create_autocmd('FocusGained', {
    group = augroup,
    callback = function()
      local node = lru_head
      while node do
        node.checked_hrtime = 0
        node = node.next
      end
    end,
  })

  api.nvim_create_autocmd('DirChanged', {
    group = augroup,
    callback = function()
      cached_cwd = nil
      norm_cache = {}
      norm_cache_count = 0
    end,
  })
end

--- Return a valid AND loaded Neovim buffer for `norm_path`, if one exists.
--- @param norm_path string?
--- @return integer?
function M.get_loaded_buf(norm_path)
  if not norm_path then
    return nil
  end
  ensure_autocmds()
  if has_unnamed_bufs then
    sweep_unnamed_bufs()
  end
  local b = bufs_by_path[norm_path]
  if b then
    if api.nvim_buf_is_valid(b) then
      if api.nvim_buf_is_loaded(b) then
        local nm = api.nvim_buf_get_name(b)
        if nm ~= '' and M.normalize_path(nm) == norm_path then
          return b
        end
        track_buf(b)
      end
    else
      untrack_buf(b)
    end
  end
  return nil
end

--- Return any valid Neovim buffer (loaded or unloaded) registered for `norm_path`.
--- @param norm_path string?
--- @return integer?
function M.get_any_buf(norm_path)
  if not norm_path then
    return nil
  end
  ensure_autocmds()
  if has_unnamed_bufs then
    sweep_unnamed_bufs()
  end
  local b = bufs_by_path[norm_path]
  if b and api.nvim_buf_is_valid(b) then
    local nm = api.nvim_buf_get_name(b)
    if nm ~= '' and M.normalize_path(nm) == norm_path then
      return b
    end
    track_buf(b)
  elseif b then
    untrack_buf(b)
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Bounded 32 MB LRU File Cache
-- ---------------------------------------------------------------------------

--- @param entry vim.mbuf.FileCacheEntry
local function lru_remove(entry)
  local p = entry.prev
  local n = entry.next
  if p then
    p.next = n
  else
    lru_head = n
  end
  if n then
    n.prev = p
  else
    lru_tail = p
  end
  entry.prev = nil
  entry.next = nil
end

--- @param entry vim.mbuf.FileCacheEntry
local function lru_push_front(entry)
  entry.prev = nil
  entry.next = lru_head
  if lru_head then
    lru_head.prev = entry
  else
    lru_tail = entry
  end
  lru_head = entry
end

--- @param entry vim.mbuf.FileCacheEntry
local function lru_touch(entry)
  if lru_head == entry then
    return
  end
  lru_remove(entry)
  lru_push_front(entry)
end

--- @param norm_path string
evict_entry = function(norm_path)
  local existing = cache_map[norm_path]
  if not existing then
    return
  end
  lru_remove(existing)
  cache_map[norm_path] = nil
  cache_count = cache_count - 1
  cache_bytes = math.max(0, cache_bytes - existing.bytes)
end

local function enforce_limits()
  while (cache_count > MAX_FILES or cache_bytes > MAX_BYTES) and lru_tail do
    if cache_count <= 1 then
      break
    end
    evict_entry(lru_tail.path)
  end
end

--- @param entry vim.mbuf.FileCacheEntry
local function put_cache(entry)
  local old = cache_map[entry.path]
  if old then
    lru_remove(old)
    cache_bytes = math.max(0, cache_bytes - old.bytes)
  else
    cache_count = cache_count + 1
  end
  cache_map[entry.path] = entry
  cache_bytes = cache_bytes + entry.bytes
  lru_push_front(entry)
  enforce_limits()
end

--- Clear cached file lines for a single path, or all files if `path` is nil.
--- @param path string?
function M.clear_cache(path)
  if path ~= nil then
    local np = M.normalize_path(path)
    if np then
      evict_entry(np)
      notify_invalidate(np)
    end
  else
    cache_map = {}
    lru_head = nil
    lru_tail = nil
    cache_count = 0
    cache_bytes = 0
    notify_invalidate(nil)
  end
end

--- Return current LRU cache occupancy statistics.
--- @return { count: integer, bytes: integer, max_files: integer, max_bytes: integer }
function M.cache_stats()
  return {
    count = cache_count,
    bytes = cache_bytes,
    max_files = MAX_FILES,
    max_bytes = MAX_BYTES,
  }
end

-- ---------------------------------------------------------------------------
-- Line Splitting (LF & CRLF, Binary-Safe)
-- ---------------------------------------------------------------------------

--- Split raw file bytes into lines without trailing `\r`.
--- Matches Neovim buffer line semantics (`""` / `"\n"` -> `{ "" }`, trailing EOF `\n` stripped).
--- @param data string?
--- @return string[]
local function split_lines(data)
  if not data or #data == 0 then
    return { '' }
  end
  if data:find('\0', 1, true) then
    data = data:gsub('%z', ' ')
  end
  local len = #data
  if data:byte(len) == 10 then
    len = len - 1
    if len > 0 and data:byte(len) == 13 then
      len = len - 1
    end
    if len == 0 then
      return { '' }
    end
  end

  local lines = {} --- @type string[]
  local pos = 1
  local n = 0
  while pos <= len do
    local nl = data:find('\n', pos, true)
    if not nl or nl > len then
      local line_end = len
      if line_end >= pos and data:byte(line_end) == 13 then
        line_end = line_end - 1
      end
      n = n + 1
      lines[n] = data:sub(pos, line_end)
      break
    end
    local line_end = nl - 1
    if line_end >= pos and data:byte(line_end) == 13 then
      line_end = line_end - 1
    end
    n = n + 1
    lines[n] = data:sub(pos, line_end)
    pos = nl + 1
    if pos == len + 1 then
      n = n + 1
      lines[n] = ''
      break
    end
  end

  if n == 0 then
    return { '' }
  end
  return lines
end

--- Count `\n` occurrences in `s` starting at `start_pos`.
--- @param s string
--- @param start_pos integer?
--- @return integer count, integer last_nl_pos
local function count_newlines(s, start_pos)
  local count = 0
  local last_nl = 0
  local pos = start_pos or 1
  while true do
    local nl = s:find('\n', pos, true)
    if not nl then
      break
    end
    count = count + 1
    last_nl = nl
    pos = nl + 1
  end
  return count, last_nl
end

--- Estimate total lines when only a prefix of a large (>64 KB) file was read.
--- @param line_count integer
--- @param bytes_read integer
--- @param file_size integer
--- @param is_partial boolean
--- @return integer
local function compute_total_lines(line_count, bytes_read, file_size, is_partial)
  if not is_partial then
    return line_count
  end
  if bytes_read <= 0 or file_size <= bytes_read then
    return line_count + 1
  end
  local est = math.floor(line_count * (file_size / bytes_read))
  return math.max(line_count + 1, est)
end

-- ---------------------------------------------------------------------------
-- Cache Lookup & Synchronous Reader
-- ---------------------------------------------------------------------------

--- Check if `entry` covers `max_end_row` (0-indexed inclusive).
--- Need at least `max_end_row + 2` lines when partial so we know lines exist past `max_end_row`.
--- @param entry vim.mbuf.FileCacheEntry
--- @param max_end_row integer?
--- @return boolean
local function partial_entry_sufficient(entry, max_end_row)
  if not entry.partial then
    return true
  end
  if max_end_row == nil then
    return false
  end
  return max_end_row < (entry.partial_lines_count - 1)
end

--- Fast cache lookup (checks loaded buffer first, then LRU cache with 300ms stat TTL).
--- @param norm_path string
--- @param max_end_row integer? 0-indexed inclusive max row needed (nil = full file)
--- @return vim.mbuf.FileCacheEntry?
function M.get_cached(norm_path, max_end_row)
  ensure_autocmds()
  local lbuf = M.get_loaded_buf(norm_path)
  if lbuf then
    local blines = api.nvim_buf_get_lines(lbuf, 0, -1, false)
    if #blines == 0 then
      blines = { '' }
    end
    return {
      path = norm_path,
      lines = blines,
      bytes = 0,
      file_size = 0,
      mtime_sec = 0,
      mtime_nsec = 0,
      checked_hrtime = 0,
      partial = false,
      partial_lines_count = #blines,
      total_lines = #blines,
      version = api.nvim_buf_get_changedtick(lbuf),
      from_buf = lbuf,
    }
  end

  local entry = cache_map[norm_path]
  if not entry then
    return nil
  end
  if not partial_entry_sufficient(entry, max_end_row) then
    return nil
  end

  local now = uv.hrtime()
  if (now - entry.checked_hrtime) < STAT_TTL_NS then
    lru_touch(entry)
    return entry
  end

  local st = uv.fs_stat(norm_path)
  if not st or st.type ~= 'file' then
    if entry.missing then
      entry.checked_hrtime = now
      lru_touch(entry)
      return entry
    end
    evict_entry(norm_path)
    notify_invalidate(norm_path)
    return nil
  end

  if
    st.size == entry.file_size
    and st.mtime.sec == entry.mtime_sec
    and st.mtime.nsec == entry.mtime_nsec
    and not entry.missing
  then
    entry.checked_hrtime = now
    lru_touch(entry)
    return entry
  end

  evict_entry(norm_path)
  notify_invalidate(norm_path)
  return nil
end

--- Compute initial partial read byte size for a large (>64 KB) file.
--- @param file_size integer
--- @param max_end_row integer?
--- @return integer
local function compute_partial_bytes(file_size, max_end_row)
  if not max_end_row or file_size <= PARTIAL_FILE_THRESHOLD then
    return file_size
  end
  local want = math.max(16384, (max_end_row + 20) * 120)
  if want >= file_size then
    return file_size
  end
  return want
end

--- @param norm_path string
--- @param now integer
--- @return vim.mbuf.FileCacheEntry
local function make_missing_entry(norm_path, now)
  version_seq = version_seq + 1
  return {
    path = norm_path,
    lines = { '' },
    bytes = 1,
    file_size = 0,
    mtime_sec = 0,
    mtime_nsec = 0,
    checked_hrtime = now,
    partial = false,
    partial_lines_count = 1,
    total_lines = 1,
    version = version_seq,
    missing = true,
  }
end

--- Synchronously read a file (or return loaded buffer / fresh cache entry).
--- Transparently upgrades partial cache entries when `max_end_row` exceeds `partial_lines_count`.
--- @param path_or_norm string
--- @param max_end_row integer? 0-indexed inclusive max row needed (nil = full file)
--- @param is_already_norm boolean?
--- @return vim.mbuf.FileCacheEntry
function M.read_sync(path_or_norm, max_end_row, is_already_norm)
  ensure_autocmds()
  local norm_path = is_already_norm and path_or_norm or M.normalize_path(path_or_norm)
  if not norm_path then
    return make_missing_entry('', uv.hrtime())
  end

  local hit = M.get_cached(norm_path, max_end_row)
  if hit then
    return hit
  end

  local now = uv.hrtime()
  local fd = uv.fs_open(norm_path, 'r', 438)
  if not fd then
    local missing_entry = make_missing_entry(norm_path, now)
    put_cache(missing_entry)
    return missing_entry
  end

  local st = uv.fs_fstat(fd)
  if not st or st.type ~= 'file' then
    uv.fs_close(fd)
    local bad_entry = make_missing_entry(norm_path, now)
    put_cache(bad_entry)
    return bad_entry
  end

  local file_size = st.size
  if file_size == 0 then
    uv.fs_close(fd)
    version_seq = version_seq + 1
    local empty_entry = {
      path = norm_path,
      lines = { '' },
      bytes = 1,
      file_size = 0,
      mtime_sec = st.mtime.sec,
      mtime_nsec = st.mtime.nsec,
      checked_hrtime = now,
      partial = false,
      partial_lines_count = 1,
      total_lines = 1,
      version = version_seq,
    }
    put_cache(empty_entry)
    return empty_entry
  end

  local want_bytes = compute_partial_bytes(file_size, max_end_row)
  local is_partial = false
  local data --- @type string

  if want_bytes >= file_size then
    data = uv.fs_read(fd, file_size, 0) or ''
    uv.fs_close(fd)
  else
    local target_newlines = (max_end_row or 0) + 2
    local chunks = {} --- @type string[]
    local offset = 0
    local total_nl = 0
    local last_nl_global = 0
    local next_read = want_bytes

    while offset < file_size and total_nl < target_newlines do
      local to_read = math.min(next_read, file_size - offset)
      local chunk = uv.fs_read(fd, to_read, offset)
      if not chunk or #chunk == 0 then
        offset = file_size
        break
      end
      chunks[#chunks + 1] = chunk
      local nl_cnt, last_nl = count_newlines(chunk, 1)
      if nl_cnt > 0 then
        total_nl = total_nl + nl_cnt
        last_nl_global = offset + last_nl
      end
      offset = offset + #chunk
      next_read = math.min(file_size - offset, next_read * 2)
    end
    uv.fs_close(fd)

    local raw = (#chunks == 1) and chunks[1] or table.concat(chunks)
    if offset < file_size and last_nl_global > 0 then
      data = raw:sub(1, last_nl_global)
      is_partial = true
    else
      data = raw
      is_partial = false
    end
  end

  local lines = split_lines(data)
  version_seq = version_seq + 1
  local entry = {
    path = norm_path,
    lines = lines,
    bytes = math.max(1, #data),
    file_size = file_size,
    mtime_sec = st.mtime.sec,
    mtime_nsec = st.mtime.nsec,
    checked_hrtime = now,
    partial = is_partial,
    partial_lines_count = #lines,
    total_lines = compute_total_lines(#lines, #data, file_size, is_partial),
    version = version_seq,
  }
  put_cache(entry)
  return entry
end

--- Fetch `[start_row, end_row_excl)` lines (0-indexed half-open) synchronously without `bufload`.
--- @param path string
--- @param start_row integer
--- @param end_row_excl integer
--- @return string[]
function M.get_lines_range(path, start_row, end_row_excl)
  if end_row_excl <= start_row then
    return {}
  end
  local entry = M.read_sync(path, math.max(0, end_row_excl - 1))
  local out = {} --- @type string[]
  local lines = entry.lines
  local s = math.max(1, start_row + 1)
  local e = math.min(#lines, end_row_excl)
  for i = s, e do
    out[#out + 1] = lines[i]
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Deduplicated Bounded-Concurrency Async Reader
-- ---------------------------------------------------------------------------

--- @class vim.mbuf.InflightRead
--- @field max_end_row integer?
--- @field full boolean
--- @field callbacks (fun(norm_path: string))[]

--- @type table<string, vim.mbuf.InflightRead>
local inflight = {}
local active_async_count = 0
--- @type { norm_path: string, max_end_row: integer?, full: boolean }[]
local async_queue = {}
local queue_head = 1
local queue_tail = 0

local pump_async_queue

--- @param norm_path string
local function finish_inflight(norm_path)
  local inf = inflight[norm_path]
  inflight[norm_path] = nil
  active_async_count = math.max(0, active_async_count - 1)
  pump_async_queue()
  if inf then
    for i = 1, #inf.callbacks do
      inf.callbacks[i](norm_path)
    end
  end
end

--- @param norm_path string
--- @param st table?
--- @param data string?
--- @param is_partial boolean
--- @param missing boolean
local function store_async_result(norm_path, st, data, is_partial, missing)
  local now = uv.hrtime()
  if missing or not st then
    put_cache(make_missing_entry(norm_path, now))
    finish_inflight(norm_path)
    return
  end

  local payload = data or ''
  local lines = split_lines(payload)
  version_seq = version_seq + 1
  put_cache({
    path = norm_path,
    lines = lines,
    bytes = math.max(1, #payload),
    file_size = st.size,
    mtime_sec = st.mtime.sec,
    mtime_nsec = st.mtime.nsec,
    checked_hrtime = now,
    partial = is_partial,
    partial_lines_count = #lines,
    total_lines = compute_total_lines(#lines, #payload, st.size, is_partial),
    version = version_seq,
  })
  finish_inflight(norm_path)
end

--- @param norm_path string
--- @param max_end_row integer?
--- @param force_full boolean
local function start_one_async(norm_path, max_end_row, force_full)
  local eff_max = force_full and nil or max_end_row

  local existing = cache_map[norm_path]
  if
    existing
    and partial_entry_sufficient(existing, eff_max)
    and (uv.hrtime() - existing.checked_hrtime) < STAT_TTL_NS
  then
    active_async_count = active_async_count + 1
    finish_inflight(norm_path)
    return
  end

  active_async_count = active_async_count + 1

  uv.fs_open(norm_path, 'r', 438, function(open_err, fd)
    if open_err or not fd then
      store_async_result(norm_path, nil, nil, false, true)
      return
    end

    uv.fs_fstat(fd, function(stat_err, st)
      if stat_err or not st or st.type ~= 'file' then
        uv.fs_close(fd, function()
          store_async_result(norm_path, nil, nil, false, true)
        end)
        return
      end

      local file_size = st.size
      if file_size == 0 then
        uv.fs_close(fd, function()
          store_async_result(norm_path, st, '', false, false)
        end)
        return
      end

      local inf = inflight[norm_path]
      local cur_max = (inf and not inf.full) and inf.max_end_row or eff_max
      if inf and inf.full then
        cur_max = nil
      end

      local want_bytes = compute_partial_bytes(file_size, cur_max)
      if want_bytes >= file_size then
        uv.fs_read(fd, file_size, 0, function(read_err, data)
          uv.fs_close(fd, function()
            if read_err then
              store_async_result(norm_path, nil, nil, false, true)
            else
              store_async_result(norm_path, st, data or '', false, false)
            end
          end)
        end)
      else
        local target_newlines = (cur_max or 0) + 2
        local chunks = {} --- @type string[]
        local offset = 0
        local total_nl = 0
        local last_nl_global = 0
        local next_read = want_bytes

        local function read_more()
          local to_read = math.min(next_read, file_size - offset)
          uv.fs_read(fd, to_read, offset, function(read_err, chunk)
            if read_err then
              uv.fs_close(fd, function()
                store_async_result(norm_path, nil, nil, false, true)
              end)
              return
            end
            if not chunk or #chunk == 0 then
              offset = file_size
            else
              chunks[#chunks + 1] = chunk
              local nl_cnt, last_nl = count_newlines(chunk, 1)
              if nl_cnt > 0 then
                total_nl = total_nl + nl_cnt
                last_nl_global = offset + last_nl
              end
              offset = offset + #chunk
              next_read = math.min(file_size - offset, next_read * 2)
            end

            if offset < file_size and total_nl < target_newlines then
              read_more()
            else
              uv.fs_close(fd, function()
                local raw = (#chunks == 1) and chunks[1] or table.concat(chunks)
                if offset < file_size and last_nl_global > 0 then
                  store_async_result(norm_path, st, raw:sub(1, last_nl_global), true, false)
                else
                  store_async_result(norm_path, st, raw, false, false)
                end
              end)
            end
          end)
        end

        read_more()
      end
    end)
  end)
end

pump_async_queue = function()
  while active_async_count < MAX_CONCURRENT_ASYNC and queue_head <= queue_tail do
    local item = async_queue[queue_head]
    async_queue[queue_head] = nil
    queue_head = queue_head + 1
    if queue_head > queue_tail then
      queue_head = 1
      queue_tail = 0
    end
    local inf = inflight[item.norm_path]
    if inf and #inf.callbacks > 0 then
      start_one_async(item.norm_path, inf.max_end_row, inf.full)
    end
  end
end

--- Enqueue deduplicated async file reads on the libuv threadpool, coalescing completions onto
--- the main loop.
--- @param requests { path: string, max_end_row: integer? }[]
--- @param on_batch fun(paths: string[]) Called on main loop with newly ready normalized paths
--- @param on_done? fun() Called on main loop when all requested paths have completed
--- @param is_cancelled? fun(): boolean Fast-event-safe cancellation predicate
--- @return { cancel: fun() }
function M.read_async(requests, on_batch, on_done, is_cancelled)
  ensure_autocmds()
  local cancelled = false
  local handle = {
    cancel = function()
      cancelled = true
    end,
  }

  local function dead()
    return cancelled or (is_cancelled ~= nil and is_cancelled())
  end

  local order = {} --- @type { norm_path: string, full: boolean, max_end_row: integer? }[]
  local req_by_path = {} --- @type table<string, { norm_path: string, full: boolean, max_end_row: integer? }>
  for i = 1, #requests do
    local req = requests[i]
    local np = M.normalize_path(req.path)
    if np then
      local cur = req_by_path[np]
      if not cur then
        cur = {
          norm_path = np,
          full = (req.max_end_row == nil),
          max_end_row = req.max_end_row,
        }
        req_by_path[np] = cur
        order[#order + 1] = cur
      else
        if req.max_end_row == nil then
          cur.full = true
          cur.max_end_row = nil
        elseif not cur.full and req.max_end_row > (cur.max_end_row or 0) then
          cur.max_end_row = req.max_end_row
        end
      end
    end
  end

  if #order == 0 then
    if on_done and not dead() then
      vim.schedule(function()
        if not dead() then
          on_done()
        end
      end)
    end
    return handle
  end

  local pending_count = #order
  local ready_batch = {} --- @type string[]
  local flush_scheduled = false
  local batch_timer --- @type uv.uv_timer_t?

  local function close_timer()
    if batch_timer then
      if not batch_timer:is_closing() then
        batch_timer:stop()
        batch_timer:close()
      end
      batch_timer = nil
    end
  end

  local function flush_on_main()
    flush_scheduled = false
    close_timer()
    if dead() then
      ready_batch = {}
      return
    end
    if #ready_batch > 0 then
      local batch = ready_batch
      ready_batch = {}
      on_batch(batch)
    end
    if pending_count <= 0 and not dead() then
      if on_done then
        on_done()
      end
    end
  end

  --- @param immediate boolean
  local function schedule_flush(immediate)
    if dead() or flush_scheduled then
      return
    end
    if immediate or pending_count <= 0 or #ready_batch >= 64 then
      flush_scheduled = true
      close_timer()
      vim.schedule(flush_on_main)
    elseif not batch_timer then
      batch_timer = uv.new_timer()
      if batch_timer then
        batch_timer:start(4, 0, function()
          close_timer()
          if not flush_scheduled and not dead() then
            flush_scheduled = true
            vim.schedule(flush_on_main)
          end
        end)
      else
        flush_scheduled = true
        vim.schedule(flush_on_main)
      end
    end
  end

  --- @param np string
  local function on_one_ready(np)
    pending_count = pending_count - 1
    if dead() then
      close_timer()
      return
    end
    ready_batch[#ready_batch + 1] = np
    schedule_flush(pending_count <= 0)
  end

  for i = 1, #order do
    local item = order[i]
    local np = item.norm_path
    local eff_max = item.full and nil or item.max_end_row

    local lbuf = M.get_loaded_buf(np)
    if lbuf then
      on_one_ready(np)
    else
      local existing = cache_map[np]
      if
        existing
        and partial_entry_sufficient(existing, eff_max)
        and (uv.hrtime() - existing.checked_hrtime) < STAT_TTL_NS
      then
        lru_touch(existing)
        on_one_ready(np)
      else
        local inf = inflight[np]
        if inf then
          if item.full then
            inf.full = true
            inf.max_end_row = nil
          elseif not inf.full and eff_max and eff_max > (inf.max_end_row or 0) then
            inf.max_end_row = eff_max
          end
          inf.callbacks[#inf.callbacks + 1] = on_one_ready
        else
          inflight[np] = {
            full = item.full,
            max_end_row = eff_max,
            callbacks = { on_one_ready },
          }
          queue_tail = queue_tail + 1
          async_queue[queue_tail] = {
            norm_path = np,
            max_end_row = eff_max,
            full = item.full,
          }
        end
      end
    end
  end

  pump_async_queue()
  return handle
end

return M
