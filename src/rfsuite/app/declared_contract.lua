-- The contract a dashboard theme declares in its init.lua (docs/dashboard-theme-contract.md), for the
-- pages that choose a theme or open its settings. Loaded for one theme at a time and not kept.
--
-- The manifest is run for that, as the dashboard does, but only where the word `contract` stands in a line
-- that is not a comment. What the manifest returns decides, so the word alone declares nothing.

--- `dir`: the theme's folder. nil for a theme without a contract.
return function(dir)
  local file = io.open((dir:find(":", 1, true) and "" or "SCRIPTS:/rfsuite/") .. dir .. "/init.lua", "rb")
  if not file then return nil end
  local named, line = false, file:read("L")
  while line do
    named = named or not line:find("^%s*%-%-") and line:find("contract", 1, true) ~= nil
    line = file:read("L")
  end
  file:close()
  local chunk = named and loadfile(dir .. "/init.lua")
  local ok, manifest = pcall(chunk or error)
  local contract = ok and type(manifest) == "table" and manifest.contract
  return type(contract) == "number" and contract or nil
end
