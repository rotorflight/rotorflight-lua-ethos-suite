-- Behaviour check for issue #2660 and the cell row of the KevD theme. Without a known cell count
-- (auto-detect without Cel#), the cell row is "-" at every pack voltage. The theme never guesses the
-- count from the voltage: a near-zero pack used to show as 1S, and a full 5S pack can look like 6S.
--
-- Run it:
--     lua5.4 bin/kevd_near_zero_cell/verify_kevd_near_zero_cell.lua
--
-- What it drives, and why:
--   * formatCellVoltageAndCount is local to each KevD screen (inflight.lua,
--     postflight.lua). The check takes it from each theme file and runs that
--     code, not a copy.
--   * The cell row is checked as the text the screen draws. The cell count
--     comes from a stub of utils.getBatteryCellCount (configured count, or the
--     Cel# count when the configuration says auto-detect).
--   * No estimator may remain in either theme file.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local THEMES = ROOT .. "/src/rfsuite/widgets/dashboard/themes/kevd/"

local failures, checks = 0, 0

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
  return ok
end

local function readFile(p)
  local f = io.open(p, "r")
  assert(f, p)
  local s = f:read("*a")
  f:close()
  -- The working copy may carry CRLF line endings; the function ends are found by "\nend\n".
  return (s:gsub("\r\n", "\n"))
end

-- A top-level local function, from its first line to the column-0 "end".
local function functionSource(src, name)
  return src:match("(local function " .. name .. "%(.-\nend\n)")
end

-- Builds one screen's formatter from its source, with only the globals it uses.
local function loadFormatter(formatter, name)
  local stub = {cells = 0}
  local env = {
    tonumber = tonumber,
    format = string.format,
    utils = {getBatteryCellCount = function() return stub.cells end},
  }
  local chunk, err = load(formatter .. "\nreturn formatCellVoltageAndCount\n", name, "t", env)
  if not chunk then return nil, err end
  return {format = chunk(), stub = stub}
end

local formatters, sources = {}, {}
for _, f in ipairs({"inflight.lua", "postflight.lua"}) do
  local src = readFile(THEMES .. f)
  sources[f] = src
  formatters[f] = functionSource(src, "formatCellVoltageAndCount")
  check("formatter found in " .. f, formatters[f] ~= nil)
  check("no voltage estimator left in " .. f, not src:find("estimateCellCountFromVoltage", 1, true))
end
if not (formatters["inflight.lua"] and formatters["postflight.lua"]) then
  print(string.format("\n%d of %d checks failed", failures, checks))
  os.exit(1)
end

check("both screens carry the same cell formatter",
  formatters["inflight.lua"] == formatters["postflight.lua"])

-- Cell row as drawn: { cell count from the theme's stub, pack voltage, expected text }
local ROWS = {
  -- no count known: a dash at every voltage, including near zero and the old 1S/2S/6S cases
  {0, 0, "-"}, {0, 0.4, "-"}, {0, 1.99, "-"}, {0, 2.0, "-"},
  {0, 8.4, "-"}, {0, 16.8, "-"}, {0, 25.2, "-"},
  -- a known count
  {4, 16.8, "4.20V (4S)"}, {6, 0.4, "0.07V (6S)"}, {6, 0, "--.--V (--S)"},
}

for _, f in ipairs({"inflight.lua", "postflight.lua"}) do
  local screen, err = loadFormatter(formatters[f], f)
  if not screen then
    check("screen loads from " .. f, false, err)
  else
    for _, case in ipairs(ROWS) do
      local cells, voltage, expected = case[1], case[2], case[3]
      screen.stub.cells = cells
      local got = screen.format(voltage)
      check(string.format("%s: %d cells, %.2f V draws %q", f, cells, voltage, expected),
        got == expected, string.format("got %q", tostring(got)))
    end
  end
end

if failures > 0 then
  print(string.format("\n%d of %d checks failed", failures, checks))
  os.exit(1)
end
print(string.format("\n%d checks passed", checks))
