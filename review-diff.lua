-- review-diff.lua — live, addressable Git diffs in a split beside the agent.
-- No files, directories, or persistent state outside this process are created.
--
--   rex do review-diff.lua [dir=DIR] [staged=true] [rev=REV] [label=LABEL]
--   rex do review-diff.lua stop=3                 -- replace the view with D3
--   rex do review-diff.lua mode=list --json       -- latest manifest
--   rex do review-diff.lua mode=approve dir=DIR   -- get an approval token
--   rex do review-diff.lua mode=verify dir=DIR generation=N digest=HASH
--
-- render runs inside the pager pipeline. watch runs as a detached local rex do
-- process and keeps its live generation state in memory until less closes.

local LABEL_DEFAULT = "Diff Review"
local REVIEW_MIN_COLUMNS = 100
local AGENT_MIN_COLUMNS = 60
local MAX_LABEL_BYTES = 64
local MAX_REX_LABEL_BYTES = 128

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", [['\'']]) .. "'"
end

local function sh_quote_all(argv)
  local parts = {}
  for i, arg in ipairs(argv) do
    parts[i] = shell_quote(arg)
  end
  return table.concat(parts, " ")
end

local function trim(s)
  return (tostring(s or ""):gsub("%s+$", ""))
end

local function resolve_toplevel(dir)
  local top, err = rex.exec({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if top == nil then error("could not run git: " .. tostring(err), 0) end
  if not top.ok then error("not a git repository: " .. dir .. "\n" .. trim(top.stderr), 0) end
  return trim(top.stdout)
end

local function config_from_args()
  local label = rex.args.label
  if label == nil or label == "" then label = LABEL_DEFAULT end
  if #label > MAX_LABEL_BYTES then
    error("label must be at most " .. MAX_LABEL_BYTES .. " UTF-8 bytes", 0)
  end
  return {
    toplevel = resolve_toplevel(rex.args.dir or "."),
    rev = rex.args.rev,
    staged = rex.args.staged == true,
    label = label,
    anchor_id = rex.args.anchor,
    review_id = rex.args.block,
    stop = rex.args.stop ~= nil and tonumber(rex.args.stop) or nil,
    untracked = rex.args.untracked == true,
    display_scope = rex.args.display_scope,
  }
end

local function git_diff_argv(config)
  local argv = { "git", "--no-pager", "diff", "--color=always" }
  if config.staged then table.insert(argv, "--cached") end
  if config.rev then
    table.insert(argv, "--end-of-options")
    table.insert(argv, config.rev)
  end
  table.insert(argv, "--")
  return argv
end

local function hash_text(config, text)
  local h, err = rex.exec(
    { "git", "hash-object", "--stdin" },
    { cwd = config.toplevel, stdin = text }
  )
  if h == nil or not h.ok then
    return nil, "could not hash content: " .. trim(err or (h and h.stderr))
  end
  return trim(h.stdout), nil
end

local function scope_parts(config)
  return table.concat({
    "rex-review-diff-v2",
    config.toplevel,
    config.rev or "<default>",
    config.staged and "index" or "worktree",
    config.untracked and "untracked" or "tracked",
  }, "\n")
end

local function scope_id(config)
  if config.display_scope == nil then
    local digest, err = hash_text(config, scope_parts(config))
    if digest == nil then error(err, 0) end
    config.display_scope = digest
  end
  return config.display_scope
end

local function view_name(config)
  return config.stop ~= nil and ("D" .. config.stop) or "full"
end

local function capture_untracked(config)
  local listed, err = rex.exec(
    { "git", "ls-files", "--others", "--exclude-standard", "-z" },
    { cwd = config.toplevel }
  )
  if listed == nil or not listed.ok then
    return nil, "could not list untracked files: " .. trim(err or (listed and listed.stderr))
  end
  local out = {}
  for path in (listed.stdout or ""):gmatch("([^%z]+)%z") do
    local diff, derr = rex.exec({
      "git",
      "--no-pager",
      "diff",
      "--color=always",
      "--no-index",
      "--",
      "/dev/null",
      path,
    }, { cwd = config.toplevel })
    if diff == nil then return nil, "could not diff untracked file: " .. tostring(derr) end
    if diff.code ~= 0 and diff.code ~= 1 then
      return nil, "could not diff untracked file " .. path .. ": " .. trim(diff.stderr)
    end
    table.insert(out, diff.stdout or "")
  end
  return table.concat(out), nil
end

local function capture_diff(config)
  local r, err = rex.exec(git_diff_argv(config), { cwd = config.toplevel })
  if r == nil then return nil, "could not run git: " .. tostring(err or "unknown error") end
  if r.code ~= 0 and r.code ~= 1 then
    return nil, "git diff failed (exit " .. tostring(r.code) .. "): " .. trim(r.stderr)
  end
  local raw = r.stdout or ""
  if config.untracked then
    local additions, untracked_err = capture_untracked(config)
    if additions == nil then return nil, untracked_err end
    raw = raw .. additions
  end
  local digest, hash_err = hash_text(config, raw)
  if digest == nil then return nil, hash_err end
  return { raw = raw, digest = digest }, nil
end

local function strip_ansi(line)
  return (line:gsub("\27%[[%d;]*m", ""))
end

local function plain_lines(lines)
  local out = {}
  for i, line in ipairs(lines or {}) do
    out[i] = strip_ansi(line)
  end
  return out
end

local function copy_lines(lines)
  local out = {}
  for i, line in ipairs(lines or {}) do
    out[i] = line
  end
  return out
end

-- ANSI is removed for parsing but retained in the rendered lines. A hunkless
-- file becomes one stop so binary, rename, and mode-only changes are visible.
local function parse_stops(diff)
  for raw_line in (diff .. "\n"):gmatch("(.-)\r?\n") do
    local line = strip_ansi(raw_line)
    if line:match("^diff %-%-cc ") or line:match("^diff %-%-combined ") or line:match("^@@@") then
      error("combined diffs (unresolved merges) are not supported: resolve the conflicts first", 0)
    end
  end

  local stops = {}
  local cur, cur_file = nil, nil
  local file_text, file_had_hunk = {}, false

  local function push_hunk()
    if cur ~= nil then
      table.insert(stops, cur)
      cur = nil
    end
  end

  local function file_stop()
    push_hunk()
    if not file_had_hunk and cur_file ~= nil then
      table.insert(stops, {
        file = cur_file,
        old_start = 0,
        old_count = 0,
        new_start = 0,
        new_count = 0,
        adds = 0,
        dels = 0,
        text = file_text,
        header = {},
      })
    end
    file_text, file_had_hunk, cur_file = {}, false, nil
  end

  local function parse_range(range_str)
    if range_str == nil or range_str == "" then return 0, 0 end
    local start_str, count_str = range_str:match("^(%-?%d+),(%d+)$")
    if count_str == nil then
      start_str = range_str:match("^(%-?%d+)$")
      count_str = "1"
    end
    return tonumber(start_str) or 0, tonumber(count_str) or 0
  end

  local function decode_path(raw)
    if raw == nil then return nil end
    if raw:sub(1, 1) == '"' and raw:sub(-1) == '"' then raw = raw:sub(2, -2) end
    raw = raw:gsub(
      "\\([0-7][0-7]?[0-7]?)",
      function(octal)
        return string.char(tonumber(octal, 8))
      end
    )
    local controls = { t = 9, n = 10, r = 13, a = 7, v = 11, b = 8, f = 12, e = 27 }
    raw = raw:gsub('\\([\\"\\t\\n\\r\\a\\v\\b\\f\\e])', function(ch)
      if ch == "\\" then return "\\" end
      if ch == '"' then return '"' end
      return string.char(controls[ch])
    end)
    return (raw:gsub("\\(.)", "%1"))
  end

  local function header_path(line)
    local new_side = line:match('^diff %-%-git%s+"a/.-"%s+"(b/.-)"$')
    if new_side ~= nil then return (new_side:match("^b/(.*)$") or new_side) end
    return line:match("^diff %-%-git%s+a/.-%s+b/(.+)$")
  end

  local function new_file_path(line)
    local quoted = line:match('^%+%+%+ "(b/.-)"')
    if quoted ~= nil then return (quoted:match("^b/(.*)$") or quoted) end
    local unquoted = line:match("^%+%+%+ b/(.+)$")
    if unquoted ~= nil then return (unquoted:gsub("\t.*$", "")) end
    return nil
  end

  local text = diff
  if not text:match("\n$") then text = text .. "\n" end
  for raw_line in text:gmatch("(.-)\r?\n") do
    local line = strip_ansi(raw_line)
    if line:match("^diff %-%-git ") then
      file_stop()
      file_text, file_had_hunk = { raw_line }, false
      local raw_path = header_path(line)
      cur_file = raw_path ~= nil and decode_path(raw_path) or "(unknown path)"
    elseif line:match("^@@") then
      push_hunk()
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
        text = { raw_line },
        header = copy_lines(file_text),
      }
      file_text, file_had_hunk = {}, true
    elseif cur ~= nil then
      table.insert(cur.text, raw_line)
      local c = line:sub(1, 1)
      if c == "+" then
        cur.adds = cur.adds + 1
      elseif c == "-" then
        cur.dels = cur.dels + 1
      end
    elseif cur_file ~= nil then
      -- The +++ header is unambiguous even when an unquoted path contains
      -- spaces or " b/". Prefer it over the necessarily ambiguous diff --git
      -- fallback. Hunkless renames/copies name their destinations explicitly.
      local new_path = new_file_path(line)
      if new_path ~= nil then cur_file = decode_path(new_path) end
      local renamed = line:match("^rename to (.+)$") or line:match("^copy to (.+)$")
      if renamed ~= nil then cur_file = decode_path(renamed) end
      table.insert(file_text, raw_line)
    end
  end
  file_stop()
  return stops
end

local function public_stops(stops)
  local out = {}
  for i, stop in ipairs(stops) do
    out[i] = {
      id = i,
      ref = "D" .. i,
      file = stop.file,
      old_start = stop.old_start,
      old_count = stop.old_count,
      new_start = stop.new_start,
      new_count = stop.new_count,
      adds = stop.adds,
      dels = stop.dels,
      text = table.concat(plain_lines(stop.text), "\n"),
    }
  end
  return out
end

local function safe_label(text)
  return (tostring(text or "(unknown path)"):gsub("%c", "?"))
end

local function render_snapshot(config, stops, generation, digest, error_text)
  local out = {
    string.format(
      "\27[1mReview R%d · %s · D<n> references use the latest generation · approval is snapshot-exact\27[0m\n",
      generation,
      digest:sub(1, 12)
    ),
  }
  if error_text ~= nil then
    table.insert(out, "\27[1;31mREVIEW ERROR · " .. safe_label(error_text) .. "\27[0m\n")
  end
  if #stops == 0 then
    table.insert(out, "No changes.\n")
    return table.concat(out)
  end

  local function append_stop(index, include_file_header)
    local stop = stops[index]
    if stop == nil then
      table.insert(out, string.format("D%d is not present in this generation.\n", index))
      return
    end
    if include_file_header and #(stop.header or {}) > 0 then
      table.insert(out, table.concat(stop.header, "\n") .. "\n")
    end
    table.insert(
      out,
      string.format(
        "\27[1;36m── D%d · %s · @@ -%d,%d +%d,%d @@ · +%d/-%d ──\27[0m\n",
        index,
        safe_label(stop.file),
        stop.old_start,
        stop.old_count,
        stop.new_start,
        stop.new_count,
        stop.adds,
        stop.dels
      )
    )
    table.insert(out, table.concat(stop.text, "\n") .. "\n")
  end

  local first, last = 1, #stops
  if config.stop ~= nil then
    first, last = config.stop, config.stop
  end
  for i = first, last do
    local include = #(stops[i].header or {}) > 0
    append_stop(i, include)
  end
  return table.concat(out)
end

local function terminal_size(block_id)
  if block_id == nil then return nil end
  local block = rex.block(block_id)
  if block == nil then return nil end
  return (block:size({}))
end

local function size_ratio(total_columns)
  local diff_columns = math.min(REVIEW_MIN_COLUMNS, total_columns - AGENT_MIN_COLUMNS)
  if diff_columns <= 0 then
    return nil, "pane is too narrow: need more than " .. AGENT_MIN_COLUMNS .. " columns"
  end
  return (total_columns - diff_columns) / total_columns, nil, diff_columns
end

local function clamp_review_width(config)
  local anchor = terminal_size(config.anchor_id)
  local review = terminal_size(config.review_id)
  if anchor == nil or review == nil then return false end
  local ratio, err, diff_columns = size_ratio(anchor.columns + review.columns)
  if ratio == nil then return false end
  if math.abs(review.columns - diff_columns) <= 1 then return true end
  local _, rerr = rex.session.resize_pane({
    before_block_id = config.anchor_id,
    after_block_id = config.review_id,
    direction = "horizontal",
    ratio = ratio,
  })
  if rerr ~= nil then
    rex.log("warn", "could not resize review: " .. rerr .. "; " .. tostring(err))
  end
  return false
end

local function scope_key(config)
  return scope_id(config):sub(1, 12)
end

local function digest_key(digest)
  return tostring(digest):sub(1, 12)
end

local function display_label(config, generation, digest, state)
  local text = config.label
    .. " · "
    .. scope_key(config)
    .. " · "
    .. view_name(config)
    .. " · R"
    .. generation
    .. " "
    .. digest_key(digest)
  if state then text = text .. " · " .. state end
  return text
end

local function set_review_label(block_id, label)
  if #label > MAX_REX_LABEL_BYTES then
    error("computed review label exceeds Rex's 128-byte limit; use a shorter label", 0)
  end
  local result, err = rex.session.set_block_label({ block_id = block_id, label = label })
  if result == nil then error("could not label review block: " .. tostring(err), 0) end
end

local function parse_display_label(text)
  local base, scope, view, generation, digest =
    tostring(text):match("^(.-) · ([0-9a-f]+) · (.-) · R(%d+) ([0-9a-f]+)")
  if base == nil or (view ~= "full" and not view:match("^D%d+$")) then return nil end
  return {
    base = base,
    scope = scope,
    view = view,
    generation = tonumber(generation),
    digest = digest,
    refresh_error = tostring(text):match(" · refresh error") ~= nil,
    render_error = tostring(text):match(" · render error") ~= nil,
    pending = tostring(text):match(" · rendering") ~= nil,
  }
end

local function find_review(label)
  local view, err = rex.session.view({})
  if view == nil then error("session.view failed: " .. tostring(err), 0) end
  local found
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      if layer.kind == "tiled" then
        for _, block in ipairs(layer.blocks or {}) do
          local info = parse_display_label(block.label)
          if info ~= nil and info.base == label then
            if found ~= nil then error("more than one review uses label " .. label, 0) end
            found = info
            found.block_id = block.block_id
          end
        end
      end
    end
  end
  return found
end

local function script_path()
  local source = debug.getinfo(1, "S").source
  local path = source:sub(1, 1) == "@" and source:sub(2) or source
  if path:sub(1, 1) == "/" then return path end
  local pwd = assert(rex.exec({ "pwd" }))
  return trim(pwd.stdout) .. "/" .. path
end

local function command_argv(config, mode)
  local argv = {
    "rex",
    "do",
    script_path(),
    "mode=" .. mode,
    "dir=" .. config.toplevel,
    "label=" .. config.label,
    "display_scope=" .. scope_id(config),
  }
  if config.staged then table.insert(argv, "staged=true") end
  if config.rev then table.insert(argv, "rev=" .. config.rev) end
  if config.stop then table.insert(argv, "stop=" .. config.stop) end
  if config.untracked then table.insert(argv, "untracked=true") end
  return argv
end

local function open_pager(config, generation, digest)
  local anchor_size = terminal_size(config.anchor_id)
  if anchor_size == nil then return nil, "could not read originating pane size" end
  local ratio, ratio_err = size_ratio(anchor_size.columns)
  if ratio == nil then return nil, ratio_err end

  local argv = command_argv(config, "render")
  table.insert(argv, "generation=" .. generation)
  table.insert(argv, "expected_digest=" .. digest)
  table.insert(argv, "anchor=" .. config.anchor_id)
  local layout = rex.layout.block({
    flavor = "com.superlogical.terminal.shell",
    options = {
      command = { "sh", "-c", sh_quote_all(argv) .. " | less -R" },
      cwd = config.toplevel,
    },
    label = config.label,
  })
  local created, err = rex.session.new_split({
    anchor_id = config.anchor_id,
    direction = "horizontal",
    side = "after",
    ratio = ratio,
    focus = false,
    layout = layout,
  })
  if created == nil then return nil, "session.new_split failed: " .. tostring(err) end
  local block_id = created.block_ids[1]
  -- A watcher is a background Rex client. Do not let its default 80x24 size
  -- own the visible pager; allow the attached app/client to supply dimensions.
  local _, disown_err = rex.session.disown_block({ block_ids = { block_id } })
  if disown_err ~= nil then
    rex.call("block.close", { block_id = block_id, session_id = rex.session_id })
    return nil, "session.disown_block failed: " .. disown_err
  end
  -- Keep manifest queries pointed at this review while mode=render waits for
  -- the applied terminal width and its own capture.
  set_review_label(block_id, display_label(config, generation, digest) .. " · rendering")
  return block_id, nil
end

local function validate_stop(stop)
  if stop == nil then return nil end
  local value = tonumber(stop)
  if value == nil or value ~= math.floor(value) or value < 1 then
    error("stop must be a positive whole number, got: " .. tostring(stop), 0)
  end
  return value
end

local mode = rex.args.mode or "diff"

if mode == "render" then
  local config = config_from_args()
  config.review_id = rex.block_id
  local generation = assert(tonumber(rex.args.generation), "render requires generation")
  local expected_digest = assert(rex.args.expected_digest, "render requires expected_digest")

  local function render_error(message)
    set_review_label(
      rex.block_id,
      display_label(config, generation, expected_digest, "render error")
    )
    io.write("Review error: " .. tostring(message) .. "\n")
  end

  -- Render is another short-lived Rex client and can own this terminal while
  -- it applies sizing. Release that claim too, not just the watcher's claim.
  rex.session.disown_block({ block_ids = { config.review_id } })

  -- less starts with no content until sizing is applied, so it cannot format
  -- the diff to an intermediate 50/50 split. Fail visibly rather than waiting
  -- forever if the origin closes or Rex cannot apply the layout.
  local attempts = 0
  while not clamp_review_width(config) do
    if terminal_size(config.anchor_id) == nil or terminal_size(config.review_id) == nil then
      render_error("review pane or originating pane closed before sizing completed")
      return
    end
    attempts = attempts + 1
    if attempts >= 100 then
      render_error("could not apply the target review width")
      return
    end
    rex.sleep(0.1)
  end
  local captured, capture_err = capture_diff(config)
  if captured == nil then
    render_error(capture_err)
    return
  end
  local ok, stops = pcall(parse_stops, captured.raw)
  if not ok then
    render_error(stops)
    return
  end
  set_review_label(rex.block_id, display_label(config, generation, captured.digest))
  if config.stop ~= nil and config.stop > #stops then
    io.write("D" .. config.stop .. " is not present in this generation.\n")
    return
  end
  io.write(render_snapshot(config, stops, generation, captured.digest))
  return
end

if mode == "watch" then
  local config = config_from_args()
  local review_id = assert(rex.args.block, "watch requires block")
  local pager_ids = { [review_id] = true }
  local expected_scope = scope_key(config)
  local expected_view = view_name(config)
  local render_retries = 0
  local stopping = false

  local function shutdown(close_pagers)
    if stopping then return end
    stopping = true
    if close_pagers then
      for _, block_id in pairs(pager_ids) do
        rex.call("block.close", { block_id = block_id, session_id = rex.session_id })
      end
    end
    rex.stop(0)
  end

  local function visible_review()
    local review = find_review(config.label)
    if
      review ~= nil
      and review.block_id == review_id
      and review.scope == expected_scope
      and review.view == expected_view
    then
      return review
    end
    return nil
  end

  local function cancelled()
    if terminal_size(config.anchor_id) == nil or visible_review() == nil then
      -- Close any replacement this watcher already created before noticing an
      -- external q/stop/replacement. Never leave a new pager without a watcher.
      shutdown(true)
      return true
    end
    return false
  end

  rex.on("block_closed", function(_, ev)
    if ev.block_id == review_id then shutdown(true) end
  end)
  rex.on("terminal.child_exited", function(ctx, ev)
    if pager_ids[ctx.block_id] and ev.exit_code == 0 then shutdown(true) end
  end)

  rex.every(1, function()
    if stopping then return end
    local visible = visible_review()
    if visible == nil or terminal_size(config.anchor_id) == nil then
      shutdown(true)
      return
    end

    local captured, capture_err = capture_diff(config)
    if captured == nil then
      if not visible.refresh_error then
        set_review_label(
          review_id,
          display_label(config, visible.generation, visible.digest, "refresh error")
        )
      end
      return
    end

    -- Capture and parsing can block while q or stop=N replaces the review.
    -- Recheck instance and scope before changing any layout.
    if cancelled() then return end
    visible = visible_review()
    if visible == nil then
      shutdown(true)
      return
    end
    if visible.pending then return end

    config.review_id = review_id
    if digest_key(captured.digest) == visible.digest and not visible.render_error then
      render_retries = 0
      if visible.refresh_error then
        set_review_label(review_id, display_label(config, visible.generation, visible.digest))
      end
      clamp_review_width(config)
      return
    end

    local ok = pcall(parse_stops, captured.raw)
    if not ok then
      if not visible.refresh_error then
        set_review_label(
          review_id,
          display_label(config, visible.generation, visible.digest, "refresh error")
        )
      end
      return
    end
    if cancelled() then return end

    if visible.render_error then
      render_retries = render_retries + 1
      if render_retries >= 4 then
        shutdown(false)
        return
      end
    else
      render_retries = 0
    end
    local next_generation = visible.generation + 1
    if visible.render_error and digest_key(captured.digest) == visible.digest then
      next_generation = visible.generation
    end

    rex.call("block.close", { block_id = review_id, session_id = rex.session_id })
    local new_id = open_pager(config, next_generation, captured.digest)
    if new_id == nil then
      shutdown(false)
      return
    end
    pager_ids[new_id] = true
    review_id = new_id
  end)
  return
end

if mode ~= "diff" and mode ~= "list" and mode ~= "approve" and mode ~= "verify" then
  error('mode must be "diff", "list", "approve", or "verify"', 0)
end

local config = config_from_args()
config.anchor_id = rex.block_id
config.stop = validate_stop(rex.args.stop)
local review = find_review(config.label)
local requested_scope = scope_id(config)
local requested_view = view_name(config)
local same_scope = review ~= nil and review.scope == scope_key(config)

local captured, capture_err = capture_diff(config)
if captured == nil then error(capture_err, 0) end
local ok, stops = pcall(parse_stops, captured.raw)
if not ok then error(tostring(stops), 0) end

local function manifest(generation, digest)
  return {
    dir = config.toplevel,
    rev = config.rev,
    staged = config.staged,
    untracked = config.untracked,
    scope = requested_scope,
    view = view_name(config),
    generation = generation,
    digest = digest,
    total = #stops,
    stops = public_stops(stops),
  }
end

local function projected_generation()
  if review == nil then return 0 end
  if review.digest ~= digest_key(captured.digest) then return review.generation + 1 end
  return review.generation
end

if mode == "list" then
  if review ~= nil and not same_scope then
    error("active review uses a different Git scope; use another label or reopen diff mode", 0)
  end
  local result = manifest(projected_generation(), captured.digest)
  if review ~= nil then
    result.block_id = review.block_id
    result.instance = review.block_id
    result.scope = requested_scope
    result.view = review.view
  end
  return result
end

if mode == "approve" or mode == "verify" then
  if review == nil or not same_scope then
    error("no displayed review exists for this Git scope", 0)
  end
  if review.view ~= "full" then
    error("final approval requires the complete diff; reopen without stop", 0)
  end
  if #stops == 0 then error("no changes are available to approve", 0) end
  if review.refresh_error or review.render_error then
    error("the last refresh failed; wait for a clean generation", 0)
  end
  if review.pending then
    error("the review is still rendering; wait for its visible generation", 0)
  end
  if review.digest ~= digest_key(captured.digest) then
    error("the current diff differs from the displayed snapshot; review it again", 0)
  end
  if mode == "verify" then
    local generation = tonumber(rex.args.generation)
    if
      generation == nil
      or rex.args.digest == nil
      or rex.args.instance == nil
      or rex.args.scope == nil
    then
      error("verify requires all values returned by approve", 0)
    end
    if
      generation ~= review.generation
      or rex.args.digest ~= captured.digest
      or rex.args.instance ~= review.block_id
      or rex.args.scope ~= requested_scope
    then
      error("approval is stale or belongs to another review instance or scope", 0)
    end
  end
  return {
    approved = true,
    instance = review.block_id,
    scope = requested_scope,
    generation = review.generation,
    digest = captured.digest,
  }
end

-- Only an exact scope+view match is reusable. In particular, reopening a
-- stopped view without stop restores the full diff instead of doing nothing.
if same_scope and review.view == requested_view then
  local result = manifest(projected_generation(), captured.digest)
  result.block_id = review.block_id
  result.instance = review.block_id
  result.scope = requested_scope
  result.view = review.view
  result.anchor_id = config.anchor_id
  result.reused = true
  return result
end
if config.stop ~= nil and config.stop > #stops then
  error("stop " .. tostring(config.stop) .. " out of range (1.." .. #stops .. ")", 0)
end
if config.anchor_id == nil then error("review requires the originating Rex block", 0) end

-- A changed scope or view starts a new review instance. Unique block IDs,
-- rather than the generation alone, invalidate all previous approval tokens.
if review ~= nil then
  rex.call("block.close", { block_id = review.block_id, session_id = rex.session_id })
end
local next_generation = review ~= nil and review.generation + 1 or 1
local review_id, open_err = open_pager(config, next_generation, captured.digest)
if review_id == nil then error(open_err, 0) end

local watch_argv = command_argv(config, "watch")
table.insert(watch_argv, "anchor=" .. config.anchor_id)
table.insert(watch_argv, "block=" .. review_id)
local watcher, watch_err =
  rex.exec.start(watch_argv, { detach = true, stdout = false, stderr = false })
if watcher == nil then
  rex.call("block.close", { block_id = review_id, session_id = rex.session_id })
  error("could not start live review: " .. tostring(watch_err), 0)
end

local result = manifest(next_generation, captured.digest)
result.block_id = review_id
result.instance = review_id
result.anchor_id = config.anchor_id
result.reused = false
return result
