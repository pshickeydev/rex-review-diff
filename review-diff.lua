-- review-diff.lua — live, addressable Git diffs beside the originating block.
-- No files, directories, or persistent state outside this process are created
-- by the less viewer. The optional revdiff backend opens a floating review
-- pane and creates one short-lived private temp dir that is removed after
-- the review.
--
--   rex do review-diff.lua [dir=DIR] [staged=true] [rev=REV] [label=LABEL]
--   rex do review-diff.lua stop=3                 -- replace the view with D3
--   rex do review-diff.lua mode=list --json       -- latest manifest
--
-- render runs inside the pager pipeline. watch runs as a detached local rex do
-- process and keeps its live generation state in memory until less closes.
--
-- Backend selection: when revdiff is on PATH it opens a floating review pane
-- and captures annotations to the manifest; otherwise the less viewer stays. Override with REX_REVIEW_DIFF_REVDIFF=0 (always less) or =1 (force
-- revdiff, error if missing).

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

local function strip_ansi(line)
  return (line:gsub("\27%[[%d;]*m", ""))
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
  local plain_capture = {}
  for line in (raw .. "\n"):gmatch("(.-)\r?\n") do
    table.insert(plain_capture, strip_ansi(line))
  end
  -- Strip ANSI once; the less viewer renders with color, revdiff gets a
  -- plain unified diff. Keep the raw bytes for the digest.
  return { raw = raw, plain = table.concat(plain_capture, "\n"), digest = digest }, nil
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
      "\27[1mReview R%d · %s · D<n> references use the latest generation · live updates\27[0m\n",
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

-- ---------------------------------------------------------------------------
-- Optional revdiff backend
--
-- revdiff is an optional, detected viewer. When present it opens a floating
-- review pane and captures annotations through a private temp file; the less
-- viewer remains the default and the hunk-focused path.
-- ---------------------------------------------------------------------------

local REVDIFF_ENV_SCRUB = {
  "REVDIFF_STAGED",
  "REVDIFF_UNTRACKED",
  "REVDIFF_TREE_WIDTH",
  "REVDIFF_TAB_WIDTH",
  "REVDIFF_NO_COLORS",
  "REVDIFF_NO_STATUS_BAR",
  "REVDIFF_NO_CONFIRM_DISCARD",
  "REVDIFF_NO_CONFIRM_RELOAD",
  "REVDIFF_NO_MOUSE",
  "REVDIFF_NO_TREE",
  "REVDIFF_WRAP",
  "REVDIFF_WRAP_HANG",
  "REVDIFF_WRAP_INDENT",
  "REVDIFF_PAGE_OVERLAP",
  "REVDIFF_COLLAPSED",
  "REVDIFF_COMPACT",
  "REVDIFF_COMPACT_CONTEXT",
  "REVDIFF_CROSS_FILE_HUNKS",
  "REVDIFF_CROSS_FILE_MOTION",
  "REVDIFF_STOP_AT_ANNOTATIONS",
  "REVDIFF_START_AT_CHANGE",
  "REVDIFF_LINE_NUMBERS",
  "REVDIFF_BLAME",
  "REVDIFF_WORD_DIFF",
  "REVDIFF_FILTER_UNREVIEWED",
  "REVDIFF_ANNOTATION_MARKER",
  "REVDIFF_EXIT_CODE_ON_ANNOTATIONS",
  "REVDIFF_VIM_MOTION",
  "REVDIFF_CHROMA_STYLE",
  "REVDIFF_EXCLUDE",
  "REVDIFF_INCLUDE",
  "REVDIFF_HISTORY_DIR",
  "REVDIFF_OUTPUT",
  "REVDIFF_POST_FLUSH_COMMAND",
  "REVDIFF_KEYS",
  "REVDIFF_THEME",
  "REVDIFF_AUTO_THEME_DARK",
  "REVDIFF_AUTO_THEME_LIGHT",
  "REVDIFF_COLOR_ACCENT",
  "REVDIFF_COLOR_ADD_BG",
  "REVDIFF_COLOR_ADD_FG",
  "REVDIFF_COLOR_ANNOTATION",
  "REVDIFF_COLOR_BORDER",
  "REVDIFF_COLOR_CURSOR_BG",
  "REVDIFF_COLOR_CURSOR_FG",
  "REVDIFF_COLOR_DIFF_BG",
  "REVDIFF_COLOR_MODIFY_BG",
  "REVDIFF_COLOR_MODIFY_FG",
  "REVDIFF_COLOR_MUTED",
  "REVDIFF_COLOR_NORMAL",
  "REVDIFF_COLOR_REMOVE_BG",
  "REVDIFF_COLOR_REMOVE_FG",
  "REVDIFF_COLOR_SEARCH_BG",
  "REVDIFF_COLOR_SEARCH_FG",
  "REVDIFF_COLOR_SELECTED_BG",
  "REVDIFF_COLOR_SELECTED_FG",
  "REVDIFF_COLOR_STATUS_BG",
  "REVDIFF_COLOR_STATUS_FG",
  "REVDIFF_COLOR_TREE_BG",
  "REVDIFF_COLOR_WORD_ADD_BG",
  "REVDIFF_COLOR_WORD_REMOVE_BG",
  "REVDIFF_CONFIG",
  "REVDIFF_DESCRIPTION",
  "REVDIFF_DESCRIPTION_FILE",
}

