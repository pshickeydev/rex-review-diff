local t = require("tests.helpers")
local diff = require("rex_review_diff.diff")
local labels = require("rex_review_diff.labels")
local viewer = require("rex_review_diff.viewer")
local types = require("rex_review_diff.types")

t.test("label round-trip preserves delimiters and state", function()
  local base = "review · abcdef · rendering"
  local formatted = labels.display_label(
    base,
    "0123456789abcdef",
    "D12",
    7,
    "abcdef1234567890",
    labels.STATE_RENDERING
  )
  local parsed = labels.parse_display_label(formatted) as types.ParsedLabel
  t.eq(parsed.base, base)
  t.eq(parsed.scope, "0123456789ab")
  t.eq(parsed.view, "D12")
  t.eq(parsed.generation, 7)
  t.eq(parsed.digest, "abcdef123456")
  t.eq(parsed.pending, true)
  t.eq(parsed.state, labels.STATE_RENDERING)
end)

t.test("label parser rejects unknown states and malformed text", function()
  t.eq(labels.parse_display_label("not a review label"), nil)
  local formatted = labels.display_label("Review", "0123456789ab", "full", 1, "abcdef123456")
  t.eq(labels.parse_display_label(formatted .. " · unknown"), nil)
end)

t.test("diff parser retains headers and counts hunks", function()
  local raw = "\27[31mdiff --git a/a.txt b/a.txt\27[0m\n"
    .. "--- a/a.txt\n"
    .. "+++ b/a.txt\n"
    .. "@@ -1,2 +1,2 @@\n"
    .. "-old\n"
    .. "+new\n"
    .. " same\n"
  local stops = diff.parse_stops(raw)
  t.eq(#stops, 1)
  t.eq(stops[1].file, "a.txt")
  t.eq(stops[1].adds, 1)
  t.eq(stops[1].dels, 1)
  t.eq(stops[1].old_start, 1)
  t.eq(stops[1].old_count, 2)
  t.eq(stops[1].new_count, 2)
  t.eq(#stops[1].header, 3)
  t.eq(stops[1].header[1]:find("\27", 1, true) ~= nil, true)
  local public = diff.public_stops(stops)
  t.eq(public[1].ref, "D1")
  t.eq(public[1].text:find("\27", 1, true), nil)
end)

t.test("diff parser handles deletions and hunkless renames", function()
  local deletion = diff.parse_stops(
    "diff --git a/old.txt b/old.txt\n"
      .. "deleted file mode 100644\n"
      .. "--- a/old.txt\n"
      .. "+++ /dev/null\n"
      .. "@@ -1 +0,0 @@\n"
      .. "-bye\n"
  )
  t.eq(#deletion, 1)
  t.eq(deletion[1].file, "old.txt")

  local rename = diff.parse_stops(
    "diff --git a/old name b/new name\n"
      .. "similarity index 100%\n"
      .. "rename from old name\n"
      .. "rename to new name\n"
  )
  t.eq(#rename, 1)
  t.eq(rename[1].file, "new name")
  t.eq(rename[1].old_count, 0)
end)

t.test("combined diffs are rejected", function()
  t.throws(function()
    diff.parse_stops("diff --cc merged.txt\n")
  end, "combined diffs")
end)

t.test(
  "plain diff output strips ANSI without dropping lines",
  function()
    t.eq(diff.build_plain("\27[31mred\27[0m\nplain"), "red\nplain")
  end
)

t.test("pane ratios preserve the calling pane minimum", function()
  local ratio, err, diff_columns = viewer.size_ratio(200)
  t.eq(err, nil)
  t.eq(ratio, 0.5)
  t.eq(diff_columns, 100)
  ratio, err, diff_columns = viewer.size_ratio(120)
  t.eq(err, nil)
  t.eq(ratio, 0.5)
  t.eq(diff_columns, 60)
  ratio, err = viewer.size_ratio(60)
  t.eq(ratio, nil)
  t.eq((err as string):find("pane is too narrow", 1, true) ~= nil, true)
end)
