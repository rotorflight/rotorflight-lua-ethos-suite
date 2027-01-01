-- The contract a dashboard theme declares in its init.lua (docs/dashboard-theme-contract.md), for the
-- pages that choose a theme or open its settings. Loaded for one theme at a time and not kept.
--
-- The manifest is run for that, as the dashboard does, but only where the word `contract` stands in a line
-- that is not a comment, and the first such line is enough. What the manifest returns decides, so the word alone
-- declares nothing, and `["contract"] = 1` declares as much as `contract = 1`.

-- The version this suite keeps. It stands on a line of its own in widgets/dashboard/theme_contract.lua,
-- where the themes repository reads it too (tools/lint_themes.py). Read here the same way, so that a page
-- compiles nothing for one number. nil where the file cannot be read.
local function kept()
  local file = io.open("SCRIPTS:/rfsuite/widgets/dashboard/theme_contract.lua", "rb")
  if not file then return nil end
  local version, line = nil, file:read("L")
  while line and not version do
    version = tonumber(line:match("^local CONTRACT = (%d+)%s*$"))
    line = file:read("L")
  end
  file:close()
  return version
end

--- `dir`: the theme's folder. The declared version, nil for a theme without a contract, and true where it
--- is later than the one this suite keeps. 0 where the manifest names one and fails: the page is opened with
--- `suite` then, and an error in it does not end the page.
return function(dir)
  local file = io.open((dir:find(":", 1, true) and "" or "SCRIPTS:/rfsuite/") .. dir .. "/init.lua", "rb")
  if not file then return nil end
  local named, line = false, file:read("L")
  while line and not named do
    named = not line:find("^%s*%-%-") and line:find("%f[%w_]contract%f[^%w_]") ~= nil
    line = file:read("L")
  end
  file:close()
  if not named then return nil end
  local chunk, manifest = loadfile(dir .. "/init.lua")
  local ok = chunk ~= nil
  if chunk then ok, manifest = pcall(chunk) end
  if not ok then
    print("[settings] " .. dir .. "/init.lua failed: " .. tostring(manifest))
    return 0
  end
  local contract = type(manifest) == "table" and manifest.contract
  if type(contract) ~= "number" then return nil end
  local suite = kept()
  return contract, suite ~= nil and contract > suite
end
