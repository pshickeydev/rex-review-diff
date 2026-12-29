local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")

local M = {}

local LABEL_DEFAULT = "Diff Review"

function M.from_args(rex, args, current_block_id, entrypoint)
  local label = args.label
  if label == nil or label == "" then label = LABEL_DEFAULT end
  label = tostring(label)
  if #label > labels.MAX_LABEL_BYTES then
    error("label must be at most " .. labels.MAX_LABEL_BYTES .. " UTF-8 bytes", 0)
  end
  return {
    toplevel = git.resolve_toplevel(rex, tostring(args.dir or ".")),
    rev = args.rev ~= nil and tostring(args.rev) or nil,
    staged = args.staged == true,
    label = label,
    anchor_id = args.anchor or current_block_id,
    entrypoint = entrypoint,
    -- stop is validated and converted by the caller; keep the raw value here
    -- so numeric-looking arguments are not coerced prematurely.
    stop = args.stop,
    untracked = args.untracked == true,
    display_scope = args.display_scope ~= nil and tostring(args.display_scope) or nil,
  }
end

function M.validate_stop(stop)
  if stop == nil then return nil end
  local value = tonumber(stop)
  if value == nil or value ~= math.floor(value) or value < 1 then
    error("stop must be a positive whole number, got: " .. tostring(stop), 0)
  end
  return value
end

function M.scope_parts(config)
  return table.concat({
    "rex-review-diff-v3",
    config.toplevel,
    config.rev or "<default>",
    config.staged and "index" or "worktree",
    config.untracked and "untracked" or "tracked",
    config.anchor_id or "<none>",
  }, "\n")
end

function M.scope_id(rex, config)
  if config.display_scope ~= nil then return config.display_scope end
  local digest, err = git.hash_text(rex, config, M.scope_parts(config))
  if digest == nil then error(err, 0) end
  return digest
end

function M.command_argv(config, mode, scope_id, stop)
  local argv = {
    "rex",
    "do",
    config.entrypoint,
    "mode=" .. mode,
    "dir=" .. config.toplevel,
    "label=" .. config.label,
    "display_scope=" .. scope_id,
  }
  if config.staged then table.insert(argv, "staged=true") end
  if config.rev then table.insert(argv, "rev=" .. config.rev) end
  -- The explicit stop is pre-validated (positive integer) or nil; the raw
  -- argument must never be forwarded unvalidated.
  if stop then table.insert(argv, "stop=" .. stop) end
  if config.untracked then table.insert(argv, "untracked=true") end
  return argv
end

return M
