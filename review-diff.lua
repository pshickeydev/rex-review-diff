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
-- User labels are capped so the computed Rex block label (label + scope + view
-- + generation + digest + optional state suffix) always fits MAX_REX_LABEL_BYTES.
-- Worst-case suffix is ~45 bytes, leaving headroom under the 128-byte limit.
local MAX_LABEL_BYTES = 48
local MAX_REX_LABEL_BYTES = 128

local function shell_quote(s)
  -- POSIX-safe: close quote, escaped quote, reopen quote: '\''
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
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
  label = tostring(label)
  if #label > MAX_LABEL_BYTES then
    error("label must be at most " .. MAX_LABEL_BYTES .. " UTF-8 bytes", 0)
  end
  return {
    toplevel = resolve_toplevel(tostring(rex.args.dir or ".")),
    rev = rex.args.rev ~= nil and tostring(rex.args.rev) or nil,
    staged = rex.args.staged == true,
    label = label,
    anchor_id = rex.args.anchor,
    review_id = rex.args.block,
    -- stop is validated and converted in the caller (validate_stop); keep the
    -- raw value here so numeric-looking arguments are not coerced prematurely.
    stop = rex.args.stop,
    untracked = rex.args.untracked == true,
    display_scope = rex.args.display_scope ~= nil and tostring(rex.args.display_scope) or nil,
  }
end

local function git_diff_argv(config)
  -- Neutralize user git config that would change or replace diff output:
  -- external drivers, custom prefixes, and color-moved reordering.
  local argv = {
    "git",
    "--no-pager",
    "diff",
    "--no-ext-diff",
    "--src-prefix=a/",
    "--dst-prefix=b/",
    "--color=always",
  }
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

