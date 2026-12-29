local t = require("tests.helpers")
local app = require("rex_review_diff.app")
local labels = require("rex_review_diff.labels")
local revdiff = require("rex_review_diff.revdiff")
local types = require("rex_review_diff.types")

local type Table = {any:any}

local record Exec
  metamethod __call: function(Exec, Table, Table): Table
  start: function(Table, Table): Table | nil, string | nil
end

local record Session
  view: function(Table): types.View
  new_split: function(Table): Table
  disown_block: function(Table): Table | nil, string | nil
  set_block_label: function(Table): Table
end

local record Layout
  block: function(Table): Table
end

local record FakeRex
  session_id: string
  new_splits: {Table}
  starts: {Table}
  closes: {Table}
  labels: {Table}
  exec: Exec | nil
  session: Session | nil
  layout: Layout | nil
  block: function(string): Table | nil
  call: function(string, Table): Table | nil
  log: function() | nil
end

local CURRENT_SCOPE = "bbbbbbbbbbbbbbbbbbbb"
local CURRENT_DIGEST = "cccccccccccccccccccc"
local OLD_SCOPE = "aaaaaaaaaaaaaaaaaaaa"
local OLD_DIGEST = "dddddddddddddddddddd"

local function fake_rex(existing_label?: string, diff_result?: Table): FakeRex
  local rex_double: FakeRex = {
    session_id = "session",
    new_splits = {},
    starts = {},
    closes = {},
    labels = {},
  }
  local exec: Exec = {}
  setmetatable(exec, {
    __call = function(_: Exec, argv: Table, opts: Table): Table
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        return diff_result or { code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        if (opts.stdin as string):find("rex-review-diff-v3", 1, true) then
          return { ok = true, stdout = CURRENT_SCOPE .. "\n" }
        end
        return { ok = true, stdout = CURRENT_DIGEST .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv as {string}, " "))
    end,
  })
  exec.start = function(argv: Table, opts: Table): Table | nil, string | nil
    table.insert(rex_double.starts, { argv = argv, opts = opts } as Table)
    return {}, nil
  end
  rex_double.exec = exec
  rex_double.session = {
    view = function(_: Table): types.View
      return {
        windows = {
          {
            window_id = "window",
            layers = {
              { blocks = { { block_id = "old-review", label = existing_label } } },
            },
          },
        },
      } as types.View
    end,
    new_split = function(spec: Table): Table
      table.insert(rex_double.new_splits, spec)
      return { block_ids = { "new-review" } }
    end,
    disown_block = function(_: Table): Table | nil, string | nil
      return {}, nil
    end,
    set_block_label = function(spec: Table): Table
      table.insert(rex_double.labels, spec)
      return {}
    end,
  }
  rex_double.layout = { block = function(spec: Table): Table return spec end }
  rex_double.block = function(id: string): Table
    return {
      size = function(): Table
        return { columns = id == "old-review" and 80 or 120 }
      end,
    }
  end
  rex_double.call = function(method: string, args: Table): Table
    table.insert(rex_double.closes, { method = method, args = args } as Table)
    return {}
  end
  rex_double.log = function() end
  return rex_double
end

local function with_less_backend(fn: function())
  local old_probe = revdiff.probe
  local old_select = revdiff.select_backend
  revdiff.probe = function(): string | nil return nil end
  revdiff.select_backend = function(): types.Backend | nil, string | nil return "less" as types.Backend end
  local ok, err = pcall(fn as function(...: any): any...)
  revdiff.probe = old_probe
  revdiff.select_backend = old_select
  if not ok then error(err, 0) end
end

t.test("same-anchor reuse returns the live ownership", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex_double: FakeRex = fake_rex(existing)
  local result: types.Manifest | nil
  with_less_backend(
    function()
      result = app.diff_mode(rex_double as Rex, { dir = "/repo" }, "anchor-a", "/plugin/review-diff.lua")
    end
  )
  t.eq((result as types.Manifest).reused, true)
  t.eq((result as types.Manifest).anchor_id, "anchor-a")
  t.eq((result as types.Manifest).block_id, "old-review")
  t.eq((result as types.Manifest).generation, 4)
  t.eq(#rex_double.new_splits, 0)
  t.eq(#rex_double.starts, 0)
end)

t.test("explicit anchor preserves ownership from a fresh invocation block", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex_double: FakeRex = fake_rex(existing)
  local result: types.Manifest | nil
  with_less_backend(
    function()
      result = app.diff_mode(
        rex_double as Rex,
        { dir = "/repo", anchor = "anchor-a" },
        "fresh-block",
        "/plugin/review-diff.lua"
      )
    end
  )
  t.eq((result as types.Manifest).reused, true)
  t.eq((result as types.Manifest).anchor_id, "anchor-a")
  t.eq((result as types.Manifest).block_id, "old-review")
  t.eq(#rex_double.new_splits, 0)
  t.eq(#rex_double.starts, 0)
end)

t.test("cross-anchor request replaces instead of misreporting ownership", function()
  local existing = labels.display_label("Diff Review", OLD_SCOPE, "full", 4, OLD_DIGEST)
  local rex_double: FakeRex = fake_rex(existing)
  local result: types.Manifest | nil
  with_less_backend(
    function()
      result = app.diff_mode(rex_double as Rex, { dir = "/repo" }, "anchor-b", "/plugin/review-diff.lua")
    end
  )
  t.eq((result as types.Manifest).reused, false)
  t.eq((result as types.Manifest).anchor_id, "anchor-b")
  t.eq((result as types.Manifest).block_id, "new-review")
  t.eq((result as types.Manifest).generation, 5)
  t.eq(#rex_double.new_splits, 1)
  t.eq(rex_double.new_splits[1].anchor_id, "anchor-b")
  t.eq(#rex_double.starts, 1)
  t.eq(t.contains(rex_double.starts[1].argv as {any}, "anchor=anchor-b"), true)
  t.eq(t.contains(rex_double.starts[1].argv as {any}, "block=new-review"), true)
  t.eq(#rex_double.closes, 1)
  t.eq((rex_double.closes[1].args as Table).block_id, "old-review")
end)

t.test("capture failure leaves the existing review untouched", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex_double: FakeRex = fake_rex(existing, { code = 128, stderr = "bad revision\n" })
  t.throws(function()
    with_less_backend(
      function()
        app.diff_mode(rex_double as Rex, { dir = "/repo" }, "anchor-a", "/plugin/review-diff.lua")
      end
    )
  end, "git diff failed")
  t.eq(#rex_double.new_splits, 0)
  t.eq(#rex_double.starts, 0)
  t.eq(#rex_double.closes, 0)
end)

t.test("out-of-range stop leaves the existing review untouched", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex_double: FakeRex = fake_rex(existing)
  t.throws(function()
    with_less_backend(
      function()
        app.diff_mode(rex_double as Rex, { dir = "/repo", stop = 1 }, "anchor-a", "/plugin/review-diff.lua")
      end
    )
  end, "out of range")
  t.eq(#rex_double.new_splits, 0)
  t.eq(#rex_double.starts, 0)
  t.eq(#rex_double.closes, 0)
end)

t.test("list rejects a review owned by another anchor", function()
  local existing = labels.display_label("Diff Review", OLD_SCOPE, "full", 4, OLD_DIGEST)
  local rex_double: FakeRex = fake_rex(existing)
  t.throws(function()
    with_less_backend(
      function()
        app.list_mode(rex_double as Rex, { dir = "/repo" }, "anchor-b", "/plugin/review-diff.lua")
      end
    )
  end, "different review scope")
end)
