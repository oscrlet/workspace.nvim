local M = {}
local providers = {}

--- Register a logical view for the winlayout backend.
--- capture(win, buf) returns a JSON-serializable reference or nil.
--- restore(win, ref, view) mounts the view synchronously and may defer loading
--- its content. The provider owns applying the saved view to that content.
---@return function unregister
function M.register(kind, provider)
  assert(type(kind) == "string" and kind ~= "", "layout view kind must be a nonempty string")
  assert(type(provider) == "table" and type(provider.capture) == "function"
    and type(provider.restore) == "function", "layout view requires capture and restore functions")
  local entry = { capture = provider.capture, restore = provider.restore }
  providers[kind] = entry
  return function()
    if providers[kind] == entry then providers[kind] = nil end
  end
end

function M.capture(win, buf)
  local kinds = vim.tbl_keys(providers)
  table.sort(kinds)
  for _, kind in ipairs(kinds) do
    local ok, ref = pcall(providers[kind].capture, win, buf)
    if ok and ref ~= nil and ref ~= false and ref ~= vim.NIL then
      local valid = pcall(vim.json.encode, ref)
      if valid then return { kind = kind, ref = ref } end
    end
  end
end

function M.available(view)
  return type(view) == "table" and type(view.kind) == "string" and providers[view.kind] ~= nil
end

function M.restore(win, logical, view)
  if not M.available(logical) then return false end
  local before = vim.api.nvim_win_get_buf(win)
  local ok, result = pcall(providers[logical.kind].restore, win, logical.ref, view)
  if not ok or result == false or not vim.api.nvim_win_is_valid(win) then return false end
  return result ~= nil or vim.api.nvim_win_get_buf(win) ~= before
end

return M
