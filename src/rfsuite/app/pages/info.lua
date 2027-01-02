-- The Info page (issue #2898), opened by the header's info button on every screen.
--
-- Two things on one page. The user level decides how much of the menu shows
-- (app/menu_data.lua's minLevel). Below it, the flight-controller link as the
-- session holds it, which is what the connection dialog of #2318 showed: the
-- link state, how far the handshake has got, the craft name, the firmware and
-- the API version. Latency and drop rates are not kept by the session, so they
-- are not shown.
--
-- The level is a setting like any other: it is saved with the page's Save
-- (app/settings_page.lua, the same wiring as Settings > General), and Back with
-- an unsaved level asks first. The save publishes settings.update, which
-- app/tool.lua hands to app/menu_container.lua; every menu screen is built anew
-- when it opens, so the screen Back returns to shows the saved level.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local i18nFormat = requireModule("lib/i18n_format.lua")
local bus = requireModule("lib/bus.lua")
local settingsPage = requireModule("app/settings_page.lua")
local settingsStore = requireModule("lib/settings_store.lua")

local PAGE_TITLE = "@i18n(app.modules.info.name)@"
local LINK_UP = "@i18n(app.connection_link_up)@"
local LINK_DOWN = "@i18n(app.connection_link_down)@"
local HANDSHAKE_FMT = "@i18n(app.connection_handshake_fmt)@"

-- Values are indexes into settingsStore.USER_LEVELS; Settings > General offers the same list.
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

local function text(value)
  if value == nil or value == "" then return "-" end
  return tostring(value)
end

local function apiVersionString(session)
  if session.apiVersion then return tostring(session.apiVersion) end
  if session.apiVersionMajor and session.apiVersionMinor then
    return string.format("%s.%s", session.apiVersionMajor, session.apiVersionMinor)
  end
  return nil
end

function info.open(opts)
  local sessionHandler = nil

  local function build(_, ctx)
    form.addChoiceField(form.addLine("@i18n(app.modules.settings.user_level)@"), nil, LEVEL_CHOICES,
      function()
        return settingsStore.userLevelRank(ctx.get())
      end,
      function(value)
        local s = ctx.get()
        value = tonumber(value)
        local name = value and settingsStore.USER_LEVELS[value]
        if not s or not name then return end
        s.general = s.general or {}
        s.general.user_level = name
        ctx.changed()
      end)

    form.addLine("@i18n(app.connection_title)@")
    local function valueLine(label, initial)
      return form.addStaticText(form.addLine(label), nil, text(initial))
    end
    local fields = {
      link = valueLine("@i18n(app.connection_link)@", LINK_DOWN),
      handshake = valueLine("@i18n(app.connection_handshake)@", nil),
      craft = valueLine("@i18n(app.modules.diagnostics.craft_name)@", nil),
      firmware = valueLine("@i18n(app.connection_firmware)@", nil),
      api = valueLine("@i18n(app.modules.info.msp_version)@", nil),
    }

    -- The session is published again and again; a field is written only when
    -- what it shows has changed, and a text is formatted only then.
    local shown = {}
    local function write(key, value)
      local field = fields[key]
      if field and field.value then field:value(text(value)) end
    end
    local function show(key, value)
      if shown[key] == value then return end
      shown[key] = value
      write(key, value)
    end

    local lastDone = nil
    local lastApi, lastMajor, lastMinor = nil, nil, nil
    local apiShown = false

    local function update(session)
      if ctx.isDisposed() then return end
      session = session or {}
      show("link", session.connected == true and LINK_UP or LINK_DOWN)
      local done, total = info.handshakeProgress(session)
      if done ~= lastDone then
        lastDone = done
        write("handshake", i18nFormat.format(HANDSHAKE_FMT, done, total))
      end
      show("craft", session.craftName)
      show("firmware", session.rfVersion or session.fcVersion)
      if not apiShown or session.apiVersion ~= lastApi or session.apiVersionMajor ~= lastMajor
          or session.apiVersionMinor ~= lastMinor then
        apiShown = true
        lastApi, lastMajor, lastMinor = session.apiVersion, session.apiVersionMajor, session.apiVersionMinor
        write("api", apiVersionString(session))
      end
    end

    update(nil)
    -- session.update is retained: subscribing replays the latest session at once.
    sessionHandler = bus.subscribe("session.update", update)
  end

  settingsPage.open(opts, {
    title = PAGE_TITLE,
    build = build,
    -- This page is what the info button opens; pressed here, it would only close
    -- the page and open it again.
    info = false,
    onClose = function()
      if sessionHandler then
        bus.unsubscribe("session.update", sessionHandler)
        sessionHandler = nil
      end
    end,
  })
end

return info
