local labels = require("rex_review_diff.labels")
local types = require("rex_review_diff.types")

local M = {}

function M.exec(rex_value: Rex, argv: {string}, opts?: types.ExecOptions): types.ExecResult | nil, string | nil
  if opts == nil then return rex_value.exec(argv) end
  return rex_value.exec(argv, opts)
end

function M.start(rex_value: Rex, argv: {string}, opts?: types.StartOptions): types.StartResult | nil, string | nil
  if opts == nil then return rex_value.exec.start(argv) end
  return rex_value.exec.start(argv, opts)
end

function M.walk_blocks<T>(
  view: types.View,
  visitor: function(block: types.Block, window: types.Window, layer: types.Layer): T | nil
): T | nil, types.Window | nil, types.Layer | nil
  local windows = view.windows
  if windows then
    for _, window in ipairs(windows as {types.Window}) do
      local layers = window.layers
      if layers then
        for _, layer in ipairs(layers as {types.Layer}) do
          local blocks = layer.blocks
          if blocks then
            for _, block in ipairs(blocks as {types.Block}) do
              local result = visitor(block, window, layer)
              if result ~= nil then return result, window, layer end
            end
          end
        end
      end
    end
  end
  return nil
end

function M.block_exists(rex_value: Rex, block_id: string): boolean
  local view = rex_value.session.view({})
  if view == nil then return true end
  local found = M.walk_blocks(view as types.View, function(block: types.Block): boolean | nil
    if block.block_id == block_id then return true end
    return nil
  end)
  return found ~= nil
end

function M.window_of_block(rex_value: Rex, block_id: string): string | nil
  local view = rex_value.session.view({})
  if view == nil then return nil end
  local _, window = M.walk_blocks(view as types.View, function(block: types.Block): boolean | nil
    if block.block_id == block_id then return true end
    return nil
  end)
  if window == nil then return nil end
  return (window as types.Window).window_id
end

function M.find_review(rex_value: Rex, label: string): types.ParsedLabel | nil
  local view, err = rex_value.session.view({})
  if view == nil then error("session.view failed: " .. tostring(err), 0) end
  local found: types.ParsedLabel | nil = nil
  M.walk_blocks(view as types.View, function(block: types.Block): boolean | nil
    local info = labels.parse_display_label(tostring(block.label))
    if info then
      local parsed = info as types.ParsedLabel
      if parsed.base == label then
        if found ~= nil then error("more than one review uses label " .. label, 0) end
        parsed.block_id = block.block_id
        found = parsed
      end
    end
    return nil
  end)
  return found
end

function M.terminal_size(rex_value: Rex, block_id: string | nil): types.TerminalSize | nil
  if block_id == nil then return nil end
  local block = rex_value.block(block_id)
  if block == nil then return nil end
  local existing_block = block as types.Block
  return (existing_block:size({}))
end

function M.close_block(rex_value: Rex, block_id: string): types.CallResult | nil, string | nil
  return rex_value.call("block.close", { block_id = block_id, session_id = rex_value.session_id })
end

function M.set_review_label(rex_value: Rex, block_id: string, label: string)
  if #label > labels.MAX_REX_LABEL_BYTES then
    error("computed review label exceeds Rex's 128-byte limit; use a shorter label", 0)
  end
  local result, err = rex_value.session.set_block_label({ block_id = block_id, label = label })
  if result == nil then error("could not label review block: " .. tostring(err), 0) end
end

return M
