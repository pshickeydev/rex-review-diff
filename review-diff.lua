-- review-diff.lua — show the pending git diff in a floating Rex window.
--
-- One floating "review" layer exists at a time, per session. Re-running
-- while a review pager is open reuses its layer: it starts a fresh pager
-- inside it (anchored at the old review block) and closes the stale pager.
-- Pressing q in the pager exits less, which closes the layer; the next
-- run then opens a new layer.
--
-- Run it from anywhere inside the repo (or pass dir=):
--
--   rex do review-diff.lua
--   rex do review-diff.lua staged=true
--   rex do review-diff.lua rev=HEAD~1
--   rex do review-diff.lua dir=/absolute/path/to/repo
--   rex do review-diff.lua focus=false label="My Review"
--   rex do review-diff.lua --args '{"bounds":{"x":0.05,"y":0.05,"w":0.9,"h":0.9}}'
--
-- Arguments (all optional):
--   dir     repo or subdirectory of it; defaults to the current directory
--   staged  true to diff the index instead of the working tree (--cached)
--   rev     a revision or range to diff against, e.g. rev=HEAD~1 or
--           rev=main..HEAD (passed to `git diff` as one argument)
--   label   block label used to find the previous review layer
--           (default "Diff Review")
--   bounds  layer bounds as {x, y, w, h} fractions of the window; pass as a
--           JSON object via --args, or as a JSON string, e.g.
--           bounds='{"x":0.1,"y":0.1,"w":0.8,"h":0.8}'
--           Only used when a new layer is created; a refresh reuses the
--           layer's current bounds.
--   focus   whether to raise and focus the layer (default true)

local shell_quote
do
  local function q(s)
    return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
  end
  shell_quote = q
end

-- One argv builder for both the preflight below and the pager pipeline, so
-- the two cannot drift apart. git accepts only one commit with --cached,
-- so staged=true with a range like a..b is rejected by the preflight before
-- the review layer is touched. --end-of-options stops a rev that starts
-- with "-" being read as an option.
local function git_diff_argv(flag)
  local argv = { "git", "--no-pager", "diff" }
  if flag ~= nil then
    table.insert(argv, flag)
  end
  if rex.args.staged then
    table.insert(argv, "--cached")
  end
  if rex.args.rev then
    table.insert(argv, "--end-of-options")
    table.insert(argv, rex.args.rev)
  end
  table.insert(argv, "--")
  return argv
end

local dir = rex.args.dir or "."
local label = rex.args.label
if label == nil or label == "" then
  label = "Diff Review"
end

local focus = rex.args.focus
if focus == nil then
  focus = true
end

local bounds = rex.args.bounds
if type(bounds) == "string" then
  local decoded, derr = rex.json.decode(bounds)
  if type(decoded) ~= "table" then
    error("bounds is not valid JSON: " .. (derr or bounds), 0)
  end
  bounds = decoded
end
if bounds == nil then
  bounds = { x = 0.1, y = 0.05, w = 0.8, h = 0.9 }
end
do
  local x, y, w, h
  if bounds[1] then
    x, y, w, h = bounds[1], bounds[2], bounds[3], bounds[4]
  else
    x, y, w, h = bounds.x, bounds.y, bounds.w, bounds.h
  end
  if type(x) ~= "number" or type(y) ~= "number" or type(w) ~= "number" or type(h) ~= "number" then
    error("bounds must be [x, y, w, h] or {x=, y=, w=, h=}", 0)
  end
  if x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > 1 or y + h > 1 then
    error("bounds must fit inside the window, as fractions of its width and height", 0)
  end
  bounds = { x, y, w, h }
end