local function revdiff_env_override()
  local v = tostring(os.getenv("REX_REVIEW_DIFF_REVDIFF") or "auto"):lower()
  if v == "" or v == "auto" then return "auto" end
  if v == "0" or v == "false" or v == "no" or v == "off" then return "off" end
  if v == "1" or v == "true" or v == "yes" or v == "on" then return "on" end
  return "auto"
end

local function revdiff_probe()
  local r, err = rex.exec({ "sh", "-c", "command -v revdiff" })
  if r == nil then return nil end
  if not r.ok or trim(r.stdout) == "" then return nil end
  local bin = trim(r.stdout)
  -- Resolve to an absolute path so the terminal block's sh -c finds it even if
  -- the block's PATH differs from the probe's.
  if bin:sub(1, 1) ~= "/" then
    local r2 = rex.exec({ "sh", "-c", "command -v " .. shell_quote(bin) })
    if r2 ~= nil and r2.ok and trim(r2.stdout) ~= "" then
      bin = trim(r2.stdout)
    end
    if bin:sub(1, 1) ~= "/" then
      local r3 = rex.exec({ "sh", "-c", "pwd" })
      if r3 ~= nil and r3.ok then bin = trim(r3.stdout) .. "/" .. bin end
    end
  end
  return bin
end

local function select_backend(stops_count, bin)
  local override = revdiff_env_override()
  if override == "off" then return "less" end
  if bin == nil then
    if override == "on" then return nil, "revdiff not found" end
    return "less"
  end
  if stops_count == 0 then return "less" end
  return "revdiff"
end

local function block_exists(block_id)
  local view = rex.session.view({})
  if view == nil then return true end -- conservative: treat RPC failure as alive
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == block_id then return true end
      end
    end
  end
  return false
end

local function window_of_block(block_id)
  local view = rex.session.view({})
  if view == nil then return nil end
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == block_id then return window.window_id end
      end
    end
  end
  return nil
end

local function tmp_dir()
  -- hb holds the parent's latest heartbeat epoch (rewritten each poll loop);
  -- a detached cleanup helper reaps the dir when it goes stale (the parent was
  -- cancelled or killed). Date math is `date +%s`/`cat` only: POSIX, no GNU
  -- stat. The marker gates what the helper may delete: no marker, no removal.
  local r, err = rex.exec({
    "sh",
    "-c",
    'umask 077 && d=$(mktemp -d) && date +%s > "$d/hb" && '
      .. 'touch "$d/.rex-review-diff-cleanup" && printf "%s" "$d"',
  })
  if r == nil or not r.ok then
    return nil, "could not create temp dir: " .. tostring(err or (r and r.stderr))
  end
  return trim(r.stdout), nil
end

local function tmp_cleanup(dir)
  if dir == nil then return end
  rex.exec({ "sh", "-c", "rm -rf " .. shell_quote(dir) })
end

