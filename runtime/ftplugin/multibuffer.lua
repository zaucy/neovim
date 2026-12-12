if vim.b.did_ftplugin then
  return
end
vim.b.did_ftplugin = 1

local api = vim.api

local undo_lines = {} --- @type string[]

if not vim.g.no_plugin_maps and not vim.g.no_multibuffer_maps then
  --- Jump to the next or previous slice group boundary in O(log S).
  --- @param forward boolean
  local function jump_group(forward)
    local buf = api.nvim_get_current_buf()
    if vim.bo[buf].buftype ~= 'mbuf' then
      return
    end
    local lc = api.nvim_buf_line_count(buf)
    if lc <= 0 then
      return
    end

    local count = vim.v.count1
    local row = api.nvim_win_get_cursor(0)[1] - 1

    for _ = 1, count do
      local ok, info = pcall(api.nvim_buf_get_slice_info, buf, row, {})
      if not ok or not info or info.slice_start == nil then
        break
      end
      local cur_group = info.group_idx

      if forward then
        local next_row = info.slice_end
        local moved = false
        while next_row < lc do
          local nok, ninfo = pcall(api.nvim_buf_get_slice_info, buf, next_row, {})
          if not nok or not ninfo or ninfo.slice_start == nil then
            break
          end
          if ninfo.group_idx ~= cur_group then
            row = ninfo.slice_start
            moved = true
            break
          end
          next_row = ninfo.slice_end
        end
        if not moved then
          break
        end
      else
        if row > info.slice_start or info.slice_idx > 0 then
          -- Jump to the start of the current group first.
          local scan = info.slice_start
          while scan > 0 do
            local pok, pinfo = pcall(api.nvim_buf_get_slice_info, buf, scan - 1, {})
            if not pok or not pinfo or pinfo.group_idx ~= cur_group then
              break
            end
            scan = pinfo.slice_start
          end
          if scan < row then
            row = scan
          elseif scan > 0 then
            -- Already at start of current group: step into previous group's start.
            local pok, pinfo = pcall(api.nvim_buf_get_slice_info, buf, scan - 1, {})
            if pok and pinfo and pinfo.slice_start ~= nil then
              local prev_group = pinfo.group_idx
              local pscan = pinfo.slice_start
              while pscan > 0 do
                local ppok, ppinfo = pcall(api.nvim_buf_get_slice_info, buf, pscan - 1, {})
                if not ppok or not ppinfo or ppinfo.group_idx ~= prev_group then
                  break
                end
                pscan = ppinfo.slice_start
              end
              row = pscan
            end
          else
            break
          end
        elseif info.slice_start > 0 then
          local pok, pinfo = pcall(api.nvim_buf_get_slice_info, buf, info.slice_start - 1, {})
          if pok and pinfo and pinfo.slice_start ~= nil then
            local prev_group = pinfo.group_idx
            local pscan = pinfo.slice_start
            while pscan > 0 do
              local ppok, ppinfo = pcall(api.nvim_buf_get_slice_info, buf, pscan - 1, {})
              if not ppok or not ppinfo or ppinfo.group_idx ~= prev_group then
                break
              end
              pscan = ppinfo.slice_start
            end
            row = pscan
          else
            break
          end
        else
          break
        end
      end
    end

    api.nvim_win_set_cursor(0, { math.max(1, math.min(row + 1, lc)), 0 })
  end

  vim.keymap.set('n', '<CR>', function()
    vim.mbuf.jump_to_source(0)
  end, { buf = 0, silent = true, desc = 'Jump to source buffer line' })

  vim.keymap.set({ 'n', 'x' }, ']]', function()
    jump_group(true)
  end, { buf = 0, silent = true, desc = 'Next multibuffer group' })

  vim.keymap.set({ 'n', 'x' }, '[[', function()
    jump_group(false)
  end, { buf = 0, silent = true, desc = 'Previous multibuffer group' })

  undo_lines[#undo_lines + 1] = 'sil! exe "nunmap <buffer> <CR>"'
  undo_lines[#undo_lines + 1] = 'sil! exe "nunmap <buffer> ]]" | sil! exe "xunmap <buffer> ]]"'
  undo_lines[#undo_lines + 1] = 'sil! exe "nunmap <buffer> [[" | sil! exe "xunmap <buffer> [["'
end

if #undo_lines > 0 then
  vim.b.undo_ftplugin = (vim.b.undo_ftplugin and (vim.b.undo_ftplugin .. '\n') or '')
    .. table.concat(undo_lines, '\n')
end
