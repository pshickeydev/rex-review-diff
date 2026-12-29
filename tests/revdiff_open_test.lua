local t = require("tests.helpers")
local revdiff = require("rex_review_diff.revdiff")

local function fake_rex(options)
  options = options or {}
  local rex = {
    session_id = "session-id",
    dir = "/tmp/revdiff-open-test",
    rc = "",
    cleaned = {},
    closed = {},
    helpers = {},
    logs = {},
  }

  rex.layout = {
    block = function(layout)
      return layout
    end,
  }
  rex.session = {
    view = function()
      return {
        windows = {
          {
            window_id = "anchor-window",
            layers = {
              { blocks = { { block_id = "anchor-block", label = "origin" } } },
            },
          },
        },
      }
    end,
    new_layer = function(args)
      rex.layer = args
      return { block_ids = { "review-block" } }
    end,
    set_block_label = function(args)
      rex.label = args
      if options.label_error then error(options.label_error, 0) end
      return {}
    end,
  }
  rex.call = function(method, args)
    table.insert(rex.closed, {
      method = method,
      block_id = args.block_id,
      session_id = args.session_id,
    })
  end
  rex.log = function(level, message)
    table.insert(rex.logs, { level = level, message = message })
  end

  local exec = {}
  exec.start = function(argv, start_options)
    table.insert(rex.helpers, { argv = argv, options = start_options })
    return { ok = true }
  end
  setmetatable(exec, {
    __call = function(_, argv, exec_options)
      local command = argv[3] or ""
      if command:find("mktemp -d", 1, true) then
        return { ok = true, stdout = rex.dir }
      end
      if command:find("cat >", 1, true) and command:find(rex.dir .. "/spool.diff", 1, true) then
        rex.spool_options = exec_options
        return { ok = true }
      end
      if command:find(rex.dir .. "/empty.ini", 1, true) then return { ok = true } end
      if command:find("cat ", 1, true) and command:find(rex.dir .. "/rc", 1, true) then
        return { ok = true, stdout = rex.rc }
      end
      if command:find("rm -rf --", 1, true) then
        t.eq(command:find(rex.dir, 1, true) ~= nil, true)
        rex.cleaned[rex.dir] = true
        return { ok = true }
      end
      error("unexpected command: " .. command)
    end,
  })
  rex.exec = exec
  return rex
end

local function open_review(rex)
  return revdiff.open_review(rex, {
    anchor_id = "anchor-block",
    entrypoint = "/tmp/review-diff.lua",
    label = "Review",
    toplevel = "/tmp/project",
  }, {
    bin = "/usr/bin/revdiff",
    plain = "diff --git a/a.txt b/a.txt\n",
    scope_id = "0123456789abcdef",
    view = "full",
    generation = 1,
    digest = "abcdef1234567890",
  })
end

local function assert_review_cleanup_helper(rex)
  local helper = rex.helpers[1]
  t.eq(helper ~= nil, true)
  t.eq(t.contains(helper.argv, "tmpdir=" .. rex.dir), true)
  t.eq(t.contains(helper.argv, "block=review-block"), true)
  t.eq(helper.options.detach, true)
end

t.test("open_review cleans up when the new review closes before writing rc", function()
  local rex = fake_rex()

  t.throws(
    function()
      open_review(rex)
    end,
    "revdiff review was closed or replaced before it completed"
  )

  t.eq(rex.layer.window_id, "anchor-window")
  t.eq(rex.cleaned[rex.dir], true)
  t.deep_eq(rex.closed, {})
  assert_review_cleanup_helper(rex)
end)

t.test("open_review closes only the new review and preserves label errors", function()
  local rex = fake_rex({ label_error = "original label error" })

  local err = t.throws(function()
    open_review(rex)
  end)

  t.eq(tostring(err), "original label error")
  t.eq(rex.label.block_id, "review-block")
  t.deep_eq(rex.closed, {
    {
      method = "block.close",
      block_id = "review-block",
      session_id = "session-id",
    },
  })
  t.eq(rex.cleaned[rex.dir], true)
  assert_review_cleanup_helper(rex)
end)
