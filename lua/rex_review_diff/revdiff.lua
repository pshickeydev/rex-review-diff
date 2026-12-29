local diff = require("rex_review_diff.diff")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local util = require("rex_review_diff.util")

local M = {}

M.TIMING = {
  parent_wait_seconds = 5,
  parent_deadline_seconds = 3600,
  helper_poll_seconds = 3,
  helper_stale_seconds = 20,
  helper_deadline_seconds = 7200,
}

local function revdiff_env_override()
  local value = tostring(os.getenv("REX_REVIEW_DIFF_REVDIFF") or "auto"):lower()
  value = (value:gsub("^%s*(.-)%s*$", "%1"))
  if value == "" or value == "auto" then return "auto" end
  if value == "0" or value == "false" or value == "no" or value == "off" then return "off" end
  if value == "1" or value == "true" or value == "yes" or value == "on" then return "on" end
  error("invalid REX_REVIEW_DIFF_REVDIFF value: " .. value, 0)
end

local function revdiff_probe(rex)
  local result = rex.exec({
    "sh",
    "-c",
    'p=$(command -v revdiff 2>/dev/null); [ -n "$p" ] && [ -x "$p" ] && printf "%s" "$p"',
  })
  if result == nil or not result.ok then return nil end
  local bin = util.trim(result.stdout)
  if bin == "" or bin:sub(1, 1) ~= "/" then return nil end
  return bin
end

function M.probe(rex)
  return revdiff_probe(rex)
end

function M.select_backend(stops_count, bin)
  local override = revdiff_env_override()
  if override == "off" then return "less" end
  if bin == nil then
    if override == "on" then return nil, "revdiff not found" end
    return "less"
  end
  if stops_count == 0 then return "less" end
  return "revdiff"
end

local function tmp_dir(rex)
  local result, err = rex.exec({
    "sh",
    "-c",
    'umask 077 && d=$(mktemp -d) && date +%s > "$d/hb" && '
      .. 'touch "$d/.rex-review-diff-cleanup" && printf "%s" "$d"',
  })
  if result == nil or not result.ok then
    return nil, "could not create temp dir: " .. tostring(err or (result and result.stderr))
  end
  return util.trim(result.stdout), nil
end

local function tmp_cleanup(rex, dir, require_marker)
  if dir == nil then return true, nil end
  local command
  if require_marker then
    command = "test -f "
      .. util.shell_quote(dir .. "/.rex-review-diff-cleanup")
      .. " && rm -rf -- "
      .. util.shell_quote(dir)
  else
    command = "rm -rf -- " .. util.shell_quote(dir)
  end
  local result, err = rex.exec({ "sh", "-c", command })
  if result == nil or not result.ok then
    return nil, tostring(err or (result and result.stderr) or "cleanup failed")
  end
  return true, nil
end

local function log_cleanup_failure(rex, dir, err)
  rex.log("warn", "could not remove temp dir " .. tostring(dir) .. ": " .. tostring(err))
end

function M.with_temp_dir(rex, fn)
  local dir, dir_err = tmp_dir(rex)
  if dir == nil then error(dir_err, 0) end
  local ok, result = xpcall(function()
    return fn(dir)
  end, function(err)
    return err
  end)
  local cleaned, cleanup_err = tmp_cleanup(rex, dir, false)
  if not cleaned then log_cleanup_failure(rex, dir, cleanup_err) end
  if not ok then error(result, 0) end
  return result
end

local function write_spool(rex, dir, plain)
  local result, err = rex.exec(
    { "sh", "-c", "umask 077 && cat > " .. util.shell_quote(dir .. "/spool.diff") },
    { stdin = plain }
  )
  if result == nil or not result.ok then
    return nil, "could not write spool: " .. tostring(err or (result and result.stderr))
  end
  return true, nil
end

