local config_mod = require("rex_review_diff.config")
local diff = require("rex_review_diff.diff")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local revdiff = require("rex_review_diff.revdiff")
local rex_adapter = require("rex_review_diff.rex_adapter")
local viewer = require("rex_review_diff.viewer")
local watcher = require("rex_review_diff.watcher")

local M = {}

local function projected_generation(review, digest)
  if review == nil then return 0 end
  if review.digest ~= labels.digest_key(digest) then return review.generation + 1 end
  return review.generation
end

local function build_manifest(
  config,
  stops,
  backend,
  installed,
  view,
  generation,
  digest,
  ownership
)
  local result = {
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
    result.block_id = ownership.block_id
    result.anchor_id = ownership.anchor_id
    result.reused = ownership.reused
    if ownership.view ~= nil then result.view = ownership.view end
    if ownership.annotated ~= nil then result.annotated = ownership.annotated end
    if ownership.annotations ~= nil then result.annotations = ownership.annotations end
    if ownership.exit_code ~= nil then result.exit_code = ownership.exit_code end
  end
  return result
end

local function main_mode(rex, args, current_block_id, entrypoint, mode)
  local config = config_mod.from_args(rex, args, current_block_id, entrypoint)
  local stop = config_mod.validate_stop(config.stop)
  local view = labels.view_name(stop)
  local review = rex_adapter.find_review(rex, config.label)
  local scope_id
  if review ~= nil or mode ~= "list" then
    scope_id = config_mod.scope_id(rex, config)
  end
  local same_scope = review ~= nil and review.scope == labels.scope_key(scope_id)

  local captured, stops, capture_err = git.capture_and_parse(rex, config)
  if captured == nil then error(tostring(capture_err), 0) end

  local revdiff_bin = revdiff.probe(rex)
  local installed = revdiff_bin ~= nil
  local backend, backend_why = revdiff.select_backend(#stops, revdiff_bin)
  if backend == nil then error(backend_why, 0) end

  if mode ~= "list" and backend == "revdiff" and stop ~= nil then
    error(
      "stop=N is not supported with the revdiff backend; reopen in less mode (set REX_REVIEW_DIFF_REVDIFF=0)",
      0
    )
  end

  if mode == "list" then
    if review ~= nil and not same_scope then
      error("active review uses a different review scope; use another label or reopen diff mode", 0)
    end
    local ownership
    if review ~= nil then
      ownership = { block_id = review.block_id, view = review.view }
    end
    return build_manifest(
      config,
      stops,
      backend,
      installed,
      view,
      projected_generation(review, captured.digest),
      captured.digest,
      ownership
    )
  end

  local existing_is_revdiff = review ~= nil and review.is_revdiff == true
  local existing_is_broken = review ~= nil and review.render_error == true
  -- scope_id includes the originating anchor, so same_scope also prevents
  -- cross-anchor reuse and keeps the returned anchor_id truthful.
  if
    same_scope
    and review ~= nil
    and review.view == view
    and not existing_is_revdiff
    and not existing_is_broken
    and backend == "less"
  then
    return build_manifest(
      config,
      stops,
      backend,
      installed,
      view,
      projected_generation(review, captured.digest),
      captured.digest,
      {
        block_id = review.block_id,
        anchor_id = config.anchor_id,
        reused = true,
        view = review.view,
      }
    )
  end

  if stop ~= nil and stop > #stops then
    error("stop " .. tostring(stop) .. " out of range (1.." .. #stops .. ")", 0)
  end
  if config.anchor_id == nil then error("review requires the originating Rex block", 0) end

  local existing_review_columns
  if review ~= nil then
    local review_size = rex_adapter.terminal_size(rex, review.block_id)
    if review_size ~= nil then existing_review_columns = review_size.columns end
  end
  local next_generation = review ~= nil and review.generation + 1 or 1

  if backend == "revdiff" then
    if review ~= nil then rex_adapter.close_block(rex, review.block_id) end
    local opened = revdiff.open_review(rex, config, {
      plain = captured.raw,
      scope_id = scope_id,
      view = view,
      generation = next_generation,
      digest = captured.digest,
      bin = revdiff_bin,
    })
    return build_manifest(
      config,
      stops,
      backend,
      installed,
      view,
      next_generation,
      captured.digest,
      {
        block_id = opened.block_id,
        anchor_id = config.anchor_id,
        reused = false,
        annotated = opened.annotated,
        annotations = opened.annotations,
        exit_code = opened.exit_code,
      }
    )
  end

  local review_id, open_err = viewer.open_pager(
    rex,
    config,
    scope_id,
    stop,
    next_generation,
    captured.digest,
    existing_review_columns
  )
  if review_id == nil then error(open_err, 0) end

  local watch_argv = config_mod.command_argv(config, "watch", scope_id, stop)
  table.insert(watch_argv, "anchor=" .. config.anchor_id)
  table.insert(watch_argv, "block=" .. review_id)
  local watcher_process, watch_err =
    rex.exec.start(watch_argv, { detach = true, stdout = false, stderr = false })
  if watcher_process == nil then
    rex_adapter.close_block(rex, review_id)
    error("could not start live review: " .. tostring(watch_err), 0)
  end

  if review ~= nil then rex_adapter.close_block(rex, review.block_id) end

  return build_manifest(config, stops, backend, installed, view, next_generation, captured.digest, {
    block_id = review_id,
    anchor_id = config.anchor_id,
    reused = false,
  })
end

function M.diff_mode(rex, args, current_block_id, entrypoint)
  return main_mode(rex, args, current_block_id, entrypoint, "diff")
end

function M.list_mode(rex, args, current_block_id, entrypoint)
  return main_mode(rex, args, current_block_id, entrypoint, "list")
end

local handlers

function M.run(rex, args, current_block_id, entrypoint)
  local mode = args.mode or "diff"
  local handler = handlers[mode]
  if handler == nil then error('mode must be "diff" or "list"', 0) end
  return handler(rex, args, current_block_id, entrypoint)
end

handlers = {
  render = viewer.render_mode,
  watch = watcher.run,
  cleanup = revdiff.cleanup_mode,
  diff = M.diff_mode,
  list = M.list_mode,
}

return M
