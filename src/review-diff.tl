local source = debug.getinfo(1, "S").source
local entrypoint = source:sub(1, 1) == "@" and source:sub(2) or source
if entrypoint:sub(1, 1) ~= "/" then
  local pwd = assert(rex.exec({ "pwd" })) as Rex.ExecResult
  entrypoint = tostring(pwd.stdout):gsub("%s+$", "") .. "/" .. entrypoint
end

local root = entrypoint:match("^(.*)/[^/]+$") or "."
package.path = table.concat({
  root .. "/?.lua",
  root .. "/?/init.lua",
  package.path,
}, ";")

local app = require("rex_review_diff.app")
return app.run(rex, rex.args, rex.block_id, entrypoint)
