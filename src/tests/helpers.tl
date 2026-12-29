local record M
  record Test
    name: string
    fn: function()
  end

  tests: {Test}
end

M.tests = {}

function M.test(name: string, fn: function())
  table.insert(M.tests, { name = name, fn = fn })
end

local function inspect(value: any, seen?: {any:boolean}): string
  if type(value) ~= "table" then return tostring(value) end
  local table_value = value as {any:any}
  local seen_tables: {any:boolean} = seen or {}
  if seen_tables[value] then return "<cycle>" end
  seen_tables[value] = true
  local keys: {string} = {}
  for key in pairs(table_value) do
    table.insert(keys, tostring(key))
  end
  table.sort(keys)
  local parts: {string} = {}
  for _, key in ipairs(keys) do
    local actual_key: any = key
    for candidate in pairs(table_value) do
      if tostring(candidate) == key then
        actual_key = candidate
        break
      end
    end
    table.insert(parts, "[" .. key .. "]=" .. inspect(table_value[actual_key], seen_tables))
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local function same(left: any, right: any): boolean
  if type(left) ~= type(right) then return false end
  if type(left) ~= "table" then return left == right end
  local left_table = left as {any:any}
  local right_table = right as {any:any}
  for key, value in pairs(left_table) do
    if not same(value, right_table[key]) then return false end
  end
  for key in pairs(right_table) do
    if left_table[key] == nil then return false end
  end
  return true
end

function M.eq(actual: any, expected: any, message?: string)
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

function M.deep_eq(actual: any, expected: any, message?: string)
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

function M.throws(fn: function(...: any): any..., message_part?: string): any
  local ok, err = pcall(fn)
  M.eq(ok, false, "expected an error")
  if message_part ~= nil then
    local found = tostring(err):find(message_part, 1, true) ~= nil
    M.eq(found, true, "error did not contain " .. message_part .. ": " .. tostring(err))
  end
  return err
end

function M.contains(argv: {any}, expected: any): boolean
  for _, value in ipairs(argv) do
    if value == expected then return true end
  end
  return false
end

function M.run()
  for _, test in ipairs(M.tests) do
    local ok, err = xpcall(test.fn as function(...: any): any..., debug.traceback)
    if not ok then
      io.stderr:write("not ok - " .. test.name .. "\n" .. tostring(err) .. "\n")
      os.exit(1)
    end
  end
  print(tostring(#M.tests) .. " tests passed")
end

return M