local function write_spool(dir, plain)
  local r, err = rex.exec(
    { "sh", "-c", "umask 077 && cat > " .. shell_quote(dir .. "/spool.diff") },
    { stdin = plain }
  )
  if r == nil or not r.ok then
    return nil, "could not write spool: " .. tostring(err or (r and r.stderr))
  end
  return true, nil
end

local function read_file_text(path, tolerate_missing)
  if tolerate_missing then
    local r, err = rex.exec({ "sh", "-c", "cat " .. shell_quote(path) .. " 2>/dev/null || true" })
    if r == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
    return r.stdout or "", nil
  end
  local r, err = rex.exec({ "sh", "-c", "cat " .. shell_quote(path) })
  if r == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
  if not r.ok or (r.stdout == nil and r.stderr ~= nil and trim(r.stderr) ~= "") then
    return nil, "could not read " .. path .. ": " .. trim(r.stderr or "")
  end
  return r.stdout or "", nil
end

local function touch_empty_ini(dir)
  local r = rex.exec({ "sh", "-c", "echo '' > " .. shell_quote(dir .. "/empty.ini") })
  return r ~= nil and r.ok
end

local function scrub_env_prefix()
  local args = {}
  for _, name in ipairs(REVDIFF_ENV_SCRUB) do
    args[#args + 1] = "-u " .. name
  end
  return "env " .. table.concat(args, " ")
end

local function revdiff_block_command(dir, bin)
  local spool = dir .. "/spool.diff"
  local rc = dir .. "/rc"
  local ann = dir .. "/annotations.md"
  local errlog = dir .. "/err.log"
  local ini = dir .. "/empty.ini"
  local hist = dir .. "/history"
  local scrub = scrub_env_prefix()
  return table.concat({
    scrub,
    "env REVDIFF_EXIT_CODE_ON_ANNOTATIONS=true",
    shell_quote(bin) .. " --stdin --stdin-name=review.diff",
    "--config=" .. shell_quote(ini),
    "--history-dir=" .. shell_quote(hist),
    "--output=" .. shell_quote(ann),
    "-- < " .. shell_quote(spool),
    "2>" .. shell_quote(errlog),
  }, " ") .. "; rc=$?; printf '%s' \"$rc\" > " .. shell_quote(rc)
end

local start_cleanup_helper -- assigned below script_path/command_argv are defined

local function open_revdiff_review(config, stops, digest, bin, generation)
  if config.anchor_id == nil then error("review requires the originating Rex block", 0) end

  local plain = config.plain or ""

  local dir, dir_err = tmp_dir()
  if dir == nil then error(dir_err, 0) end

  local ok_write, spool_err = write_spool(dir, plain)
  if not ok_write then
    tmp_cleanup(dir)
    error(spool_err, 0)
  end

  if not touch_empty_ini(dir) then
    tmp_cleanup(dir)
    error("could not create empty config for revdiff", 0)
  end

  local inner = revdiff_block_command(dir, bin)
  local layout = rex.layout.block({
    flavor = "com.superlogical.terminal.shell",
    options = {
      command = { "sh", "-c", inner },
      cwd = config.toplevel,
    },
    label = config.label,
  })

  -- Floating pane above the caller's window: revdiff keeps keyboard focus
  -- while the surrounding layout stays visible behind it. Closing the block
  -- (quit or helper) closes the layer with it.
  local created, err = rex.session.new_layer({
    window_id = window_of_block(config.anchor_id),
    bounds = { x = 0.08, y = 0.06, w = 0.84, h = 0.88 },
    focus = true,
    layout = layout,
  })
  if created == nil then
    tmp_cleanup(dir)
    error("session.new_layer failed: " .. tostring(err), 0)
  end
  local review_id = created.block_ids and created.block_ids[1]
  if review_id == nil then
    tmp_cleanup(dir)
    error("session.new_layer returned no block", 0)
  end

  -- Best effort: a cancelled parent strands the floating block and temp dir;
  -- the helper reaps both when the heartbeat goes stale.
  start_cleanup_helper(dir, review_id)

  -- A label RPC failure after the split exists must not strand the temp dir
  -- or the running block; close and clean up, then rethrow the original.
  local ok_label, label_err =
    pcall(set_review_label, review_id, display_label(config, generation, digest) .. " · revdiff")
  if not ok_label then
    rex.call("block.close", { block_id = review_id, session_id = rex.session_id })
    tmp_cleanup(dir)
    error(label_err, 0)
  end

  -- A revdiff that exits before rex.wait registers emits block_closed too
  -- early to catch, so never sit in one long wait: poll with short waits and
  -- treat the review as closed when the event arrives, the block is gone, or
  -- the rc sentinel has content. The 3600s budget is enforced by elapsed
  -- time; worst-case event loss costs one poll interval (~5s), not an hour.
  local deadline = os.time() + 3600
  local closed = not block_exists(review_id)
  while not closed do
    rex.exec({ "sh", "-c", "date +%s > " .. shell_quote(dir .. "/hb") })
    if rex.wait("block_closed", { block_id = review_id }, 5) ~= nil then
      closed = true
    elseif not block_exists(review_id) then
      closed = true
    else
      local rc_probe = read_file_text(dir .. "/rc", true)
      if rc_probe ~= nil and trim(rc_probe) ~= "" then closed = true end
    end
    if not closed and os.time() >= deadline then
      rex.call("block.close", { block_id = review_id, session_id = rex.session_id })
      tmp_cleanup(dir)
      error("revdiff review did not complete in 1 hour", 0)
    end
  end

  local rc_text = read_file_text(dir .. "/rc", true) or ""
  if trim(rc_text) == "" then
    tmp_cleanup(dir)
    error("revdiff review was closed or replaced before it completed; reopen it to review", 0)
  end
  local rc = tonumber(trim(rc_text))
  if rc == nil then
    tmp_cleanup(dir)
    error("revdiff wrote a non-numeric exit code: " .. trim(rc_text), 0)
  end

  local annotations = read_file_text(dir .. "/annotations.md", true) or ""
  local errlog = read_file_text(dir .. "/err.log", true) or ""

  tmp_cleanup(dir)

  local annotated = trim(annotations) ~= ""
  if rc ~= 0 and rc ~= 10 then
    local detail = trim(errlog)
    error(
      "revdiff exited with code " .. tostring(rc) .. (detail ~= "" and (": " .. detail) or ""),
      0
    )
  end

  return {
    backend = "revdiff",
    annotated = annotated,
    annotations = annotations,
    exit_code = rc,
    block_id = review_id,
  }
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
    is_revdiff = tostring(text):match(" · revdiff") ~= nil,
  }
