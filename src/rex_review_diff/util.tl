local M = {}

function M.shell_quote(s: string | number): string
  -- POSIX-safe: close quote, escaped quote, reopen quote: '\''
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.sh_quote_all(argv: {string}): string
  local parts: {string} = {}
  for i, value in ipairs(argv) do
    parts[i] = M.shell_quote(value)
  end
  return table.concat(parts, " ")
end

function M.trim(s?: string | number): string
  return (tostring(s or ""):gsub("%s+$", ""))
end

function M.strip_ansi(line: string): string
  return (line:gsub("\27%[[%d;]*m", ""))
end

function M.copy_lines(lines?: {string}): {string}
  local out: {string} = {}
  if lines then
    for i, line in ipairs(lines) do
      out[i] = line
    end
  end
  return out
end

function M.plain_lines(lines?: {string}): {string}
  local out: {string} = {}
  if lines then
    for i, line in ipairs(lines) do
      out[i] = M.strip_ansi(line)
    end
  end
  return out
end

return M
