local t = require("tests.helpers")
local revdiff = require("rex_review_diff.revdiff")

local type Table = {any:any}

local function temp_rex(cleanup_ok: boolean): Table
  local rex_double: Table = { cleaned = 0, logs = {} }
  rex_double.exec = function(argv: Table): Table
    local command = (argv[3] or "") as string
    if command:find("mktemp -d", 1, true) then
      return { ok = true, stdout = "/tmp/review-test\n" }
    end
    if command:find("rm -rf", 1, true) then
      rex_double.cleaned = (rex_double.cleaned as number) + 1
      if cleanup_ok then return { ok = true } end
      return { ok = false, stderr = "denied" }
    end
    error("unexpected command: " .. command)
  end
  rex_double.log = function(level: string, message: string)
    table.insert(rex_double.logs as {Table}, { level = level, message = message } as Table)
  end
  return rex_double
end

t.test(
  "revdiff timing matches the documented heartbeat and deadline contract",
  function()
    t.deep_eq(revdiff.TIMING, {
      parent_wait_seconds = 5,
      parent_deadline_seconds = 3600,
      helper_poll_seconds = 3,
      helper_stale_seconds = 20,
      helper_deadline_seconds = 7200,
    })
  end
)

t.test("temp dir is removed after success", function()
  local rex_double: Table = temp_rex(true)
  local result = revdiff.with_temp_dir(rex_double as Rex, function(dir: string): string
    t.eq(dir, "/tmp/review-test")
    return "result"
  end)
  t.eq(result, "result")
  t.eq(rex_double.cleaned, 1)
end)

t.test("temp dir is removed after an error", function()
  local rex_double: Table = temp_rex(true)
  local ok, err = pcall((function()
    revdiff.with_temp_dir(rex_double as Rex, function(): string
      error("boom", 0)
    end)
  end) as function(...: any): any...)
  t.eq(ok, false)
  t.eq(tostring(err), "boom")
  t.eq(rex_double.cleaned, 1)
end)

t.test("temp dir removal failures are visible", function()
  local rex_double: Table = temp_rex(false)
  local result = revdiff.with_temp_dir(rex_double as Rex, function(): string
    return "result"
  end)
  t.eq(result, "result")
  t.eq(rex_double.cleaned, 1)
  local logs = rex_double.logs as {Table}
  t.eq(#logs, 1)
  t.eq((logs[1].message as string):find("denied", 1, true) ~= nil, true)
end)

t.test("stale cleanup retains the marker guard and closes the review", function()
  local rex_double: Table = { commands = {}, closes = {}, session_id = "session" }
  rex_double.exec = function(argv: Table): Table
    local command = (argv[3] or "") as string
    table.insert(rex_double.commands as {string}, command)
    if command:find("rm -rf", 1, true) then return { ok = true } end
    if command:find("now=$(date", 1, true) then return { ok = true, stdout = "stale\n" } end
    if command:find("test -f", 1, true) then return { ok = true } end
    error("unexpected command: " .. command)
  end
  rex_double.call = function(method: string, args: Table)
    table.insert(rex_double.closes as {Table}, { method = method, args = args } as Table)
  end
  rex_double.sleep = function() end
  rex_double.log = function() end

  revdiff.cleanup_mode(rex_double as Rex, { tmpdir = "/tmp/marked", block = "review" })
  local closes = rex_double.closes as {Table}
  t.eq(#closes, 1)
  t.eq((closes[1].args as Table).block_id, "review")
  local commands = rex_double.commands as {string}
  local cleanup_command = commands[#commands]
  t.eq(cleanup_command:find(".rex-review-diff-cleanup", 1, true) ~= nil, true)
  t.eq(cleanup_command:find("rm -rf", 1, true) ~= nil, true)
end)
