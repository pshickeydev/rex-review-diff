local t = require("tests.helpers")
local labels = require("rex_review_diff.labels")
local viewer = require("rex_review_diff.viewer")
local types = require("rex_review_diff.types")

local type Table = {any:any}
local type IoWrite = function((string | number)...): FILE, string, integer

local record Exec
  metamethod __call: function(Exec, Table): Table
end

local record Session
  disown_block: function(Table): Table | nil, string | nil
  set_block_label: function(Table): Table | nil, string | nil
  resize_pane: function(Table): Table | nil, string | nil
  new_split: function(Table): Table | nil, string | nil
end

local record Layout
  block: function(Table): Table
end

local record FakeRex
  session_id: string
  sizes: Table
  disowned: {Table}
  labels: {Table}
  resizes: {Table}
  splits: {Table}
  closes: {Table}
  diff_captures: number
  hash_captures: number
  exec: Exec
  block: function(string): Table
  session: Session
  layout: Layout
  call: function(string, Table): Table
  log: function()
  sleep: function()
end

local ENTRYPOINT = "/plugin/review-diff.lua"
local SCOPE = "aaaaaaaaaaaaaaaaaaaa"
local EXPECTED_DIGEST = "bbbbbbbbbbbbbbbbbbbb"
local CAPTURED_DIGEST = "0123456789abcdef0123456789abcdef"

local function fake_rex(sizes?: Table): FakeRex
  local rex_double: FakeRex = {
    session_id = "session",
    sizes = sizes or {
      anchor = { columns = 140 },
      review = { columns = 100 },
    },
    disowned = {},
    labels = {},
    resizes = {},
    splits = {},
    closes = {},
    diff_captures = 0,
    hash_captures = 0,
  }

  local exec: Exec = {}
  setmetatable(exec, {
    __call = function(_: Exec, argv: Table): Table
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, code = 0, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        rex_double.diff_captures = rex_double.diff_captures + 1
        return { ok = true, code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        rex_double.hash_captures = rex_double.hash_captures + 1
        return { ok = true, code = 0, stdout = CAPTURED_DIGEST .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv as {string}, " "))
    end,
  })
  rex_double.exec = exec

  rex_double.block = function(id: string): Table
    return {
      size = function(): Table
        return rex_double.sizes[id] as Table
      end,
    }
  end
  rex_double.session = {
    disown_block = function(args: Table): Table | nil, string | nil
      table.insert(rex_double.disowned, args)
      return {}
    end,
    set_block_label = function(args: Table): Table | nil, string | nil
      table.insert(rex_double.labels, args)
      return {}
    end,
    resize_pane = function(args: Table): Table | nil, string | nil
      table.insert(rex_double.resizes, args)
      return {}
    end,
    new_split = function(args: Table): Table | nil, string | nil
      table.insert(rex_double.splits, args)
      return { block_ids = { "new-review" } }
    end,
  }
  rex_double.layout = { block = function(spec: Table): Table return spec end }
  rex_double.call = function(method: string, args: Table): Table
    table.insert(rex_double.closes, { method = method, args = args } as Table)
    return {}
  end
  rex_double.log = function() end
  rex_double.sleep = function() error("unexpected sleep") end
  return rex_double
end

