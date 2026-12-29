local t = require("tests.helpers")
local labels = require("rex_review_diff.labels")
local viewer = require("rex_review_diff.viewer")

local ENTRYPOINT = "/plugin/review-diff.lua"
local SCOPE = "aaaaaaaaaaaaaaaaaaaa"
local EXPECTED_DIGEST = "bbbbbbbbbbbbbbbbbbbb"
local CAPTURED_DIGEST = "0123456789abcdef0123456789abcdef"

local function fake_rex(sizes)
  local rex = {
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

  rex.exec = {}
  setmetatable(rex.exec, {
    __call = function(_, argv)
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, code = 0, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        rex.diff_captures = rex.diff_captures + 1
        return { ok = true, code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        rex.hash_captures = rex.hash_captures + 1
        return { ok = true, code = 0, stdout = CAPTURED_DIGEST .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv, " "))
    end,
  })

  rex.block = function(id)
    return {
      size = function()
        return rex.sizes[id]
      end,
    }
  end
  rex.session = {
    disown_block = function(args)
      table.insert(rex.disowned, args)
      return {}
    end,
    set_block_label = function(args)
      table.insert(rex.labels, args)
      return {}
    end,
    resize_pane = function(args)
      table.insert(rex.resizes, args)
      return {}
    end,
    new_split = function(args)
      table.insert(rex.splits, args)
      return { block_ids = { "new-review" } }
    end,
  }
  rex.layout = { block = function(spec) return spec end }
  rex.call = function(method, args)
    table.insert(rex.closes, { method = method, args = args })
    return {}
  end
  rex.log = function() end
  rex.sleep = function() error("unexpected sleep") end
  return rex
end

local function capture_write(fn)
  local original_write = io.write
  local chunks = {}
  io.write = function(...)
    for index = 1, select("#", ...) do
      chunks[#chunks + 1] = tostring(select(index, ...))
    end
  end
  local ok, err = xpcall(fn, debug.traceback)
  io.write = original_write
  if not ok then error(err, 0) end
  return table.concat(chunks)
end

local function render_args(stop)
  return {
    dir = ".",
    anchor = "anchor",
    label = "Review",
    display_scope = SCOPE,
    stop = stop,
    generation = "7",
    expected_digest = EXPECTED_DIGEST,
  }
end

t.test("render mode disowns and labels an invalid stop without capturing a diff", function()
  local rex = fake_rex()
  local original_write = io.write
  local output = capture_write(
    function()
      viewer.render_mode(rex, render_args("invalid"), "review", ENTRYPOINT)
    end
  )

  t.eq(io.write, original_write, "io.write was not restored")
  t.eq(rex.disowned[1].block_ids[1], "review")
  t.eq(rex.diff_captures, 0, "invalid stop captured a diff")
  t.eq(rex.hash_captures, 0, "invalid stop hashed a diff")
  t.eq(#rex.labels, 1)
  t.eq(rex.labels[1].block_id, "review")
  local parsed = labels.parse_display_label(rex.labels[1].label)
  t.eq(parsed ~= nil, true, "render-error label is not parseable")
  t.eq(parsed.render_error, true)
  t.eq(parsed.view, "full")
  t.eq(parsed.digest, EXPECTED_DIGEST:sub(1, 12))
  t.eq(output:find("Review error:", 1, true) ~= nil, true)
  t.eq(output:find("stop must be a positive whole number", 1, true) ~= nil, true)
end)

t.test("render mode labels an absent stop with the captured digest and requested view", function()
  local rex = fake_rex()
  local output = capture_write(
    function()
      viewer.render_mode(rex, render_args("4"), "review", ENTRYPOINT)
    end
  )

  t.eq(rex.diff_captures, 1)
  t.eq(#rex.labels, 1)
  local parsed = labels.parse_display_label(rex.labels[1].label)
  t.eq(parsed ~= nil, true, "final label is not parseable")
  t.eq(parsed.render_error, false)
  t.eq(parsed.state, nil)
  t.eq(parsed.view, "D4")
  t.eq(parsed.digest, CAPTURED_DIGEST:sub(1, 12))
  t.eq(output, "D4 is not present in this generation.\n")
end)

t.test("clamp review width resizes to the computed ratio only when needed", function()
  local rex = fake_rex({
    anchor = { columns = 120 },
    review = { columns = 40 },
  })

  viewer.clamp_review_width(rex, "anchor", "review")
  t.eq(#rex.resizes, 1)
  local resize = rex.resizes[1]
  t.eq(resize.before_block_id, "anchor")
  t.eq(resize.after_block_id, "review")
  t.eq(resize.direction, "horizontal")
  t.eq(resize.ratio, 0.375)

  rex.sizes.anchor = { columns = 140 }
  rex.sizes.review = { columns = 100 }
  t.eq(viewer.clamp_review_width(rex, "anchor", "review"), true)
  t.eq(#rex.resizes, 1, "correct width triggered another resize")
end)

t.test("open pager closes the new block and returns a useful label error", function()
  local rex = fake_rex()
  rex.session.set_block_label = function(args)
    table.insert(rex.labels, args)
    return nil, "label rejected"
  end

  local block_id, err = viewer.open_pager(rex, {
    anchor_id = "anchor",
    toplevel = "/repo",
    entrypoint = ENTRYPOINT,
    label = "Review",
  }, SCOPE, 2, 7, CAPTURED_DIGEST, 100)

  t.eq(block_id, nil)
  t.eq(type(err), "string")
  t.eq(err:find("could not label review block", 1, true) ~= nil, true)
  t.eq(err:find("label rejected", 1, true) ~= nil, true)
  t.eq(#rex.splits, 1)
  t.eq(#rex.closes, 1)
  t.eq(rex.closes[1].method, "block.close")
  t.eq(rex.closes[1].args.block_id, "new-review")
end)

t.test("open pager closes the new block when disowning fails", function()
  local rex = fake_rex()
  rex.session.disown_block = function(args)
    table.insert(rex.disowned, args)
    return nil, "disown denied"
  end

  local block_id, err = viewer.open_pager(rex, {
    anchor_id = "anchor",
    toplevel = "/repo",
    entrypoint = ENTRYPOINT,
    label = "Review",
  }, SCOPE, 2, 7, CAPTURED_DIGEST, 100)

  t.eq(block_id, nil)
  t.eq(type(err), "string")
  t.eq(err:find("session.disown_block failed", 1, true) ~= nil, true)
  t.eq(err:find("disown denied", 1, true) ~= nil, true)
  t.eq(#rex.splits, 1)
  t.eq(#rex.closes, 1)
  t.eq(rex.closes[1].method, "block.close")
  t.eq(rex.closes[1].args.block_id, "new-review")
end)
