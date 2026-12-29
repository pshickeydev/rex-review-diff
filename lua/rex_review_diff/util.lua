local M = {}

function M.shell_quote(s)
  -- POSIX-safe: close quote, escaped quote, reopen quote: '\''
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.sh_quote_all(argv)
  local parts = {}
  for i, arg in ipairs(argv) do
    parts[i] = M.shell_quote(arg)
  end
  return table.concat(parts, " ")
end

function M.trim(s)
  return (tostring(s or ""):gsub("%s+$", ""))
end

function M.strip_ansi(line)
  return (line:gsub("\27%[[%d;]*m", ""))
end

function M.copy_lines(lines)
  local out = {}
  for i, line in ipairs(lines or {}) do
    out[i] = line
  end
  return out
end

function M.plain_lines(lines)
  local out = {}
  for i, line in ipairs(lines or {}) do
    out[i] = M.strip_ansi(line)
  end
  return out
end

return M