end

local function find_review(label)
  local view, err = rex.session.view({})
  if view == nil then error("session.view failed: " .. tostring(err), 0) end
  local found
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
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

start_cleanup_helper = function(dir, block_id)
  local argv = { "rex", "do", script_path(), "mode=cleanup", "tmpdir=" .. dir }
  if block_id ~= nil then table.insert(argv, "block=" .. block_id) end
  local started, err = rex.exec.start(argv, { detach = true, stdout = false, stderr = false })
  if started == nil then
    rex.log("warn", "could not start cleanup helper: " .. tostring(err))
  end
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

if mode == "cleanup" then
  local tmpdir = tostring(rex.args.tmpdir or "")
  if tmpdir:sub(1, 1) ~= "/" then error("cleanup requires an absolute tmpdir", 0) end
  -- Only ever remove a directory carrying our marker: a stray
  -- `rex do ... mode=cleanup tmpdir=/somewhere` must never touch user data.
  local marker = tmpdir .. "/.rex-review-diff-cleanup"
  local present = rex.exec({ "sh", "-c", "test -f " .. shell_quote(marker) })
  if present == nil or not present.ok then return end
  local watch_block = rex.args.block
  local stale_seconds = 20
  local helper_deadline = os.time() + 7200
  while true do
    rex.sleep(3)
    local aged = rex.exec({
      "sh",
      "-c",
      table.concat({
        "now=$(date +%s)",
        "if [ ! -d " .. shell_quote(tmpdir) .. " ]; then echo gone",
        "elif hb=$(cat " .. shell_quote(tmpdir .. "/hb") .. " 2>/dev/null); then",
        -- A full epoch always exceeds 1e9; anything else is a torn read of a
        -- partial write -> young, re-check next poll.
        'if [ -n "$hb" ] && [ "$hb" -gt 1000000000 ] 2>/dev/null; then',
        "if [ $((now - hb)) -gt " .. stale_seconds .. " ]; then echo stale; else echo young; fi",
        "else echo young",
        "fi",
        "else echo stale",
        "fi",
      }, "\n"), -- newline-joined: one element per shell statement line
    })
    if aged == nil or not aged.ok then
      rex.log(
        "warn",
        "cleanup probe failed for "
          .. tmpdir
          .. ": "
          .. tostring((aged and aged.stderr) or "exec error")
      )
    end
    local verdict = aged ~= nil and trim(aged.stdout) or ""
    if verdict == "gone" then return end -- parent completed and cleaned up
    if verdict == "stale" then
      if watch_block ~= nil then
        pcall(rex.call, "block.close", { block_id = watch_block, session_id = rex.session_id })
      end
      rex.exec({
        "sh",
        "-c",
        "test -f " .. shell_quote(marker) .. " && rm -rf -- " .. shell_quote(tmpdir),
      })
      return
    end
    if os.time() >= helper_deadline then return end
  end
