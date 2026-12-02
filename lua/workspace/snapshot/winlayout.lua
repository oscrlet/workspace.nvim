--- workspace/snapshot/winlayout.lua
--- Winlayout backend: pure-lua per-tab capture of the nested split tree
--- plus per-window {file, cursor, topline}. Zero external dependencies.
local M = {}
local api = vim.api
local views = require("workspace.snapshot.views")

M.kind = "winlayout"

function M.available()
  return true
end

-- Match on ownership instead of absence of file metadata. An unmarked leaf
-- can be a deliberate empty split or part of an older workspace snapshot.
local function prune(node, remove)
  if type(node) ~= "table" then return nil end
  if node[1] == "leaf" then
    if not remove[tostring(node[2])] then return node end
    return nil
  end
  if (node[1] ~= "row" and node[1] ~= "col") or type(node[2]) ~= "table" then return nil end
  local children = {}
  for _, child in ipairs(node[2]) do
    local keep = prune(child, remove)
    if keep then children[#children + 1] = keep end
  end
  if #children > 1 then return { node[1], children } end
  return children[1]
end

local function first_leaf(node)
  if not node then return nil end
  if node[1] == "leaf" then return node[2] end
  return first_leaf(node[2][1])
end

local function contains_win(node, win)
  if not node or not win then return false end
  if node[1] == "leaf" then return node[2] == win end
  for _, child in ipairs(node[2]) do
    if contains_win(child, win) then return true end
  end
  return false
end

local function metadata(win, identity)
  identity.view = api.nvim_win_call(win, vim.fn.winsaveview)
  identity.cursor = api.nvim_win_get_cursor(win)
  identity.topline = vim.fn.line("w0", win)
  identity.width = api.nvim_win_get_width(win)
  identity.height = api.nvim_win_get_height(win)
  return identity
end

local function transient(win, buf)
  return vim.w[win].workspace_layout_transient == true or vim.b[buf].workspace_layout_transient == true
end

local function canvas(win)
  local cfg = api.nvim_win_get_config(win)
  return cfg.relative == "" and not cfg.external and not transient(win, api.nvim_win_get_buf(win))
end

local function empty_buffer(buf, name)
  return name == "" and vim.bo[buf].buftype == "" and not vim.bo[buf].modified
    and api.nvim_buf_line_count(buf) == 1 and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

--- Capture a single tabpage's window layout into a blob.
---@param tabnr integer  tabpage handle
---@return table|nil decoded blob, or nil if the tabpage no longer exists
function M.capture(tabnr)
  local ok_idx, idx = pcall(api.nvim_tabpage_get_number, tabnr)
  if not ok_idx or not idx then
    return nil
  end
  local layout = vim.fn.winlayout(idx)
  local wins_meta = {}
  local files = {}
  local seen = {}
  local remove = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(tabnr)) do
    local buf = api.nvim_win_get_buf(win)
    local name = api.nvim_buf_get_name(buf)
    local key = tostring(win)
    if api.nvim_win_get_config(win).relative == "" then
      if transient(win, buf) then
        remove[key] = true
      else
        local stat = name ~= "" and (vim.uv or vim.loop).fs_stat(name)
        local logical = not stat and views.capture(win, buf)
        if stat then
          wins_meta[key] = metadata(win, { file = name })
          if not seen[name] then
            seen[name] = true
            files[#files + 1] = name
          end
        elseif logical then
          wins_meta[key] = metadata(win, { logical = logical })
        elseif empty_buffer(buf, name) then
          wins_meta[key] = metadata(win, { empty = true })
        end
      end
    end
  end
  local current = api.nvim_tabpage_get_win(tabnr)
  layout = prune(layout, remove)
  if not contains_win(layout, current) then
    local owner = vim.w[current].workbench_canvas_win
    local alternate = vim.fn.win_getid(vim.fn.tabpagewinnr(idx, "#"), idx)
    if contains_win(layout, owner) then
      current = owner
    else
      current = contains_win(layout, alternate) and alternate or first_leaf(layout)
    end
  end
  return {
    kind   = "winlayout",
    layout = layout,
    wins   = wins_meta,
    files  = files,  -- back-compat: older readers can still display file list
    current_win = current,
  }
end

--- Restore one tabpage's layout from a decoded blob.
--- Caller must have already focused the target tabpage.
---@param decoded table  blob returned by capture()
---@param tabnr integer  tabpage handle (already focused)
function M.restore(decoded, tabnr)
  if type(decoded) ~= "table" then return end
  -- Keep the root split on Canvas if a transient panel has the tab's focus.
  if not canvas(api.nvim_get_current_win()) then
    local wins = api.nvim_tabpage_list_wins(tabnr or 0)
    local target = vim.iter(wins):find(canvas)
    if target then
      api.nvim_set_current_win(target)
    else
      api.nvim_open_win(api.nvim_create_buf(true, false), true, { split = "below", win = -1 })
    end
  end
  pcall(vim.cmd, "silent only")
  local wins = decoded.wins or {}
  local restored = {}

  -- Legacy "files" form: just :edit / :badd each file.
  if decoded.kind == "files" then
    local first = true
    for _, f in ipairs(decoded.files or {}) do
      if first then
        pcall(vim.cmd, "silent edit " .. vim.fn.fnameescape(f))
        first = false
      else
        pcall(vim.cmd, "badd " .. vim.fn.fnameescape(f))
      end
    end
    return
  end

  local remove = {}
  for id, meta in pairs(wins) do
    if meta.logical and not views.available(meta.logical) then remove[id] = true end
  end
  local failed = {}
  local function build(node)
    if type(node) ~= "table" then return end
    if node[1] == "leaf" then
      local key = tostring(node[2])
      local meta = wins[key]
      if not meta then return end
      local win = api.nvim_get_current_win()
      if meta.file then
        pcall(vim.cmd, "silent edit " .. vim.fn.fnameescape(meta.file))
        if meta.cursor then
          pcall(api.nvim_win_set_cursor, win, meta.cursor)
        end
        if meta.topline then
          pcall(vim.fn.winrestview, { topline = meta.topline })
        end
      elseif meta.logical then
        if not views.restore(win, meta.logical, meta.view) then
          failed[#failed + 1] = win
          return
        end
      elseif meta.empty then
        api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
      else
        return
      end
      restored[key] = win
    elseif node[1] == "row" or node[1] == "col" then
      local children = node[2] or {}
      local split_cmd = node[1] == "row" and "rightbelow vsplit" or "rightbelow split"
      -- Allocate sibling roots before recursively subdividing any child.
      local roots = { vim.api.nvim_get_current_win() }
      for i = 2, #children do
        vim.cmd('silent ' .. split_cmd)
        roots[i] = vim.api.nvim_get_current_win()
      end
      for i, child in ipairs(children) do
        vim.api.nvim_set_current_win(roots[i])
        build(child)
      end
    end
  end
  local layout = prune(decoded.layout, remove)
  if layout then
    build(layout)
  elseif decoded.layout then
    -- Every saved leaf was logical and its provider is unavailable.
    api.nvim_win_set_buf(0, api.nvim_create_buf(true, false))
  end
  for _, win in ipairs(failed) do
    if not pcall(api.nvim_win_close, win, false) then
      api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
    end
  end
  for old, win in pairs(restored) do
    local meta = wins[old]
    if meta.width then pcall(api.nvim_win_set_width, win, meta.width) end
    if meta.height then pcall(api.nvim_win_set_height, win, meta.height) end
  end
  for old, win in pairs(restored) do
    local meta = wins[old]
    if meta.view and not meta.logical then
      api.nvim_win_call(win, function() vim.fn.winrestview(meta.view) end)
    end
  end
  if decoded.current_win then
    local focused = restored[tostring(decoded.current_win)] or restored[tostring(first_leaf(layout))]
    if focused then api.nvim_set_current_win(focused) end
  end
end

return M