local function capture_write(fn: function()): string
  local original_write = io.write
  local chunks: {string} = {}
  io.write = (function(...: any)
    for index = 1, select("#", ...) do
      chunks[#chunks + 1] = tostring(select(index, ...))
    end
  end) as IoWrite
  local ok, err = xpcall(fn as function(...: any): any..., debug.traceback)
  io.write = original_write
  if not ok then error(err, 0) end
  return table.concat(chunks)
end

local function render_args(stop: string): types.Args
  return {
    dir = ".",
    anchor = "anchor",
    label = "Review",
    display_scope = SCOPE,
    stop = stop,
    generation = "7",
    expected_digest = EXPECTED_DIGEST,
  } as types.Args
end

t.test("render mode disowns and labels an invalid stop without capturing a diff", function()
  local rex_double = fake_rex()
  local original_write = io.write
  local output = capture_write(
    function()
      viewer.render_mode(rex_double as Rex, render_args("invalid"), "review", ENTRYPOINT)
    end
  )

  t.eq(io.write, original_write, "io.write was not restored")
  t.eq((rex_double.disowned[1].block_ids as {string})[1], "review")
  t.eq(rex_double.diff_captures, 0, "invalid stop captured a diff")
  t.eq(rex_double.hash_captures, 0, "invalid stop hashed a diff")
  t.eq(#rex_double.labels, 1)
  t.eq(rex_double.labels[1].block_id, "review")
  local parsed = labels.parse_display_label(rex_double.labels[1].label as string) as types.ParsedLabel
  t.eq(parsed ~= nil, true, "render-error label is not parseable")
  t.eq(parsed.render_error, true)
  t.eq(parsed.view, "full")
  t.eq(parsed.digest, EXPECTED_DIGEST:sub(1, 12))
  t.eq(output:find("Review error:", 1, true) ~= nil, true)
  t.eq(output:find("stop must be a positive whole number", 1, true) ~= nil, true)
end)

t.test("render mode labels an absent stop with the captured digest and requested view", function()
  local rex_double = fake_rex()
  local output = capture_write(
    function()
      viewer.render_mode(rex_double as Rex, render_args("4"), "review", ENTRYPOINT)
    end
  )

  t.eq(rex_double.diff_captures, 1)
  t.eq(#rex_double.labels, 1)
  local parsed = labels.parse_display_label(rex_double.labels[1].label as string) as types.ParsedLabel
  t.eq(parsed ~= nil, true, "final label is not parseable")
  t.eq(parsed.render_error, false)
  t.eq(parsed.state, nil)
  t.eq(parsed.view, "D4")
  t.eq(parsed.digest, CAPTURED_DIGEST:sub(1, 12))
  t.eq(output, "D4 is not present in this generation.\n")
end)

t.test("clamp review width resizes to the computed ratio only when needed", function()
  local rex_double = fake_rex({
    anchor = { columns = 120 },
    review = { columns = 40 },
  })

  viewer.clamp_review_width(rex_double as Rex, "anchor", "review")
  t.eq(#rex_double.resizes, 1)
  local resize = rex_double.resizes[1]
  t.eq(resize.before_block_id, "anchor")
  t.eq(resize.after_block_id, "review")
  t.eq(resize.direction, "horizontal")
  t.eq(resize.ratio, 0.375)

  rex_double.sizes.anchor = { columns = 140 }
  rex_double.sizes.review = { columns = 100 }
  t.eq(viewer.clamp_review_width(rex_double as Rex, "anchor", "review"), true)
  t.eq(#rex_double.resizes, 1, "correct width triggered another resize")
end)

t.test("open pager closes the new block and returns a useful label error", function()
  local rex_double = fake_rex()
  rex_double.session.set_block_label = function(args: Table): Table | nil, string | nil
    table.insert(rex_double.labels, args)
    return nil, "label rejected"
  end

  local block_id, err = viewer.open_pager(rex_double as Rex, {
    anchor_id = "anchor",
    toplevel = "/repo",
    entrypoint = ENTRYPOINT,
    label = "Review",
  }, SCOPE, 2, 7, CAPTURED_DIGEST, 100)

  t.eq(block_id, nil)
  t.eq(type(err), "string")
  t.eq((err as string):find("could not label review block", 1, true) ~= nil, true)
  t.eq((err as string):find("label rejected", 1, true) ~= nil, true)
  t.eq(#rex_double.splits, 1)
  t.eq(#rex_double.closes, 1)
  t.eq(rex_double.closes[1].method, "block.close")
  t.eq((rex_double.closes[1].args as Table).block_id, "new-review")
end)

t.test("open pager closes the new block when disowning fails", function()
  local rex_double = fake_rex()
  rex_double.session.disown_block = function(args: Table): Table | nil, string | nil
    table.insert(rex_double.disowned, args)
    return nil, "disown denied"
  end

  local block_id, err = viewer.open_pager(rex_double as Rex, {
    anchor_id = "anchor",
    toplevel = "/repo",
    entrypoint = ENTRYPOINT,
    label = "Review",
  }, SCOPE, 2, 7, CAPTURED_DIGEST, 100)

  t.eq(block_id, nil)
  t.eq(type(err), "string")
  t.eq((err as string):find("session.disown_block failed", 1, true) ~= nil, true)
  t.eq((err as string):find("disown denied", 1, true) ~= nil, true)
  t.eq(#rex_double.splits, 1)
  t.eq(#rex_double.closes, 1)
  t.eq(rex_double.closes[1].method, "block.close")
  t.eq((rex_double.closes[1].args as Table).block_id, "new-review")
end)