-- The repo root, so the terminal lands at the top of the working tree.
local top, terr = rex.exec({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
if top == nil then
  error("could not run git: " .. (terr or "unknown error"), 0)
end
if not top.ok then
  error("not a git repository: " .. dir .. "\n" .. (top.stderr or ""), 0)
end
local toplevel = (top.stdout or ""):gsub("%s+$", "")

-- Preflight the exact command about to run, so a bad revision (or a --cached
-- range) fails the script before the review layer is touched. git diff
-- exits 0 (no changes) and 1 (changes) normally; 129 is a usage error and
-- 128 a bad revision. Reject everything else and keep the old pager.
if rex.args.rev or rex.args.staged then
  local r, rerr = rex.exec(git_diff_argv("--quiet"), { cwd = toplevel })
  if r == nil then
    error("could not run git: " .. (rerr or "unknown error"), 0)
  end
  if r.code ~= 0 and r.code ~= 1 then
    error(
      "git diff failed (exit " .. tostring(r.code) .. "): " .. (r.stderr or ""):gsub("%s+$", ""),
      0
    )
  end
end

-- The pager runs the same argv the preflight validated, with --color=always.
local function sh_quote_all(argv)
  local parts = {}
  for _, a in ipairs(argv) do
    table.insert(parts, shell_quote(a))
  end
  return table.concat(parts, " ")
end
local pipeline = sh_quote_all(git_diff_argv("--color=always")) .. " | less -R"
local review_layout = rex.layout.block({
  flavor = "com.superlogical.terminal.shell",
  options = {
    command = { "sh", "-c", pipeline },
    cwd = toplevel,
    -- no `exit.on_completion=false` here: the floating layer must close when
    -- less exits (q), not leave a blank pager behind.
  },
  label = label,
})

-- A floating review layer is reusable when every block in it carries our
-- review label (a previous run's leftovers, or the one block from the last
-- run). Anything else in the layer means the user took it over; make a
-- fresh layer instead of disturbing it.
local function reusable_layer()
  local view, verr = rex.session.view({})
  if verr ~= nil then
    error("session.view failed: " .. verr, 0)
  end
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      if layer.kind ~= "tiled" then
        local blocks = layer.blocks or {}
        if #blocks > 0 then
          local all_review = true
          for _, block in ipairs(blocks) do
            if block.label ~= label then
              all_review = false
              break
            end
          end
          if all_review then
            return layer
          end
        end
      end
    end
  end
  return nil
end

local old_layer = reusable_layer()

if old_layer == nil then
  local created, cerr = rex.session.new_layer({
    bounds = bounds,
    focus = focus,
    layout = review_layout,
  })
  if cerr ~= nil then
    error("session.new_layer failed: " .. cerr, 0)
  end
  return {
    layer_id = created.layer_id,
    block_ids = created.block_ids,
    rev = rex.args.rev,
    staged = rex.args.staged and true or false,
    toplevel = toplevel,
    reused = false,
  }
end

-- Reuse the layer. If it is minimized, return it to normal first so the
-- split is actually visible.
if old_layer.state == "minimized" then
  local _, serr = rex.session.set_layer_state({
    layer_id = old_layer.layer_id,
    state = "normal",
  })
  if serr ~= nil then
    rex.log("warn", "could not unminimize layer " .. old_layer.layer_id .. ": " .. serr)
  end
end

local old_block = old_layer.blocks[1]
local created, cerr = rex.session.new_split({
  anchor_id = old_block.block_id,
  direction = "horizontal",
  side = "after",
  ratio = 0.001, -- the stale pager gets almost nothing; it is closing
  focus = focus,
  layout = review_layout,
})
if cerr ~= nil then
  error("session.new_split failed: " .. cerr, 0)
end

-- Close every stale pager in the layer except the new one, now that the
-- new pager spans (nearly) the whole layer. Closing a block runs
-- block.close, so this is only safe because we verified above that every
-- block in the layer is a review block.
local new_id = created.block_ids and created.block_ids[1]
local closed = {}
for _, block in ipairs(old_layer.blocks or {}) do
  if block.block_id ~= new_id then
    local _, clerr =
      rex.call("block.close", { block_id = block.block_id, session_id = rex.session_id })
    if clerr == nil then
      table.insert(closed, block.block_id)
    else
      rex.log("warn", "could not close stale block " .. block.block_id .. ": " .. clerr)
    end
  end
end

return {
  layer_id = old_layer.layer_id,
  block_ids = created.block_ids,
  closed = closed,
  rev = rex.args.rev,
  staged = rex.args.staged and true or false,
  toplevel = toplevel,
  reused = true,
}
