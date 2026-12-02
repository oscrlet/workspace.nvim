-- Verifies winlayout-based snapshot/restore preserves split structure
-- and global listed buffers (incl. hidden/badd-only).

local ws_snap   = require("workspace.workspace.snapshot")
local ws_state  = require("workspace.workspace.state")
local tab_state = require("workspace.tab.state")

local function tmpfile(content)
  local p = vim.fn.tempname()
  local f = io.open(p, "w"); f:write(content or "x\n"); f:close()
  -- Normalize via realpath so it matches nvim_buf_get_name (which resolves
  -- /var -> /private/var on macOS).
  return vim.uv.fs_realpath(p) or p
end

local function listed_paths()
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].buflisted then
      local n = vim.api.nvim_buf_get_name(b)
      if n ~= "" then out[#out + 1] = n end
    end
  end
  return out
end

local function contains(list, target)
  for _, v in ipairs(list) do if v == target then return true end end
  return false
end

describe("workspace snapshot winlayout (vsplit + hidden buffer roundtrip)", function()
  before_each(function()
    pcall(vim.cmd, "silent! tabonly")
    pcall(vim.cmd, "silent! enew")
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
    tab_state._reset()
    ws_state._reset()
  end)

  it("captures vsplit and restores both windows + hidden listed buffer", function()
    local f1 = tmpfile("alpha\n")
    local f2 = tmpfile("beta\n")
    local f3 = tmpfile("gamma\n") -- never window-shown, only badd

    vim.cmd("edit " .. vim.fn.fnameescape(f1))
    vim.cmd("vsplit " .. vim.fn.fnameescape(f2))
    vim.cmd("badd " .. vim.fn.fnameescape(f3))

    tab_state.ensure(vim.api.nvim_get_current_tabpage())

    local snap = ws_snap.snapshot()
    assert.equals(1, #snap.tabs)
    local entry = snap.tabs[1]
    local decoded = vim.json.decode(entry.nvim_state)
    assert.equals("winlayout", decoded.kind)
    assert.equals("row", decoded.layout[1]) -- vsplit becomes "row"
    assert.is_true(contains(snap.listed_buffers, f3),
      "hidden buffer should be in workspace listed_buffers")

    -- Wipe and restore.
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
    tab_state._reset()
    ws_state._reset()

    ws_snap.restore(snap)

    local wins = vim.api.nvim_tabpage_list_wins(vim.api.nvim_get_current_tabpage())
    assert.equals(2, #wins, "expected 2 windows after vsplit restore")

    local paths = listed_paths()
    assert.is_true(contains(paths, f1), "f1 should be listed")
    assert.is_true(contains(paths, f2), "f2 should be listed")
    assert.is_true(contains(paths, f3), "f3 (hidden) should be restored as listed")

    for _, p in ipairs({ f1, f2, f3 }) do os.remove(p) end
  end)
end)

describe("winlayout logical views and transient splits", function()
  local api = vim.api
  local winlayout = require("workspace.snapshot.winlayout")
  local snapshot = require("workspace.snapshot")
  local filename, tab, source, hidden
  local unregister

  local function names()
    return vim.tbl_map(function(win)
      return api.nvim_buf_get_name(api.nvim_win_get_buf(win))
    end, api.nvim_tabpage_list_wins(tab))
  end

  before_each(function()
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    filename = tmpfile("source\n")
    hidden = vim.o.hidden
    vim.o.hidden = true
    vim.cmd("edit " .. vim.fn.fnameescape(filename))
    tab = api.nvim_get_current_tabpage()
    source = api.nvim_get_current_win()
  end)

  after_each(function()
    if unregister then unregister() end
    unregister = nil
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    vim.cmd("silent! enew!")
    vim.o.hidden = hidden
    os.remove(filename)
  end)

  it("prunes marked sidebars and keeps an intentional empty split and its focus", function()
    vim.cmd("vnew")
    local empty = api.nvim_get_current_win()
    local left_buf = api.nvim_create_buf(false, true)
    vim.b[left_buf].workspace_layout_transient = true
    local left = api.nvim_open_win(left_buf, false, { split = "left", win = -1, width = 8 })
    local right = api.nvim_open_win(api.nvim_create_buf(false, true), false, { split = "right", win = -1, width = 8 })
    vim.w[right].workspace_layout_transient = true
    api.nvim_set_current_win(left)

    local saved = winlayout.capture(tab)
    assert.is_nil(saved.wins[tostring(left)])
    assert.is_nil(saved.wins[tostring(right)])
    assert.is_true(saved.wins[tostring(empty)].empty)
    assert.equals(empty, saved.current_win)
    assert.equals("row", saved.layout[1])
    assert.equals(2, #saved.layout[2])
    assert.same({ filename }, saved.files)

    winlayout.restore(saved, tab)
    local restored = names()
    assert.equals(2, #restored)
    assert.is_true(contains(restored, ""))
    assert.is_true(contains(restored, filename))
    assert.equals("", api.nvim_buf_get_name(0))
    assert.is_false(api.nvim_win_is_valid(left))
    assert.is_false(api.nvim_win_is_valid(right))
    assert.equals(2, #winlayout.capture(tab).layout[2], "restored splits must both survive another save")
  end)

  it("saves the owning split as current when a composer float has focus", function()
    vim.cmd("vnew")
    local current = api.nvim_get_current_win()
    local composer = api.nvim_open_win(api.nvim_create_buf(false, true), true,
      { relative = "win", win = source, row = 0, col = 0, width = 10, height = 1 })
    vim.w[composer].workbench_canvas_win = source
    assert.equals(source, winlayout.capture(tab).current_win)
    api.nvim_win_close(composer, false)
    assert.equals(current, api.nvim_get_current_win())
  end)

  it("omits a focused review tab from both snapshots and closes it on restore", function()
    tab_state._reset()
    ws_state._reset()
    local first = tab_state.ensure(tab)
    vim.cmd("tabnew")
    local review = api.nvim_get_current_tabpage()
    vim.t[review].workspace_layout_transient = true
    local temporary = tab_state.ensure(review)
    vim.cmd("tabnew")
    local previous = tab_state.ensure(api.nvim_get_current_tabpage())
    vim.cmd("edit " .. vim.fn.fnameescape(filename))
    api.nvim_set_current_tabpage(review)
    vim.cmd.tabmove(0)
    ws_state.set_active_tab_id(temporary.id)

    local full = ws_snap.snapshot()
    for _, saved in ipairs({ full, ws_snap.snapshot_meta() }) do
      assert.same({ first.id, previous.id }, vim.tbl_map(function(entry) return entry.id end, saved.tabs))
      assert.equals(2, saved.active_tab_index)
      assert.equals(previous.id, saved.active_tab_id)
    end
    ws_snap.restore(full)
    assert.is_false(api.nvim_tabpage_is_valid(review))
    assert.equals(2, #api.nvim_list_tabpages())
    assert.equals(filename, api.nvim_buf_get_name(0))
    tab_state._reset()
    ws_state._reset()
  end)

  it("restores a logical leaf by reference and omits it when its provider is absent", function()
    local view = api.nvim_create_buf(true, true)
    api.nvim_buf_set_name(view, "codex://fixture/thread")
    api.nvim_buf_set_lines(view, 0, -1, false, { "one", "two", "three" })
    local win = api.nvim_open_win(view, true, { split = "right", win = source })
    api.nvim_win_set_cursor(win, { 3, 0 })
    local mounted, ref, saved_view
    unregister = snapshot.register_layout_view("fixture", {
      capture = function(_, buf)
        if buf == view then return { root = "/project", thread = "thread" } end
      end,
      restore = function(target, value, position)
        mounted = api.nvim_create_buf(true, true)
        api.nvim_buf_set_name(mounted, "codex://fixture/restored")
        api.nvim_win_set_buf(target, mounted)
        ref, saved_view = value, position
      end,
    })

    local saved = vim.json.decode(snapshot.capture(tab, { session = { snapshot_backend = "winlayout" } }))
    assert.same({ filename }, saved.files)
    assert.same({ kind = "fixture", ref = { root = "/project", thread = "thread" } }, saved.wins[tostring(win)].logical)
    snapshot.restore(saved, tab)
    assert.equals(mounted, api.nvim_get_current_buf())
    assert.same({ root = "/project", thread = "thread" }, ref)
    assert.equals(3, saved_view.lnum)
    assert.equals(2, #names())

    unregister()
    unregister = nil
    snapshot.restore(saved, tab)
    assert.same({ filename }, names())
  end)

  it("removes a logical leaf if its provider fails during restore", function()
    local view = api.nvim_create_buf(true, true)
    api.nvim_open_win(view, true, { split = "right", win = source })
    unregister = snapshot.register_layout_view("broken", {
      capture = function(_, buf)
        if buf == view then return "saved" end
      end,
      restore = function() error("fixture failed to mount") end,
    })
    local saved = winlayout.capture(tab)
    winlayout.restore(saved, tab)
    assert.same({ filename }, names())
  end)
end)
