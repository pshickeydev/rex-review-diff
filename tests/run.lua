local source = debug.getinfo(1, "S").source
local path = source:sub(1, 1) == "@" and source:sub(2) or source
local tests_dir = path:match("^(.*)/[^/]+$") or "."
local root = tests_dir:match("^(.*)/[^/]+$") or "."
package.path = root
  .. "/lua/?.lua;"
  .. root
  .. "/lua/?/init.lua;"
  .. root
  .. "/?.lua;"
  .. package.path

local helpers = require("tests.helpers")
require("tests.core_test")
require("tests.viewer_test")
require("tests.git_config_test")
require("tests.rex_adapter_test")
require("tests.revdiff_test")
require("tests.revdiff_open_test")
require("tests.app_test")
require("tests.watcher_test")
helpers.run()
