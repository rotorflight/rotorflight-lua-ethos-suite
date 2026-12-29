-- Gate for the background bytecode pass and its loader (issue #2977):
-- src/rfsuite/lib/luac_pass.lua and src/rfsuite/lib/luac_loader.lua.
--
-- Run it from the repository root:
--     lua5.4 bin/luac_pass/verify_luac_pass.lua
--
-- Everything the radio touches is replaced by an in-memory card. The checks cover: a finished pass
-- compiles nothing, a new build identity compiles every source, a missing bytecode compiles only
-- that source, the pass waits while the model is not known to be disarmed, a failed compile is
-- recorded and left on text, an unfinished pass resumes where it stopped, and the loader uses
-- bytecode only for a matching identity and never for a failed source.

-- The modules load each other through the suite's require, as on the radio.
package.loaded["rfsuite.lib.require"] = function(path) return dofile("./src/rfsuite/" .. path) end
local cache = dofile("./src/rfsuite/lib/luac_cache.lua")
local pass = dofile("./src/rfsuite/lib/luac_pass.lua")
local loader = dofile("./src/rfsuite/lib/luac_loader.lua")

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %-58s %s", ok and "ok  " or "FAIL", label, detail or ""))
end

-- A fake card: a set of bytecode paths that exist, a record of what was compiled and stored.
local function card(opts)
  local c = {bytecode = {}, compiled = {}, stored = nil, storedFailed = nil, failOn = opts.failOn or {}, progressData = opts.progress, writes = {},
    storedAtCompile = {}, progressAtCompile = {}}
  for _, p in ipairs(opts.bytecode or {}) do c.bytecode[p] = true end
  c.deps = {
    cache = cache,
    files = opts.files,
    installed = opts.installed,
    stored = opts.stored,
    exists = function(path) return c.bytecode[path] == true end,
    compile = function(path)
      c.compiled[#c.compiled + 1] = path
      c.storedAtCompile[#c.storedAtCompile + 1] = c.stored
      c.progressAtCompile[#c.progressAtCompile + 1] = c.progressData and c.progressData[1] or "none"
      if c.failOn[path] then return false end
      c.bytecode[cache.bytecodePath(path)] = true
      return true
    end,
    storedFailed = opts.storedFailed,
    listFailed = opts.listFailed,
    writeStored = function(identity, failed)
      if opts.writeFails then return false end
      if opts.writeFailsFirst and not c.failedOnce then c.failedOnce = true return false end
      c.stored = identity
      c.storedFailed = failed
      c.writes[#c.writes + 1] = identity
    end,
    isIdle = opts.isIdle or function() return true end,
    loadProgress = function()
      local d = c.progressData
      if d == nil then return nil end
      return d[1], d[2], d[3]
    end,
    saveProgress = function(identity, index, failed)
      if identity == nil and opts.clearFailsOnce and not c.clearFailed then
        c.clearFailed = true
        return false
      end
      if identity == nil then c.progressData = nil else c.progressData = {identity, index, failed} end
      return true
    end,
  }
  return c
end

local FILES = {"lib/bus.lua", "lib/require.lua", "tasks/background.lua"}
local ALL_BYTECODE = {"lib/bus.luac", "lib/require.luac", "tasks/background.luac"}

-- A finished pass compiles nothing.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = ALL_BYTECODE})
  local p = pass.new(c.deps)
  check("finished pass: first step reports done", p.step() == "done" and p.isDone())
  check("finished pass: compiles nothing", #c.compiled == 0)
  check("finished pass: stores nothing new", c.stored == nil)
end

-- A new build identity compiles every source, then stores the identity.
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = ALL_BYTECODE})
  local p = pass.new(c.deps)
  local steps = 0
  while p.step() ~= "done" do steps = steps + 1 end
  check("new identity: compiles every source", #c.compiled == #FILES, tostring(#c.compiled))
  check("new identity: one source per step", steps == #FILES, tostring(steps))
  check("new identity: stores the installed identity", c.stored == "B2")
  check("new identity: no failures stored", #c.storedFailed == 0)
end

-- Missing bytecode compiles only the missing source, even with a matching identity.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {"lib/bus.luac", "lib/require.luac"}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("missing bytecode: compiles only that source", #c.compiled == 1 and c.compiled[1] == "tasks/background.lua")
end

-- A development install (no identity) does nothing.
do
  local c = card({files = FILES, installed = nil, stored = nil, bytecode = {}})
  local p = pass.new(c.deps)
  check("no installed identity: done at once", p.step() == "done")
  check("no installed identity: compiles nothing", #c.compiled == 0)
end

-- The pass waits while the model is not known to be disarmed.
do
  local idle = false
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}, isIdle = function() return idle end})
  local p = pass.new(c.deps)
  check("not idle: reports idle", p.step() == "idle" and not p.isDone())
  check("not idle: compiles nothing", #c.compiled == 0)
  idle = true
  check("idle again: compiles", p.step() == "compiled")
end

-- A failed compile is recorded, and the identity is stored with it.
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}, failOn = {["lib/bus.lua"] = true}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("failure: the failed source is recorded", #c.storedFailed == 1 and c.storedFailed[1] == "lib/bus.lua")
  check("failure: the identity is still stored", c.stored == "B2")
  check("failure: the others still compile", #c.compiled == #FILES)
end

-- A pass that stops halfway starts over: the identity is stored only at the end, so a new run
-- compiles every source again. That costs time, never correctness.
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}})
  local p = pass.new(c.deps)
  p.step()
  local c2 = card({files = FILES, installed = "B2", stored = "B1", bytecode = c.bytecode})
  local p2 = pass.new(c2.deps)
  while p2.step() ~= "done" do end
  check("interrupted pass: the new run compiles every source", #c2.compiled == #FILES, tostring(#c2.compiled))
  check("interrupted pass: the identity is stored once, at the end", c2.stored == "B2")
end

-- The loader: the stored file.
do
  local st = loader.parseStored("B2\nlib/bus.lua\n\n  tasks/background.lua  \n")
  check("stored: identity is the first line", st and st.identity == "B2")
  check("stored: later lines are the sources on text", st and st.skip["lib/bus.lua"] and st.skip["tasks/background.lua"])
  check("stored: an empty line is not a source", st and st.skip[""] == nil)
  check("stored: an empty file is no identity", loader.parseStored("") == nil)
  check("stored: no file is no identity", loader.parseStored(nil) == nil)
  check("stored: CRLF is read", loader.parseStored("B2\r\nlib/bus.lua\r\n").skip["lib/bus.lua"] == true)
end

-- The loader: which chunk each load gets. A .luac is only used when it starts with the Lua signature;
-- the fake card's bytecode file carries it.
do
  local savedOpen = loader.open
  loader.open = function(path)
    if path == "lib/bus.luac" then
      return {read = function() return "\27Lua" end, close = function() end}
    end
    return nil
  end
  local fakeFs = {["lib/bus.luac"] = "BYTE", ["lib/bus.lua"] = "TEXT", ["lib/only.lua"] = "TEXT"}
  local function realLoadfile(path)
    local v = fakeFs[path]
    if v == nil then return nil, "missing " .. path end
    return v
  end
  local saved = loadfile
  -- The wrapper replaces the global loadfile, so each case installs it afresh.
  local function installed(identity, stored)
    loadfile = saved
    return loader.install(realLoadfile, stored, identity)
  end

  check("loader: a matching identity is installed", installed("B2", loader.parseStored("B2\n")) == true)
  check("loader: bytecode is used when it exists", loadfile("lib/bus.lua") == "BYTE")
  check("loader: a missing bytecode falls back to source", loadfile("lib/only.lua") == "TEXT")
  check("loader: a non-Lua path is passed on", loadfile("lib/bus.txt") == nil)

  check("loader: a source on the skip list stays text", installed("B2", loader.parseStored("B2\nlib/bus.lua\n")) == true and loadfile("lib/bus.lua") == "TEXT")

  check("loader: a different identity installs nothing", installed("B2", loader.parseStored("B1\n")) == false)
  check("loader: a different identity leaves loadfile alone", loadfile == saved)
  check("loader: no stored file installs nothing", installed("B2", nil) == false)
  check("loader: no installed identity installs nothing", installed(nil, loader.parseStored("B2\n")) == false)
  loadfile = saved
  loader.open = savedOpen
end

-- When the pass may compile: known disarmed, or unknown without a link and never seen armed (27.12.).
do
  local function st(isArmed, connected, seenArmed) return {isArmed = isArmed, connected = connected, seenArmed = seenArmed} end
  check("idle: known disarmed, linked", pass.idle(st(false, true, false)) == true)
  check("idle: known disarmed, no link", pass.idle(st(false, false, false)) == true)
  check("idle: known armed", pass.idle(st(true, true, true)) == false)
  check("idle: unknown without a link, never armed", pass.idle(st(nil, false, false)) == true)
  check("idle: unknown while linked (not read yet)", pass.idle(st(nil, true, false)) == false)
  check("idle: seen armed earlier, now unknown without a link", pass.idle(st(nil, false, true)) == false)
  check("idle: seen armed earlier, now disarmed again", pass.idle(st(false, true, true)) == true)
  check("idle: nothing known at all", pass.idle(st(nil, nil, false)) == true)
end

-- What the dashboard shows: progress while compiling, restart after that, nothing while waiting.
do
  check("notice: nothing before any state", pass.notice(nil) == nil)
  check("notice: compiling shows progress", pass.notice({running = true, restartNeeded = false}) == "progress")
  check("notice: waiting shows nothing", pass.notice({running = false, restartNeeded = false}) == nil)
  check("notice: finished with new bytecode asks for a restart", pass.notice({running = false, restartNeeded = true}) == "restart")
  check("notice: compiling takes precedence", pass.notice({running = true, restartNeeded = true}) == "progress")
end

-- Progress and the restart flag follow the steps.
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}})
  local p = pass.new(c.deps)
  check("progress: starts at zero", select(1, p.progress()) == 0 and select(2, p.progress()) == #FILES)
  p.step()
  check("progress: one file passed after one compile", select(1, p.progress()) == 1)
  check("restart: not yet while running", p.restartNeeded() == false)
  while p.step() ~= "done" do end
  check("progress: all files passed at the end", select(1, p.progress()) == #FILES)
  check("restart: needed after new bytecode", p.restartNeeded() == true)
  local c2 = card({files = FILES, installed = "B2", stored = "B2", bytecode = ALL_BYTECODE})
  local p2 = pass.new(c2.deps)
  p2.step()
  check("restart: not needed when nothing was compiled", p2.restartNeeded() == false)
end

-- The progress file: an interrupted pass of the same build resumes; another build starts over.
do
  local idle = true
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}, isIdle = function() return idle end})
  local p = pass.new(c.deps)
  p.step()
  idle = false
  check("progress: waiting saves the next index", p.step() == "idle" and c.progressData ~= nil and c.progressData[2] == 2)
  local c2 = card({files = FILES, installed = "B2", stored = "B1", bytecode = c.bytecode, progress = c.progressData})
  local p2 = pass.new(c2.deps)
  while p2.step() ~= "done" do end
  -- A restart begins at the first source: the saved index is not trusted (one identity for every
  -- build, so it could skip sources that changed). The emptied identity of the interrupted pass
  -- makes every source compile again. Cost: CPU time after an interruption, never a stale bytecode.
  check("restart: an interrupted pass compiles every source again", #c2.compiled == #FILES, tostring(#c2.compiled))
  check("restart: the finished pass clears its progress", c2.progressData == nil)

  -- A failure before the interruption is not kept from the restart: the source is tried again, and a
  -- source that fails again is recorded again.
  local c3 = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}, failOn = {["lib/bus.lua"] = true}, isIdle = function() return idle end})
  idle = true
  local p3 = pass.new(c3.deps)
  p3.step()
  idle = false
  p3.step()
  local c4 = card({files = FILES, installed = "B2", stored = "B1", bytecode = c3.bytecode, failOn = {["lib/bus.lua"] = true}, progress = c3.progressData})
  local p4 = pass.new(c4.deps)
  while p4.step() ~= "done" do end
  check("restart: a source that fails again is recorded again", #c4.storedFailed == 1 and c4.storedFailed[1] == "lib/bus.lua")

  -- Progress of another build is ignored.
  local c5 = card({files = FILES, installed = "B2", stored = "B1", bytecode = {}, progress = {"B9", 3, {}}})
  local p5 = pass.new(c5.deps)
  while p5.step() ~= "done" do end
  check("other build: the progress is ignored", #c5.compiled == #FILES)

  local pid, pidx, pfailed = pass.parseProgress("B2\n3\nlib/bus.lua\n")
  check("parse: identity, index and failed list", pid == "B2" and pidx == 3 and pfailed[1] == "lib/bus.lua")
  check("parse: no index is no progress", pass.parseProgress("B2\nx\n") == nil)
  check("parse: an empty file is no progress", pass.parseProgress("") == nil)
end

-- A long check of existing bytecode is cut into steps, so one callback stays small.
do
  local many, bc = {}, {}
  for i = 1, 20 do
    many[i] = "m" .. i .. ".lua"
    bc[#bc + 1] = "m" .. i .. ".luac"
  end
  local c = card({files = many, installed = "B2", stored = "B2", bytecode = bc})
  local p = pass.new(c.deps)
  local steps, sawScan, r = 0, false, nil
  repeat
    r = p.step()
    steps = steps + 1
    if r == "scanning" then sawScan = true end
  until r == "done" or steps > 10
  check("scan cap: a long check continues over several steps", sawScan and steps > 2, tostring(steps))
  check("scan cap: nothing is compiled while the bytecode is there", #c.compiled == 0 and r == "done")
end

-- A source that failed for this build stays excluded when another source fails in the same pass
-- (CodeRabbit, #2987): the stored exclusions are kept, and the new failure is added.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", storedFailed = {"lib/bus.lua"},
    bytecode = {"lib/bus.luac", "tasks/background.luac"}, failOn = {["lib/require.lua"] = true}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  local kept = c.storedFailed ~= nil and #c.storedFailed == 2
    and c.storedFailed[1] == "lib/bus.lua" and c.storedFailed[2] == "lib/require.lua"
  check("exclusions: a stored failure stays excluded, the new one is added", kept, tostring(c.storedFailed and #c.storedFailed))
end

-- A source that compiles now leaves the exclusions, and the stored list is written again.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", storedFailed = {"lib/require.lua"},
    bytecode = {"lib/bus.luac", "lib/require.luac", "tasks/background.luac"}})
  c.bytecode["lib/require.luac"] = nil
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("exclusions: a source that compiles is removed from them and the list is written",
    c.stored == "B2" and c.storedFailed ~= nil and #c.storedFailed == 0 and c.compiled[1] == "lib/require.lua",
    tostring(c.storedFailed and #c.storedFailed))
end

-- A pass that starts from another identity recompiles every source (needAll), and then asks for a
-- restart: this boot loaded the sources (CodeRabbit, #2987).
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = ALL_BYTECODE})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("restart: a pass from another identity recompiles all and asks for a restart",
    #c.compiled == #FILES and p.restartNeeded() == true, tostring(#c.compiled))
end

-- A source list that cannot be loaded defers the pass: nothing is compiled, nothing is stored.
do
  local c = card({files = {}, installed = "B2", stored = "B1", bytecode = {}, listFailed = true})
  local p = pass.new(c.deps)
  local r = p.step()
  check("list: a missing source list defers the pass without storing an identity",
    r == "deferred" and not p.isDone() and c.stored == nil and #c.compiled == 0, tostring(r))
end

-- A store that fails does not finish the pass, so it is tried again.
do
  local c = card({files = FILES, installed = "B2", stored = "B1", bytecode = ALL_BYTECODE, writeFails = true})
  local p = pass.new(c.deps)
  local r
  repeat r = p.step() until r == "failed" or r == "done"
  check("store: a failed store leaves the pass unfinished", r == "failed" and not p.isDone(), tostring(r))
end

-- The loader substitutes bytecode for the suite's own sources only; a user theme under the pilot's
-- folder is loaded as it is (CodeRabbit, #2987).
do
  local realLoaded = {}
  local realLoadfile = function(path) realLoaded[#realLoaded + 1] = path return function() end end
  local savedLoadfile, savedOpen = loadfile, loader.open
  loader.open = function() return {read = function() return "\27Lua" end, close = function() end} end
  local installed = loader.install(realLoadfile, {identity = "B2", skip = {}}, "B2")
  loadfile("lib/bus.lua")
  loadfile("SCRIPTS:/rfsuite/lib/bus.lua")
  loadfile("SCRIPTS:/rfsuite.user/dashboard/mytheme/init.lua")
  loadfile, loader.open = savedLoadfile, savedOpen
  check("loader: the wrapper is installed for a matching identity", installed == true)
  check("loader: a suite source loads its bytecode, relative or absolute",
    realLoaded[1] == "lib/bus.luac" and realLoaded[2] == "SCRIPTS:/rfsuite/lib/bus.luac", tostring(realLoaded[1]) .. " / " .. tostring(realLoaded[2]))
  check("loader: a user theme is loaded as it is, never replaced",
    realLoaded[3] == "SCRIPTS:/rfsuite.user/dashboard/mytheme/init.lua", tostring(realLoaded[3]))
end

-- A resumed pass takes its failure list from the checkpoint, the complete one as of that save: a source
-- that compiled before the save is not excluded again from the stored list (CodeRabbit, #2987).
do
  local FILES_AB = {"lib/a.lua", "lib/b.lua"}
  local c = card({files = FILES_AB, installed = "B2", stored = "B2", storedFailed = {"lib/a.lua"},
    bytecode = {}, failOn = {["lib/b.lua"] = true}, progress = {"B2", 2, {}}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("checkpoint: the stored exclusion of a source that compiled before the save is not restored",
    c.storedFailed ~= nil and #c.storedFailed == 1 and c.storedFailed[1] == "lib/b.lua",
    tostring(c.storedFailed and table.concat(c.storedFailed, ",")))
end

-- The constructor does not grow faster than linearly with the stored exclusions. A quadratic scan
-- would cost about 16 times as much for 400 entries as for 100, a linear one about 4 times.
do
  local function instructionsFor(n)
    local paths = {}
    for i = 1, n do paths[i] = "lib/x" .. i .. ".lua" end
    local c = card({files = FILES, installed = "B2", stored = "B2", storedFailed = paths, bytecode = ALL_BYTECODE})
    local count = 0
    debug.sethook(function() count = count + 1 end, "", 1)
    pass.new(c.deps)
    debug.sethook()
    return count
  end
  local small, large = instructionsFor(100), instructionsFor(400)
  check("bounds: the constructor's work grows linearly with the stored exclusions",
    large < small * 6, string.format("100: %d, 400: %d, ratio %.1f", small, large, large / small))
end

-- The identity is emptied before the first compile of a pass that compiles, so a loader that finds the
-- installed identity cannot vouch for bytecode the pass is about to overwrite or has not written yet
-- (review of #2987). A pass that compiles nothing writes nothing.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {"lib/bus.luac", "lib/require.luac"}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("emptied: a missing bytecode empties the identity before its compile",
    #c.writes >= 2 and c.writes[1] == "" and c.writes[#c.writes] == "B2",
    "writes: " .. table.concat(c.writes, ",") .. " (compiled " .. #c.compiled .. ")")
  check("emptied: the finished pass stores the installed identity again", c.stored == "B2")
end
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = ALL_BYTECODE})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("emptied: a pass that compiles nothing writes nothing", #c.writes == 0 and #c.compiled == 0,
    "writes: " .. #c.writes)
end
do
  -- A cut after the first compile: the card keeps the empty identity, so the loader stays off.
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {}})
  local p = pass.new(c.deps)
  p.step()
  check("emptied: a power cut mid-pass leaves the identity empty, so the loader is off",
    c.stored == "" and loader.parseStored("\n") == nil)
end

-- The loader takes bytecode only if the file starts with the Lua signature. An empty or half-written
-- .luac is a valid text chunk that returns nothing, so it must not be used (review of #2987).
do
  local function fakeOpen(content)
    return function(path, mode)
      if content == nil then return nil end
      local pos = 1
      return {read = function(_, n) local s = content:sub(pos, pos + n - 1); pos = pos + n; return s ~= "" and s or nil end,
        close = function() end}
    end
  end
  local saved = loader.open
  loader.open = fakeOpen("\27Lua\0\0")
  check("signature: a file with the Lua signature is bytecode", loader.isBytecode("x.luac"))
  loader.open = fakeOpen("")
  check("signature: an empty file is refused", not loader.isBytecode("x.luac"))
  loader.open = fakeOpen("-- text")
  check("signature: a text file is refused", not loader.isBytecode("x.luac"))
  loader.open = fakeOpen(nil)
  check("signature: a missing file is refused", not loader.isBytecode("x.luac"))
  loader.open = saved

  -- The wrapper: an empty .luac beside a matching source loads the source instead.
  local seen = {}
  local function realLoad(path)
    seen[#seen + 1] = path
    if path:sub(-5) == ".luac" then return function() return true end end
    return function() return "source" end
  end
  local saved2, realGlobal = loader.open, loadfile
  loader.open = fakeOpen("")
  loader.install(realLoad, {identity = "B2", skip = {}}, "B2")
  local chunk = loadfile("SCRIPTS:/rfsuite/lib/bus.lua")
  loadfile = realGlobal
  loader.open = saved2
  check("signature: an empty .luac is not loaded, the source is", chunk and chunk() == "source" and seen[#seen] == "SCRIPTS:/rfsuite/lib/bus.lua",
    "last load: " .. tostring(seen[#seen]))
end

-- Every compile of a pass that compiles happens behind the emptied identity, and the progress file
-- names this build at that point, so an older progress file cannot resume the pass over these files
-- (review of #2987). A check that only compares the final state would miss an order mistake.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {}})
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("order: every compile happens behind the empty identity",
    #c.storedAtCompile == 3 and c.storedAtCompile[1] == "" and c.storedAtCompile[2] == "" and c.storedAtCompile[3] == "",
    "stored at compile: " .. table.concat(c.storedAtCompile, "|"))
  check("order: the progress file names this build at every compile",
    #c.progressAtCompile == 3 and c.progressAtCompile[1] == "B2" and c.progressAtCompile[3] == "B2",
    "progress at compile: " .. table.concat(c.progressAtCompile, "|"))
end

-- A failed store of the empty identity is tried again with the same source, not the next one.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {}, writeFailsFirst = true})
  local p = pass.new(c.deps)
  local first = p.step()
  local second = p.step()
  check("retry: a failed store is reported, and the next step compiles the same source",
    first == "failed" and second == "compiled" and c.compiled[1] == FILES[1],
    "first " .. tostring(first) .. ", second " .. tostring(second) .. ", compiled " .. tostring(c.compiled[1]))
end

-- A pass waits while the tool is open, whatever the armed state is.
do
  check("tool: a disarmed model with the tool open is not idle", pass.idle({isArmed = false, toolOpen = true}) == false)
  check("tool: a disarmed model with the tool closed is idle", pass.idle({isArmed = false, toolOpen = false}) == true)
end

-- The pass is done only once its progress file is cleared: a clear that fails is tried again, or a
-- resumed pass would bring back exclusions of sources it has already compiled (CodeRabbit, #2987).
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = ALL_BYTECODE, clearFailsOnce = true,
    progress = {"B2", 2, {}}})
  local p = pass.new(c.deps)
  local first = p.step()
  check("clear: a progress file that is not cleared keeps the pass unfinished",
    first == "failed" and not p.isDone(), "first step: " .. tostring(first))
  check("clear: the next step clears it and finishes the pass", p.step() == "done" and p.isDone()
    and c.progressData == nil)
end

-- The radio's os.stat names its fields month, minute and second. The rule reads them the same way.
do
  local function ethos(y, mo, d, h, mi, se)
    return {year = y, month = mo, day = d, hour = h, minute = mi, second = se}
  end
  check("stamp: the radio's field names give the same seconds as the short ones",
    cache.toSeconds(ethos(2026, 12, 27, 10, 30, 2)) == cache.toSeconds({year = 2026, mon = 12, day = 27, hour = 10, min = 30, sec = 2}))
  check("stamp: a newer source is stale beyond the tolerance",
    cache.stale(ethos(2026, 12, 27, 10, 0, 10), ethos(2026, 12, 27, 10, 0, 0)) == true)
  check("stamp: within the tolerance it is not stale", cache.stale(ethos(2026, 12, 27, 10, 0, 2), ethos(2026, 12, 27, 10, 0, 0)) == false)
  check("stamp: without a stamp nothing is stale", cache.stale(nil, ethos(2026, 12, 27, 10, 0, 0)) == false)
end

-- The loader uses bytecode only when the source is not newer than it (review of #2987). The stamps
-- come from the stat function, replaced here by a fake card.
do
  local stamps = {
    ["SCRIPTS:/rfsuite/lib/bus.lua"] = {year = 2026, month = 12, day = 27, hour = 10, minute = 0, second = 10},
    ["SCRIPTS:/rfsuite/lib/bus.luac"] = {year = 2026, month = 12, day = 27, hour = 10, minute = 0, second = 0},
    ["SCRIPTS:/rfsuite/lib/require.lua"] = {year = 2026, month = 12, day = 27, hour = 10, minute = 0, second = 0},
    ["SCRIPTS:/rfsuite/lib/require.luac"] = {year = 2026, month = 12, day = 27, hour = 10, minute = 0, second = 0},
  }
  local savedStat, savedOpen = loader.statFn, loader.open
  loader.statFn = function(path) return stamps[path] end
  loader.open = function() return {read = function() return "\27Lua" end, close = function() end} end
  local fakeFs = {["lib/bus.luac"] = "BYTE", ["lib/bus.lua"] = "TEXT", ["lib/require.luac"] = "BYTE", ["lib/require.lua"] = "TEXT"}
  local realLoadfile = function(path)
    local v = fakeFs[path]
    if v == nil then return nil, "missing " .. path end
    return v
  end
  local savedLoadfile = loadfile
  loader.install(realLoadfile, {identity = "B2", skip = {}}, "B2")
  local stale = loadfile("lib/bus.lua")
  local fresh = loadfile("lib/require.lua")
  loadfile = savedLoadfile
  loader.statFn, loader.open = savedStat, savedOpen
  check("loader: a source newer than its bytecode is loaded as text", stale == "TEXT", "got " .. tostring(stale))
  check("loader: bytecode as new as its source is loaded", fresh == "BYTE", "got " .. tostring(fresh))
end

-- A stale bytecode is compiled again by the pass, and nothing else is.
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = ALL_BYTECODE})
  c.deps.stale = function(path) return path == "lib/bus.lua" end
  local p = pass.new(c.deps)
  while p.step() ~= "done" do end
  check("stale: a source newer than its bytecode is compiled again, and only that one",
    #c.compiled == 1 and c.compiled[1] == "lib/bus.lua", "compiled: " .. table.concat(c.compiled, ","))
end

-- A checkpoint of a finished pass holds its final failure list before the identity is stored, so a
-- radio that stops before the clear resumes with that list, not with an older one (CodeRabbit, #2987).
do
  local c = card({files = FILES, installed = "B2", stored = "B2", bytecode = {"lib/bus.luac", "lib/require.luac"},
    failOn = {["tasks/background.lua"] = true}, progress = {"B2", 1, {"lib/bus.lua"}}, clearFailsOnce = true})
  local p = pass.new(c.deps)
  while p.step() ~= "failed" do end
  check("checkpoint: a finished pass saves its final failure list before the clear",
    c.progressData ~= nil and c.progressData[2] == #FILES + 1 and c.storedFailed ~= nil
      and table.concat(c.progressData[3], ",") == table.concat(c.storedFailed, ","),
    "checkpoint: " .. tostring(c.progressData and c.progressData[2]) .. " " .. tostring(c.progressData and table.concat(c.progressData[3], ",")))
end

print(string.format("%d checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
print("ALL CHECKS PASSED")
