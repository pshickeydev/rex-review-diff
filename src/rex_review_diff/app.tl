local config_mod = require("rex_review_diff.config")
local diff = require("rex_review_diff.diff")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local revdiff = require("rex_review_diff.revdiff")
local rex_adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")
local viewer = require("rex_review_diff.viewer")
local watcher = require("rex_review_diff.watcher")

local M = {}

local record Ownership
  block_id: string | nil
  anchor_id: string | nil
  reused: boolean | nil
  view: string | nil
  annotated: boolean | nil
  annotations: string | nil
  exit_code: number | nil
end

local type ModeHandler = function(Rex, types.Args, string | nil, string): types.Manifest | nil

local function projected_generation(review: types.ParsedLabel | nil, digest: string): number
  if review == nil then return 0 end
  local existing_review = review as types.ParsedLabel
  if existing_review.digest ~= labels.digest_key(digest) then return existing_review.generation + 1 end
  return existing_review.generation
end

local function build_manifest(
  config: types.Config,
  stops: {types.Stop},
  backend: types.Backend,
  installed: boolean,
  view: string,
  generation: number,
  digest: string,
  ownership: Ownership | nil
): types.Manifest
  local result: types.Manifest = {
    dir = config.toplevel,
    rev = config.rev,
    staged = config.staged,
    untracked = config.untracked,
    view = view,
    generation = generation,
    digest = digest,
    total = #stops,
    stops = diff.public_stops(stops),
    backend = backend,
    revdiff_available = installed,
  }
  if ownership ~= nil then
    local existing_ownership = ownership as Ownership
    result.block_id = existing_ownership.block_id
    result.anchor_id = existing_ownership.anchor_id
    result.reused = existing_ownership.reused
    if existing_ownership.view ~= nil then result.view = existing_ownership.view end
    if existing_ownership.annotated ~= nil then result.annotated = existing_ownership.annotated end
    if existing_ownership.annotations ~= nil then result.annotations = existing_ownership.annotations end
    if existing_ownership.exit_code ~= nil then result.exit_code = existing_ownership.exit_code end
  end
  return result
end

