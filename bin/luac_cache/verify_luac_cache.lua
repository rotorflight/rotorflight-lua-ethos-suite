-- Gate for the background bytecode cache rules (issue #2977): src/rfsuite/lib/luac_cache.lua.
--
-- Run it from the repository root:
--     lua5.4 bin/luac_cache/verify_luac_cache.lua
--
-- The rules decide which .luac the suite may load and which source the background step compiles
-- next. A wrong rule loads stale bytecode or compiles the same file forever, so each boundary is
-- checked: the FAT tolerance, a missing bytecode, a source older than its bytecode, an identity
-- that differs or is empty, and the order of the next file to compile.

local root = "./" -- run from the repository root, as the header says
local cache = dofile(root .. "src/rfsuite/lib/luac_cache.lua")

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %-54s %s", ok and "ok  " or "FAIL", label, detail or ""))
end

local function stamp(y, mo, d, h, mi, s)
  return {year = y, mon = mo, day = d, hour = h, min = mi, sec = s}
end

-- Calendar arithmetic: the seconds between two calendar stamps.
do
  check("epoch is zero", cache.toSeconds(stamp(1970, 1, 1, 0, 0, 0)) == 0)
  check("a plain day is 86400 s", cache.toSeconds(stamp(2026, 3, 1, 0, 0, 0)) - cache.toSeconds(stamp(2026, 2, 28, 0, 0, 0)) == 86400)
  check("2028 is a leap year", cache.toSeconds(stamp(2028, 3, 1, 0, 0, 0)) - cache.toSeconds(stamp(2028, 2, 28, 0, 0, 0)) == 2 * 86400)
  check("2100 is not a leap year", cache.toSeconds(stamp(2100, 3, 1, 0, 0, 0)) - cache.toSeconds(stamp(2100, 2, 28, 0, 0, 0)) == 86400)
  check("year boundary", cache.toSeconds(stamp(2027, 1, 1, 0, 0, 0)) - cache.toSeconds(stamp(2026, 12, 31, 23, 59, 59)) == 1)
  check("hours, minutes, seconds add up", cache.toSeconds(stamp(2026, 12, 27, 1, 2, 3)) - cache.toSeconds(stamp(2026, 12, 27, 0, 0, 0)) == 3723)
  check("missing stamp gives nil", cache.toSeconds(nil) == nil)
end

-- The FAT tolerance: a difference up to two seconds is not a change.
do
  local base = stamp(2026, 12, 27, 10, 0, 0)
  check("same time: no compile", cache.needsCompile(base, stamp(2026, 12, 27, 10, 0, 0)) == false)
  check("source 1 s newer: no compile", cache.needsCompile(stamp(2026, 12, 27, 10, 0, 1), base) == false)
  check("source 2 s newer: no compile (tolerance)", cache.needsCompile(stamp(2026, 12, 27, 10, 0, 2), base) == false)
  check("source 3 s newer: compile", cache.needsCompile(stamp(2026, 12, 27, 10, 0, 3), base) == true)
  check("source a minute newer: compile", cache.needsCompile(stamp(2026, 12, 27, 10, 1, 0), base) == true)
  check("source older than bytecode: no compile", cache.needsCompile(base, stamp(2026, 12, 27, 10, 5, 0)) == false)
end

-- Missing files.
do
  check("no bytecode yet: compile", cache.needsCompile(stamp(2026, 12, 27, 10, 0, 0), nil) == true)
  check("no source: nothing to compile", cache.needsCompile(nil, stamp(2026, 12, 27, 10, 0, 0)) == false)
  check("no source and no bytecode: nothing", cache.needsCompile(nil, nil) == false)
end

-- Identity: the stored build identity must name the installed build.
do
  check("same identity matches", cache.identityMatches("abc123-2.3.1\n", "abc123-2.3.1") == true)
  check("surrounding whitespace is ignored", cache.identityMatches("  abc123-2.3.1 \r\n", "abc123-2.3.1\n") == true)
  check("a different build does not match", cache.identityMatches("abc123-2.3.0", "abc123-2.3.1") == false)
  check("an empty stored identity does not match", cache.identityMatches("", "") == false)
  check("a missing stored identity does not match", cache.identityMatches(nil, "abc123-2.3.1") == false)
  check("a missing installed identity does not match", cache.identityMatches("abc123-2.3.1", nil) == false)
end

-- Bytecode path.
do
  check("bytecode path of a .lua", cache.bytecodePath("lib/bus.lua") == "lib/bus.luac")
  check("a non-Lua path has no bytecode path", cache.bytecodePath("lib/bus.txt") == nil)
  check("a bare .lua name", cache.bytecodePath(".lua") == ".luac")
end

-- Which file comes next: the first in order that needs compiling, skipping the current ones.
do
  local stamps = {
    ["a.lua"] = {stamp(2026, 12, 27, 10, 0, 0), stamp(2026, 12, 27, 10, 0, 0)},
    ["b.lua"] = {stamp(2026, 12, 27, 10, 0, 0), nil},
    ["c.lua"] = {nil, nil},
    ["d.lua"] = {stamp(2026, 12, 27, 11, 0, 0), stamp(2026, 12, 27, 10, 0, 0)},
  }
  local function statFn(path) local e = stamps[path] return e[1], e[2] end
  check("next is the first that needs compiling", cache.nextToCompile({"a.lua", "b.lua", "c.lua", "d.lua"}, statFn) == "b.lua")
  check("current bytecode is skipped", cache.nextToCompile({"a.lua", "c.lua"}, statFn) == nil)
  check("missing source is skipped", cache.nextToCompile({"c.lua", "d.lua"}, statFn) == "d.lua")
  check("empty list: nothing next", cache.nextToCompile({}, statFn) == nil)
end

-- Source list from the card: a directory listing only, no build file.
do
  local tree = {
    ["R"] = {"main.lua", "lib", "app", ".", "..", "README.txt", "._main.lua", "bus.luac"},
    ["R/lib"] = {"bus.lua", "._bus.lua", "sub", "."},
    ["R/lib/sub"] = {"deep.lua"},
    ["R/app"] = {"page.lua", "gfx"},
    ["R/app/gfx"] = {"icon.png", "x.luac"},
  }
  local function listFiles(path) return tree[path] end
  local got = cache.collectSources(listFiles, "R")
  local want = {"app/page.lua", "lib/bus.lua", "lib/sub/deep.lua", "main.lua"}
  local same = #got == #want
  for i = 1, #want do if got[i] ~= want[i] then same = false end end
  check("sources: .lua files, sorted, relative to root", same, table.concat(got, " "))
  check("sources: a missing folder gives no files", #cache.collectSources(function() return nil end, "R") == 0)
  check("sources: a file name is not walked into", #cache.collectSources(function(p) if p == "R" then return {"x.png"} end return nil end, "R") == 0)
  check("pass identity is a fixed scheme name", type(cache.PASS_IDENTITY) == "string" and cache.PASS_IDENTITY ~= "")
end

-- The walk takes one directory per step, and no step comes near the radio's 20 000 instruction limit.
do
  local tree = {R = {}}
  for d = 1, 80 do
    tree.R[#tree.R + 1] = "d" .. d
    local names = {"f1.lua"}
    for f = 2, 14 do names[#names + 1] = "f" .. f .. ".png" end
    tree["R/d" .. d] = names
  end
  local function listFiles(p) return tree[p] end
  local walk = cache.newSourceWalk(listFiles, "R")
  local steps, worst, done = 0, 0, false
  repeat
    local n = 0
    debug.sethook(function() n = n + 1 end, "", 1)
    done = walk.step()
    debug.sethook()
    steps = steps + 1
    if n > worst then worst = n end
  until done
  check("walk: one directory per step (root + 80 + finish)", steps == 82, "steps " .. steps)
  check("walk: worst step far below 20000 instructions", worst < 2000, "worst " .. worst)
  check("walk: all 80 sources found", walk.sources ~= nil and #walk.sources == 80)
end

-- A missing suite folder is a failed walk, not an empty suite.
do
  local walk = cache.newSourceWalk(function() return nil end, "R")
  check("walk: unreadable root fails", walk.step() == true and walk.failed == true)
end

-- An unreadable subdirectory, or a listing that raises, fails the whole walk: a partial list must
-- never mark the pass as done (CodeRabbit, #2993).
do
  local tree = {R = {"sub", "a.lua"}}
  local walk = cache.newSourceWalk(function(p) return tree[p] end, "R")
  while not walk.step() do end
  check("walk: an unreadable subdirectory fails the whole walk", walk.failed == true and #walk.sources == 0)

  local raising = cache.newSourceWalk(function(p) if p == "R" then return {"sub"} end error("boom") end, "R")
  while not raising.step() do end
  check("walk: a listing that raises fails the whole walk", raising.failed == true and #raising.sources == 0)
end

print(string.format("%d checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
print("ALL CHECKS PASSED")
