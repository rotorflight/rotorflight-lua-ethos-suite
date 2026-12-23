-- Behaviour check for Flight Tuning > Rate Options > Coll. Curve and its MSP codec.
--
-- Run it:
--     lua5.4 bin/collective_curve/verify_collective_curve.lua
--     lua5.4 bin/collective_curve/verify_collective_curve.lua --self-test
--
-- The firmware (msp.c, MSP2_GET/SET_COLLECTIVE_CURVE 0x5F18/0x5F19) sends and takes nine S8 points
-- of -100..100 % and refuses a write of any other length. Drives the real codec and the real
-- app/pages/rates_collective.lua with a stand-in page runtime. --self-test breaks the sign handling
-- and the straight-line helper in turn and requires the checks to fail.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local SRC = scriptDir() .. "/../../src/rfsuite"
local PAGE = "app/pages/rates_collective.lua"
local CODEC = "lib/msp_collective_curve.lua"

local failures = 0
local function check(label, got, want)
  if got == want then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  end
end

local function readFile(path)
  local f = assert(io.open(SRC .. "/" .. path, "rb"))
  local s = f:read("a")
  f:close()
  return s
end

-- Ethos stand-ins: only what the page touches
local fields, circles, lines
system = {getVersion = function() return {lcdWidth = 480, lcdHeight = 320} end}
lcd = {
  getWindowSize = function() return 480, 320 end,
  invalidate = function() end,
  drawLine = function() lines = lines + 1 end,
  drawFilledCircle = function(_, y) circles[#circles + 1] = y end,
}
form = {
  clear = function() end,
  addNumberField = function(_, rect, min, max, getter, setter)
    local field = {rect = rect, min = min, max = max, get = getter, set = setter}
    function field:default(value) self.defaultValue = value end
    fields[#fields + 1] = field
    return field
  end,
}

local config, runtime
local pageRuntime = {
  new = function(cfg)
    config = cfg
    runtime = {data = {}, controlRef = {}}
    runtime.dataRef = {data = runtime.data}
    runtime.controlRef.runtime = runtime
    function runtime:buildChrome() end
    function runtime:registerField() end
    function runtime:loadInitial() end
    function runtime:markDirty() self.dirty = true end
    return runtime
  end,
}

local function join(t) return table.concat(t, ",") end

local function run(edit)
  edit = edit or {}
  failures, fields, circles, lines = 0, {}, {}, 0
  package.loaded["rfsuite.lib.msp_collective_curve"] = nil
  local cache = {["app/page_runtime.lua"] = pageRuntime}
  local function requireModule(name)
    if cache[name] == nil then
      local source = readFile(name)
      if edit[name] then
        local from, to = edit[name][1], edit[name][2]
        local at, last = source:find(from, 1, true)
        assert(at, "self-test text not found in " .. name)
        source = source:sub(1, at - 1) .. to .. source:sub(last + 1)
      end
      cache[name] = assert(load(source, "@" .. name))()
    end
    return cache[name]
  end
  package.loaded["rfsuite.lib.require"] = requireModule

  print("Codec")
  local codec = requireModule(CODEC)
  local data, reason
  local message = codec.buildReadMessage(function(v) data = v end, function(r) reason = r end)
  check("read command", message.command, 0x5F18)
  message.processReply(message, {156, 181, 206, 231, 0, 25, 50, 75, 100})
  check("first point is signed", data.point_1, -100)
  check("last point", data.point_9, 100)
  local write = codec.buildWriteMessage(data)
  check("write command", write.command, 0x5F19)
  check("round trip", join(write.payload), "156,181,206,231,0,25,50,75,100")
  data = nil
  message.processReply(message, {156, 181, 206, 231, 0, 25, 50, 75})
  check("a short reply gives no data", data, nil)
  check("a short reply is a failed read", type(reason), "string")

  print("Page")
  requireModule(PAGE).open({})
  check("nine fields", #fields, 9)
  check("lowest value", fields[1].min, -100)
  check("highest value", fields[9].max, 100)
  check("default of the first point", fields[1].defaultValue, -100)
  check("default of the middle point", fields[5].defaultValue, 0)
  check("fields fit a 480 px screen", fields[9].rect.x + fields[9].rect.w <= 480, true)
  check("rate profile page", config.profileField, "rateProfile")
  config.onPaint()
  check("no curve before the read", #circles, 0)
  config.onTool()
  check("Tool before the read edits nothing", runtime.dirty, nil)

  local loaded = codec.decode({156, 181, 206, 231, 0, 25, 50, 75, 100})
  runtime.data, runtime.dataRef.data = loaded, loaded
  fields[1].set(-60)
  check("an edit marks the page dirty", runtime.dirty, true)
  config.onTool()
  check("Tool straightens both sides", join({loaded.point_1, loaded.point_2, loaded.point_3,
    loaded.point_4, loaded.point_5, loaded.point_6, loaded.point_7, loaded.point_8, loaded.point_9}),
    "-60,-45,-30,-15,0,25,50,75,100")
  config.onPaint()
  check("nine points drawn", #circles, 9)
  check("positive collective is drawn above negative", circles[9] < circles[1], true)
  return failures
end

local failed = run()

for _, a in ipairs(arg or {}) do
  if a == "--self-test" then
    print("\nSelf-test: each edit must be caught")
    local unsigned = run({[CODEC] = {'mspcodec.readS8(buf)', 'mspcodec.readU8(buf)'}})
    local bent = run({[PAGE] = {'(center - low) * i / bins', '(center - low) * i'}})
    if unsigned == 0 or bent == 0 then
      print("SELF-TEST FAILED: a broken copy passed")
      os.exit(1)
    end
    print("\nSelf-test ok (the FAIL lines above are the broken copies)")
  end
end

if failed > 0 then
  print("\n" .. failed .. " check(s) failed")
  os.exit(1)
end
print("\nAll checks passed")