local function main_mode(
  rex_value: Rex,
  args: types.Args,
  current_block_id: string | nil,
  entrypoint: string,
  mode: types.Mode
): types.Manifest
  local config = config_mod.from_args(rex_value, args, current_block_id, entrypoint)
  local stop = config_mod.validate_stop(config.stop)
  local view = labels.view_name(stop)
  local review = rex_adapter.find_review(rex_value, config.label)
  local scope_id: string | nil = nil
  if review ~= nil or mode ~= "list" then
    scope_id = config_mod.scope_id(rex_value, config)
  end
  local same_scope = false
  if review ~= nil and scope_id ~= nil then
    local existing_review = review as types.ParsedLabel
    local existing_scope_id = scope_id as string
    same_scope = existing_review.scope == labels.scope_key(existing_scope_id)
  end

  local captured, stops, capture_err = git.capture_and_parse(rex_value, config)
  if captured == nil then error(tostring(capture_err), 0) end
  local existing_captured = captured as types.CapturedDiff
  local parsed_stops = stops as {types.Stop}

  local revdiff_bin = revdiff.probe(rex_value)
  local installed = revdiff_bin ~= nil
  local backend, backend_why = revdiff.select_backend(#parsed_stops, revdiff_bin)
  if backend == nil then error(backend_why, 0) end
  local selected_backend = backend as types.Backend

  if mode ~= "list" and selected_backend == "revdiff" and stop ~= nil then
    error(
      "stop=N is not supported with the revdiff backend; reopen in less mode (set REX_REVIEW_DIFF_REVDIFF=0)",
      0
    )
  end

  if mode == "list" then
    if review ~= nil and not same_scope then
      error("active review uses a different review scope; use another label or reopen diff mode", 0)
    end
    local ownership: Ownership | nil = nil
    if review ~= nil then
      local existing_review = review as types.ParsedLabel
      ownership = { block_id = existing_review.block_id, view = existing_review.view }
    end
    return build_manifest(
      config,
      parsed_stops,
      selected_backend,
      installed,
      view,
      projected_generation(review, existing_captured.digest),
      existing_captured.digest,
      ownership
    )
  end

  local existing_is_revdiff = false
  local existing_is_broken = false
  if review ~= nil then
    local existing_review = review as types.ParsedLabel
    existing_is_revdiff = existing_review.is_revdiff == true
    existing_is_broken = existing_review.render_error == true
  end
  -- scope_id includes the originating anchor, so same_scope also prevents
  -- cross-anchor reuse and keeps the returned anchor_id truthful.
  if same_scope and review ~= nil and selected_backend == "less" then
    local existing_review = review as types.ParsedLabel
    if existing_review.view == view and not existing_is_revdiff and not existing_is_broken then
      return build_manifest(
        config,
        parsed_stops,
        selected_backend,
        installed,
        view,
        projected_generation(existing_review, existing_captured.digest),
        existing_captured.digest,
        {
          block_id = existing_review.block_id,
          anchor_id = config.anchor_id,
          reused = true,
          view = existing_review.view,
        }
      )
    end
  end

  if stop ~= nil and stop > #parsed_stops then
    error("stop " .. tostring(stop) .. " out of range (1.." .. #parsed_stops .. ")", 0)
  end
  local anchor_id = config.anchor_id
  if anchor_id == nil then error("review requires the originating Rex block", 0) end
  local existing_anchor_id = anchor_id as string
  local existing_scope_id = scope_id as string

  local existing_review_columns: number | nil = nil
  if review ~= nil then
    local existing_review = review as types.ParsedLabel
    local review_size = rex_adapter.terminal_size(rex_value, existing_review.block_id)
    if review_size ~= nil then
      local existing_review_size = review_size as types.TerminalSize
      existing_review_columns = existing_review_size.columns
    end
  end
  local next_generation: number = 1
  if review ~= nil then
    local existing_review = review as types.ParsedLabel
    next_generation = existing_review.generation + 1
  end

  if selected_backend == "revdiff" then
    if review ~= nil then
      local existing_review = review as types.ParsedLabel
      rex_adapter.close_block(rex_value, existing_review.block_id as string)
    end
    local opened = revdiff.open_review(rex_value, config, {
      plain = existing_captured.raw,
      scope_id = existing_scope_id,
      view = view,
      generation = next_generation,
      digest = existing_captured.digest,
      bin = revdiff_bin as string,
    })
    return build_manifest(
      config,
      parsed_stops,
      selected_backend,
      installed,
      view,
      next_generation,
      existing_captured.digest,
      {
        block_id = opened.block_id,
        anchor_id = existing_anchor_id,
        reused = false,
        annotated = opened.annotated,
        annotations = opened.annotations,
        exit_code = opened.exit_code,
      }
    )
  end

  local review_id, open_err = viewer.open_pager(
    rex_value,
    config,
    existing_scope_id,
    stop,
    next_generation,
    existing_captured.digest,
    existing_review_columns
  )
  if review_id == nil then error(open_err, 0) end
  local existing_review_id = review_id as string

  local watch_argv = config_mod.command_argv(config, "watch", existing_scope_id, stop)
  table.insert(watch_argv, "anchor=" .. existing_anchor_id)
  table.insert(watch_argv, "block=" .. existing_review_id)
  local watcher_process, watch_err = rex_adapter.start(
    rex_value,
    watch_argv,
    { detach = true, stdout = false, stderr = false }
  )
  if watcher_process == nil then
    rex_adapter.close_block(rex_value, existing_review_id)
    error("could not start live review: " .. tostring(watch_err), 0)
  end

  if review ~= nil then
    local existing_review = review as types.ParsedLabel
    rex_adapter.close_block(rex_value, existing_review.block_id as string)
  end

  return build_manifest(
    config,
    parsed_stops,
    selected_backend,
    installed,
    view,
    next_generation,
    existing_captured.digest,
    {
      block_id = existing_review_id,
      anchor_id = existing_anchor_id,
      reused = false,
    }
  )
end

function M.diff_mode(
  rex_value: Rex,
  args: types.Args,
  current_block_id: string | nil,
  entrypoint: string
): types.Manifest
  return main_mode(rex_value, args, current_block_id, entrypoint, "diff")
end

function M.list_mode(
  rex_value: Rex,
  args: types.Args,
  current_block_id: string | nil,
  entrypoint: string
): types.Manifest
  return main_mode(rex_value, args, current_block_id, entrypoint, "list")
end

local handlers: {string:function}

function M.run(
  rex_value: Rex,
  args: types.Args,
  current_block_id: string | nil,
  entrypoint: string
): types.Manifest | nil
  local mode = (args.mode or "diff") as types.Mode
  local handler = handlers[mode]
  if handler == nil then error('mode must be "diff" or "list"', 0) end
  local mode_handler = handler as ModeHandler
  return mode_handler(rex_value, args, current_block_id, entrypoint)
end

handlers = {
  render = viewer.render_mode,
  watch = watcher.run,
  cleanup = revdiff.cleanup_mode,
  diff = M.diff_mode,
  list = M.list_mode,
}

return M
