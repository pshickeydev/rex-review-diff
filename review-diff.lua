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
--   rex do review-diff.lua mode=list                 -- print stops as JSON
--   rex do review-diff.lua stop=3                    -- show only stop 3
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
--   mode    "diff" (default) to open the pager, or "list" to print the
--           parsed stop manifest as JSON and exit without touching the
--           layer. mode=list is the agent path: it names every reviewable
--           unit (hunk) with its file, line range and +/- counts.
--   stop    1-based index into that manifest. Only that stop is shown in
--           the pager, so a prompt can be anchored to one portion of the
--           diff. Requires a non-empty diff.

local shell_quote
do
  local function q(s)
    return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
  end
  shell_quote = q
end

-- One argv builder for the preflight below and the pager pipeline (and the
-- captured diff used by mode=list / stop=N), so the three cannot drift
-- apart. git accepts only one commit with --cached, so staged=true with a
-- range like a..b is rejected by the preflight before the review layer is
-- touched. --end-of-options stops a rev that starts with "-" being read as
-- an option.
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

-- Parse the captured diff into per-hunk stops. A stop is the smallest
-- coherent unit of review — one hunk for a normal file — so a prompt can
-- be anchored to exactly one portion of the diff. A file with no hunks
-- (binary, mode-only change, or a pure rename/copy) becomes one stop
-- holding the header text, since there is nothing to point at any other
-- way.
--
-- Combined diffs (unresolved merges) have a different shape and a different
-- meaning: a hunk header lists multiple ranges (@@@ -1,1 -1,1 +1,5 @@@)
-- and the body columns are the markers for each parent, not +/- lines.
-- That layout cannot be mapped to one stop per hunk, so it is rejected
-- here rather than producing silently wrong metadata.
local function parse_stops(diff)
  -- Reject combined diffs (unresolved merges) before parsing: their shape
  -- (@@@ multi-range headers, column markers per parent) cannot be mapped
  -- to one stop per hunk. Check per line so a conflicted path after an
  -- ordinary staged change still trips the guard.
  -- Walk the lines once up front.
  for raw_line in (diff .. "\n"):gmatch("(.-)\r?\n") do
    if
      raw_line:match("^diff %-%-cc ")
      or raw_line:match("^diff %-%-combined ")
      or raw_line:match("^@@@")
    then
      error("combined diffs (unresolved merges) are not supported: resolve the conflicts first", 0)
    end
  end
  local stops = {}
  local cur = nil -- the hunk being built, or nil
  local cur_file = nil -- the file the current section belongs to
  local file_text = {} -- lines of the current file's header (before the
  -- first hunk), kept for a hunkless stop
  local file_had_hunk = false

  local function push_hunk()
    if cur ~= nil then
      table.insert(stops, cur)
      cur = nil
    end
  end

  local function file_stop()
    push_hunk()
    if not file_had_hunk and cur_file ~= nil then
      -- A file with no hunks: emit one stop holding the header text.
      table.insert(stops, {
        file = cur_file,
        old_start = 0,
        old_count = 0,
        new_start = 0,
        new_count = 0,
        adds = 0,
        dels = 0,
        text = file_text,
      })
    end
    file_text = {}
    file_had_hunk = false
    cur_file = nil
  end

  -- git ranges look like "1", "1,5", "0,0", "-1", "3,1". A range of the
  -- form "5" means start=5 count=1; "5,0" means count=0.
  local function parse_range(range_str)
    if range_str == nil or range_str == "" then
      return 0, 0
    end
    local start_str, count_str = range_str:match("^(%-?%d+),?(%d+)$")
    if count_str == nil then
      -- Plain "N" means start=N count=1 (the omitted count means 1).
      start_str = range_str:match("^(%-?%d+)")
      count_str = "1"
    end
    return tonumber(start_str) or 0, tonumber(count_str) or 0
  end

  -- git quotes paths containing non-ASCII bytes or special characters with
  -- C-style quoting: "a/\\303\\251.txt", "b/tab\\tname.txt". Decode those
  -- byte sequences to UTF-8 so the manifest is readable, and handle the
  -- unquoted form too.
  -- Decode a git-quoted path. Git C-quotes paths containing non-ASCII
  -- bytes or special characters: the inner content is ASCII-escaped (octal
  -- \\nnn or \\t, \\n, \\", \\\\), so we strip the surrounding quotes
  -- and decode the escapes back to bytes.
  local function decode_path(raw)
    if raw == nil then return nil end
    if raw:sub(1, 1) == '"' and raw:sub(-1) == '"' then
      raw = raw:sub(2, -2)
    end
    raw = raw:gsub(
      "\\([0-7][0-7]?[0-7]?)",
      function(octal)
        return string.char(tonumber(octal, 8))
      end
    )
    -- In Lua 5.1 there is no \e, \a, \v, \f escape, so build control
    -- bytes with string.char in decimal/hex.
    raw = raw:gsub('\\([\\"\\t\\n\\r\\a\\v\\b\\f\\e])', function(ch)
      if ch == "\\" then
        return "\\"
      elseif ch == '"' then
        return '"'
      elseif ch == "t" then
        return string.char(9)
      elseif ch == "n" then
        return string.char(10)
      elseif ch == "r" then
        return string.char(13)
      elseif ch == "a" then
        return string.char(7)
      elseif ch == "v" then
        return string.char(11)
      elseif ch == "b" then
        return string.char(8)
      elseif ch == "f" then
        return string.char(12)
      elseif ch == "e" then
        return string.char(27)
      end
      return ch
    end)
    raw = raw:gsub("\\(.)", function(c)
      -- Any other backslash-escaped char: keep the char (C-quoting emits
      -- only \\n, \\t, \\r, \\a, \\v, \\b, \\f, \\e, \\", \\\\ and octal).
      return c
    end)
    return raw
  end

  -- Extract the b/<new> path from a "diff --git" line. Paths may be
  -- C-quoted (see decode_path); quoted paths can contain spaces, so split
  -- on the quote-aware boundary instead of naive %s+.
  local function git_diff_header_path(line)
    -- Quoted form: "a/<old>" "b/<new>" (the old and new sides are each
    -- quoted with double quotes; the inner content may contain escaped
    -- quotes and backslashes).
    local old_side, new_side = line:match('^diff %-%-git%s+"(a/.-)"%s+"(b/.-)"$')
    if new_side ~= nil then
      local stripped = new_side:match("^b/(.*)$")
      if stripped ~= nil then
        return stripped
      end
      return new_side
    end
    -- Unquoted form: a/<old> b/<new> (both sides have no embedded spaces
    -- unless quoted, so the first space is the boundary).
    local old_side, new_side_unquoted = line:match("^diff %-%-git%s+a/(.-)%s+b/(.+)$")
    if new_side_unquoted ~= nil then
      return new_side_unquoted
    end
    return nil
  end

  -- Keep exactly the real lines, including a last line that has no
  -- trailing newline: append one if missing, then split.
  local text = diff
  if not text:match("\n$") then
    text = text .. "\n"
  end
  for line in text:gmatch("(.-)\r?\n") do
    if line:match("^diff %-%-git ") then
      file_stop()
      file_text = { line }
      file_had_hunk = false
      -- Use the b/ side of "diff --git a/<old> b/<new>". Paths may be
      -- C-quoted (see decode_path); quoted paths can contain spaces, so
      -- split on the quote-aware boundary instead of naive %s+.
      local raw_path = git_diff_header_path(line)
      if raw_path ~= nil then
        cur_file = decode_path(raw_path)
      else
        cur_file = nil
      end
    elseif line:match("^@@") then
      -- A new hunk in the same file: close the previous hunk if one is open.
      if cur ~= nil then
        push_hunk()
      end
      local old_range, new_range = line:match("^@@%s+-([^%s]+)%s+%+([^%s]+)")
      local old_start, old_count = parse_range(old_range)
      local new_start, new_count = parse_range(new_range)
      cur = {
        file = cur_file,
        old_start = old_start,
        old_count = old_count,
        new_start = new_start,
        new_count = new_count,
        adds = 0,
        dels = 0,
        text = { line },
      }
      file_had_hunk = true
      -- Lines between hunks are hunk text, not header text.
      file_text = {}
    elseif cur ~= nil then
      -- Inside a hunk: append every line and count the +/- ones.
      table.insert(cur.text, line)
      local c = line:sub(1, 1)
      if c == "+" then
        cur.adds = cur.adds + 1
      elseif c == "-" then
        cur.dels = cur.dels + 1
      end
    else
      -- A file-header line before the first hunk of the current file.
      table.insert(file_text, line)
    end
  end
  file_stop()

  return stops
end

local function sh_quote_all(argv)
  local parts = {}
  for _, a in ipairs(argv) do
    table.insert(parts, shell_quote(a))
  end
  return table.concat(parts, " ")
end

-- Open (or refresh) the floating review layer. Wrapped in a function so
-- the default and stop paths share one implementation and one return shape.
local function open_layer(pipeline)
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
end

local mode = rex.args.mode or "diff"
if mode ~= "list" and mode ~= "diff" then
  error('mode must be "list" or "diff"', 0)
end
local stop_arg = rex.args.stop
if stop_arg ~= nil then
  stop_arg = tonumber(stop_arg)
  if stop_arg == nil then
    error("stop must be a number, got: " .. tostring(rex.args.stop), 0)
  end
  if stop_arg ~= math.floor(stop_arg) then
    error("stop must be a whole number, got: " .. tostring(rex.args.stop), 0)
  end
end

local pipeline
if mode == "list" then
  local r, rerr = rex.exec(git_diff_argv("--color=never"), { cwd = toplevel })
  if r == nil then
    error("could not run git: " .. (rerr or "unknown error"), 0)
  end
  -- git diff exits 0 (no changes) and 1 (changes); anything else is a bug.
  if r.code ~= 0 and r.code ~= 1 then
    error(
      "git diff failed (exit " .. tostring(r.code) .. "): " .. (r.stderr or ""):gsub("%s+$", ""),
      0
    )
  end
  local stops = parse_stops(r.stdout or "")
  local stops_out = {}
  for i, s in ipairs(stops) do
    table.insert(stops_out, {
      id = i,
      file = s.file,
      old_start = s.old_start,
      old_count = s.old_count,
      new_start = s.new_start,
      new_count = s.new_count,
      adds = s.adds,
      dels = s.dels,
      text = table.concat(s.text, "\n"),
    })
  end
  return {
    dir = toplevel,
    rev = rex.args.rev,
    staged = rex.args.staged and true or false,
    total = #stops_out,
    -- rex.json encodes an empty Lua table as {} (not []), so an empty
    -- diff yields an object with no keys and total=0.
    stops = stops_out,
  }
end

if stop_arg ~= nil then
  local r, rerr = rex.exec(git_diff_argv("--color=never"), { cwd = toplevel })
  if r == nil then
    error("could not run git: " .. (rerr or "unknown error"), 0)
  end
  if r.code ~= 0 and r.code ~= 1 then
    error(
      "git diff failed (exit " .. tostring(r.code) .. "): " .. (r.stderr or ""):gsub("%s+$", ""),
      0
    )
  end
  local stops = parse_stops(r.stdout or "")
  if stop_arg < 1 or stop_arg > #stops then
    error("stop " .. tostring(stop_arg) .. " out of range (1.." .. #stops .. ")", 0)
  end
  local s = stops[stop_arg]
  local header = string.format(
    "\n── stop %d/%d · %s · @@ -%d,%d +%d,%d @@ · +%d/-%d ────────────────────────\n\n",
    stop_arg,
    #stops,
    s.file,
    s.old_start,
    s.old_count,
    s.new_start,
    s.new_count,
    s.adds,
    s.dels
  )
  local stop_text = header .. table.concat(s.text, "\n")
  -- Feed the text through a temporary file rather than the command line:
  -- a large stop would otherwise blow past the exec argv limit.
  -- os.tmpname can race with another process, but this is a local pager
  -- for an interactive session; the file is created with the process umask
  -- and deleted by the pager wrapper below.
  local tmp = tostring(os.tmpname())
  local f = assert(io.open(tmp, "w"))
  f:write(stop_text)
  f:close()
  -- Delete the temp file when the pager exits: launch less under a wrapper
  -- that removes it after less exits, so no temp files accumulate.
  pipeline = "less -R " .. shell_quote(tmp) .. "; rm -f " .. shell_quote(tmp)
else
  -- The pager runs the same argv the preflight validated, with --color=always.
  pipeline = sh_quote_all(git_diff_argv("--color=always")) .. " | less -R"
end

return open_layer(pipeline)
