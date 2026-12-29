local source = debug.getinfo(1, "S").source
local entrypoint = source:sub(1, 1) == "@" and source:sub(2) or source
if entrypoint:sub(1, 1) ~= "/" then
  local pwd = assert(rex.exec({ "pwd" }))
  entrypoint = tostring(pwd.stdout):gsub("%s+$", "") .. "/" .. entrypoint
end

local root = entrypoint:match("^(.*)/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local app = require("rex_review_diff.app")
return app.run(rex, rex.args, rex.block_id, entrypoint)
