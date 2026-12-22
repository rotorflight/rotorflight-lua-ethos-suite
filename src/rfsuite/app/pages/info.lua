-- The Info page (issue #2898), opened by the header's info button on every screen.
--
-- Two things on one page. The user level decides how much of the menu shows
-- (app/menu_data.lua's minLevel). Below it, the flight-controller link as the
-- session holds it, which is what the connection dialog of #2318 showed: the
-- link state, how far the handshake has got, the craft name, the firmware and
-- the API version. Latency and drop rates are not kept by the session, so they
-- are not shown.
--
-- The level applies the moment it is chosen, without a Save: it is written to
-- settings.ini and published on settings.update, which app/tool.lua hands to
-- app/menu_container.lua. Every menu screen is built anew when it opens, so the
-- screen Back returns to already shows the new level.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local common = requireModule("app/diagnostics_common.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")

local PAGE_TITLE = "@i18n(app.modules.info.name)@"
local LINK_UP = "@i18n(app.connection_link_up)@"
local LINK_DOWN = "@i18n(app.connection_link_down)@"
local HANDSHAKE_FMT = "@i18n(app.connection_handshake_fmt)@"

-- Values are indexes into settingsStore.USER_LEVELS.
local LEVEL_CHOICES = {
  {"@i18n(app.modules.settings.user_level_beginner)@", 1},
  {"@i18n(app.modules.settings.user_level_intermediate)@", 2},
  {"@i18n(app.modules.settings.user_level_advanced)@", 3},
}

-- The handshake's steps, as the session records them (tasks/session.lua copyHandshake).
local HANDSHAKE_STEPS = {
  "apiVersion", "fcVariant", "mcuId", "craftName", "clockSynced",
  "batteryConfig", "smartfuelConfig", "rxMap",
}

local info = {}

-- How many of the handshake's steps the link has completed, and how many there are.
function info.handshakeProgress(session)
  local handshake = session and session.handshake
  local done = 0
  if type(handshake) == "table" then
    for _, step in ipairs(HANDSHAKE_STEPS) do
      if handshake[step] == true then done = done + 1 end
    end
  end
  return done, #HANDSHAKE_STEPS
end

local function apiVersionString(session)
  if session.apiVersion then return tostring(session.apiVersion) end
  if session.apiVersionMajor and session.apiVersionMinor then
    return string.format("%s.%s", session.apiVersionMajor, session.apiVersionMinor)
  end
  return nil
end

function info.open(opts)
  opts = opts or {}
  -- This page is what the info button opens; pressed here, it would only close
  -- the page and open it again.
  opts.info = false
  common.openReadOnlyPage(opts, PAGE_TITLE, function(ctx)
    -- The file as it was when the page opened. A level change writes this table
    -- with the new level, which costs what a settings page's Save costs
    -- (settings_store.commit, issue #2892). Loading the file again for each
    -- change could mean parsing it whole first, since a save drops the cache.
    local base = settingsStore.load()
    local level = settingsStore.userLevelRank(base)

    form.addChoiceField(form.addLine("@i18n(app.modules.settings.user_level)@"), nil, LEVEL_CHOICES,
      function() return level end,
      function(value)
        value = tonumber(value)
        local name = value and settingsStore.USER_LEVELS[value]
        if not name or value == level or ctx.isDisposed() then return end
        base.general = base.general or {}
        base.general.user_level = name
        local published, baseline = settingsStore.commit(base)
        if not published then
          base.general.user_level = settingsStore.USER_LEVELS[level]
          settingsSave.reportFailure()
          return
        end
        base = baseline
        level = value
        bus.publish("settings.update", published)
      end)

    form.addLine("@i18n(app.connection_title)@")
    local fields = {
      link = common.addValueLine("@i18n(app.connection_link)@", LINK_DOWN),
      handshake = common.addValueLine("@i18n(app.connection_handshake)@", nil),
      craft = common.addValueLine("@i18n(app.modules.diagnostics.craft_name)@", nil),
      firmware = common.addValueLine("@i18n(app.connection_firmware)@", nil),
      api = common.addValueLine("@i18n(app.modules.info.msp_version)@", nil),
    }

    -- The session is published again and again; a field is written only when
    -- what it shows has changed, and a text is formatted only then.
    local shown = {}
    local function show(key, value)
      if shown[key] == value then return end
      shown[key] = value
      common.updateField(fields[key], value)
    end

    local lastDone = nil
    local lastApi, lastMajor, lastMinor = nil, nil, nil
    local apiShown = false

    local function update(session)
      show("link", session.connected == true and LINK_UP or LINK_DOWN)
      local done, total = info.handshakeProgress(session)
      if done ~= lastDone then
        lastDone = done
        common.updateField(fields.handshake, string.format(HANDSHAKE_FMT, done, total))
      end
      show("craft", session.craftName)
      show("firmware", session.rfVersion or session.fcVersion)
      if not apiShown or session.apiVersion ~= lastApi or session.apiVersionMajor ~= lastMajor
          or session.apiVersionMinor ~= lastMinor then
        apiShown = true
        lastApi, lastMajor, lastMinor = session.apiVersion, session.apiVersionMajor, session.apiVersionMinor
        common.updateField(fields.api, apiVersionString(session))
      end
    end

    update(ctx.session)
    return {
      onSession = update,
      onReload = function() update(ctx.session) end,
    }
  end)
end

return info
