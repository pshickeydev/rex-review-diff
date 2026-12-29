local t = require("tests.helpers")
local revdiff = require("rex_review_diff.revdiff")
local types = require("rex_review_diff.types")

local type Table = {any:any}

local record Exec
  metamethod __call: function(Exec, Table, Table): Table
  start: function(Table, Table): Table
end

local record Session
  view: function(Table): types.View
  new_layer: function(Table): Table
  set_block_label: function(Table): Table
end

local record Layout
  block: function(Table): Table
end

local record FakeRex
  session_id: string
  dir: string
  rc: string
  cleaned: {string:boolean}
  closed: {Table}
  helpers: {Table}
  logs: {Table}
  layout: Layout
  session: Session
  call: function(string, Table)
  log: function(string, string)
  exec: Exec | nil
  layer: Table | nil
  label: Table | nil
  spool_options: Table | nil
end

local record Options
  label_error: string | nil
end

local function fake_rex(options?: Options): FakeRex
  local opts: Options = options or {}
  local rex_double: FakeRex = {
    session_id = "session-id",
    dir = "/tmp/revdiff-open-test",
    rc = "",
    cleaned = {},
    closed = {},
    helpers = {},
    logs = {},
  }

  rex_double.layout = {
    block = function(layout: Table): Table
      return layout
    end,
  }
  rex_double.session = {
    view = function(_: Table): types.View
      return {
        windows = {
          {
            window_id = "anchor-window",
            layers = {
              { blocks = { { block_id = "anchor-block", label = "origin" } } },
            },
          },
        },
      } as types.View
    end,
    new_layer = function(args: Table): Table
      rex_double.layer = args
      return { block_ids = { "review-block" } }
    end,
    set_block_label = function(args: Table): Table
      rex_double.label = args
      if opts.label_error then error(opts.label_error, 0) end
      return {}
    end,
  }
  rex_double.call = function(method: string, args: Table)
    table.insert(rex_double.closed, {
      method = method,
      block_id = args.block_id,
      session_id = args.session_id,
    } as Table)
  end
  rex_double.log = function(level: string, message: string)
    table.insert(rex_double.logs, { level = level, message = message } as Table)
  end

  local exec: Exec = {
    start = function(argv: Table, start_options: Table): Table
      table.insert(rex_double.helpers, { argv = argv, options = start_options } as Table)
      return { ok = true }
    end,
  }
  setmetatable(exec, {
    __call = function(_: Exec, argv: Table, exec_options: Table): Table
      local command = (argv[3] or "") as string
      if command:find("mktemp -d", 1, true) then
        return { ok = true, stdout = rex_double.dir }
      end
      if command:find("cat >", 1, true) and command:find(rex_double.dir .. "/spool.diff", 1, true) then
        rex_double.spool_options = exec_options
        return { ok = true }
      end
      if command:find(rex_double.dir .. "/empty.ini", 1, true) then return { ok = true } end
      if command:find("cat ", 1, true) and command:find(rex_double.dir .. "/rc", 1, true) then
        return { ok = true, stdout = rex_double.rc }
      end
      if command:find("rm -rf --", 1, true) then
        t.eq(command:find(rex_double.dir, 1, true) ~= nil, true)
        rex_double.cleaned[rex_double.dir] = true
        return { ok = true }
      end
      error("unexpected command: " .. command)
    end,
  })
  rex_double.exec = exec
  return rex_double
end

local function open_review(rex_double: FakeRex): any
  return revdiff.open_review(rex_double as Rex, {
    anchor_id = "anchor-block",
    entrypoint = "/tmp/review-diff.lua",
    label = "Review",
    toplevel = "/tmp/project",
  } as types.Config, {
    bin = "/usr/bin/revdiff",
    plain = "diff --git a/a.txt b/a.txt\n",
    scope_id = "0123456789abcdef",
    view = "full",
    generation = 1,
    digest = "abcdef1234567890",
  })
end

local function assert_review_cleanup_helper(rex_double: FakeRex)
  local helper = rex_double.helpers[1]
  t.eq(helper ~= nil, true)
  t.eq(t.contains(helper.argv as {any}, "tmpdir=" .. rex_double.dir), true)
  t.eq(t.contains(helper.argv as {any}, "block=review-block"), true)
  t.eq((helper.options as Table).detach, true)
end

t.test("open_review cleans up when the new review closes before writing rc", function()
  local rex_double = fake_rex()

  t.throws(
    function()
      open_review(rex_double)
    end,
    "revdiff review was closed or replaced before it completed"
  )

  t.eq((rex_double.layer as Table).window_id, "anchor-window")
  t.eq(rex_double.cleaned[rex_double.dir], true)
  t.deep_eq(rex_double.closed, {})
  assert_review_cleanup_helper(rex_double)
end)

t.test("open_review closes only the new review and preserves label errors", function()
  local rex_double = fake_rex({ label_error = "original label error" })

  local err = t.throws(function()
    open_review(rex_double)
  end)

  t.eq(tostring(err), "original label error")
  t.eq((rex_double.label as Table).block_id, "review-block")
  t.deep_eq(rex_double.closed, {
    {
      method = "block.close",
      block_id = "review-block",
      session_id = "session-id",
    },
  })
  t.eq(rex_double.cleaned[rex_double.dir], true)
  assert_review_cleanup_helper(rex_double)
end)
