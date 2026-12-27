-- The background bytecode pass (issue #2977). Pure: every access to the radio is injected, so the
-- pass can be tested on the desktop. lib/luac_cache.lua holds the naming rule it uses.
--
-- One source is compiled per step, like EdgeTX. A source is compiled when its bytecode is missing,
-- or when the build identity stored by the last finished pass is not the installed one. When the
-- list is done, the identity is stored with the failed sources, so the loader leaves them alone.
-- An interrupted pass starts over: the identity is stored only at the end, so a new run compiles
-- every source again. That costs time, never correctness.

local cache = nil -- set by the caller: the rules module, so this file needs no require

local M = {}

-- deps:
--   cache      the rules module (lib/luac_cache.lua)
--   files      list of source paths, e.g. "lib/bus.lua"
--   installed  the build identity of the installed suite, or nil (a development install)
--   stored     the identity the last finished pass stored, or nil
--   exists(path) -> boolean            the bytecode is there
--   compile(path) -> boolean           compile one source, true on success
--   writeStored(identity, failed)      store the identity and the failed sources
--   isIdle() -> boolean                nothing that must not be disturbed is running
function M.new(deps)
  cache = deps.cache
  local self = {index = 1, done = false, compiled = 0, failed = {}}

  function self.step()
    if self.done then return "done" end
    if deps.installed == nil then
      self.done = true
      return "done"
    end
    if not deps.isIdle() then return "idle" end
    while self.index <= #deps.files do
      local path = deps.files[self.index]
      self.index = self.index + 1
      local bytecode = cache.bytecodePath(path)
      if bytecode and (deps.stored ~= deps.installed or not deps.exists(bytecode)) then
        if deps.compile(path) then
          self.compiled = self.compiled + 1
        else
          self.failed[#self.failed + 1] = path
        end
        return "compiled"
      end
    end
    if deps.stored ~= deps.installed or #self.failed > 0 then
      deps.writeStored(deps.installed, self.failed)
    end
    self.done = true
    return "done"
  end

  function self.isDone() return self.done end

  return self
end

return M
