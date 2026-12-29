local config_mod = require("rex_review_diff.config")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")
local util = require("rex_review_diff.util")

local M = {}

local REVIEW_MIN_COLUMNS = 100
local AGENT_MIN_COLUMNS = 60

function M.size_ratio(total_columns: number): number | nil, string | nil, number | nil
  local diff_columns = math.min(REVIEW_MIN_COLUMNS, total_columns - AGENT_MIN_COLUMNS)
  if diff_columns <= 0 then
    return nil, "pane is too narrow: need more than " .. AGENT_MIN_COLUMNS .. " columns"
  end
  return (total_columns - diff_columns) / total_columns, nil, diff_columns
end

function M.render_snapshot(
  stops: {types.Stop},
  generation: number,
  digest: string,
  stop?: number,
  error_text?: string | number
): string
  local out = {
    string.format(
      "\27[1mReview R%d · %s · D<n> references use the latest generation · live updates\27[0m\n",
      generation as integer,
      digest:sub(1, 12)
    ),
  }
  if error_text ~= nil then
    table.insert(out, "\27[1;31mREVIEW ERROR · " .. labels.safe_label(error_text) .. "\27[0m\n")
  end
  if #stops == 0 then
    table.insert(out, "No changes.\n")
    return table.concat(out)
  end

  local function append_stop(index: integer, include_file_header: boolean)
    local current = stops[index]
    if current == nil then
      table.insert(out, string.format("D%d is not present in this generation.\n", index))
      return
    end
    if include_file_header and #(current.header or {}) > 0 then
      table.insert(out, table.concat(current.header, "\n") .. "\n")
    end
    table.insert(
      out,
      string.format(
        "\27[1;36m── D%d · %s · @@ -%d,%d +%d,%d @@ · +%d/-%d ──\27[0m\n",
        index,
        labels.safe_label(current.file),
        current.old_start as integer,
        current.old_count as integer,
        current.new_start as integer,
        current.new_count as integer,
        current.adds as integer,
        current.dels as integer
      )
    )
    table.insert(out, table.concat(current.text, "\n") .. "\n")
  end

  local first, last = 1, #stops
  if stop ~= nil then
    local requested_stop = stop as integer
    first, last = requested_stop, requested_stop
  end
  for i = first, last do
    local current = stops[i]
    local include = current ~= nil and #(current.header or {}) > 0
    append_stop(i, include)
  end
  return table.concat(out)
end

function M.clamp_review_width(rex_value: Rex, anchor_id: string | nil, review_id: string | nil): boolean
  local anchor = rex_adapter.terminal_size(rex_value, anchor_id)
  local review = rex_adapter.terminal_size(rex_value, review_id)
  if anchor == nil or review == nil then return false end
  local existing_anchor = anchor as types.TerminalSize
  local existing_review = review as types.TerminalSize
  local ratio, _, diff_columns = M.size_ratio(existing_anchor.columns + existing_review.columns)
  if ratio == nil or diff_columns == nil then return false end
  local column_delta = existing_review.columns - diff_columns
  if column_delta <= 1 and column_delta >= -1 then return true end
  local _, resize_err = rex_value.session.resize_pane({
    before_block_id = anchor_id,
    after_block_id = review_id,
    direction = "horizontal",
    ratio = ratio,
  })
  if resize_err ~= nil then
    rex_value.log("warn", "could not resize review: " .. tostring(resize_err))
  end
  return false
end

