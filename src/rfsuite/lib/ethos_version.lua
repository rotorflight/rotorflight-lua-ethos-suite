-- Ethos firmware-version comparison. Stateless -- same category of
-- neutral utility as lib/elrs_decode_primitives.lua -- so any subsystem
-- may load this without it becoming shared state.
--
-- Ethos's version numbering jumped from an old 1.x line to a new 26.x
-- line, so {26, 1, 0} is a *newer* release than {1, 6, 5}, not an older
-- one -- callers gating on "has the new API" (e.g. lib/diy_sensor.lua's
-- rawValue/value push, widgets/dashboard.lua's theme-color support)
-- should compare against the 26.x line, not assume a small major number
-- means old.

local ethos_version = {}

function ethos_version.atLeast(target)
  -- system.getVersion() is available in Ethos 1.1.0 and later; this function is only
  -- called from Ethos contexts where it is guaranteed to exist.
  local version = system.getVersion() or {}
  local current = {
    tonumber(version.major or version.majorVersion) or 0,
    tonumber(version.minor or version.minorVersion) or 0,
    tonumber(version.revision or version.patch or version.revisionNumber) or 0,
  }
  for i = 1, 3 do
    local want = tonumber(target and target[i]) or 0
    if current[i] > want then return true end
    if current[i] < want then return false end
  end
  return true
end

-- True when form.openProgressDialog() is safe to call. Ethos 26.2.0 and
-- 26.2.1 retain every dialog's Lua callbacks (and what they reference) after
-- it closes, fixed in 26.2.2; on older firmware the suites skip the cosmetic
-- progress dialog instead. A getVersion() without version fields (test
-- stubs) is treated as fixed so harnesses keep exercising the dialog path.
function ethos_version.progressDialogSafe()
  local version = system.getVersion() or {}
  local major = tonumber(version.major or version.majorVersion)
  if not major then return true end
  local minor = tonumber(version.minor or version.minorVersion) or 0
  local revision = tonumber(version.revision or version.patch or version.revisionNumber) or 0
  if major ~= 26 then return major > 26 end
  if minor ~= 2 then return minor > 2 end
  return revision >= 2
end

-- True when Ethos lets go of every callback of a form or dialog that has closed. Before
-- 26.2.2 it can keep some, and with them whatever they reference. A version that cannot be
-- read counts as older.
function ethos_version.releasesClosedCallbacks()
  return ethos_version.atLeast({26, 2, 2})
end

-- True when the tool may release the field cache (app/field_layout.lua) on close: a callback
-- that Ethos keeps can reference the cached fields.
function ethos_version.fieldCacheReleasable()
  return ethos_version.releasesClosedCallbacks()
end

return ethos_version
