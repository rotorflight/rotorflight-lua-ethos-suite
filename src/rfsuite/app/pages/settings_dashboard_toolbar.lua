-- Settings -> Dashboard -> Toolbar.
--
-- Which target each of the five toolbar slots of the dashboard widget opens
-- (lib/toolbar_targets.lua). One choice per slot. The choice values are the
-- positions in toolbarTargets.ORDER, because Ethos choice fields hold numbers;
-- the saved value is the target id.
-- The page wiring (state, Save, Back, handlers) is in app/settings_page.lua.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local settingsPage = requireModule("app/settings_page.lua")
local toolbarTargets = requireModule("lib/toolbar_targets.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@ / @i18n(app.modules.settings.dashboard_toolbar)@"

-- Position of each target id in the offered order, and the choice list for the fields.
local POSITION = {}
local CHOICES = {}
for i, id in ipairs(toolbarTargets.ORDER) do
  POSITION[id] = i
  local def = toolbarTargets.TARGETS[id]
  CHOICES[i] = { def.choice or def.title, i }
end

local function build(settings, ctx)
  settings.dashboard = settings.dashboard or {}

  for slot = 1, toolbarTargets.SLOT_COUNT do
    local key = toolbarTargets.slotKey(slot)
    form.addChoiceField(form.addLine("@i18n(app.modules.settings.toolbar_position)@ " .. slot), nil, CHOICES,
      function()
        -- The slots live in the dashboard section; the setter below writes there too.
        local s = ctx.get()
        local id = toolbarTargets.slotTarget(s and s.dashboard, slot)
        return POSITION[id]
      end,
      function(value)
        local s = ctx.get()
        if not s then return end
        local id = toolbarTargets.ORDER[tonumber(value)]
        if not id then return end
        s.dashboard = s.dashboard or {}
        s.dashboard[key] = id
        ctx.changed()
      end)
  end
end

local function open(opts)
  settingsPage.open(opts, {title = PAGE_TITLE, build = build})
end

return {open = open}