function M.open_pager(
  rex_value: Rex,
  config: types.Config,
  scope_id: string,
  stop: number | nil,
  generation: number,
  digest: string,
  review_columns: number | nil
): string | nil, string | nil
  local anchor_id = config.anchor_id
  local anchor_size = rex_adapter.terminal_size(rex_value, anchor_id)
  if anchor_size == nil or anchor_id == nil then return nil, "could not read originating pane size" end
  local existing_anchor_size = anchor_size as types.TerminalSize
  local total_columns = existing_anchor_size.columns + (review_columns or 0)
  local ratio, ratio_err = M.size_ratio(total_columns)
  if ratio == nil then return nil, ratio_err end

  local argv = config_mod.command_argv(config, "render", scope_id, stop)
  table.insert(argv, "generation=" .. generation)
  table.insert(argv, "expected_digest=" .. digest)
  table.insert(argv, "anchor=" .. anchor_id)
  local layout = rex_value.layout.block({
    flavor = "com.superlogical.terminal.shell",
    options = {
      command = { "sh", "-c", util.sh_quote_all(argv) .. " | less -R" },
      cwd = config.toplevel,
    },
    label = config.label,
  })
  local created, err = rex_value.session.new_split({
    anchor_id = anchor_id,
    direction = "horizontal",
    side = "after",
    ratio = ratio,
    focus = false,
    layout = layout,
  })
  if created == nil then return nil, "session.new_split failed: " .. tostring(err) end
  local new_split = created as types.NewSplitResult
  local block_id = new_split.block_ids[1]
  local _, disown_err = rex_value.session.disown_block({ block_ids = { block_id } })
  if disown_err ~= nil then
    rex_adapter.close_block(rex_value, block_id)
    return nil, "session.disown_block failed: " .. disown_err
  end

  local label = labels.display_label(
    config.label,
    scope_id,
    labels.view_name(stop),
    generation,
    digest,
    labels.STATE_RENDERING
  )
  local set_label_result = rex_adapter.set_review_label as function(Rex, string, string): string | nil
  local ok_label, label_err = pcall(set_label_result, rex_value, block_id, label)
  if not ok_label then
    rex_adapter.close_block(rex_value, block_id)
    return nil, "could not label review block: " .. tostring(label_err)
  end
  return block_id, nil
end

local function set_final_label(
  rex_value: Rex,
  config: types.Config,
  scope_id: string,
  view: string,
  generation: number,
  digest: string,
  review_id: string
)
  local label = labels.display_label(config.label, scope_id, view, generation, digest)
  pcall(rex_adapter.set_review_label, rex_value, review_id, label)
end

function M.render_mode(rex_value: Rex, args: types.Args, current_block_id: string, entrypoint: string)
  local config = config_mod.from_args(rex_value, args, current_block_id, entrypoint)
  local review_id = current_block_id
  local generation = assert(tonumber(args.generation), "render requires generation")
  local expected_digest = assert(args.expected_digest, "render requires expected_digest")
  local scope_id = assert(config.display_scope, "render requires display_scope")
  local stop_ok, stop_or_err = pcall(config_mod.validate_stop, config.stop)
  local stop: number | nil = nil
  if stop_ok then stop = stop_or_err as number end
  local view = labels.view_name(stop)

  local function render_error(message: string | number | nil)
    local label = labels.display_label(
      config.label,
      scope_id,
      view,
      generation,
      expected_digest,
      labels.STATE_RENDER_ERROR
    )
    pcall(rex_adapter.set_review_label, rex_value, review_id, label)
    io.write("Review error: " .. tostring(message) .. "\n")
  end

  local _, disown_err = rex_value.session.disown_block({ block_ids = { review_id } })
  if disown_err ~= nil then
    rex_value.log("warn", "could not disown render block: " .. tostring(disown_err))
  end

  if not stop_ok then
    render_error(stop_or_err as string | number | nil)
    return
  end

  local attempts = 0
  while not M.clamp_review_width(rex_value, config.anchor_id, review_id) do
    if
      rex_adapter.terminal_size(rex_value, config.anchor_id) == nil
      or rex_adapter.terminal_size(rex_value, review_id) == nil
    then
      render_error("review pane or originating pane closed before sizing completed")
      return
    end
    attempts = attempts + 1
    if attempts >= 100 then
      render_error("could not apply the target review width")
      return
    end
    rex_value.sleep(0.1)
  end

  local captured, stops, capture_err = git.capture_and_parse(rex_value, config)
  if captured == nil or stops == nil then
    render_error(capture_err)
    return
  end
  local captured_diff = captured as types.CapturedDiff
  local parsed_stops = stops as {types.Stop}
  if stop ~= nil and stop > #parsed_stops then
    set_final_label(rex_value, config, scope_id, view, generation, captured_diff.digest, review_id)
    io.write("D" .. stop .. " is not present in this generation.\n")
    return
  end
  set_final_label(rex_value, config, scope_id, view, generation, captured_diff.digest, review_id)
  io.write(M.render_snapshot(parsed_stops, generation, captured_diff.digest, stop))
end

return M
