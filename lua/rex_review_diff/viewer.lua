local config_mod = require("rex_review_diff.config")
local git = require("rex_review_diff.git")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local util = require("rex_review_diff.util")

local M = {}

local REVIEW_MIN_COLUMNS = 100
local AGENT_MIN_COLUMNS = 60

function M.size_ratio(total_columns)
  local diff_columns = math.min(REVIEW_MIN_COLUMNS, total_columns - AGENT_MIN_COLUMNS)
  if diff_columns <= 0 then
    return nil, "pane is too narrow: need more than " .. AGENT_MIN_COLUMNS .. " columns"
  end
  return (total_columns - diff_columns) / total_columns, nil, diff_columns
end

function M.render_snapshot(stops, generation, digest, stop, error_text)
  local out = {
    string.format(
      "\27[1mReview R%d · %s · D<n> references use the latest generation · live updates\27[0m\n",
      generation,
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

  local function append_stop(index, include_file_header)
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
        current.old_start,
        current.old_count,
        current.new_start,
        current.new_count,
        current.adds,
        current.dels
      )
    )
    table.insert(out, table.concat(current.text, "\n") .. "\n")
  end

  local first, last = 1, #stops
  if stop ~= nil then
    first, last = stop, stop
  end
  for i = first, last do
    local current = stops[i]
    local include = current ~= nil and #(current.header or {}) > 0
    append_stop(i, include)
  end
  return table.concat(out)
end

function M.clamp_review_width(rex, anchor_id, review_id)
  local anchor = rex_adapter.terminal_size(rex, anchor_id)
  local review = rex_adapter.terminal_size(rex, review_id)
  if anchor == nil or review == nil then return false end
  local ratio, _, diff_columns = M.size_ratio(anchor.columns + review.columns)
  if ratio == nil then return false end
  if math.abs(review.columns - diff_columns) <= 1 then return true end
  local _, resize_err = rex.session.resize_pane({
    before_block_id = anchor_id,
    after_block_id = review_id,
    direction = "horizontal",
    ratio = ratio,
  })
  if resize_err ~= nil then
    rex.log("warn", "could not resize review: " .. tostring(resize_err))
  end
  return false
end

function M.open_pager(rex, config, scope_id, stop, generation, digest, review_columns)
  local anchor_size = rex_adapter.terminal_size(rex, config.anchor_id)
  if anchor_size == nil then return nil, "could not read originating pane size" end
  local total_columns = anchor_size.columns + (review_columns or 0)
  local ratio, ratio_err = M.size_ratio(total_columns)
  if ratio == nil then return nil, ratio_err end

  local argv = config_mod.command_argv(config, "render", scope_id, stop)
  table.insert(argv, "generation=" .. generation)
  table.insert(argv, "expected_digest=" .. digest)
  table.insert(argv, "anchor=" .. config.anchor_id)
  local layout = rex.layout.block({
    flavor = "com.superlogical.terminal.shell",
    options = {
      command = { "sh", "-c", util.sh_quote_all(argv) .. " | less -R" },
      cwd = config.toplevel,
    },
    label = config.label,
  })
  local created, err = rex.session.new_split({
    anchor_id = config.anchor_id,
    direction = "horizontal",
    side = "after",
    ratio = ratio,
    focus = false,
    layout = layout,
  })
  if created == nil then return nil, "session.new_split failed: " .. tostring(err) end
  local block_id = created.block_ids[1]
  local _, disown_err = rex.session.disown_block({ block_ids = { block_id } })
  if disown_err ~= nil then
    rex_adapter.close_block(rex, block_id)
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
  local ok_label, label_err = pcall(rex_adapter.set_review_label, rex, block_id, label)
  if not ok_label then
    rex_adapter.close_block(rex, block_id)
    return nil, "could not label review block: " .. tostring(label_err)
  end
  return block_id, nil
end

local function set_final_label(rex, config, scope_id, view, generation, digest, review_id)
  local label = labels.display_label(config.label, scope_id, view, generation, digest)
  pcall(rex_adapter.set_review_label, rex, review_id, label)
end

function M.render_mode(rex, args, current_block_id, entrypoint)
  local config = config_mod.from_args(rex, args, current_block_id, entrypoint)
  local review_id = current_block_id
  local generation = assert(tonumber(args.generation), "render requires generation")
  local expected_digest = assert(args.expected_digest, "render requires expected_digest")
  local scope_id = assert(config.display_scope, "render requires display_scope")
  local stop_ok, stop_or_err = pcall(config_mod.validate_stop, config.stop)
  local stop = stop_ok and stop_or_err or nil
  local view = labels.view_name(stop)

  local function render_error(message)
    local label = labels.display_label(
      config.label,
      scope_id,
      view,
      generation,
      expected_digest,
      labels.STATE_RENDER_ERROR
    )
    pcall(rex_adapter.set_review_label, rex, review_id, label)
    io.write("Review error: " .. tostring(message) .. "\n")
  end

  local _, disown_err = rex.session.disown_block({ block_ids = { review_id } })
  if disown_err ~= nil then
    rex.log("warn", "could not disown render block: " .. tostring(disown_err))
  end

  if not stop_ok then
    render_error(stop_or_err)
    return
  end

  local attempts = 0
  while not M.clamp_review_width(rex, config.anchor_id, review_id) do
    if
      rex_adapter.terminal_size(rex, config.anchor_id) == nil
      or rex_adapter.terminal_size(rex, review_id) == nil
    then
      render_error("review pane or originating pane closed before sizing completed")
      return
    end
    attempts = attempts + 1
    if attempts >= 100 then
      render_error("could not apply the target review width")
      return
    end
    rex.sleep(0.1)
  end

  local captured, stops, capture_err = git.capture_and_parse(rex, config)
  if captured == nil then
    render_error(capture_err)
    return
  end
  if stop ~= nil and stop > #stops then
    set_final_label(rex, config, scope_id, view, generation, captured.digest, review_id)
    io.write("D" .. stop .. " is not present in this generation.\n")
    return
  end
  set_final_label(rex, config, scope_id, view, generation, captured.digest, review_id)
  io.write(M.render_snapshot(stops, generation, captured.digest, stop))
end

return M