end

if mode ~= "diff" and mode ~= "list" then
  error('mode must be "diff" or "list"', 0)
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
config.plain = captured.plain
local ok, stops = pcall(parse_stops, captured.raw)
if not ok then error(tostring(stops), 0) end

local revdiff_bin = revdiff_probe()
local installed = revdiff_bin ~= nil

local backend, backend_why = select_backend(#stops, revdiff_bin)
if backend == nil then error(backend_why, 0) end

-- stop=N is only rejected in diff mode; mode=list stays a pure manifest.
if mode ~= "list" and backend == "revdiff" and config.stop ~= nil then
  error(
    "stop=N is not supported with the revdiff backend; reopen in less mode (set REX_REVIEW_DIFF_REVDIFF=0)",
    0
  )
end

local function manifest(generation, digest)
  return {
    dir = config.toplevel,
    rev = config.rev,
    staged = config.staged,
    untracked = config.untracked,
    view = view_name(config),
    generation = generation,
    digest = digest,
    total = #stops,
    stops = public_stops(stops),
    backend = backend,
    revdiff_available = installed,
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
    result.view = review.view
  end
  return result
end

-- Only an exact scope+view match is reusable. In particular, reopening a
-- stopped view without stop restores the full diff instead of doing nothing.
-- Reuse is only valid when both the live review and the selected backend are
-- the less pager for the same scope+view: the watcher guarantees a less pager
-- tracks the newest capture. A revdiff review is a blocking single-shot
-- session with no live refresh and possibly unsaved annotations, so it can
-- never be "reused"; a revdiff request always takes the blocking open path,
-- replacing a stale review if one exists.
local existing_is_revdiff = review ~= nil and review.is_revdiff == true
if
  same_scope
  and review.view == requested_view
  and not existing_is_revdiff
  and backend == "less"
then
  local result = manifest(projected_generation(), captured.digest)
  result.block_id = review.block_id
  result.view = review.view
  result.anchor_id = config.anchor_id
  result.reused = true
  return result
end
if config.stop ~= nil and config.stop > #stops then
  error("stop " .. tostring(config.stop) .. " out of range (1.." .. #stops .. ")", 0)
end
if config.anchor_id == nil then error("review requires the originating Rex block", 0) end

-- A changed scope or view requires a new pager and watcher.
if review ~= nil then
  rex.call("block.close", { block_id = review.block_id, session_id = rex.session_id })
end
local next_generation = review ~= nil and review.generation + 1 or 1

if backend == "revdiff" then
  local opened = open_revdiff_review(config, stops, captured.digest, revdiff_bin, next_generation)
  local revdiff_result = manifest(next_generation, captured.digest)
  revdiff_result.block_id = opened.block_id
  revdiff_result.anchor_id = config.anchor_id
  revdiff_result.reused = false
  revdiff_result.annotated = opened.annotated
  revdiff_result.annotations = opened.annotations
  revdiff_result.exit_code = opened.exit_code
  return revdiff_result
end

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
result.anchor_id = config.anchor_id
result.reused = false
return result
