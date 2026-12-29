local M = {}

M.MAX_LABEL_BYTES = 48
M.MAX_REX_LABEL_BYTES = 128

local STATE_REFRESH_ERROR = "refresh error"
local STATE_RENDER_ERROR = "render error"
local STATE_RENDERING = "rendering"
local STATE_REVDIFF = "revdiff"

M.STATE_REFRESH_ERROR = STATE_REFRESH_ERROR
M.STATE_RENDER_ERROR = STATE_RENDER_ERROR
M.STATE_RENDERING = STATE_RENDERING
M.STATE_REVDIFF = STATE_REVDIFF

function M.view_name(stop)
  return stop ~= nil and ("D" .. stop) or "full"
end

function M.scope_key(scope_id)
  return scope_id:sub(1, 12)
end

function M.digest_key(digest)
  return tostring(digest):sub(1, 12)
end

function M.safe_label(text)
  return (tostring(text or "(unknown path)"):gsub("%c", "?"))
end

function M.display_label(label, scope_id, view, generation, digest, state)
  local text = label
    .. " · "
    .. M.scope_key(scope_id)
    .. " · "
    .. view
    .. " · R"
    .. generation
    .. " "
    .. M.digest_key(digest)
  if state then text = text .. " · " .. state end
  return text
end

-- Parse the fixed display-label grammar. States are matched ONLY at the end of
-- the label, after the digest; matching them anywhere let a user label
-- containing " · rendering" permanently stall the watcher.
function M.parse_display_label(text)
  text = tostring(text)
  -- Greedy base (.*) anchors on the last valid grammar boundary. Lazy (.-)
  -- can misparse labels containing hex tokens: "foo · abcdef · ..." would
  -- match scope="abcdef" instead of the real scope later in the label.
  local base, scope, view, generation, digest, rest =
    text:match("^(.*) · ([0-9a-f]+) · (.-) · R(%d+) ([0-9a-f]+)(.*)$")
  if base == nil or (view ~= "full" and not view:match("^D%d+$")) then return nil end
  -- rest is "" (no state) or " · <state>"; exactly one state is allowed.
  local state = rest:match("^ · (.*)$")
  if state == nil and rest ~= "" then return nil end
  if
    state ~= nil
    and state ~= ""
    and state ~= STATE_REFRESH_ERROR
    and state ~= STATE_RENDER_ERROR
    and state ~= STATE_RENDERING
    and state ~= STATE_REVDIFF
  then
    return nil
  end
  return {
    base = base,
    scope = scope,
    view = view,
    generation = tonumber(generation),
    digest = digest,
    refresh_error = state == STATE_REFRESH_ERROR,
    render_error = state == STATE_RENDER_ERROR,
    pending = state == STATE_RENDERING,
    is_revdiff = state == STATE_REVDIFF,
    state = state,
  }
end

return M
