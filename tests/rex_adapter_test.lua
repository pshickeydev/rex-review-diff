local t = require("tests.helpers")
local labels = require("rex_review_diff.labels")
local adapter = require("rex_review_diff.rex_adapter")

local function sample_view(review_label)
  return {
    windows = {
      {
        window_id = "w1",
        layers = {
          { blocks = { { block_id = "a" }, { block_id = "b", label = review_label } } },
        },
      },
      {
        window_id = "w2",
        layers = {
          { blocks = { { block_id = "c" } } },
        },
      },
    },
  }
end

t.test("block traversal shares early termination", function()
  local finished = false
  local found_window
  local result, window = adapter.walk_blocks(sample_view(), function(block, current_window)
    if finished then error("visitor called after an early result") end
    if block.block_id == "b" then
      finished = true
      found_window = current_window.window_id
      return "found"
    end
  end)
  t.eq(result, "found")
  t.eq(finished, true)
  t.eq(window.window_id, found_window)
end)

t.test("block lookup preserves RPC failure policies", function()
  local rex = { session = { view = function() return nil, "down" end } }
  t.eq(adapter.block_exists(rex, "missing"), true)
  t.eq(adapter.window_of_block(rex, "missing"), nil)

  rex.session.view = function() return sample_view() end
  t.eq(adapter.window_of_block(rex, "c"), "w2")
end)

t.test("review lookup attaches block identity", function()
  local label = labels.display_label("Review", "0123456789ab", "full", 1, "abcdef123456")
  local rex = { session = { view = function() return sample_view(label) end } }
  local found = adapter.find_review(rex, "Review")
  t.eq(found.block_id, "b")
  t.eq(found.view, "full")
end)

t.test("review lookup rejects duplicate labels across windows", function()
  local label = labels.display_label("Review", "0123456789ab", "full", 1, "abcdef123456")
  local view = sample_view(label)
  view.windows[2].layers[1].blocks[1].label = label
  local rex = { session = { view = function() return view end } }
  t.throws(function()
    adapter.find_review(rex, "Review")
  end, "more than one review")
end)

t.test("block close and label updates share adapters", function()
  local closed
  local labelled
  local rex = {
    session_id = "session",
    call = function(method, args)
      closed = { method = method, args = args }
    end,
    session = {
      set_block_label = function(args)
        labelled = args
        return {}
      end,
    },
  }
  adapter.close_block(rex, "review")
  t.eq(closed.method, "block.close")
  t.eq(closed.args.block_id, "review")
  t.eq(closed.args.session_id, "session")
  adapter.set_review_label(rex, "review", "label")
  t.eq(labelled.block_id, "review")
  t.eq(labelled.label, "label")
  t.throws(
    function()
      adapter.set_review_label(rex, "review", string.rep("x", 129))
    end,
    "128-byte"
  )
end)
