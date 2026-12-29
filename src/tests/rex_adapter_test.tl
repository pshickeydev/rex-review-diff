local t = require("tests.helpers")
local labels = require("rex_review_diff.labels")
local adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")

local type Table = {any:any}

local function sample_view(review_label?: string): types.View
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
  } as types.View
end

t.test("block traversal shares early termination", function()
  local finished = false
  local found_window: string | nil
  local result, window = adapter.walk_blocks(sample_view(), function(block: types.Block, current_window: types.Window): string | nil
    if finished then error("visitor called after an early result") end
    if block.block_id == "b" then
      finished = true
      found_window = current_window.window_id
      return "found"
    end
  end)
  t.eq(result, "found")
  t.eq(finished, true)
  t.eq((window as types.Window).window_id, found_window)
end)

t.test("block lookup preserves RPC failure policies", function()
  local rex_double: Table = { session = { view = function(_: Table): types.View | nil, string | nil return nil, "down" end } }
  t.eq(adapter.block_exists(rex_double as Rex, "missing"), true)
  t.eq(adapter.window_of_block(rex_double as Rex, "missing"), nil)

  (rex_double.session as Table).view = function(_: Table): types.View return sample_view() end
  t.eq(adapter.window_of_block(rex_double as Rex, "c"), "w2")
end)

t.test("review lookup attaches block identity", function()
  local label = labels.display_label("Review", "0123456789ab", "full", 1, "abcdef123456")
  local rex_double: Table = { session = { view = function(_: Table): types.View return sample_view(label) end } }
  local found = adapter.find_review(rex_double as Rex, "Review") as types.ParsedLabel
  t.eq(found.block_id, "b")
  t.eq(found.view, "full")
end)

t.test("review lookup rejects duplicate labels across windows", function()
  local label = labels.display_label("Review", "0123456789ab", "full", 1, "abcdef123456")
  local view = sample_view(label)
  local windows = view.windows as {types.Window}
  local layers = windows[2].layers as {types.Layer}
  local blocks = layers[1].blocks as {types.Block}
  blocks[1].label = label
  local rex_double: Table = { session = { view = function(_: Table): types.View return view end } }
  t.throws(function()
    adapter.find_review(rex_double as Rex, "Review")
  end, "more than one review")
end)

t.test("block close and label updates share adapters", function()
  local closed: Table | nil
  local labelled: Table | nil
  local rex_double: Table = {
    session_id = "session",
    call = function(method: string, args: Table)
      closed = { method = method, args = args }
    end,
    session = {
      set_block_label = function(args: Table): Table
        labelled = args
        return {}
      end,
    },
  }
  adapter.close_block(rex_double as Rex, "review")
  local closed_call = closed as Table
  local closed_args = closed_call.args as Table
  t.eq(closed_call.method, "block.close")
  t.eq(closed_args.block_id, "review")
  t.eq(closed_args.session_id, "session")
  adapter.set_review_label(rex_double as Rex, "review", "label")
  local labelled_args = labelled as Table
  t.eq(labelled_args.block_id, "review")
  t.eq(labelled_args.label, "label")
  t.throws(
    function()
      adapter.set_review_label(rex_double as Rex, "review", string.rep("x", 129))
    end,
    "128-byte"
  )
end)
