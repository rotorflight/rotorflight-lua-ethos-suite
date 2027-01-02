-- Small INI reader/writer shared by pages and tasks.

if package.loaded["rfsuite.lib.ini"] then
  return package.loaded["rfsuite.lib.ini"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local atomicWrite = requireModule("lib/atomic_write.lua")

local ini = {}

function ini.load_file_as_string(path)
  local file = io.open(path, "rb")
  if not file then return nil, "Cannot open file: " .. tostring(path) end

  local chunks = {}
  while true do
    local chunk = file:read("L")
    if not chunk then break end
    chunks[#chunks + 1] = chunk
  end

  io.close(file)
  return table.concat(chunks)
end

local function parseLine(data, section, line)
  line = line:match("^%s*(.-)%s*$")

  if line == "" or line:sub(1, 1) == ";" then
    return section
  end

  if line:match("^%[.+%]$") then
    section = line:match("^%[(.+)%]$")
    if section then
      section = section:match("^%s*(.-)%s*$")
      section = tonumber(section) or section
      data[section] = data[section] or {}
    end
    return section
  end

  local param, value = line:match("^([%w_]+)%s-=%s-(.*)$")
  if param and value and section then
    param = tonumber(param) or param
    if value == "true" then
      value = true
    elseif value == "false" then
      value = false
    elseif tonumber(value) then
      value = tonumber(value)
    end
    data[section][param] = value
  end

  return section
end

-- Whether a failed open (its error and code, errno) means the file is not there (#2923).
-- ENOENT is errno 2 in most C libraries; the Ethos simulator, a WebAssembly build, numbers it
-- 44 and reports the same message, so the message counts too. Shared by settings_store.lua and
-- model_preferences.lua.
function ini.is_no_such_file(code, message)
  if code == 2 then return true end
  return type(message) == "string" and message:find("No such file or directory", 1, true) ~= nil
end

-- A failed open with neither a code nor a message says nothing, and is taken as missing. One
-- that carries a message or a code must say ENOENT: "Permission denied" without a code is not
-- missing, so it is not written over (#2923).
function ini.is_missing(code, message)
  if code == nil and message == nil then return true end
  return ini.is_no_such_file(code, message)
end

-- An INI file read in slices, for a caller that must not spend a whole Ethos
-- callback's instruction limit on it. nil when the file cannot be opened, with the
-- open error and its code (errno) so a caller can tell a missing file from one it
-- could not open (#2923).
function ini.open_reader(fileName)
  assert(type(fileName) == "string", 'Parameter "fileName" must be a string.')

  local file, message, code = io.open(fileName, "rb")
  if not file then return nil, message, code end
  return {file = file, data = {}, section = nil, done = false}
end

function ini.close_reader(reader)
  if reader.file then
    io.close(reader.file)
    reader.file = nil
  end
end

-- Reads up to maxLines lines (all of them when nil) into reader.data. Returns
-- true, with the file closed, once the end is reached. A read error closes the
-- file too and returns nil and the error.
function ini.read_lines(reader, maxLines)
  local file = reader.file
  local count = 0
  while not maxLines or count < maxLines do
    local line, err = file:read("L")
    if not line then
      ini.close_reader(reader)
      if err then return nil, err end
      reader.done = true
      return true
    end
    reader.section = parseLine(reader.data, reader.section, line)
    count = count + 1
  end
  return false
end

-- On a read error: what was read up to there, and the error.
function ini.load_ini_file(fileName)
  local reader = ini.open_reader(fileName)
  if not reader then return nil end
  local _, err = ini.read_lines(reader)
  return reader.data, err
end

function ini.save_ini_file(fileName, data)
  assert(type(fileName) == "string", 'Parameter "fileName" must be a string.')
  assert(type(data) == "table", 'Parameter "data" must be a table.')

  -- Staged into a temp file and swapped in on commit, so a write interrupted
  -- by power-off, sleep or a flat battery leaves the previous file intact
  -- rather than truncated. See lib/atomic_write.lua.
  local file = atomicWrite.stage(fileName)
  if not file then return false end

  local ok, err = pcall(function()
    for section, params in pairs(data) do
      file:write("[", tostring(section), "]\n")
      for key, value in pairs(params) do
        if type(value) == "boolean" then value = value and "true" or "false" end
        file:write(("%s=%s\n"):format(tostring(key), tostring(value)))
      end
      file:write("\n")
    end
  end)
  if not ok then
    atomicWrite.abort(file, fileName)
    return false, err
  end

  return atomicWrite.commit(file, fileName)
end

function ini.merge_ini_tables(master, slave)
  assert(type(master) == "table", "master must be a table")
  assert(type(slave) == "table", "slave must be a table")

  local merged = {}

  for section, slaveSection in pairs(slave) do
    merged[section] = {}
    for key, value in pairs(slaveSection) do merged[section][key] = value end
    if master[section] then
      for key, value in pairs(master[section]) do merged[section][key] = value end
    end
  end

  for section, masterSection in pairs(master) do
    if not merged[section] then
      merged[section] = {}
      for key, value in pairs(masterSection) do merged[section][key] = value end
    end
  end

  return merged
end

function ini.ini_tables_equal(a, b)
  for section, bVals in pairs(b) do
    local aVals = a[section] or {}
    for key in pairs(bVals) do
      if aVals[key] == nil then return false end
    end
  end
  return true
end

function ini.getvalue(data, section, key)
  if data and section and key and data[section] and data[section][key] ~= nil then
    return data[section][key]
  end
  return nil
end

function ini.section_exists(data, section)
  return data and data[section] ~= nil
end

function ini.setvalue(data, section, key, value)
  if not data then return end
  if not data[section] then data[section] = {} end
  data[section][key] = value
end

package.loaded["rfsuite.lib.ini"] = ini
return ini
