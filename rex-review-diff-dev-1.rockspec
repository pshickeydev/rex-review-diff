rockspec_format = "3.0"
package = "rex-review-diff"
version = "dev-1"
source = {
  url = "git://github.com/pshickeydev/rex-review-diff",
}
description = {
  summary = "Development dependency pins for rex-review-diff",
  detailed = "Build-time dependency pins for the Teal conversion; not a runtime package.",
  homepage = "https://github.com/pshickeydev/rex-review-diff",
  license = "MIT",
}
dependencies = {
  "lua >= 5.1, < 5.2",
  "argparse == 0.7.2-1",
  "compat53 == 0.15.1-1",
  "luafilesystem == 1.9.0-1",
  "luasystem == 0.7.1-1",
  "tl == 0.24.8-1",
  "cyan == 0.4.1-1",
}
build = {
  type = "command",
  build_command = "true",
  install_command = "true",
}
