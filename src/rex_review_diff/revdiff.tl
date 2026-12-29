local diff = require("rex_review_diff.diff")
local labels = require("rex_review_diff.labels")
local rex_adapter = require("rex_review_diff.rex_adapter")
local types = require("rex_review_diff.types")
local util = require("rex_review_diff.util")

local record OpenRequest
  plain: string | nil
  scope_id: string
  view: string
  generation: number
  digest: string
  bin: string
end

local record OpenResult
  backend: types.Backend
  annotated: boolean
  annotations: string
  exit_code: number
  block_id: string
end

local record Timing
  parent_wait_seconds: number
  parent_deadline_seconds: number
  helper_poll_seconds: number
  helper_stale_seconds: number
  helper_deadline_seconds: number
end

local record M
  TIMING: Timing
  probe: function(Rex): string | nil
  select_backend: function(integer, string | nil): types.Backend | nil, string | nil
  with_temp_dir: function<T>(Rex, function(string): T): T
  open_review: function(Rex, types.Config, OpenRequest): OpenResult
  cleanup_mode: function(Rex, types.Args)
end

M.TIMING = {
  parent_wait_seconds = 5,
  parent_deadline_seconds = 3600,
  helper_poll_seconds = 3,
  helper_stale_seconds = 20,
  helper_deadline_seconds = 7200,
}

local function revdiff_env_override(): string
  local value = tostring(os.getenv("REX_REVIEW_DIFF_REVDIFF") or "auto"):lower()
  value = (value:gsub("^%s*(.-)%s*$", "%1"))
  if value == "" or value == "auto" then return "auto" end
  if value == "0" or value == "false" or value == "no" or value == "off" then return "off" end
  if value == "1" or value == "true" or value == "yes" or value == "on" then return "on" end
  error("invalid REX_REVIEW_DIFF_REVDIFF value: " .. value, 0)
end

local function revdiff_probe(rex_value: Rex): string | nil
  local result = rex_adapter.exec(rex_value, {
    "sh",
    "-c",
    'p=$(command -v revdiff 2>/dev/null); [ -n "$p" ] && [ -x "$p" ] && printf "%s" "$p"',
  })
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then return nil end
  local existing_result = exec_result as types.ExecResult
  if not existing_result.ok then return nil end
  local bin = util.trim(existing_result.stdout)
  if bin == "" or bin:sub(1, 1) ~= "/" then return nil end
  return bin
end

function M.probe(rex_value: Rex): string | nil
  return revdiff_probe(rex_value)
end

function M.select_backend(stops_count: integer, bin: string | nil): types.Backend | nil, string | nil
  local override = revdiff_env_override()
  if override == "off" then return "less" end
  if bin == nil then
    if override == "on" then return nil, "revdiff not found" end
    return "less"
  end
  if stops_count == 0 then return "less" end
  return "revdiff"
end

local function tmp_dir(rex_value: Rex): string | nil, string | nil
  local result, err = rex_adapter.exec(rex_value, {
    "sh",
    "-c",
    'umask 077 && d=$(mktemp -d) && date +%s > "$d/hb" && '
      .. 'touch "$d/.rex-review-diff-cleanup" && printf "%s" "$d"',
  })
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then
    return nil, "could not create temp dir: " .. tostring(err)
  end
  local existing_result = exec_result as types.ExecResult
  if not existing_result.ok then
    return nil, "could not create temp dir: " .. tostring(err or existing_result.stderr)
  end
  return util.trim(existing_result.stdout), nil
end

local function tmp_cleanup(rex_value: Rex, dir: string | nil, require_marker: boolean): boolean | nil, string | nil
  if dir == nil then return true, nil end
  local command: string
  if require_marker then
    command = "test -f "
      .. util.shell_quote(dir .. "/.rex-review-diff-cleanup")
      .. " && rm -rf -- "
      .. util.shell_quote(dir)
  else
    command = "rm -rf -- " .. util.shell_quote(dir)
  end
  local result, err = rex_adapter.exec(rex_value, { "sh", "-c", command })
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then
    return nil, tostring(err or "cleanup failed")
  end
  local existing_result = exec_result as types.ExecResult
  if not existing_result.ok then
    return nil, tostring(err or existing_result.stderr or "cleanup failed")
  end
  return true, nil
end

local function log_cleanup_failure(rex_value: Rex, dir: string | nil, err: string | nil)
  rex_value.log("warn", "could not remove temp dir " .. tostring(dir) .. ": " .. tostring(err))
end

