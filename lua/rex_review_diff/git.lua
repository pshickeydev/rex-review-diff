local diff = require("rex_review_diff.diff")
local util = require("rex_review_diff.util")

local M = {}

function M.resolve_toplevel(rex, dir)
  local top, err = rex.exec({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if top == nil then error("could not run git: " .. tostring(err), 0) end
  if not top.ok then
    error("not a git repository: " .. dir .. "\n" .. util.trim(top.stderr), 0)
  end
  return util.trim(top.stdout)
end

function M.diff_argv(config, options)
  options = options or {}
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
  if options.no_index then
    table.insert(argv, "--no-index")
  else
    if config.staged then table.insert(argv, "--cached") end
    if config.rev then
      table.insert(argv, "--end-of-options")
      table.insert(argv, config.rev)
    end
  end
  table.insert(argv, "--")
  for _, path in ipairs(options.paths or {}) do
    table.insert(argv, path)
  end
  return argv
end

function M.hash_text(rex, config, text)
  local h, err = rex.exec(
    { "git", "hash-object", "--stdin" },
    { cwd = config.toplevel, stdin = text }
  )
  if h == nil or not h.ok then
    return nil, "could not hash content: " .. util.trim(err or (h and h.stderr))
  end
  return util.trim(h.stdout), nil
end

-- `git diff --no-index` only accepts exactly two paths (unless both are
-- directories), so batching is impossible; one process per untracked file is
-- the only temp-state-free form.
local function capture_untracked(rex, config)
  local listed, err = rex.exec(
    { "git", "ls-files", "--others", "--exclude-standard", "-z" },
    { cwd = config.toplevel }
  )
  if listed == nil or not listed.ok then
    return nil, "could not list untracked files: " .. util.trim(err or (listed and listed.stderr))
  end
  local out = {}
  for path in (listed.stdout or ""):gmatch("([^%z]+)%z") do
    local argv = M.diff_argv({}, { no_index = true, paths = { "/dev/null", path } })
    local captured, diff_err = rex.exec(argv, { cwd = config.toplevel })
    if captured == nil then
      return nil, "could not diff untracked file: " .. tostring(diff_err)
    end
    if captured.code ~= 0 and captured.code ~= 1 then
      return nil, "could not diff untracked file " .. path .. ": " .. util.trim(captured.stderr)
    end
    table.insert(out, captured.stdout or "")
  end
  return table.concat(out), nil
end

function M.capture_diff(rex, config)
  local r, err = rex.exec(M.diff_argv(config), { cwd = config.toplevel })
  if r == nil then return nil, "could not run git: " .. tostring(err or "unknown error") end
  if r.code ~= 0 and r.code ~= 1 then
    return nil, "git diff failed (exit " .. tostring(r.code) .. "): " .. util.trim(r.stderr)
  end
  local raw = r.stdout or ""
  if config.untracked then
    local additions, untracked_err = capture_untracked(rex, config)
    if additions == nil then return nil, untracked_err end
    -- Keep sections on separate lines even when git output does not end in a
    -- newline, so the appended /dev/null patches never glue onto prior output.
    if raw ~= "" and raw:sub(-1) ~= "\n" then raw = raw .. "\n" end
    raw = raw .. additions
  end
  local digest, hash_err = M.hash_text(rex, config, raw)
  if digest == nil then return nil, hash_err end
  return { raw = raw, digest = digest }, nil
end

function M.capture_and_parse(rex, config)
  local captured, err = M.capture_diff(rex, config)
  if captured == nil then return nil, nil, err, "capture" end
  local ok, stops = pcall(diff.parse_stops, captured.raw)
  if not ok then return nil, nil, tostring(stops), "parse" end
  return captured, stops, nil, nil
end

return M
