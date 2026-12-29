local t = require("tests.helpers")
local diff = require("rex_review_diff.diff")
local labels = require("rex_review_diff.labels")
local viewer = require("rex_review_diff.viewer")
local watcher = require("rex_review_diff.watcher")

t.test("watcher reuses fresh lookups and retires replaced pagers", function()
  local scope = "cccccccccccccccccccc"
  local old_digest = "aaaaaaaaaaaaaaaaaaaa"
  local new_digest = "bbbbbbbbbbbbbbbbbbbb"
  local existing = labels.display_label("Diff Review", scope, "full", 1, old_digest)
  local fresh = labels.display_label("Diff Review", scope, "full", 4, old_digest)
  local current_label = existing
  local rex = {
    session_id = "session",
    handlers = {},
    closes = {},
    logs = {},
    new_splits = {},
    label_updates = {},
  }
  rex.exec = {}
  setmetatable(rex.exec, {
    __call = function(_, argv, opts)
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        return { code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        return { ok = true, stdout = new_digest .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv, " "))
    end,
  })
  rex.session = {
    view = function()
      return {
        windows = {
          {
            window_id = "window",
            layers = {
              { blocks = { { block_id = "review-1", label = current_label } } },
            },
          },
        },
      }
    end,
    new_split = function(spec)
      table.insert(rex.new_splits, spec)
      return { block_ids = { "review-2" } }
    end,
    disown_block = function()
      return {}, nil
    end,
    set_block_label = function(spec)
      table.insert(rex.label_updates, spec)
      return {}
    end,
  }
  rex.layout = { block = function(spec) return spec end }
  rex.block = function()
    return { size = function() return { columns = 100 } end }
  end
  rex.call = function(method, args)
    table.insert(rex.closes, { method = method, args = args })
    return {}
  end
  rex.on = function(name, handler)
    rex.handlers[name] = handler
  end
  rex.every = function(_, handler)
    rex.tick = handler
  end
  rex.stop = function(code)
    rex.stopped = code
  end
  rex.log = function(level, message)
    table.insert(rex.logs, { level = level, message = message })
  end

  watcher.run(rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = scope,
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
  local original_parse = diff.parse_stops
  local ok, err = pcall(function()
    diff.parse_stops = function(text)
      current_label = fresh
      return original_parse(text)
    end
    rex.tick()
  end)
  diff.parse_stops = original_parse
  if not ok then error(err, 0) end

  t.eq(#rex.logs, 0)
  local replacement_label = rex.label_updates[#rex.label_updates]
  t.eq(replacement_label ~= nil, true)
  t.eq(replacement_label.label:find(" · R5 ", 1, true) ~= nil, true)
  t.eq(#rex.new_splits, 1)
  t.eq(#rex.closes, 1)
  t.eq(rex.closes[1].args.block_id, "review-1")

  rex.handlers.block_closed(nil, { block_id = "review-1" })
  t.eq(rex.stopped, nil)
  rex.handlers.block_closed(nil, { block_id = "review-2" })
  t.eq(rex.stopped, 0)
  t.eq(#rex.closes, 2)
  t.eq(rex.closes[2].args.block_id, "review-2")
end)

local function run_close_failure(close)
  local rex = { session_id = "session", handlers = {}, logs = {} }
  rex.exec = function(argv)
    if argv[1] == "git" and argv[2] == "-C" then
      return { ok = true, stdout = "/repo\n" }
    end
    error("unexpected exec")
  end
  rex.on = function(name, handler)
    rex.handlers[name] = handler
  end
  rex.every = function() end
  rex.call = close
  rex.log = function(level, message)
    table.insert(rex.logs, { level = level, message = message })
  end
  rex.stop = function(code)
    rex.stopped = code
  end

  watcher.run(rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = "cccccccccccccccccccc",
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
  rex.handlers.block_closed(nil, { block_id = "review-1" })
  return rex
end

t.test("watcher stops and logs thrown close failures", function()
  local rex = run_close_failure(function()
    error("block already closed", 0)
  end)
  t.eq(rex.stopped, 0)
  t.eq(#rex.logs, 1)
  t.eq(rex.logs[1].message:find("block already closed", 1, true) ~= nil, true)
end)

t.test("watcher stops and logs returned close failures", function()
  local rex = run_close_failure(function()
    return nil, "rpc denied"
  end)
  t.eq(rex.stopped, 0)
  t.eq(#rex.logs, 1)
  t.eq(rex.logs[1].message:find("rpc denied", 1, true) ~= nil, true)
end)

local REPLACEMENT_SCOPE = "cccccccccccccccccccc"
local REPLACEMENT_OLD_DIGEST = "aaaaaaaaaaaaaaaaaaaa"
local REPLACEMENT_NEW_DIGEST = "bbbbbbbbbbbbbbbbbbbb"

local function new_replacement_rex(initial_label)
  local rex = {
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
  rex.exec = function(argv)
    if argv[1] == "git" and argv[2] == "-C" then
      return { ok = true, code = 0, stdout = "/repo\n" }
    end
    if argv[1] == "git" and argv[2] == "--no-pager" then
      return { ok = true, code = 0, stdout = "" }
    end
    if argv[1] == "git" and argv[2] == "hash-object" then
      return { ok = true, code = 0, stdout = rex.captured_digest .. "\n" }
    end
    error("unexpected exec: " .. table.concat(argv, " "))
  end
  rex.session = {
    view = function()
      local blocks = {}
      if not rex.closed[rex.current_block_id] then
        blocks = {
          { block_id = rex.current_block_id, label = rex.current_label },
        }
      end
      return {
        windows = {
          {
            window_id = "window",
            layers = { { blocks = blocks } },
          },
        },
      }
    end,
  }
  rex.block = function(id)
    if id ~= "anchor" and (id ~= rex.current_block_id or rex.closed[id]) then return nil end
    return { size = function() return { columns = 100 } end }
  end
  rex.call = function(method, args)
    table.insert(rex.closes, { method = method, args = args })
    rex.closed[args.block_id] = true
    return {}
  end
  rex.on = function(name, handler)
    rex.handlers[name] = handler
  end
  rex.every = function(_, handler)
    rex.tick = handler
  end
  rex.stop = function(code)
    rex.stopped = code
  end
  rex.log = function(level, message)
    table.insert(rex.logs, { level = level, message = message })
  end
  return rex
end

local function start_replacement_watcher(rex)
  watcher.run(rex, {
    dir = "/repo",
    anchor = "anchor",
    block = "review-1",
    display_scope = REPLACEMENT_SCOPE,
    label = "Diff Review",
  }, "watcher-client", "/plugin/review-diff.lua")
end

t.test("watcher logs replacement failure and stops without closing a missing pager", function()
  local rex = new_replacement_rex(
    labels.display_label("Diff Review", REPLACEMENT_SCOPE, "full", 1, REPLACEMENT_OLD_DIGEST)
  )
  start_replacement_watcher(rex)
  local original_open_pager = viewer.open_pager
  local ok, err = xpcall(function()
    viewer.open_pager = function()
      return nil, "pager rejected"
    end
    rex.tick()

    t.eq(rex.stopped, 0)
    t.eq(#rex.logs, 1)
    t.eq(rex.logs[1].level, "warn")
    t.eq(rex.logs[1].message:find("watch replacement failed", 1, true) ~= nil, true)
    t.eq(rex.logs[1].message:find("pager rejected", 1, true) ~= nil, true)
    t.eq(#rex.closes, 1, "failure closed a nonexistent replacement")
    t.eq(rex.closes[1].args.block_id, "review-1")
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
  local rex = new_replacement_rex(
    labels.display_label(
      "Diff Review",
      REPLACEMENT_SCOPE,
      "full",
      1,
      digests[1],
      labels.STATE_RENDER_ERROR
    )
  )
  start_replacement_watcher(rex)
  local original_open_pager = viewer.open_pager
  local ok, err = xpcall(function()
    viewer.open_pager = function(_, config, scope_id, stop, generation, digest)
      local new_id = "review-" .. (#rex.replacement_ids + 2)
      table.insert(rex.replacement_ids, new_id)
      rex.current_block_id = new_id
      rex.current_label = labels.display_label(
        config.label,
        scope_id,
        labels.view_name(stop),
        generation,
        digest,
        labels.STATE_RENDER_ERROR
      )
      rex.captured_digest = digests[#rex.replacement_ids + 2]
      return new_id
    end

    for attempt = 1, 4 do
      rex.tick()
      if attempt < 4 then
        t.eq(rex.stopped, nil, "watcher stopped before the retry limit")
      end
    end

    t.eq(rex.stopped, 0)
    t.deep_eq(rex.replacement_ids, { "review-2", "review-3", "review-4" })
    t.eq(#rex.closes, 3)
    t.eq(rex.closes[1].args.block_id, "review-1")
    t.eq(rex.closes[2].args.block_id, "review-2")
    t.eq(rex.closes[3].args.block_id, "review-3")
    local current = labels.parse_display_label(rex.current_label)
    t.eq(rex.current_block_id, "review-4")
    t.eq(current ~= nil, true)
    t.eq(current.generation, 4)
    t.eq(current.render_error, true)

    rex.tick()
    t.eq(#rex.replacement_ids, 3, "stopped watcher replaced another pager")
    t.eq(#rex.closes, 3, "stopped watcher closed another pager")
  end, debug.traceback)
  viewer.open_pager = original_open_pager
  if not ok then error(err, 0) end
  t.eq(viewer.open_pager, original_open_pager, "viewer.open_pager was not restored")
end)
