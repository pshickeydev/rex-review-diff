local labels = require("rex_review_diff.labels")

local M = {}

function M.walk_blocks(view, visitor)
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        local result = visitor(block, window, layer)
        if result ~= nil then return result, window, layer end
      end
    end
  end
  return nil
end

function M.block_exists(rex, block_id)
  local view = rex.session.view({})
  if view == nil then return true end
  local found = M.walk_blocks(view, function(block)
    if block.block_id == block_id then return true end
  end)
  return found ~= nil
end

function M.window_of_block(rex, block_id)
  local view = rex.session.view({})
  if view == nil then return nil end
  local _, window = M.walk_blocks(view, function(block)
    if block.block_id == block_id then return true end
  end)
  if window == nil then return nil end
  return window.window_id
end

function M.find_review(rex, label)
  local view, err = rex.session.view({})
  if view == nil then error("session.view failed: " .. tostring(err), 0) end
  local found
  M.walk_blocks(view, function(block)
    local info = labels.parse_display_label(block.label)
    if info ~= nil and info.base == label then
      if found ~= nil then error("more than one review uses label " .. label, 0) end
      found = info
      found.block_id = block.block_id
    end
  end)
  return found
end

function M.terminal_size(rex, block_id)
  if block_id == nil then return nil end
  local block = rex.block(block_id)
  if block == nil then return nil end
  return (block:size({}))
end

function M.close_block(rex, block_id)
  return rex.call("block.close", { block_id = block_id, session_id = rex.session_id })
end

function M.set_review_label(rex, block_id, label)
  if #label > labels.MAX_REX_LABEL_BYTES then
    error("computed review label exceeds Rex's 128-byte limit; use a shorter label", 0)
  end
  local result, err = rex.session.set_block_label({ block_id = block_id, label = label })
  if result == nil then error("could not label review block: " .. tostring(err), 0) end
end

return M
