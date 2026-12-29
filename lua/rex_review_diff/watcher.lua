local config_mod = require("rex_review_diff.config")
local diff = require("rex_review_diff.diff")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local viewer = require("rex_review_diff.viewer")

local M = {}

function M.run(rex, args, current_block_id, entrypoint)
  local config = config_mod.from_args(rex, args, current_block_id, entrypoint)
  local stop = config_mod.validate_stop(config.stop)
  local scope_id = assert(config.display_scope, "watch requires display_scope")
  local review_id = assert(args.block, "watch requires block")
  local state = {
    review_id = review_id,
    pagers = { [review_id] = "live" },
    scope_id = scope_id,
    expected_scope = labels.scope_key(scope_id),
    stop = stop,
    expected_view = labels.view_name(stop),
    review_columns = nil,
    render_retries = 0,
    stopping = false,
    in_flight = false,
  }

  local function shutdown(close_pagers)
    if state.stopping then return end
    state.stopping = true
    if close_pagers then
      for block_id, status in pairs(state.pagers) do
        if status == "live" then
          local ok, result, err = pcall(rex_adapter.close_block, rex, block_id)
          if not ok then err = result end
          if not ok or result == nil then
            rex.log(
              "warn",
              "could not close review pager " .. tostring(block_id) .. ": " .. tostring(err)
            )
          end
        end
      end
    end
    rex.stop(0)
  end

  local function visible_review()
    local review = rex_adapter.find_review(rex, config.label)
    if
      review ~= nil
      and review.block_id == state.review_id
      and review.scope == state.expected_scope
      and review.view == state.expected_view
    then
      return review
    end
    return nil
  end

  local function cancelled()
    if rex_adapter.terminal_size(rex, config.anchor_id) == nil then
      shutdown(true)
      return true, nil
    end
    local visible = visible_review()
    if visible == nil then
      shutdown(true)
      return true, nil
    end
    return false, visible
  end

  local function visible_label(visible, state_name)
    return labels.display_label(
      config.label,
      state.scope_id,
      state.expected_view,
      visible.generation,
      visible.digest,
      state_name
    )
  end

  rex.on("block_closed", function(_, event)
    if state.pagers[event.block_id] == "replaced" then return end
    if event.block_id == state.review_id then shutdown(true) end
  end)
  rex.on("terminal.child_exited", function(context, event)
    if state.pagers[context.block_id] == "live" and event.exit_code == 0 then
      shutdown(true)
    end
  end)

  rex.every(1, function()
    if state.stopping or state.in_flight then return end
    state.in_flight = true
    local ok, err = pcall(function()
      local visible = visible_review()
      if visible == nil or rex_adapter.terminal_size(rex, config.anchor_id) == nil then
        shutdown(true)
        return
      end

      local captured, capture_err = git.capture_diff(rex, config)
      if captured == nil then
        rex.log("warn", "watch capture failed: " .. tostring(capture_err))
        if not visible.refresh_error then
          pcall(
            rex_adapter.set_review_label,
            rex,
            state.review_id,
            visible_label(visible, labels.STATE_REFRESH_ERROR)
          )
        end
        return
      end

      local is_cancelled, fresh = cancelled()
      if is_cancelled then return end
      visible = fresh
      if visible.pending then return end

      local review_size = rex_adapter.terminal_size(rex, state.review_id)
      state.review_columns = review_size ~= nil and review_size.columns or nil
      if labels.digest_key(captured.digest) == visible.digest and not visible.render_error then
        state.render_retries = 0
        if visible.refresh_error then
          pcall(rex_adapter.set_review_label, rex, state.review_id, visible_label(visible))
        end
        viewer.clamp_review_width(rex, config.anchor_id, state.review_id)
        return
      end

      local ok_parse, stops_or_err = pcall(diff.parse_stops, captured.raw)
      if not ok_parse then
        rex.log("warn", "watch parse failed: " .. tostring(stops_or_err))
        if not visible.refresh_error then
          pcall(
            rex_adapter.set_review_label,
            rex,
            state.review_id,
            visible_label(visible, labels.STATE_REFRESH_ERROR)
          )
        end
        return
      end

      local cancelled_after_parse, fresh_after_parse = cancelled()
      if cancelled_after_parse then return end
      visible = fresh_after_parse

      if visible.render_error then
        state.render_retries = state.render_retries + 1
        if state.render_retries >= 4 then
          shutdown(false)
          return
        end
      else
        state.render_retries = 0
      end
      local next_generation = visible.generation + 1
      if visible.render_error and labels.digest_key(captured.digest) == visible.digest then
        next_generation = visible.generation
      end

      local old_id = state.review_id
      state.pagers[old_id] = "replaced"
      rex_adapter.close_block(rex, old_id)
      local new_id, open_err = viewer.open_pager(
        rex,
        config,
        state.scope_id,
        state.stop,
        next_generation,
        captured.digest,
        state.review_columns
      )
      if new_id == nil then
        rex.log("warn", "watch replacement failed: " .. tostring(open_err))
        shutdown(false)
        return
      end
      state.pagers[new_id] = "live"
      state.review_id = new_id
      state.pagers[old_id] = nil
    end)
    state.in_flight = false
    if not ok then
      rex.log("warn", "watch iteration failed: " .. tostring(err))
    end
  end)
end

return M
