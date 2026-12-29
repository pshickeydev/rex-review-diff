local types = require("rex_review_diff.types")

local record M
  MAX_LABEL_BYTES: number
  MAX_REX_LABEL_BYTES: number
  STATE_REFRESH_ERROR: string
  STATE_RENDER_ERROR: string
  STATE_RENDERING: string
  STATE_REVDIFF: string
  view_name: function(stop?: number): string
  scope_key: function(scope_id: string): string
  digest_key: function(digest: string | number): string
  safe_label: function(text?: string | number): string
  display_label: function(label: string, scope_id: string, view: string, generation: number, digest: string | number, state?: string): string
  parse_display_label: function(text: string): types.ParsedLabel | nil
end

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

function M.view_name(stop?: number): string
  return stop ~= nil and ("D" .. stop) or "full"
end

function M.scope_key(scope_id: string): string
  return scope_id:sub(1, 12)
end

function M.digest_key(digest: string | number): string
  return tostring(digest):sub(1, 12)
end

function M.safe_label(text?: string | number): string
  return (tostring(text or "(unknown path)"):gsub("%c", "?"))
end

function M.display_label(
  label: string,
  scope_id: string,
  view: string,
  generation: number,
  digest: string | number,
  state?: string
): string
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
function M.parse_display_label(text: string): types.ParsedLabel | nil
  text = tostring(text)
  -- Greedy base (.*) anchors on the last valid grammar boundary. Lazy (.-)
  -- can misparse labels containing hex tokens: "foo · abcdef · ..." would
  -- match scope="abcdef" instead of the real scope later in the label.
  local display_pattern <const> = "^(.*) · ([0-9a-f]+) · (.-) · R(%d+) ([0-9a-f]+)(.*)$"
  local base, scope, view, generation, digest, rest = text:match(display_pattern)
  if base == nil or scope == nil or view == nil or generation == nil or digest == nil or rest == nil then
    return nil
  end
  if view ~= "full" and not view:match("^D%d+$") then return nil end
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
  local generation_number = assert(tonumber(generation))
  return {
    base = base,
    scope = scope,
    view = view,
    generation = generation_number,
    digest = digest,
    refresh_error = state == STATE_REFRESH_ERROR,
    render_error = state == STATE_RENDER_ERROR,
    pending = state == STATE_RENDERING,
    is_revdiff = state == STATE_REVDIFF,
    state = state,
  }
end

return M
