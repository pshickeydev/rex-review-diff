local diff = require("rex_review_diff.diff")
local rex_adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")
local util = require("rex_review_diff.util")

local M = {}

function M.resolve_toplevel(rex_value: Rex, dir: string): string
  local top, err = rex_adapter.exec(rex_value, { "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if top == nil then error("could not run git: " .. tostring(err), 0) end
  local result = top as types.ExecResult
  if not result.ok then
    error("not a git repository: " .. dir .. "\n" .. util.trim(result.stderr), 0)
  end
  return util.trim(result.stdout)
end

function M.diff_argv(config: types.GitConfig, options?: types.DiffOptions): {string}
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
  local paths = options.paths
  if paths then
    for _, path in ipairs(paths as {string}) do
      table.insert(argv, path)
    end
  end
  return argv
end

function M.hash_text(rex_value: Rex, config: types.GitConfig, text: string): string | nil, string | nil
  local h, err = rex_adapter.exec(
    rex_value,
    { "git", "hash-object", "--stdin" },
    { cwd = config.toplevel, stdin = text }
  )
  if h == nil then
    return nil, "could not hash content: " .. util.trim(err)
  end
  local result = h as types.ExecResult
  if not result.ok then
    return nil, "could not hash content: " .. util.trim(err or result.stderr)
  end
  return util.trim(result.stdout), nil
end

-- `git diff --no-index` only accepts exactly two paths (unless both are
-- directories), so batching is impossible; one process per untracked file is
-- the only temp-state-free form.
local function capture_untracked(rex_value: Rex, config: types.GitConfig): string | nil, string | nil
  local listed, err = rex_adapter.exec(
    rex_value,
    { "git", "ls-files", "--others", "--exclude-standard", "-z" },
    { cwd = config.toplevel }
  )
  if listed == nil then
    return nil, "could not list untracked files: " .. util.trim(err)
  end
  local listed_result = listed as types.ExecResult
  if not listed_result.ok then
    return nil, "could not list untracked files: " .. util.trim(err or listed_result.stderr)
  end
  local out: {string} = {}
  local listed_stdout = (listed_result.stdout or "") as string
  for path in listed_stdout:gmatch("([^%z]+)%z") do
    local argv = M.diff_argv({}, { no_index = true, paths = { "/dev/null", path } })
    local captured, diff_err = rex_adapter.exec(rex_value, argv, { cwd = config.toplevel })
    if captured == nil then
      return nil, "could not diff untracked file: " .. tostring(diff_err)
    end
    local captured_result = captured as types.ExecResult
    if captured_result.code ~= 0 and captured_result.code ~= 1 then
      return nil, "could not diff untracked file " .. path .. ": " .. util.trim(captured_result.stderr)
    end
    table.insert(out, captured_result.stdout or "")
  end
  return table.concat(out), nil
end

function M.capture_diff(rex_value: Rex, config: types.GitConfig): types.CapturedDiff | nil, string | nil
  local r, err = rex_adapter.exec(rex_value, M.diff_argv(config), { cwd = config.toplevel })
  if r == nil then return nil, "could not run git: " .. tostring(err or "unknown error") end
  local result = r as types.ExecResult
  if result.code ~= 0 and result.code ~= 1 then
    return nil, "git diff failed (exit " .. tostring(result.code) .. "): " .. util.trim(result.stderr)
  end
  local raw = (result.stdout or "") as string
  if config.untracked then
    local additions, untracked_err = capture_untracked(rex_value, config)
    if additions == nil then return nil, untracked_err end
    -- Keep sections on separate lines even when git output does not end in a
    -- newline, so the appended /dev/null patches never glue onto prior output.
    if raw ~= "" and raw:sub(-1) ~= "\n" then raw = raw .. "\n" end
    raw = raw .. (additions as string)
  end
  local digest, hash_err = M.hash_text(rex_value, config, raw)
  if digest == nil then return nil, hash_err end
  return { raw = raw, digest = digest as string }, nil
end

function M.capture_and_parse(
  rex_value: Rex,
  config: types.GitConfig
): types.CapturedDiff | nil, {types.Stop} | nil, string | nil, string | nil
  local captured, err = M.capture_diff(rex_value, config)
  if captured == nil then return nil, nil, err, "capture" end
  local result = captured as types.CapturedDiff
  local ok, stops = pcall(diff.parse_stops, result.raw)
  if not ok then return nil, nil, tostring(stops), "parse" end
  return result, stops, nil, nil
end

return M
