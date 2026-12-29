local config_mod = require("rex_review_diff.config")
local diff = require("rex_review_diff.diff")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")
local viewer = require("rex_review_diff.viewer")

local M = {}

function M.run(rex_value: Rex, args: types.Args, current_block_id: string | nil, entrypoint: string)
  local config = config_mod.from_args(rex_value, args, current_block_id, entrypoint)
  local stop = config_mod.validate_stop(config.stop)
  local scope_id = assert(config.display_scope, "watch requires display_scope")
  local review_id = assert(args.block, "watch requires block")
  local state: types.WatcherState = {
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

  local function shutdown(close_pagers: boolean)
    if state.stopping then return end
    state.stopping = true
    if close_pagers then
      for block_id, status in pairs(state.pagers) do
        if status == "live" then
          local ok, result, err = pcall(rex_adapter.close_block, rex_value, block_id)
          if not ok then err = result as string | nil end
          if not ok or result == nil then
            rex_value.log(
              "warn",
              "could not close review pager " .. tostring(block_id) .. ": " .. tostring(err)
            )
          end
        end
      end
    end
    rex_value.stop(0)
  end

  local function visible_review(): types.ParsedLabel | nil
    local review = rex_adapter.find_review(rex_value, config.label)
    if review == nil then return nil end
    local existing_review = review as types.ParsedLabel
    if
      existing_review.block_id == state.review_id
      and existing_review.scope == state.expected_scope
      and existing_review.view == state.expected_view
    then
      return existing_review
    end
    return nil
  end

  local function cancelled(): boolean, types.ParsedLabel | nil
    if rex_adapter.terminal_size(rex_value, config.anchor_id) == nil then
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

  local function visible_label(visible: types.ParsedLabel, state_name: string | nil): string
    return labels.display_label(
      config.label,
      state.scope_id,
      state.expected_view,
      visible.generation,
      visible.digest,
      state_name
    )
  end

  rex_value.on("block_closed", function(_, event)
    local existing_event = event as types.Event
    local block_id = existing_event.block_id
    if block_id == nil then return end
    if state.pagers[block_id] == "replaced" then return end
    if block_id == state.review_id then shutdown(true) end
  end)
  rex_value.on("terminal.child_exited", function(context, event)
    local existing_context = context as types.EventContext
    local existing_event = event as types.Event
    local block_id = existing_context.block_id
    if block_id == nil then return end
    if state.pagers[block_id] == "live" and existing_event.exit_code == 0 then
      shutdown(true)
    end
  end)

  rex_value.every(1, function()
    if state.stopping or state.in_flight then return end
    state.in_flight = true
    local ok, err = pcall(function(): string | nil
      local visible = visible_review()
      if visible == nil then
        shutdown(true)
        return nil
      end
      local existing_visible = visible as types.ParsedLabel
      if rex_adapter.terminal_size(rex_value, config.anchor_id) == nil then
        shutdown(true)
        return nil
      end

      local captured, capture_err = git.capture_diff(rex_value, config)
      if captured == nil then
        rex_value.log("warn", "watch capture failed: " .. tostring(capture_err))
        if not existing_visible.refresh_error then
          pcall(
            rex_adapter.set_review_label,
            rex_value,
            state.review_id,
            visible_label(existing_visible, labels.STATE_REFRESH_ERROR)
          )
        end
        return
      end
      local existing_captured = captured as types.CapturedDiff

      local is_cancelled, fresh = cancelled()
      if is_cancelled then return end
      visible = fresh as types.ParsedLabel
      local fresh_visible = visible as types.ParsedLabel
      if fresh_visible.pending then return nil end

      local review_size = rex_adapter.terminal_size(rex_value, state.review_id)
      if review_size ~= nil then
        local existing_review_size = review_size as types.TerminalSize
        state.review_columns = existing_review_size.columns
      else
        state.review_columns = nil
      end
      if labels.digest_key(existing_captured.digest) == fresh_visible.digest and not fresh_visible.render_error then
        state.render_retries = 0
        if fresh_visible.refresh_error then
          pcall(rex_adapter.set_review_label, rex_value, state.review_id, visible_label(fresh_visible, nil))
        end
        viewer.clamp_review_width(rex_value, config.anchor_id, state.review_id)
        return
      end

      local ok_parse, stops_or_err = pcall(diff.parse_stops, existing_captured.raw)
      if not ok_parse then
        rex_value.log("warn", "watch parse failed: " .. tostring(stops_or_err))
        if not fresh_visible.refresh_error then
          pcall(
            rex_adapter.set_review_label,
            rex_value,
            state.review_id,
            visible_label(fresh_visible, labels.STATE_REFRESH_ERROR)
          )
        end
        return
      end

      local cancelled_after_parse, fresh_after_parse = cancelled()
      if cancelled_after_parse then return end
      visible = fresh_after_parse as types.ParsedLabel
      local parsed_visible = visible as types.ParsedLabel

      if parsed_visible.render_error then
        state.render_retries = state.render_retries + 1
        if state.render_retries >= 4 then
          shutdown(false)
          return
        end
      else
        state.render_retries = 0
      end
      local next_generation = parsed_visible.generation + 1
      if parsed_visible.render_error and labels.digest_key(existing_captured.digest) == parsed_visible.digest then
        next_generation = parsed_visible.generation
      end

      local old_id = state.review_id
      state.pagers[old_id] = "replaced"
      rex_adapter.close_block(rex_value, old_id)
      local new_id, open_err = viewer.open_pager(
        rex_value,
        config,
        state.scope_id,
        state.stop,
        next_generation,
        existing_captured.digest,
        state.review_columns
      )
      if new_id == nil then
        rex_value.log("warn", "watch replacement failed: " .. tostring(open_err))
        shutdown(false)
        return
      end
      state.pagers[new_id] = "live"
      state.review_id = new_id
      state.pagers[old_id] = nil
      return nil
    end)
    state.in_flight = false
    if not ok then
      rex_value.log("warn", "watch iteration failed: " .. tostring(err))
    end
  end)
end

return M
