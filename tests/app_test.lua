local t = require("tests.helpers")
local app = require("rex_review_diff.app")
local labels = require("rex_review_diff.labels")
local revdiff = require("rex_review_diff.revdiff")

local CURRENT_SCOPE = "bbbbbbbbbbbbbbbbbbbb"
local CURRENT_DIGEST = "cccccccccccccccccccc"
local OLD_SCOPE = "aaaaaaaaaaaaaaaaaaaa"
local OLD_DIGEST = "dddddddddddddddddddd"

local function fake_rex(existing_label, diff_result)
  local rex = {
    session_id = "session",
    new_splits = {},
    starts = {},
    closes = {},
    labels = {},
  }
  rex.exec = {}
  setmetatable(rex.exec, {
    __call = function(_, argv, opts)
      if argv[1] == "git" and argv[2] == "-C" then
        return { ok = true, stdout = "/repo\n" }
      end
      if argv[1] == "git" and argv[2] == "--no-pager" then
        return diff_result or { code = 0, stdout = "" }
      end
      if argv[1] == "git" and argv[2] == "hash-object" then
        if opts.stdin:find("rex-review-diff-v3", 1, true) then
          return { ok = true, stdout = CURRENT_SCOPE .. "\n" }
        end
        return { ok = true, stdout = CURRENT_DIGEST .. "\n" }
      end
      error("unexpected exec: " .. table.concat(argv, " "))
    end,
  })
  rex.exec.start = function(argv, opts)
    table.insert(rex.starts, { argv = argv, opts = opts })
    return {}, nil
  end
  rex.session = {
    view = function()
      return {
        windows = {
          {
            window_id = "window",
            layers = {
              { blocks = { { block_id = "old-review", label = existing_label } } },
            },
          },
        },
      }
    end,
    new_split = function(spec)
      table.insert(rex.new_splits, spec)
      return { block_ids = { "new-review" } }
    end,
    disown_block = function()
      return {}, nil
    end,
    set_block_label = function(spec)
      table.insert(rex.labels, spec)
      return {}
    end,
  }
  rex.layout = { block = function(spec) return spec end }
  rex.block = function(id)
    return {
      size = function()
        return { columns = id == "old-review" and 80 or 120 }
      end,
    }
  end
  rex.call = function(method, args)
    table.insert(rex.closes, { method = method, args = args })
    return {}
  end
  rex.log = function() end
  return rex
end

local function with_less_backend(fn)
  local old_probe = revdiff.probe
  local old_select = revdiff.select_backend
  revdiff.probe = function() return nil end
  revdiff.select_backend = function() return "less" end
  local ok, err = pcall(fn)
  revdiff.probe = old_probe
  revdiff.select_backend = old_select
  if not ok then error(err, 0) end
end

t.test("same-anchor reuse returns the live ownership", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex = fake_rex(existing)
  local result
  with_less_backend(
    function()
      result = app.diff_mode(rex, { dir = "/repo" }, "anchor-a", "/plugin/review-diff.lua")
    end
  )
  t.eq(result.reused, true)
  t.eq(result.anchor_id, "anchor-a")
  t.eq(result.block_id, "old-review")
  t.eq(result.generation, 4)
  t.eq(#rex.new_splits, 0)
  t.eq(#rex.starts, 0)
end)

t.test("explicit anchor preserves ownership from a fresh invocation block", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex = fake_rex(existing)
  local result
  with_less_backend(
    function()
      result = app.diff_mode(
        rex,
        { dir = "/repo", anchor = "anchor-a" },
        "fresh-block",
        "/plugin/review-diff.lua"
      )
    end
  )
  t.eq(result.reused, true)
  t.eq(result.anchor_id, "anchor-a")
  t.eq(result.block_id, "old-review")
  t.eq(#rex.new_splits, 0)
  t.eq(#rex.starts, 0)
end)

t.test("cross-anchor request replaces instead of misreporting ownership", function()
  local existing = labels.display_label("Diff Review", OLD_SCOPE, "full", 4, OLD_DIGEST)
  local rex = fake_rex(existing)
  local result
  with_less_backend(
    function()
      result = app.diff_mode(rex, { dir = "/repo" }, "anchor-b", "/plugin/review-diff.lua")
    end
  )
  t.eq(result.reused, false)
  t.eq(result.anchor_id, "anchor-b")
  t.eq(result.block_id, "new-review")
  t.eq(result.generation, 5)
  t.eq(#rex.new_splits, 1)
  t.eq(rex.new_splits[1].anchor_id, "anchor-b")
  t.eq(#rex.starts, 1)
  t.eq(t.contains(rex.starts[1].argv, "anchor=anchor-b"), true)
  t.eq(t.contains(rex.starts[1].argv, "block=new-review"), true)
  t.eq(#rex.closes, 1)
  t.eq(rex.closes[1].args.block_id, "old-review")
end)

t.test("capture failure leaves the existing review untouched", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex = fake_rex(existing, { code = 128, stderr = "bad revision\n" })
  t.throws(function()
    with_less_backend(
      function()
        app.diff_mode(rex, { dir = "/repo" }, "anchor-a", "/plugin/review-diff.lua")
      end
    )
  end, "git diff failed")
  t.eq(#rex.new_splits, 0)
  t.eq(#rex.starts, 0)
  t.eq(#rex.closes, 0)
end)

t.test("out-of-range stop leaves the existing review untouched", function()
  local existing = labels.display_label("Diff Review", CURRENT_SCOPE, "full", 4, CURRENT_DIGEST)
  local rex = fake_rex(existing)
  t.throws(function()
    with_less_backend(
      function()
        app.diff_mode(rex, { dir = "/repo", stop = 1 }, "anchor-a", "/plugin/review-diff.lua")
      end
    )
  end, "out of range")
  t.eq(#rex.new_splits, 0)
  t.eq(#rex.starts, 0)
  t.eq(#rex.closes, 0)
end)

t.test("list rejects a review owned by another anchor", function()
  local existing = labels.display_label("Diff Review", OLD_SCOPE, "full", 4, OLD_DIGEST)
  local rex = fake_rex(existing)
  t.throws(function()
    with_less_backend(
      function()
        app.list_mode(rex, { dir = "/repo" }, "anchor-b", "/plugin/review-diff.lua")
      end
    )
  end, "different review scope")
end)