function M.with_temp_dir<T>(rex_value: Rex, fn: function(dir: string): T): T
  local dir, dir_err = tmp_dir(rex_value)
  if dir == nil then error(dir_err, 0) end
  local ok, result = xpcall(function(): T
    return fn(dir)
  end, function(err: string): string
    return err
  end)
  local cleaned, cleanup_err = tmp_cleanup(rex_value, dir, false)
  if not cleaned then log_cleanup_failure(rex_value, dir, cleanup_err) end
  if not ok then error(result, 0) end
  return result
end

local function write_spool(rex_value: Rex, dir: string, plain: string): boolean | nil, string | nil
  local result, err = rex_adapter.exec(
    rex_value,
    { "sh", "-c", "umask 077 && cat > " .. util.shell_quote(dir .. "/spool.diff") },
    { stdin = plain }
  )
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then
    return nil, "could not write spool: " .. tostring(err)
  end
  local existing_result = exec_result as types.ExecResult
  if not existing_result.ok then
    return nil, "could not write spool: " .. tostring(err or existing_result.stderr)
  end
  return true, nil
end

local function read_file_text(rex_value: Rex, path: string, tolerate_missing: boolean): string | nil, string | nil
  if tolerate_missing then
    local result, err = rex_adapter.exec(rex_value, {
      "sh",
      "-c",
      "cat " .. util.shell_quote(path) .. " 2>/dev/null || true",
    })
    local exec_result = result as types.ExecResult | nil
    if exec_result == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
    local existing_result = exec_result as types.ExecResult
    return existing_result.stdout or "", nil
  end
  local result, err = rex_adapter.exec(rex_value, { "sh", "-c", "cat " .. util.shell_quote(path) })
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then return nil, "could not read " .. path .. ": " .. tostring(err) end
  local existing_result = exec_result as types.ExecResult
  if
    not existing_result.ok
    or (existing_result.stdout == nil and existing_result.stderr ~= nil and util.trim(existing_result.stderr) ~= "")
  then
    return nil, "could not read " .. path .. ": " .. util.trim(existing_result.stderr or "")
  end
  return existing_result.stdout or "", nil
end

local function touch_empty_ini(rex_value: Rex, dir: string): boolean
  local result = rex_adapter.exec(rex_value, { "sh", "-c", ": > " .. util.shell_quote(dir .. "/empty.ini") })
  local exec_result = result as types.ExecResult | nil
  if exec_result == nil then return false end
  local existing_result = exec_result as types.ExecResult
  return existing_result.ok
end

local function revdiff_block_command(dir: string, bin: string): string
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

local function start_cleanup_helper(rex_value: Rex, entrypoint: string, dir: string, block_id: string | nil)
  local argv = { "rex", "do", entrypoint, "mode=cleanup", "tmpdir=" .. dir }
  if block_id ~= nil then table.insert(argv, "block=" .. block_id) end
  local started, err = rex_adapter.start(rex_value, argv, { detach = true, stdout = false, stderr = false })
  if started == nil then
    rex_value.log("warn", "could not start cleanup helper: " .. tostring(err))
  end
end

