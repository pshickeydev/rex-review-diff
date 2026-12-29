local t = require("tests.helpers")
local config = require("rex_review_diff.config")
local git = require("rex_review_diff.git")
local types = require("rex_review_diff.types")

local type Table = {any:any}

t.test("tracked diff argv preserves selection flags", function()
  local argv = git.diff_argv({ staged = true, rev = "HEAD~1" })
  t.deep_eq(argv, {
    "git",
    "--no-pager",
    "diff",
    "--no-ext-diff",
    "--src-prefix=a/",
    "--dst-prefix=b/",
    "--color=always",
    "--cached",
    "--end-of-options",
    "HEAD~1",
    "--",
  })
end)

t.test("untracked diff argv uses the same builder", function()
  local argv = git.diff_argv(
    { staged = true, rev = "ignored" },
    { no_index = true, paths = { "/dev/null", "new file.txt" } }
  )
  t.deep_eq(argv, {
    "git",
    "--no-pager",
    "diff",
    "--no-ext-diff",
    "--src-prefix=a/",
    "--dst-prefix=b/",
    "--color=always",
    "--no-index",
    "--",
    "/dev/null",
    "new file.txt",
  })
end)

t.test("untracked capture appends and hashes the exact bytes", function()
  local calls: {Table} = {}
  local rex_double: Table = {}
  rex_double.exec = function(argv: Table, opts: Table): Table
    table.insert(calls, { argv = argv, opts = opts } as Table)
    if argv[2] == "ls-files" then return { ok = true, stdout = "new.txt\0" } end
    if argv[2] == "hash-object" then return { ok = true, stdout = "digest\n" } end
    if t.contains(argv as {any}, "--no-index") then return { code = 1, stdout = "new diff\n" } end
    if argv[3] == "diff" then return { code = 0, stdout = "tracked\n" } end
    error("unexpected argv")
  end
  local captured, err = git.capture_diff(rex_double as Rex, { toplevel = "/repo", untracked = true })
  t.eq(err, nil)
  local captured_diff = captured as types.CapturedDiff
  t.eq(captured_diff.raw, "tracked\nnew diff\n")
  t.eq(captured_diff.digest, "digest")
  local no_index_call: Table | nil
  local hash_call: Table | nil
  for _, call in ipairs(calls) do
    local call_argv = call.argv as Table
    if t.contains(call_argv as {any}, "--no-index") then no_index_call = call end
    if call_argv[2] == "hash-object" then hash_call = call end
  end
  t.eq(no_index_call ~= nil, true)
  local no_index_argv = (no_index_call as Table).argv as {any}
  t.eq(no_index_argv[#no_index_argv], "new.txt")
  t.eq(hash_call ~= nil, true)
  local hash_opts = (hash_call as Table).opts as Table
  t.eq(hash_opts.stdin, "tracked\nnew diff\n")
end)

t.test("review scope includes the originating anchor", function()
  local left = {
    toplevel = "/repo",
    staged = false,
    untracked = false,
    anchor_id = "anchor-a",
  }
  local right = {
    toplevel = "/repo",
    staged = false,
    untracked = false,
    anchor_id = "anchor-b",
  }
  t.eq(config.scope_parts(left) == config.scope_parts(right), false)
  t.eq(config.scope_parts(left):find("rex-review-diff-v3", 1, true) ~= nil, true)
end)

t.test("scope hashing does not mutate config", function()
  local seen_stdin: string | nil
  local rex_double: Table = {}
  rex_double.exec = function(_: Table, opts: Table): Table
    seen_stdin = opts.stdin as string
    return { ok = true, stdout = "scope-digest\n" }
  end
  local cfg = { toplevel = "/repo", anchor_id = "anchor-a", staged = false }
  local scope_id = config.scope_id(rex_double as Rex, cfg)
  t.eq(scope_id, "scope-digest")
  t.eq((cfg as types.Config).display_scope, nil)
  t.eq((seen_stdin as string):find("anchor-a", 1, true) ~= nil, true)
end)

t.test("supplied scope avoids another hash", function()
  local rex_double: Table = {}
  rex_double.exec = function(): Table | nil
    error("unexpected exec")
  end
  t.eq(config.scope_id(rex_double as Rex, { display_scope = "provided" }), "provided")
end)

t.test("stop validation accepts positive integers only", function()
  t.eq(config.validate_stop(nil), nil)
  t.eq(config.validate_stop("3"), 3)
  t.throws(function()
    config.validate_stop(0)
  end, "positive whole number")
  t.throws(function()
    config.validate_stop(-1)
  end, "positive whole number")
  t.throws(function()
    config.validate_stop(1.5)
  end, "positive whole number")
  t.throws(function()
    config.validate_stop("abc")
  end, "positive whole number")
end)

t.test("command argv forwards only the explicit validated stop", function()
  local cfg = {
    entrypoint = "/plugin/review-diff.lua",
    toplevel = "/repo",
    label = "Diff Review",
    staged = false,
    untracked = false,
    stop = "unvalidated",
  }
  local without_stop = config.command_argv(cfg, "watch", "scope", nil)
  t.eq(t.contains(without_stop, "stop=unvalidated"), false)
  local with_stop = config.command_argv(cfg, "watch", "scope", 2)
  t.eq(t.contains(with_stop, "stop=2"), true)
  t.eq(t.contains(with_stop, "display_scope=scope"), true)
end)

t.test("explicit anchor overrides the current block", function()
  local rex_double: Table = {}
  rex_double.exec = function(): Table
    return { ok = true, stdout = "/repo\n" }
  end
  local cfg = config.from_args(rex_double as Rex, { anchor = "explicit" }, "current", "/plugin/review-diff.lua")
  t.eq(cfg.anchor_id, "explicit")
  t.eq(cfg.entrypoint, "/plugin/review-diff.lua")
end)