local function read_file_text(rex, path, tolerate_missing)
  if tolerate_missing then
    local result, err = rex.exec({
      "sh",
      "-c",
      "cat " .. util.shell_quote(path) .. " 2>/dev/null || true",
    })
    if result == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
    return result.stdout or "", nil
  end
  local result, err = rex.exec({ "sh", "-c", "cat " .. util.shell_quote(path) })
  if result == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
  if
    not result.ok
    or (result.stdout == nil and result.stderr ~= nil and util.trim(result.stderr) ~= "")
  then
    return nil, "could not read " .. path .. ": " .. util.trim(result.stderr or "")
  end
  return result.stdout or "", nil
end

local function touch_empty_ini(rex, dir)
  local result = rex.exec({ "sh", "-c", ": > " .. util.shell_quote(dir .. "/empty.ini") })
  return result ~= nil and result.ok
end

local function revdiff_block_command(dir, bin)
  local spool = dir .. "/spool.diff"
  local rc = dir .. "/rc"
  local annotations = dir .. "/annotations.md"
  local errlog = dir .. "/err.log"
  local ini = dir .. "/empty.ini"
  local history = dir .. "/history"
  local command = table.concat({
    "env $(for v in $(env | sed -n 's/^\\(REVDIFF_[^=][^=]*\\)=.*/\\1/p'); do "
      .. "printf ' -u %s' \"$v\"; done) "
      .. "REVDIFF_EXIT_CODE_ON_ANNOTATIONS=true "
      .. util.shell_quote(bin)
      .. " --stdin --stdin-name=review.diff",
    "--config=" .. util.shell_quote(ini),
    "--history-dir=" .. util.shell_quote(history),
    "--output=" .. util.shell_quote(annotations),
    "-- < " .. util.shell_quote(spool),
    "2>" .. util.shell_quote(errlog),
  }, " ")
  return command
    .. "; rc=$?; printf '%s' \"$rc\" > "
    .. util.shell_quote(rc)
    .. ".tmp && mv "
    .. util.shell_quote(rc)
    .. ".tmp "
    .. util.shell_quote(rc)
end

local function start_cleanup_helper(rex, entrypoint, dir, block_id)
  local argv = { "rex", "do", entrypoint, "mode=cleanup", "tmpdir=" .. dir }
  if block_id ~= nil then table.insert(argv, "block=" .. block_id) end
  local started, err = rex.exec.start(argv, { detach = true, stdout = false, stderr = false })
  if started == nil then
    rex.log("warn", "could not start cleanup helper: " .. tostring(err))
  end
end