function M.open_review(rex_value: Rex, config: types.Config, request: OpenRequest): OpenResult
  local anchor_id = config.anchor_id
  if anchor_id == nil then error("review requires the originating Rex block", 0) end
  local requested_plain = request.plain
  if requested_plain == nil then error("revdiff review requires plain diff") end
  local window_id = rex_adapter.window_of_block(rex_value, anchor_id)
  if window_id == nil then error("could not resolve originating window", 0) end
  local originating_window_id = window_id as string

  return M.with_temp_dir(rex_value, function(dir: string): OpenResult
    local plain = diff.build_plain(requested_plain)
    if plain == "" then error("revdiff review has no plain diff to display", 0) end

    local ok_write, spool_err = write_spool(rex_value, dir, plain)
    if not ok_write then error(spool_err, 0) end
    if not touch_empty_ini(rex_value, dir) then
      error("could not create empty config for revdiff", 0)
    end

    local inner = revdiff_block_command(dir, request.bin)
    local layout = rex_value.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = {
        command = { "sh", "-c", inner },
        cwd = config.toplevel,
      },
      label = config.label,
    })
    local created, err = rex_value.session.new_layer({
      window_id = originating_window_id,
      bounds = { x = 0.08, y = 0.06, w = 0.84, h = 0.88 },
      focus = true,
      layout = layout,
    })
    if created == nil then error("session.new_layer failed: " .. tostring(err), 0) end
    local new_layer = created as types.NewLayerResult
    local review_id: string | nil = nil
    local block_ids = new_layer.block_ids
    if block_ids ~= nil then
      local existing_block_ids = block_ids as {string}
      review_id = existing_block_ids[1]
    end
    if review_id == nil then error("session.new_layer returned no block", 0) end
    local existing_review_id = review_id as string

    start_cleanup_helper(rex_value, config.entrypoint, dir, existing_review_id)

    local label = labels.display_label(
      config.label,
      request.scope_id,
      request.view,
      request.generation,
      request.digest,
      labels.STATE_REVDIFF
    )
    local set_label_result = rex_adapter.set_review_label as function(Rex, string, string): string | nil
    local ok_label, label_err = pcall(set_label_result, rex_value, existing_review_id, label)
    if not ok_label then
      rex_adapter.close_block(rex_value, existing_review_id)
      error(label_err, 0)
    end

    local deadline = os.time() + M.TIMING.parent_deadline_seconds
    local closed = not rex_adapter.block_exists(rex_value, existing_review_id)
    while not closed do
      rex_adapter.exec(rex_value, { "sh", "-c", "date +%s > " .. util.shell_quote(dir .. "/hb") })
      if
        rex_value.wait("block_closed", { block_id = existing_review_id }, M.TIMING.parent_wait_seconds) ~= nil
      then
        closed = true
      elseif not rex_adapter.block_exists(rex_value, existing_review_id) then
        closed = true
      else
        local rc_probe = read_file_text(rex_value, dir .. "/rc", true)
        if rc_probe ~= nil and util.trim(rc_probe) ~= "" then closed = true end
      end
      if not closed and os.time() >= deadline then
        rex_adapter.close_block(rex_value, existing_review_id)
        error("revdiff review did not complete in 1 hour", 0)
      end
    end

    local rc_text = read_file_text(rex_value, dir .. "/rc", true) or ""
    if util.trim(rc_text) == "" then
      error("revdiff review was closed or replaced before it completed; reopen it to review", 0)
    end
    local rc = tonumber(util.trim(rc_text))
    if rc == nil then error("revdiff wrote a non-numeric exit code: " .. util.trim(rc_text), 0) end
    local exit_code = rc as number

    local annotations = read_file_text(rex_value, dir .. "/annotations.md", true) or ""
    local errlog = read_file_text(rex_value, dir .. "/err.log", true) or ""
    local annotated = util.trim(annotations) ~= ""
    if exit_code ~= 0 and exit_code ~= 10 then
      local detail = util.trim(errlog)
      error(
        "revdiff exited with code " .. tostring(exit_code) .. (detail ~= "" and (": " .. detail) or ""),
        0
      )
    end

    return {
      backend = "revdiff",
      annotated = annotated,
      annotations = annotations,
      exit_code = exit_code,
      block_id = existing_review_id,
    }
  end)
end

function M.cleanup_mode(rex_value: Rex, args: types.Args)
  local tmpdir = tostring(args.tmpdir or "")
  if tmpdir:sub(1, 1) ~= "/" then error("cleanup requires an absolute tmpdir", 0) end
  local marker = tmpdir .. "/.rex-review-diff-cleanup"
  local present = rex_adapter.exec(rex_value, { "sh", "-c", "test -f " .. util.shell_quote(marker) })
  local present_result = present as types.ExecResult | nil
  if present_result == nil then return end
  local existing_present = present_result as types.ExecResult
  if not existing_present.ok then return end
  local review_block_id = args.block
  local helper_deadline = os.time() + M.TIMING.helper_deadline_seconds
  while true do
    rex_value.sleep(M.TIMING.helper_poll_seconds)
    local aged = rex_adapter.exec(rex_value, {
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
    local aged_result = aged as types.ExecResult | nil
    if aged_result == nil then
      rex_value.log("warn", "cleanup probe failed for " .. tmpdir .. ": exec error")
    else
      local existing_aged = aged_result as types.ExecResult
      if not existing_aged.ok then
        rex_value.log(
          "warn",
          "cleanup probe failed for "
            .. tmpdir
            .. ": "
            .. tostring(existing_aged.stderr or "exec error")
        )
      end
    end
    local verdict = ""
    if aged_result ~= nil then
      local existing_aged = aged_result as types.ExecResult
      verdict = util.trim(existing_aged.stdout)
    end
    if verdict == "gone" then return end
    if verdict == "stale" then
      if review_block_id ~= nil then
        pcall(rex_adapter.close_block, rex_value, review_block_id)
      end
      local cleaned, cleanup_err = tmp_cleanup(rex_value, tmpdir, true)
      if not cleaned then log_cleanup_failure(rex_value, tmpdir, cleanup_err) end
      return
    end
    if os.time() >= helper_deadline then return end
  end
end

return M
