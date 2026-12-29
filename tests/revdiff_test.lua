local t = require("tests.helpers")
local revdiff = require("rex_review_diff.revdiff")

local function temp_rex(cleanup_ok)
  local rex = { cleaned = 0, logs = {} }
  rex.exec = function(argv)
    local command = argv[3] or ""
    if command:find("mktemp -d", 1, true) then
      return { ok = true, stdout = "/tmp/review-test\n" }
    end
    if command:find("rm -rf", 1, true) then
      rex.cleaned = rex.cleaned + 1
      if cleanup_ok then return { ok = true } end
      return { ok = false, stderr = "denied" }
    end
    error("unexpected command: " .. command)
  end
  rex.log = function(level, message)
    table.insert(rex.logs, { level = level, message = message })
  end
  return rex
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
  local rex = temp_rex(true)
  local result = revdiff.with_temp_dir(rex, function(dir)
    t.eq(dir, "/tmp/review-test")
    return "result"
  end)
  t.eq(result, "result")
  t.eq(rex.cleaned, 1)
end)

t.test("temp dir is removed after an error", function()
  local rex = temp_rex(true)
  local ok, err = pcall(function()
    revdiff.with_temp_dir(rex, function()
      error("boom", 0)
    end)
  end)
  t.eq(ok, false)
  t.eq(tostring(err), "boom")
  t.eq(rex.cleaned, 1)
end)

t.test("temp dir removal failures are visible", function()
  local rex = temp_rex(false)
  local result = revdiff.with_temp_dir(rex, function()
    return "result"
  end)
  t.eq(result, "result")
  t.eq(rex.cleaned, 1)
  t.eq(#rex.logs, 1)
  t.eq(rex.logs[1].message:find("denied", 1, true) ~= nil, true)
end)

t.test("stale cleanup retains the marker guard and closes the review", function()
  local rex = { commands = {}, closes = {}, session_id = "session" }
  rex.exec = function(argv)
    local command = argv[3] or ""
    table.insert(rex.commands, command)
    if command:find("rm -rf", 1, true) then return { ok = true } end
    if command:find("now=$(date", 1, true) then return { ok = true, stdout = "stale\n" } end
    if command:find("test -f", 1, true) then return { ok = true } end
    error("unexpected command: " .. command)
  end
  rex.call = function(method, args)
    table.insert(rex.closes, { method = method, args = args })
  end
  rex.sleep = function() end
  rex.log = function() end

  revdiff.cleanup_mode(rex, { tmpdir = "/tmp/marked", block = "review" })
  t.eq(#rex.closes, 1)
  t.eq(rex.closes[1].args.block_id, "review")
  local cleanup_command = rex.commands[#rex.commands]
  t.eq(cleanup_command:find(".rex-review-diff-cleanup", 1, true) ~= nil, true)
  t.eq(cleanup_command:find("rm -rf", 1, true) ~= nil, true)
end)
