local util = require("rex_review_diff.util")

local M = {}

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

-- ANSI is removed for parsing but retained in the rendered lines. A hunkless
-- file becomes one stop so binary, rename, and mode-only changes are visible.
-- One pass handles combined-diff detection, file stops, hunks, and headers;
-- a separate detection pass previously scanned every line twice.
function M.parse_stops(diff)
  local state = {
    stops = {},
    cur = nil,
    cur_file = nil,
    file_text = {},
    file_had_hunk = false,
    stashed_old_path = nil,
  }

  local function push_hunk()
    if state.cur ~= nil then
      table.insert(state.stops, state.cur)
      state.cur = nil
    end
  end

  local function file_stop()
    push_hunk()
    if not state.file_had_hunk and state.cur_file ~= nil then
      table.insert(state.stops, {
        file = state.cur_file,
        old_start = 0,
        old_count = 0,
        new_start = 0,
        new_count = 0,
        adds = 0,
        dels = 0,
        text = state.file_text,
        header = {},
      })
    end
    state.file_text = {}
    state.file_had_hunk = false
    state.cur_file = nil
    state.stashed_old_path = nil
  end

  local text = diff
  if not text:match("\n$") then text = text .. "\n" end
  for raw_line in text:gmatch("(.-)\r?\n") do
    local line = util.strip_ansi(raw_line)
    if line:match("^diff %-%-cc ") or line:match("^diff %-%-combined ") or line:match("^@@@") then
      error("combined diffs (unresolved merges) are not supported: resolve the conflicts first", 0)
    elseif line:match("^diff %-%-git ") then
      file_stop()
      state.file_text = { raw_line }
      state.file_had_hunk = false
      local raw_path = header_path(line)
      state.cur_file = raw_path ~= nil and decode_path(raw_path) or "(unknown path)"
    elseif line:match("^@@") then
      push_hunk()
      local old_range, new_range = line:match("^@@%s+%-([^%s]+)%s+%+([^%s]+)")
      local old_start, old_count = parse_range(old_range)
      local new_start, new_count = parse_range(new_range)
      state.cur = {
        file = state.cur_file,
        old_start = old_start,
        old_count = old_count,
        new_start = new_start,
        new_count = new_count,
        adds = 0,
        dels = 0,
        text = { raw_line },
        header = util.copy_lines(state.file_text),
      }
      state.file_text = {}
      state.file_had_hunk = true
      state.stashed_old_path = nil
    elseif state.cur ~= nil then
      table.insert(state.cur.text, raw_line)
      local c = line:sub(1, 1)
      if c == "+" then
        state.cur.adds = state.cur.adds + 1
      elseif c == "-" then
        state.cur.dels = state.cur.dels + 1
      end
    elseif state.cur_file ~= nil then
      -- For deletions (+++ /dev/null), record the --- old-side path now so
      -- we have it when we see +++ /dev/null on the next line.
      if line:match("^%-%-%- ") then
        local old_candidate = old_file_path(line)
        if old_candidate ~= nil then
          -- Stash for use when we see the corresponding +++ line
          state.stashed_old_path = decode_path(old_candidate)
        end
      end
      -- Prefer the unambiguous +++ header over the diff --git fallback.
      -- Hunkless renames/copies name their destinations explicitly.
      if line:match("^%+%+%+ /dev/null") then
        -- Deletion: use the stashed --- path if available
        if state.stashed_old_path ~= nil then
          state.cur_file = state.stashed_old_path
        end
      else
        local new_path = new_file_path(line)
        if new_path ~= nil then state.cur_file = decode_path(new_path) end
      end
      local renamed = line:match("^rename to (.+)$") or line:match("^copy to (.+)$")
      if renamed ~= nil then state.cur_file = decode_path(renamed, false) end
      table.insert(state.file_text, raw_line)
    end
  end
  file_stop()
  return state.stops
end

function M.public_stops(stops)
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
      text = table.concat(util.plain_lines(stop.text), "\n"),
    }
  end
  return out
end

function M.build_plain(raw)
  local out = {}
  for line in (raw .. "\n"):gmatch("(.-)\r?\n") do
    out[#out + 1] = util.strip_ansi(line)
  end
  return table.concat(out, "\n")
end

return M