-- `git diff --no-index` only accepts exactly two paths (unless both are
-- directories), so batching is impossible; one process per untracked file is
-- the only temp-state-free form.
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
      "--no-ext-diff",
      "--src-prefix=a/",
      "--dst-prefix=b/",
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
    -- Keep sections on separate lines even when git output does not end in a
    -- newline, so the appended /dev/null patches never glue onto prior output.
    if raw ~= "" and raw:sub(-1) ~= "\n" then raw = raw .. "\n" end
    raw = raw .. additions
  end
  local digest, hash_err = hash_text(config, raw)
  if digest == nil then return nil, hash_err end
  -- Plain text is built lazily by the revdiff backend (the only consumer);
  -- stripping ANSI from every line on each 1s watcher poll was wasted work.
  return { raw = raw, digest = digest }, nil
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
-- One pass handles combined-diff detection, file stops, hunks, and headers;
-- a separate detection pass previously scanned every line twice.
local function parse_stops(diff)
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

  -- Git C-quotes paths with special characters: whole path wrapped in "..."
  -- with \NNN octal and \t \n \r \a \v \b \f \e \" \\ escapes. Unquoted paths
  -- must be returned verbatim; running escape handling over them corrupted
  -- literal backslashes ("a\\b" became "ab").
  local function decode_path(raw, strip_prefix)
    if raw == nil then return nil end
    -- Detect quoting and strip surrounding quotes; only decode escapes if quoted
    local was_quoted = raw:sub(1, 1) == '"' and raw:sub(-1) == '"'
    if was_quoted then
      raw = raw:sub(2, -2)
    end
    -- Strip a/ or b/ prefix (diff --git, ---, +++ carry this prefix; rename/copy do not)
    if strip_prefix == nil then strip_prefix = true end
    if strip_prefix then
      raw = raw:match("^[ab]/(.*)$") or raw
    end
    -- If not quoted, return verbatim (no escape decoding)
    if not was_quoted then
      return raw
    end
    -- Decode escapes (only for quoted paths)
    local controls = { t = 9, n = 10, r = 13, a = 7, v = 11, b = 8, f = 12, e = 27 }
    local out = {}
    local i = 1
    while i <= #raw do
      local b = raw:sub(i, i)
      if b == "\\" and i < #raw then
        local c = raw:sub(i + 1, i + 1)
        if controls[c] ~= nil then
          out[#out + 1] = string.char(controls[c])
          i = i + 2
        elseif c >= "0" and c <= "7" then
          local oct = raw:match("^(%d%d?%d?)", i + 1)
          if oct ~= nil and #oct <= 3 then
            out[#out + 1] = string.char(tonumber(oct, 8))
            i = i + 1 + #oct
          else
            out[#out + 1] = c
            i = i + 2
          end
        else
          out[#out + 1] = c
          i = i + 2
        end
      else
        out[#out + 1] = b
        i = i + 1
      end
    end
    return table.concat(out)
  end

  local function header_path(line)
    -- Capture with quotes so decode_path can detect and unescape quoted paths
    local new_side = line:match('^diff %-%-git%s+"a/.-"%s+("b/.-")$')
    if new_side ~= nil then return new_side end
    -- Unquoted: capture the b/ prefix so decode_path strips it once
    return line:match("^diff %-%-git%s+a/.-%s+(b/.+)$")
  end

  -- The +++ header is authoritative for the new-side path. /dev/null means a
  -- deletion; the old side of the --- header then names the deleted file.
  local function new_file_path(line)
    -- Capture with quotes and anchor with $ to avoid truncation at escaped quotes
    local quoted = line:match('^%+%+%+ ("b/.-")$')
    if quoted ~= nil then return quoted end
    local unquoted = line:match("^%+%+%+ b/(.+)$")
    if unquoted ~= nil then return "b/" .. (unquoted:gsub("\t.*$", "")) end
    return nil
  end

  local function old_file_path(line)
    -- Capture with quotes and anchor with $ to avoid truncation at escaped quotes
    local quoted = line:match('^%-%-%- ("a/.-")$')
    if quoted ~= nil then return quoted end
    local unquoted = line:match("^%-%-%- a/(.+)$")
    if unquoted ~= nil then return "a/" .. (unquoted:gsub("\t.*$", "")) end
    return nil
  end

  local text = diff
  if not text:match("\n$") then text = text .. "\n" end
  for raw_line in text:gmatch("(.-)\r?\n") do
    local line = strip_ansi(raw_line)
    if line:match("^diff %-%-cc ") or line:match("^diff %-%-combined ") or line:match("^@@@") then
      error("combined diffs (unresolved merges) are not supported: resolve the conflicts first", 0)
    elseif line:match("^diff %-%-git ") then
      file_stop()
      file_text, file_had_hunk = { raw_line }, false
      local raw_path = header_path(line)
      cur_file = raw_path ~= nil and decode_path(raw_path) or "(unknown path)"
    elseif line:match("^@@") then
      push_hunk()
      local old_range, new_range = line:match("^@@%s+%-([^%s]+)%s+%+([^%s]+)")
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
      -- For deletions (+++ /dev/null), record the --- old-side path now so
      -- we have it when we see +++ /dev/null on the next line.
      if line:match("^%-%-%- ") then
        local old_candidate = old_file_path(line)
        if old_candidate ~= nil then
          -- Stash for use when we see the corresponding +++ line
          file_text.stashed_old_path = decode_path(old_candidate)
        end
      end
      -- Prefer the unambiguous +++ header over the diff --git fallback.
      -- Hunkless renames/copies name their destinations explicitly.
      if line:match("^%+%+%+ /dev/null") then
        -- Deletion: use the stashed --- path if available
        if file_text.stashed_old_path ~= nil then
          cur_file = file_text.stashed_old_path
        end
      else
        local new_path = new_file_path(line)
        if new_path ~= nil then cur_file = decode_path(new_path) end
      end
      local renamed = line:match("^rename to (.+)$") or line:match("^copy to (.+)$")
      if renamed ~= nil then cur_file = decode_path(renamed, false) end
      table.insert(file_text, raw_line)
    end
  end
  file_stop()
  return stops
end

-- (set_render_final_label moved below set_review_label definition to avoid forward reference)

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

local function build_plain(capture)
  local out = {}
  for line in (capture.raw .. "\n"):gmatch("(.-)\r?\n") do
    out[#out + 1] = strip_ansi(line)
  end
  return table.concat(out, "\n")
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
    -- append_stop handles out-of-range stops; reading stops[i].header here
    -- would crash on a nil stop before the guard ever ran.
    local stop = stops[i]
    local include = stop ~= nil and #(stop.header or {}) > 0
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
    rex.log("warn", "could not resize review: " .. tostring(rerr))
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

-- Render mode edge case: when stop > #stops, set the final label before returning
-- so the watcher doesn't stall on visible.pending.
local function set_render_final_label(config, generation, digest)
  pcall(set_review_label, rex.block_id, display_label(config, generation, digest))
end

-- ---------------------------------------------------------------------------
-- Optional revdiff backend
--
-- revdiff is an optional, detected viewer. When present it opens a floating
-- review pane and captures annotations through a private temp file; with no
-- changes the less viewer prints "No changes.", and with an operator override
-- it is always skipped.
-- ---------------------------------------------------------------------------

local function revdiff_env_override()
  local v = tostring(os.getenv("REX_REVIEW_DIFF_REVDIFF") or "auto"):lower()
  v = (v:gsub("^%s*(.-)%s*$", "%1"))
  if v == "" or v == "auto" then return "auto" end
  if v == "0" or v == "false" or v == "no" or v == "off" then return "off" end
  if v == "1" or v == "true" or v == "yes" or v == "on" then return "on" end
  error("invalid REX_REVIEW_DIFF_REVDIFF value: " .. v, 0)
end

-- Probe once for an absolute, executable path. A shell function or alias is
-- not a usable binary: requiring [ -x ] rejects it instead of fabricating a
-- bogus path by prefixing pwd.
local function revdiff_probe()
  local r = rex.exec({
    "sh",
    "-c",
    'p=$(command -v revdiff 2>/dev/null); [ -n "$p" ] && [ -x "$p" ] && printf "%s" "$p"',
  })
  if r == nil or not r.ok then return nil end
  local bin = trim(r.stdout)
  if bin == "" or bin:sub(1, 1) ~= "/" then return nil end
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
  -- Truncation only: a genuinely empty file, not echo's newline byte.
  local r = rex.exec({ "sh", "-c", ": > " .. shell_quote(dir .. "/empty.ini") })
  return r ~= nil and r.ok
end

-- One `env` process: unset every REVDIFF_* variable the shell environment
-- carries (a maintained allowlist would silently drift as revdiff adds
-- variables) and set the one variable the review needs.
local function revdiff_block_command(dir, bin)
  local spool = dir .. "/spool.diff"
  local rc = dir .. "/rc"
  local ann = dir .. "/annotations.md"
  local errlog = dir .. "/err.log"
  local ini = dir .. "/empty.ini"
  local hist = dir .. "/history"
  local cmd = table.concat({
    -- POSIX-safe dynamic scrub: enumerate current REVDIFF_* names and unset
    -- each via one env -u invocation. No GNU extensions, no eval.
    -- Unquoted $(...) is intentional: word splitting is required so each
    -- "-u NAME" becomes a separate argument.
    "env $(for v in $(env | sed -n 's/^\\(REVDIFF_[^=][^=]*\\)=.*/\\1/p'); do "
      .. "printf ' -u %s' \"$v\"; done) "
      .. "REVDIFF_EXIT_CODE_ON_ANNOTATIONS=true "
      .. shell_quote(bin)
      .. " --stdin --stdin-name=review.diff",
    "--config=" .. shell_quote(ini),
    "--history-dir=" .. shell_quote(hist),
    "--output=" .. shell_quote(ann),
    "-- < " .. shell_quote(spool),
    "2>" .. shell_quote(errlog),
  }, " ")
  -- The rc sentinel is written via a temp file + rename so a poller can never
  -- observe a torn (partial) exit code.
  return cmd
    .. "; rc=$?; printf '%s' \"$rc\" > "
    .. shell_quote(rc)
    .. ".tmp && mv "
    .. shell_quote(rc)
    .. ".tmp "
    .. shell_quote(rc)
end

local function open_revdiff_review(config, digest, bin, generation)
  if config.anchor_id == nil then error("review requires the originating Rex block", 0) end

  local window_id = window_of_block(config.anchor_id)
  if window_id == nil then error("could not resolve originating window", 0) end

  local dir, dir_err = tmp_dir()
  if dir == nil then error(dir_err, 0) end

  local plain = build_plain({ raw = config.plain or "" })
  if plain == "" then
    tmp_cleanup(dir)
    error("revdiff review has no plain diff to display", 0)
  end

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
    window_id = window_id,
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
    pcall(set_review_label, review_id, display_label(config, generation, digest, "revdiff"))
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

-- Parse the fixed display-label grammar. States ("refresh error", "render
-- error", "rendering", "revdiff") are matched ONLY at the end of the label,
-- after the digest; matching them anywhere let a user label containing
-- " · rendering" permanently stall the watcher.
local function parse_display_label(text)
  text = tostring(text)
  -- Greedy base (.*) anchors on the last valid grammar boundary. Lazy (.-)
  -- can misparse labels containing hex tokens: "foo · abcdef · ..." would
  -- match scope="abcdef" instead of the real scope later in the label.
  local base, scope, view, generation, digest, rest =
    text:match("^(.*) · ([0-9a-f]+) · (.-) · R(%d+) ([0-9a-f]+)(.*)$")
  if base == nil or (view ~= "full" and not view:match("^D%d+$")) then return nil end
  -- rest is "" (no state) or " · <state>"; exactly one state is allowed.
  local state = rest:match("^ · (.*)$")
  if state == nil and rest ~= "" then return nil end
  if
    state ~= nil
    and state ~= ""
    and state ~= "refresh error"
    and state ~= "render error"
    and state ~= "rendering"
    and state ~= "revdiff"
  then
    return nil
  end
  return {
    base = base,
    scope = scope,
    view = view,
    generation = tonumber(generation),
    digest = digest,
    refresh_error = state == "refresh error",
    render_error = state == "render error",
    pending = state == "rendering",
    is_revdiff = state == "revdiff",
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
  -- config.stop is pre-validated (positive integer) or nil; the raw argument
  -- must never be forwarded unvalidated.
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
  -- total_columns may come from the anchor alone (fresh open) or from the
  -- anchor plus an existing review (replacement). Callers pass the combined
  -- width so a replacement is not sized against the still-narrow anchor.
  local anchor_size = terminal_size(config.anchor_id)
  if anchor_size == nil then return nil, "could not read originating pane size" end
  local total_columns = anchor_size.columns
  if config.review_columns then total_columns = total_columns + config.review_columns end
  local ratio, ratio_err = size_ratio(total_columns)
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
  -- the applied terminal width and its own capture. A label RPC failure must
  -- not strand the split: close it and report the error like the revdiff path.
  local ok_label, label_err =
    pcall(set_review_label, block_id, display_label(config, generation, digest, "rendering"))
  if not ok_label then
    rex.call("block.close", { block_id = block_id, session_id = rex.session_id })
    return nil, "could not label review block: " .. tostring(label_err)
  end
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
    -- The block may already be closed (user q, watcher replacement); a label
    -- RPC failure here must not replace the real error message.
    pcall(
      set_review_label,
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
  -- Validate before any label update or output: stop=0 or a non-numeric stop
  -- must fail the render, not slip past the #stops check below.
  local stop_ok, stop_value = pcall(validate_stop, config.stop)
  if not stop_ok then
    render_error(stop_value)
    return
  end
  config.stop = stop_value
  if config.stop ~= nil and config.stop > #stops then
    -- Set the final label before returning so the watcher doesn't stall
    -- on visible.pending when the diff shrinks between main's check and render's capture.
    set_render_final_label(config, generation, captured.digest)
    io.write("D" .. config.stop .. " is not present in this generation.\n")
    return
  end
  set_render_final_label(config, generation, captured.digest)
  io.write(render_snapshot(config, stops, generation, captured.digest))
  return
end

if mode == "watch" then
  local config = config_from_args()
  config.stop = validate_stop(config.stop)
  local review_id = assert(rex.args.block, "watch requires block")
  local pager_ids = { [review_id] = true }
  local expected_scope = scope_key(config)
  local expected_view = view_name(config)
  local render_retries = 0
  local stopping = false
  local in_flight = false
  local replaced = {}

  local function shutdown(close_pagers)
    if stopping then return end
    stopping = true
    if close_pagers then
      -- Iterate keys: pager_ids is a set keyed by block id.
      for block_id in pairs(pager_ids) do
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
    -- Ignore closes this watcher initiated for replacement: the new pager is
    -- already opening (or opened), and shutting down here would destroy it.
    if replaced[ev.block_id] then return end
    if ev.block_id == review_id then shutdown(true) end
  end)
  rex.on("terminal.child_exited", function(ctx, ev)
    -- Ignore exits for blocks being replaced; only react to unexpected exits.
    if not replaced[ctx.block_id] and pager_ids[ctx.block_id] and ev.exit_code == 0 then
      shutdown(true)
    end
  end)

  rex.every(1, function()
    if stopping or in_flight then return end
    in_flight = true
    local ok, err = pcall(function()
      local visible = visible_review()
      if visible == nil or terminal_size(config.anchor_id) == nil then
        shutdown(true)
        return
      end

      local captured, capture_err = capture_diff(config)
      if captured == nil then
        rex.log("warn", "watch capture failed: " .. tostring(capture_err))
        if not visible.refresh_error then
          pcall(
            set_review_label,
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
      -- Labels carry no column metadata; read the live review size so a
      -- replacement is sized against anchor + review, not the narrow anchor.
      local review_size = terminal_size(review_id)
      config.review_columns = review_size ~= nil and review_size.columns or nil
      if digest_key(captured.digest) == visible.digest and not visible.render_error then
        render_retries = 0
        if visible.refresh_error then
          pcall(
            set_review_label,
            review_id,
            display_label(config, visible.generation, visible.digest)
          )
        end
        clamp_review_width(config)
        return
      end

      local ok_parse, stops_or_err = pcall(parse_stops, captured.raw)
      if not ok_parse then
        rex.log("warn", "watch parse failed: " .. tostring(stops_or_err))
        if not visible.refresh_error then
          pcall(
            set_review_label,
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

      local old_id = review_id
      replaced[old_id] = true
      -- Remove from pager_ids BEFORE closing to prevent child_exited race.
      pager_ids[old_id] = nil
      rex.call("block.close", { block_id = old_id, session_id = rex.session_id })
      local new_id, open_err = open_pager(config, next_generation, captured.digest)
      if new_id == nil then
        rex.log("warn", "watch replacement failed: " .. tostring(open_err))
        shutdown(false)
        return
      end
      pager_ids[new_id] = true
      pager_ids[old_id] = nil
      review_id = new_id
    end)
    in_flight = false
    if not ok then
      rex.log("warn", "watch iteration failed: " .. tostring(err))
    end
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
config.stop = validate_stop(config.stop)
local review = find_review(config.label)
local requested_view = view_name(config)
local same_scope = review ~= nil and review.scope == scope_key(config)

local captured, capture_err = capture_diff(config)
if captured == nil then error(capture_err, 0) end
config.plain = captured.raw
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
-- Reuse is only valid when the live review is a healthy less pager for the
-- same scope+view: the watcher guarantees a less pager tracks the newest
-- capture. A revdiff review is a blocking single-shot session with no live
-- refresh and possibly unsaved annotations, so it can never be "reused"; a
-- revdiff request always takes the blocking open path, replacing a stale
-- review if one exists. A review in the "render error" state is broken too:
-- reusing it would strand the user on a dead error pane instead of repairing.
local existing_is_revdiff = review ~= nil and review.is_revdiff == true
local existing_is_broken = review ~= nil and review.render_error == true
if
  same_scope
  and review ~= nil
  and review.view == requested_view
  and not existing_is_revdiff
  and not existing_is_broken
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

-- A changed scope or view requires a new pager and watcher. Close the old
-- review only after the new one is validated: block.close restores the
-- anchor width asynchronously, so opening first avoids sizing the replacement
-- against a still-narrow anchor and never destroys a healthy review when the
-- replacement cannot open.
local existing_review_columns
if review ~= nil then
  local review_size = terminal_size(review.block_id)
  if review_size ~= nil then existing_review_columns = review_size.columns end
end
local next_generation = review ~= nil and review.generation + 1 or 1

if backend == "revdiff" then
  -- Close the old review BEFORE opening revdiff: open_revdiff_review blocks
  -- until the review closes, so leaving the old pane (and its watcher) alive
  -- during the entire revdiff session would cause "more than one review"
  -- errors when the watcher polls find_review.
  if review ~= nil then
    rex.call("block.close", { block_id = review.block_id, session_id = rex.session_id })
  end
  local opened = open_revdiff_review(config, captured.digest, revdiff_bin, next_generation)
  local revdiff_result = manifest(next_generation, captured.digest)
  revdiff_result.block_id = opened.block_id
  revdiff_result.anchor_id = config.anchor_id
  revdiff_result.reused = false
  revdiff_result.annotated = opened.annotated
  revdiff_result.annotations = opened.annotations
  revdiff_result.exit_code = opened.exit_code
  return revdiff_result
end

-- Sizing: when replacing an existing review, the anchor is still narrow (the
-- old review occupies the other side); total width is anchor + old review so
-- the ratio is computed against the combined window, not the shrunken anchor.
if existing_review_columns then
  config.review_columns = existing_review_columns
end
local review_id, open_err = open_pager(config, next_generation, captured.digest)
if review_id == nil then
  config.review_columns = nil
  error(open_err, 0)
end

local watch_argv = command_argv(config, "watch")
table.insert(watch_argv, "anchor=" .. config.anchor_id)
table.insert(watch_argv, "block=" .. review_id)
local watcher, watch_err =
  rex.exec.start(watch_argv, { detach = true, stdout = false, stderr = false })
if watcher == nil then
  rex.call("block.close", { block_id = review_id, session_id = rex.session_id })
  error("could not start live review: " .. tostring(watch_err), 0)
end

-- The replacement pager is open and its watcher is running; only now is it
-- safe to close the old review.
if review ~= nil then
  rex.call("block.close", { block_id = review.block_id, session_id = rex.session_id })
end

local result = manifest(next_generation, captured.digest)
result.block_id = review_id
result.anchor_id = config.anchor_id
result.reused = false
return result