function M.open_review(rex, config, request)
  if config.anchor_id == nil then error("review requires the originating Rex block", 0) end
  assert(request.plain ~= nil, "revdiff review requires plain diff")
  local window_id = rex_adapter.window_of_block(rex, config.anchor_id)
  if window_id == nil then error("could not resolve originating window", 0) end

  return M.with_temp_dir(rex, function(dir)
    local plain = diff.build_plain(request.plain)
    if plain == "" then error("revdiff review has no plain diff to display", 0) end

    local ok_write, spool_err = write_spool(rex, dir, plain)
    if not ok_write then error(spool_err, 0) end
    if not touch_empty_ini(rex, dir) then
      error("could not create empty config for revdiff", 0)
    end

    local inner = revdiff_block_command(dir, request.bin)
    local layout = rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = {
        command = { "sh", "-c", inner },
        cwd = config.toplevel,
      },
      label = config.label,
    })
    local created, err = rex.session.new_layer({
      window_id = window_id,
      bounds = { x = 0.08, y = 0.06, w = 0.84, h = 0.88 },
      focus = true,
      layout = layout,
    })
    if created == nil then error("session.new_layer failed: " .. tostring(err), 0) end
    local review_id = created.block_ids and created.block_ids[1]
    if review_id == nil then error("session.new_layer returned no block", 0) end

    start_cleanup_helper(rex, config.entrypoint, dir, review_id)

    local label = labels.display_label(
      config.label,
      request.scope_id,
      request.view,
      request.generation,
      request.digest,
      labels.STATE_REVDIFF
    )
    local ok_label, label_err = pcall(rex_adapter.set_review_label, rex, review_id, label)
    if not ok_label then
      rex_adapter.close_block(rex, review_id)
      error(label_err, 0)
    end

    local deadline = os.time() + M.TIMING.parent_deadline_seconds
    local closed = not rex_adapter.block_exists(rex, review_id)
    while not closed do
      rex.exec({ "sh", "-c", "date +%s > " .. util.shell_quote(dir .. "/hb") })
      if
        rex.wait("block_closed", { block_id = review_id }, M.TIMING.parent_wait_seconds) ~= nil
      then
        closed = true
      elseif not rex_adapter.block_exists(rex, review_id) then
        closed = true
      else
        local rc_probe = read_file_text(rex, dir .. "/rc", true)
        if rc_probe ~= nil and util.trim(rc_probe) ~= "" then closed = true end
      end
      if not closed and os.time() >= deadline then
        rex_adapter.close_block(rex, review_id)
        error("revdiff review did not complete in 1 hour", 0)
      end
    end

    local rc_text = read_file_text(rex, dir .. "/rc", true) or ""
    if util.trim(rc_text) == "" then
      error("revdiff review was closed or replaced before it completed; reopen it to review", 0)
    end
    local rc = tonumber(util.trim(rc_text))
    if rc == nil then error("revdiff wrote a non-numeric exit code: " .. util.trim(rc_text), 0) end

    local annotations = read_file_text(rex, dir .. "/annotations.md", true) or ""
    local errlog = read_file_text(rex, dir .. "/err.log", true) or ""
    local annotated = util.trim(annotations) ~= ""
    if rc ~= 0 and rc ~= 10 then
      local detail = util.trim(errlog)
      error(
        "revdiff exited with code " .. tostring(rc) .. (detail ~= "" and (": " .. detail) or ""),
        0
      )
    end

    return {
      backend = "revdiff",
      annotated = annotated,
      annotations = annotations,
      exit_code = rc,
      block_id = review_id,
    }
  end)
end

function M.cleanup_mode(rex, args)
  local tmpdir = tostring(args.tmpdir or "")
  if tmpdir:sub(1, 1) ~= "/" then error("cleanup requires an absolute tmpdir", 0) end
  local marker = tmpdir .. "/.rex-review-diff-cleanup"
  local present = rex.exec({ "sh", "-c", "test -f " .. util.shell_quote(marker) })
  if present == nil or not present.ok then return end
  local review_block_id = args.block
  local helper_deadline = os.time() + M.TIMING.helper_deadline_seconds
  while true do
    rex.sleep(M.TIMING.helper_poll_seconds)
    local aged = rex.exec({
      "sh",
      "-c",
      table.concat({
        "now=$(date +%s)",
        "if [ ! -d " .. util.shell_quote(tmpdir) .. " ]; then echo gone",
        "elif hb=$(cat " .. util.shell_quote(tmpdir .. "/hb") .. " 2>/dev/null); then",
        'if [ -n "$hb" ] && [ "$hb" -gt 1000000000 ] 2>/dev/null; then',
        "if [ $((now - hb)) -gt "
          .. M.TIMING.helper_stale_seconds
          .. " ]; then echo stale; else echo young; fi",
        "else echo young",
        "fi",
        "else echo stale",
        "fi",
      }, "\n"),
    })
    if aged == nil or not aged.ok then
      rex.log(
        "warn",
        "cleanup probe failed for "
          .. tmpdir
          .. ": "
          .. tostring((aged and aged.stderr) or "exec error")
      )
    end
    local verdict = aged ~= nil and util.trim(aged.stdout) or ""
    if verdict == "gone" then return end
    if verdict == "stale" then
      if review_block_id ~= nil then
        pcall(rex_adapter.close_block, rex, review_block_id)
      end
      local cleaned, cleanup_err = tmp_cleanup(rex, tmpdir, true)
      if not cleaned then log_cleanup_failure(rex, tmpdir, cleanup_err) end
      return
    end
    if os.time() >= helper_deadline then return end
  end
end

return M
