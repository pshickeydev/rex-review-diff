local t = require("tests.helpers")
local diff = require("rex_review_diff.diff")
local labels = require("rex_review_diff.labels")
local viewer = require("rex_review_diff.viewer")
local watcher = require("rex_review_diff.watcher")
local types = require("rex_review_diff.types")

local type Table = {any:any}
local type Handler = function(...: any): any...

local record Exec
  metamethod __call: function(Exec, Table, Table): Table
end

local record FakeRex
  session_id: string
  handlers: {string:Handler}
  closes: {Table}
  closed: {string:boolean}
  logs: {Table}
  new_splits: {Table}
  label_updates: {Table}
  replacement_ids: {string}
  current_block_id: string
  current_label: string
  captured_digest: string
  stopped: number | nil
  tick: function()
  exec: any
  session: any
  layout: any
  block: any
  call: any
  on: any
  every: any
  stop: any
  log: any
end

t.test("watcher reuses fresh lookups and retires replaced pagers", function()
  local scope = "cccccccccccccccccccc"
  local old_digest = "aaaaaaaaaaaaaaaaaaaa"
  local new_digest = "bbbbbbbbbbbbbbbbbbbb"
  local existing = labels.display_label("Diff Review", scope, "full", 1, old_digest)
  local fresh = labels.display_label("Diff Review", scope, "full", 4, old_digest)
  local current_label = existing
  local rex_double: FakeRex = {
    session_id = "session",
    handlers = {},
    closes = {},
    logs = {},
    new_splits = {},
    label_updates = {},
  }
  local exec: Exec = {}
  setmetatable(exec, {
    __call = function(_: Exec, argv: Table, _opts: Table): Table
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        return { code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        return { ok = true, stdout = new_digest .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv as {string}, " "))
    end,
  })
  rex_double.exec = exec
  rex_double.session = {
    view = function(_: Table): types.View
      return {
        windows = {
          {
            window_id = "window",
            layers = {
              { blocks = { { block_id = "review-1", label = current_label } } },
            },
          },
        },
      } as types.View
    end,
    new_split = function(spec: Table): Table
      table.insert(rex_double.new_splits, spec)
      return { block_ids = { "review-2" } }
    end,
    disown_block = function(_: Table): Table | nil, string | nil
      return {}, nil
    end,
    set_block_label = function(spec: Table): Table
      table.insert(rex_double.label_updates, spec)
      return {}
    end,
  }
  rex_double.layout = { block = function(spec: Table): Table return spec end }
  rex_double.block = function(): Table
    return { size = function(): Table return { columns = 100 } end }
  end
  rex_double.call = function(method: string, args: Table): Table
    table.insert(rex_double.closes, { method = method, args = args } as Table)
    return {}
  end
  rex_double.on = function(name: string, handler: Handler)
    rex_double.handlers[name] = handler
  end
  rex_double.every = function(_: number, handler: function())
    rex_double.tick = handler
  end
  rex_double.stop = function(code: number)
    rex_double.stopped = code
  end
  rex_double.log = function(level: string, message: string)
    table.insert(rex_double.logs, { level = level, message = message } as Table)
  end

  watcher.run(rex_double as Rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = scope,
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
  local original_parse = diff.parse_stops
  local ok, err = pcall(function(): any
    diff.parse_stops = function(text: string): {types.Stop}
      current_label = fresh
      return original_parse(text)
    end
    rex_double.tick()
  end)
  diff.parse_stops = original_parse
  if not ok then error(err, 0) end

  t.eq(#rex_double.logs, 0)
  local replacement_label = rex_double.label_updates[#rex_double.label_updates]
  t.eq(replacement_label ~= nil, true)
  t.eq((replacement_label.label as string):find(" · R5 ", 1, true) ~= nil, true)
  t.eq(#rex_double.new_splits, 1)
  t.eq(#rex_double.closes, 1)
  t.eq((rex_double.closes[1].args as Table).block_id, "review-1")

  rex_double.handlers.block_closed(nil, { block_id = "review-1" })
  t.eq(rex_double.stopped, nil)
  rex_double.handlers.block_closed(nil, { block_id = "review-2" })
  t.eq(rex_double.stopped, 0)
  t.eq(#rex_double.closes, 2)
  t.eq((rex_double.closes[2].args as Table).block_id, "review-2")
end)

local function run_close_failure(close: Handler): FakeRex
  local rex_double: FakeRex = { session_id = "session", handlers = {}, logs = {} }
  rex_double.exec = function(argv: Table): Table
    if argv[1] == "git" and argv[2] == "-C" then
      return { ok = true, stdout = "/repo\n" }
    end
    error("unexpected exec")
  end
  rex_double.on = function(name: string, handler: Handler)
    rex_double.handlers[name] = handler
  end
  rex_double.every = function() end
  rex_double.call = close
  rex_double.log = function(level: string, message: string)
    table.insert(rex_double.logs, { level = level, message = message } as Table)
  end
  rex_double.stop = function(code: number)
    rex_double.stopped = code
  end

  watcher.run(rex_double as Rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = "cccccccccccccccccccc",
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
  rex_double.handlers.block_closed(nil, { block_id = "review-1" })
  return rex_double
end

t.test("watcher stops and logs thrown close failures", function()
  local rex_double = run_close_failure(function(): any
    error("block already closed", 0)
  end)
  t.eq(rex_double.stopped, 0)
  t.eq(#rex_double.logs, 1)
  t.eq((rex_double.logs[1].message as string):find("block already closed", 1, true) ~= nil, true)
end)

t.test("watcher stops and logs returned close failures", function()
  local rex_double = run_close_failure(function(): any...
    return nil, "rpc denied"
  end)
  t.eq(rex_double.stopped, 0)
  t.eq(#rex_double.logs, 1)
  t.eq((rex_double.logs[1].message as string):find("rpc denied", 1, true) ~= nil, true)
end)

local REPLACEMENT_SCOPE = "cccccccccccccccccccc"
local REPLACEMENT_OLD_DIGEST = "aaaaaaaaaaaaaaaaaaaa"
local REPLACEMENT_NEW_DIGEST = "bbbbbbbbbbbbbbbbbbbb"

local function new_replacement_rex(initial_label: string): FakeRex
  local rex_double: FakeRex = {
    session_id = "session",
    handlers = {},
    closes = {},
    closed = {},
    logs = {},
    replacement_ids = {},
    current_block_id = "review-1",
    current_label = initial_label,
    captured_digest = REPLACEMENT_NEW_DIGEST,
  }
  rex_double.exec = function(argv: Table): Table
    if argv[1] == "git" and argv[2] == "-C" then
      return { ok = true, code = 0, stdout = "/repo\n" }
    end
    if argv[1] == "git" and argv[2] == "--no-pager" then
      return { ok = true, code = 0, stdout = "" }
    end
    if argv[1] == "git" and argv[2] == "hash-object" then
      return { ok = true, code = 0, stdout = rex_double.captured_digest .. "\n" }
    end
    error("unexpected exec: " .. table.concat(argv as {string}, " "))
  end
  rex_double.session = {
    view = function(): types.View
      local blocks: {Table} = {}
      if not rex_double.closed[rex_double.current_block_id] then
        blocks = {
          { block_id = rex_double.current_block_id, label = rex_double.current_label } as Table,
        }
      end
      return {
        windows = {
          {
            window_id = "window",
            layers = { { blocks = blocks } },
          },
        },
      } as types.View
    end,
  }
  rex_double.block = function(id: string): Table | nil
    if id ~= "anchor" and (id ~= rex_double.current_block_id or rex_double.closed[id]) then return nil end
    return { size = function(): Table return { columns = 100 } end }
  end
  rex_double.call = function(method: string, args: Table): Table
    table.insert(rex_double.closes, { method = method, args = args } as Table)
    rex_double.closed[args.block_id as string] = true
    return {}
  end
  rex_double.on = function(name: string, handler: Handler)
    rex_double.handlers[name] = handler
  end
  rex_double.every = function(_: number, handler: function())
    rex_double.tick = handler
  end
  rex_double.stop = function(code: number)
    rex_double.stopped = code
  end
  rex_double.log = function(level: string, message: string)
    table.insert(rex_double.logs, { level = level, message = message } as Table)
  end
  return rex_double
end

local function start_replacement_watcher(rex_double: FakeRex)
  watcher.run(rex_double as Rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = REPLACEMENT_SCOPE,
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
end

t.test("watcher logs replacement failure and stops without closing a missing pager", function()
  local rex_double = new_replacement_rex(
    labels.display_label("Diff Review", REPLACEMENT_SCOPE, "full", 1, REPLACEMENT_OLD_DIGEST)
  )
  start_replacement_watcher(rex_double)
  local original_open_pager = viewer.open_pager
  local ok, err = xpcall(function(): any
    viewer.open_pager = function(): string | nil, string | nil
      return nil, "pager rejected"
    end
    rex_double.tick()

    t.eq(rex_double.stopped, 0)
    t.eq(#rex_double.logs, 1)
    t.eq(rex_double.logs[1].level, "warn")
    t.eq((rex_double.logs[1].message as string):find("watch replacement failed", 1, true) ~= nil, true)
    t.eq((rex_double.logs[1].message as string):find("pager rejected", 1, true) ~= nil, true)
    t.eq(#rex_double.closes, 1, "failure closed a nonexistent replacement")
    t.eq((rex_double.closes[1].args as Table).block_id, "review-1")
  end, debug.traceback)
  viewer.open_pager = original_open_pager
  if not ok then error(err, 0) end
  t.eq(viewer.open_pager, original_open_pager, "viewer.open_pager was not restored")
end)

t.test("watcher stops after four visible render errors with three replacements", function()
  local digests = {
    REPLACEMENT_OLD_DIGEST,
    REPLACEMENT_NEW_DIGEST,
    "cccccccccccccccccccc",
    "dddddddddddddddddddd",
    "eeeeeeeeeeeeeeeeeeee",
  }
  local rex_double = new_replacement_rex(
    labels.display_label(
      "Diff Review",
      REPLACEMENT_SCOPE,
      "full",
      1,
      digests[1],
      labels.STATE_RENDER_ERROR
    )
  )
  start_replacement_watcher(rex_double)
  local original_open_pager = viewer.open_pager
  local ok, err = xpcall(function(): any
    viewer.open_pager = function(_: Rex, config: types.Config, scope_id: string, stop: number | nil, generation: number, digest: string): string | nil, string | nil
      local new_id = "review-" .. (#rex_double.replacement_ids + 2)
      table.insert(rex_double.replacement_ids, new_id)
      rex_double.current_block_id = new_id
      rex_double.current_label = labels.display_label(
        config.label,
        scope_id,
        labels.view_name(stop),
        generation,
        digest,
        labels.STATE_RENDER_ERROR
      )
      rex_double.captured_digest = digests[#rex_double.replacement_ids + 2]
      return new_id
    end

    for attempt = 1, 4 do
      rex_double.tick()
      if attempt < 4 then
        t.eq(rex_double.stopped, nil, "watcher stopped before the retry limit")
      end
    end

    t.eq(rex_double.stopped, 0)
    t.deep_eq(rex_double.replacement_ids, { "review-2", "review-3", "review-4" })
    t.eq(#rex_double.closes, 3)
    t.eq((rex_double.closes[1].args as Table).block_id, "review-1")
    t.eq((rex_double.closes[2].args as Table).block_id, "review-2")
    t.eq((rex_double.closes[3].args as Table).block_id, "review-3")
    local current = labels.parse_display_label(rex_double.current_label) as types.ParsedLabel
    t.eq(rex_double.current_block_id, "review-4")
    t.eq(current ~= nil, true)
    t.eq(current.generation, 4)
    t.eq(current.render_error, true)

    rex_double.tick()
    t.eq(#rex_double.replacement_ids, 3, "stopped watcher replaced another pager")
    t.eq(#rex_double.closes, 3, "stopped watcher closed another pager")
  end, debug.traceback)
  viewer.open_pager = original_open_pager
  if not ok then error(err, 0) end
  t.eq(viewer.open_pager, original_open_pager, "viewer.open_pager was not restored")
end)
