local M = { tests = {} }

function M.test(name, fn)
  table.insert(M.tests, { name = name, fn = fn })
end

local function inspect(value, seen)
  if type(value) ~= "table" then return tostring(value) end
  seen = seen or {}
  if seen[value] then return "<cycle>" end
  seen[value] = true
  local keys = {}
  for key in pairs(value) do
    table.insert(keys, tostring(key))
  end
  table.sort(keys)
  local parts = {}
  for _, key in ipairs(keys) do
    local actual_key = key
    for candidate in pairs(value) do
      if tostring(candidate) == key then
        actual_key = candidate
        break
      end
    end
    table.insert(parts, "[" .. key .. "]=" .. inspect(value[actual_key], seen))
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local function same(left, right)
  if type(left) ~= type(right) then return false end
  if type(left) ~= "table" then return left == right end
  for key, value in pairs(left) do
    if not same(value, right[key]) then return false end
  end
  for key in pairs(right) do
    if left[key] == nil then return false end
  end
  return true
end

function M.eq(actual, expected, message)
  if actual ~= expected then
    error(
      (message and (message .. ": ") or "")
        .. "expected "
        .. inspect(expected)
        .. ", got "
        .. inspect(actual),
      2
    )
  end
end

function M.deep_eq(actual, expected, message)
  if not same(actual, expected) then
    error(
      (message and (message .. ": ") or "")
        .. "expected "
        .. inspect(expected)
        .. ", got "
        .. inspect(actual),
      2
    )
  end
end

function M.throws(fn, message_part)
  local ok, err = pcall(fn)
  M.eq(ok, false, "expected an error")
  if message_part ~= nil then
    local found = tostring(err):find(message_part, 1, true) ~= nil
    M.eq(found, true, "error did not contain " .. message_part .. ": " .. tostring(err))
  end
  return err
end

function M.contains(argv, expected)
  for _, value in ipairs(argv) do
    if value == expected then return true end
  end
  return false
end

function M.run()
  for _, test in ipairs(M.tests) do
    local ok, err = xpcall(test.fn, debug.traceback)
    if not ok then
      io.stderr:write("not ok - " .. test.name .. "\n" .. tostring(err) .. "\n")
      os.exit(1)
    end
  end
  print(tostring(#M.tests) .. " tests passed")
end

return M
