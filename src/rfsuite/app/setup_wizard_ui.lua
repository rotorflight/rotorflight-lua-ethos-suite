-- Setup Wizard screens: what every step's screen is made of. A title, a few
-- lines of text, an optional picture (app/setup_wizard_art.lua) or other
-- drawing, rows of values, and one row of buttons along the bottom in the
-- same order on every screen: Back on the left, the screen's own buttons
-- (answers, Start, nudges), the way forward on the right.
-- The buttons are form fields (touch and the rotary encoder both work); the
-- rest is drawn from the page's paint handler, below the header.
--
--   local screen = ui.new(wiz)
--   -- in step.build():
--   screen:begin()
--   screen:text(title, body, accentLine)
--   screen:picture(art.layout(...), caption)   -- or screen:draw(fn)
--   screen:checks({{label =, answer =, press =}, ...}, focus) -- Yes/No beside it
--   screen:status("Step 1 of 4")              -- in the row, before row()
--   return screen:row(backFn, {{text =, press =, primary =, needsMotion =, small =, weight =}, ...}, forwardSpec)
--   -- in step.paint():
--   screen:paint()
--
-- begin() is called from build() only (it reads form.height()); paint()
-- does not allocate.

if package.loaded["rfsuite.app.setup_wizard_ui"] then
  return package.loaded["rfsuite.app.setup_wizard_ui"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local i18nFormat = requireModule("lib/i18n_format.lua")
local pageModules = requireModule("app/page_modules.lua")
local art = requireModule("app/setup_wizard_art.lua")

local floor = math.floor
local BUTTON_GAP = 6
local MARGIN = 8
local GRID_MIN_H = 30
local GRID_MAX_H = 56
local NEXT = "@i18n(app.modules.setup_wizard.btn_next)@"
local STEP_OF = "@i18n(app.modules.setup_wizard.step_progress_fmt)@"
local YES = "@i18n(app.modules.setup_wizard.btn_yes)@"
local NO = "@i18n(app.modules.setup_wizard.btn_no)@"

-- The row's Back and plain Next are small icon-only buttons (as the
-- header's): chevrons, not the header's arrow, which leaves the wizard.
-- Loaded with the module, which the wizard frees when it closes.
local PREV_ICON = lcd.loadMask("app/gfx/nav/prev.png")
local NEXT_ICON = lcd.loadMask("app/gfx/nav/next.png")
-- Row geometry: nav buttons are square-ish, a forward button with words
-- (Save and continue, Save and restart, ...) a fixed width; NAV_GAP keeps
-- the screen's own buttons clear of them; ACTION_MAX stops a lone Start
-- stretching across the screen.
local NAV_W = 48
local FORWARD_TEXT_SHARE = 0.36
local NAV_GAP = 16
local ACTION_MAX_SHARE = 0.4

local Screen = {}
Screen.__index = Screen

local ui = {}

-- Ethos may retain a form callback after form.clear(). Give it a bounded
-- set of dispatchers, never a step closure (which captures its whole screen).
-- Keep slots across visits, but detach their targets before rebuilding/leaving.
local actions = {}
function ui.action(key, target)
  local slot = actions[key]
  if not slot then
    slot = {}
    slot.press = function()
      if slot.target then return slot.target() end
    end
    actions[key] = slot
  end
  slot.target = target
  return slot.press
end

-- The same for a number field's getter and setter.
local values = {}
function ui.value(key, get, set)
  local slot = values[key]
  if not slot then
    slot = {}
    slot.get = function()
      if slot.getTarget then return slot.getTarget() end
      return 0
    end
    slot.set = function(value)
      if slot.setTarget then slot.setTarget(value) end
    end
    values[key] = slot
  end
  slot.getTarget, slot.setTarget = get, set
  return slot.get, slot.set
end

-- A drop-down's list in Ethos's form: {"text", value} pairs. {text =, value =}
-- pairs are accepted too and turned into those.
local function choiceList(list)
  local out = {}
  for i, v in ipairs(list) do out[i] = {v[1] or v.text, v[2] or v.value} end
  return out
end

function ui.releaseActions()
  for _, slot in pairs(actions) do slot.target = nil end
  for _, slot in pairs(values) do slot.getTarget, slot.setTarget = nil, nil end
end

-- Modules a step loads only for itself are freed when the step closes, as
-- app/page_runtime.lua's unloadPackageKeys does for other pages; otherwise
-- every step visited leaves its codecs in package.loaded for the rest of the
-- session. A step calls notLoaded() before requiring them and returns the
-- result as `owned`; the shell passes it to unload(). A module that another
-- page or the background task had loaded first is not in the list, so it
-- stays loaded.
function ui.notLoaded(keys)
  local out = {}
  for i = 1, #keys do
    if package.loaded[keys[i]] == nil then out[#out + 1] = keys[i] end
  end
  return out
end

function ui.unload(keys)
  pageModules.release(keys)
end

function ui.new(wiz)
  return setmetatable({wiz = wiz, view = {lines = {}, rows = {}}, buttonList = {}}, Screen)
end

function Screen:begin()
  local v = self.view
  v.top = form.height() + 4
  v.bottom = nil
  v.title = nil
  v.titleIcon, v.badge = nil, nil
  v.lines = {}
  v.accentFrom = nil
  v.picture, v.caption, v.drawFn = nil, nil, nil
  v.rows = {}
  v.textStop = nil
  v.pictureStop = nil
  v.checks, v.checksX = nil, nil
  v.wide = nil
  v.split = nil
  v.status, v.statusX, v.statusY, v.statusH = nil, nil, nil, nil
  self.buttonList = {}
end

-- title (FONT_STD), body (wrapped, FONT_S), accent (wrapped, FONT_S, in the
-- accent colour: a status or warning line), progress ("4 of 4", or true).
-- Any may be nil. With progress the title is the thing being worked on now
-- (a servo, an axis, a check, a mode): it is drawn in the accent colour, and
-- a progress string muted after it. A step's fixed titles stay plain.
function Screen:text(title, body, accent, progress)
  local v = self.view
  local width = lcd.getWindowSize()
  v.title = title
  v.progress = progress
  v.lines = body and self.wiz.wrapLines(body, width - 2 * MARGIN, FONT_S) or {}
  v.accentFrom = nil
  if accent and accent ~= "" then
    v.accentFrom = #v.lines + 1
    local extra = self.wiz.wrapLines(accent, width - 2 * MARGIN, FONT_S)
    for i = 1, #extra do v.lines[#v.lines + 1] = extra[i] end
  end
end

-- The title line as the Configurator's cards: a mode icon before the title
-- (art.modeIcon's name) and a badge after it ("Required"). Call after text().
function Screen:titleExtras(icon, badge)
  self.view.titleIcon, self.view.badge = icon, badge
end

function Screen:picture(layout, caption)
  self.view.picture = layout
  self.view.caption = caption
end

-- fn(x, y, w, h, colors) draws in the space below the text.
function Screen:draw(fn, caption)
  self.view.drawFn = fn
  self.view.caption = caption
end

-- Rows of "label  value" below the text: {{label, value, accent}, ...}.
-- Values may be changed in place later (screen:setRow) without a rebuild.
function Screen:rows(list)
  self.view.rows = list
end

-- A checks() fact's value, changed in place (from wakeup, then invalidate):
-- true when it changed. Not for a row with a button.
function Screen:setCheckValue(i, value)
  local row = self.view.checks and self.view.checks[i]
  if not row or row.value == value then return false end
  row.value = value
  return true
end

-- A checks() note's text, changed in place (then invalidate): true when changed.
function Screen:setCheckNote(i, note)
  local row = self.view.checks and self.view.checks[i]
  if not row or row.note == note then return false end
  row.note = note
  local lines = nil
  if note and note ~= "" then
    local width = lcd.getWindowSize()
    local room = width - self.wiz.FORM_RIGHT_PADDING
    local noteX = row.noteX or self.view.checksX or MARGIN
    lines = self.wiz.wrapLines(note, room - noteX, FONT_S)
  end
  row.lines = lines
  return true
end

function Screen:setRow(i, value, accent)
  local row = self.view.rows[i]
  if not row or (row[2] == value and row[3] == accent) then return false end
  row[2], row[3] = value, accent
  return true
end

local function addButton(self, rect, key, s, font)
  local field
  if s.icon then
    field = form.addButton(nil, rect, {icon = s.icon, press = ui.action(key, s.press)})
  else
    field = form.addButton(nil, rect, {
      text = s.text,
      options = font + CENTERED,
      press = ui.action(key, s.press),
    })
  end
  -- The field is Ethos userdata: the flags live beside it.
  self.buttonList[#self.buttonList + 1] = {field = field, needsMotion = s.needsMotion, disabled = s.disabled}
  return field
end

-- Where the screen is within its step ("Step 1 of 4"), in the row of buttons:
-- centred on the screen, or in the gap between the buttons when one covers
-- the middle; left out when it does not fit. Call before row().
function Screen:status(text)
  self.view.status = text
end

-- The screen's place in its step: step(2, 5) reads "Schritt 2 von 5" (the
-- wording of the locale). Every step with more than one screen calls it on
-- each screen; a step with one screen does not. Items inside a screen (a
-- servo, a check) keep their own count beside the title.
function Screen:step(i, n)
  self.view.status = i18nFormat.format(STEP_OF, i, n)
end

-- The right half beside the picture, as the EdgeTX suite's cards. Each entry
-- is one row:
--   {label =, answer =, press =}   a question: the label, its answer a button
--                                  on the right ("Yes" / "No")
--   {answer =, press =, disabled =, needsMotion =}
--                                  an action: a button across the whole half
--   {label =, value =, valueRight =}  a fact: the label, its value where the
--                                  answers sit ("Accelerometer  Available")
--   {label =, toggle = {get, set}}  a yes/no toggle button: the label, its answer a 1-click button ("No" / "Yes")
--   {label =, switch = {get, set}, disabled =}
--                                  an on/off switch where the answers sit: the native
--                                  switch the telemetry sensors use
--   {label =, choice = {values, get, set}, disabled =}
--                                  a drop-down where the answers sit, as EdgeTX's
--                                  choice fields (values as {{text, value}, ...})
--   {label =, pair = {{min, max, get, set}, {min, max, get, set}}, disabled =}
--   {cells = {{label =, number = {min, max, get, set, suffix, decimals}}, {label =, number = {...}}}}
--                                  cells side by side across the row (two across the width with
--                                  screen:wide()), each a label before its number field; a cell
--                                  may have a choice = {values, get, set} instead, or both (the
--                                  drop-down first, then the number); columns = n keeps the
--                                  width of n cells when the row has fewer
--                                  two numbers side by side, "a : b", where the answers sit
--   {label =, number = {min, max, get, set, suffix}, disabled =}
--                                  a value to edit: the label, a number field
--                                  where the answers sit
--   {note =, plain =}              a result in the accent colour (plain: the text colour), wrapped to
--                                  the half (last, so it moves nothing else)
--   focus  index of the button to return (the one just pressed), or nil
-- The picture moves to the left part (half the width, or what split() says). Call after text() (the rows start below
-- it). Returns the field at `focus`.
local CHECK_ROW_GAP = 8
local CHECK_BUTTON_SHARE = 0.2
local CHECK_BUTTON_MIN = 64
-- The width of the ":" between the two numbers of a pair row.
local PAIR_SEP = 18
-- Two cells side by side across the full width (checks with wide()): the gap between them,
-- the label's gap to its field, and the field's share of its cell.
local CELL_GAP = 16
local CELL_LABEL_GAP = 8
local CELL_FIELD_SHARE = 0.5
-- A cell with a drop-down and a number: both fields' share of the cell, the drop-down's share of
-- that, and the gap between the two.
local CELL_BOTH_SHARE = 0.70
local CELL_CHOICE_SHARE = 0.53
local CELL_FIELD_GAP = 4
-- A marked row (checks(): marked = true or false) keeps room for its tick.
local MARK_SIZE = 22
local MARK_GAP = 10

-- The rows of checks() take the whole width, not the half beside a picture. For a screen that
-- has no picture (its checks then start at the margin).
function Screen:wide()
  self.view.wide = true
end

-- Where the rows start, as a fraction of the width (the picture takes the part before it): 0.5 by
-- default. Two pictures and the controls in three equal parts: split(2 / 3).
function Screen:split(fraction)
  self.view.split = fraction
end

function Screen:checks(list, focus)
  local v = self.view
  -- Rows with a mark keep the button column clear of it: notes line up with it.
  local hasMark = false
  for i = 1, #list do if list[i].marked ~= nil then hasMark = true end end
  local width, height = lcd.getWindowSize()
  local room = width - self.wiz.FORM_RIGHT_PADDING
  -- Beside the picture, or across the whole width when the screen asks for it (wide()).
  local x = v.wide and MARGIN or floor(width * (v.split or 0.5))
  lcd.font(FONT_STD)
  local _, titleH = lcd.getTextSize("Ag")
  lcd.font(FONT_S)
  local _, lineH = lcd.getTextSize("Ag")
  local y = v.top + (v.title and (titleH + 2) or 0) + #v.lines * lineH + 8
  local h = math.max(30, floor(height * 0.09))
  local bw = math.max(CHECK_BUTTON_MIN, floor(room * CHECK_BUTTON_SHARE))
  local labelW = room - bw - x - 8
  -- A drop-down has more room than an answer button: its names are longer.
  local cw = math.max(bw, floor(room * 0.3))
  local choiceLabelW = room - cw - x - 8
  v.checks, v.checksX = {}, x
  local field
  for i = 1, #list do
    local c = list[i]
    local row = {}
    local rowTop = y
    if c.label then
      -- A label wraps onto two lines when it does not fit beside the answer;
      -- anything beyond the second line is cut short.
      lcd.font(FONT_S)
      -- A label with nothing beside it (no button, field or value) has the width.
      local w = (c.press or c.number or c.toggle or c.value or c.choice or c.switch) and labelW or (room - x)
      if c.choice or c.number or c.switch or c.pair then w = choiceLabelW end
      local lines = self.wiz.wrapLines(c.label, w, FONT_S)
      if #lines > 2 then lines = {lines[1], ui.fit(table.concat(lines, " ", 2), w)} end
      row.labelLines = lines
    end
    if c.press then
      local bx = c.label and (room - bw) or x
      if c.marked ~= nil then
        row.mark = {x = x, y = y + floor((h - MARK_SIZE) / 2), s = MARK_SIZE, on = c.marked == true}
        bx = x + MARK_SIZE + MARK_GAP
      end
      local w = room - bx
      -- A long action drops to the small font rather than lose its end.
      lcd.font(FONT_STD)
      local font = (lcd.getTextSize(c.answer) > w - 16) and FONT_S or FONT_STD
      local f = addButton(self, {x = bx, y = y, w = w, h = h}, "check_" .. i,
        {text = c.answer, press = c.press, disabled = c.disabled, needsMotion = c.needsMotion}, font)
      if i == focus then field = f end
      row.y = y + floor((h - lineH) / 2)
      y = y + h + CHECK_ROW_GAP
    elseif c.number then
      -- A number to edit: {min, max, get, set, suffix}.
      local n = c.number
      local get, set = ui.value("check_" .. i, n[3], n[4])
      -- As wide as a drop-down beside it: the same column.
      local f = form.addNumberField(nil, {x = room - cw, y = y, w = cw, h = h}, n[1], n[2], get, set)
      if n[5] and f.suffix then f:suffix(n[5]) end
      if n[6] and f.decimals then f:decimals(n[6]) end
      self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
      if i == focus then field = f end
      row.y = y + floor((h - lineH) / 2)
      y = y + h + CHECK_ROW_GAP
    elseif c.toggle then
      local get, set = c.toggle[1], c.toggle[2]
      local current = get and get() == true
      local text = current and (c.toggle[4] or YES) or (c.toggle[3] or NO)
      lcd.font(FONT_STD)
      local font = (lcd.getTextSize(text) > bw - 16) and FONT_S or FONT_STD
      local f = addButton(self, {x = room - bw, y = y, w = bw, h = h}, "check_" .. i, {
        text = text,
        disabled = c.disabled,
        press = function()
          if set then set(not current) end
        end,
      }, font)
      if i == focus then field = f end
      row.y = y + floor((h - lineH) / 2)
      y = y + h + CHECK_ROW_GAP
    elseif c.switch then
      -- An on/off switch in the answers' place: {get, set}, the native field.
      local get, set = ui.value("check_" .. i, c.switch[1], c.switch[2])
      local f = form.addBooleanField(nil, {x = room - cw, y = y, w = cw, h = h}, get, set)
      self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
      if i == focus then field = f end
      row.y = y + floor((h - lineH) / 2)
      y = y + h + CHECK_ROW_GAP
    elseif c.choice then
      -- A drop-down in the answers' place: {values = {{text, value}, ...}, get, set}.
      local ch = c.choice
      local get, set = ui.value("check_" .. i, ch.get, ch.set)
      local f = form.addChoiceField(nil, {x = room - cw, y = y, w = cw, h = h}, choiceList(ch.values), get, set)
      self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
      if i == focus then field = f end
      row.y = y + floor((h - lineH) / 2)
      y = y + h + CHECK_ROW_GAP
    elseif c.cells then
      -- Cells side by side across the row, each a label to the left of its number field.
      local n = math.max(c.columns or 0, #c.cells)
      local colW = floor((room - x - CELL_GAP * (n - 1)) / n)
      local fieldW = floor(colW * CELL_FIELD_SHARE)
      row.cells = {}
      local first
      for k, cell in ipairs(c.cells) do
        local cx = x + (k - 1) * (colW + CELL_GAP)
        local both = cell.choice ~= nil and cell.number ~= nil
        local fieldsW = both and floor(colW * CELL_BOTH_SHARE) or fieldW
        local lblW = colW - fieldsW - CELL_LABEL_GAP
        lcd.font(FONT_S)
        local lines = self.wiz.wrapLines(cell.label, lblW, FONT_S)
        if #lines > 2 then lines = {lines[1], ui.fit(table.concat(lines, " ", 2), lblW)} end
        local fx = cx + colW - fieldsW
        local f
        if cell.choice then
          local ch = cell.choice
          local chW = both and floor((fieldsW - CELL_FIELD_GAP) * CELL_CHOICE_SHARE) or fieldsW
          local get, set = ui.value("check_" .. i .. "_" .. k .. "_choice", ch.get, ch.set)
          f = form.addChoiceField(nil, {x = fx, y = y, w = chW, h = h}, choiceList(ch.values), get, set)
          self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
          if k == 1 then first = f end
          fx = fx + chW + CELL_FIELD_GAP
        end
        local n_ = cell.number
        if n_ then
          local get, set = ui.value("check_" .. i .. "_" .. k, n_[3], n_[4])
          f = form.addNumberField(nil, {x = fx, y = y, w = cx + colW - fx, h = h}, n_[1], n_[2], get, set)
          if n_[5] and f.suffix then f:suffix(n_[5]) end
          if n_[6] and f.decimals then f:decimals(n_[6]) end
          self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
          if k == 1 and not first then first = f end
        end
        row.cells[k] = {x = cx, lines = lines, labelY = rowTop + floor((h - #lines * lineH) / 2)}
      end
      if i == focus then field = first end
      row.y = y
      y = y + h + CHECK_ROW_GAP
    elseif c.pair then
      -- Two numbers side by side with a colon between them, in the answers' place.
      local half = floor((cw - PAIR_SEP) / 2)
      local x1 = room - cw
      local x2 = x1 + half + PAIR_SEP
      local first
      for k, n in ipairs(c.pair) do
        local get, set = ui.value("check_" .. i .. "_" .. k, n[3], n[4])
        local f = form.addNumberField(nil, {x = k == 1 and x1 or x2, y = y, w = half, h = h}, n[1], n[2], get, set)
        self.buttonList[#self.buttonList + 1] = {field = f, needsMotion = c.needsMotion, disabled = c.disabled}
        if k == 1 then first = f end
      end
      if i == focus then field = first end
      row.y = y + floor((h - lineH) / 2)
      row.sep = {x = x1 + half + floor(PAIR_SEP / 2), y = row.y}
      y = y + h + CHECK_ROW_GAP
    elseif c.note then
      local noteX = hasMark and (x + MARK_SIZE + MARK_GAP) or x
      row.lines = self.wiz.wrapLines(c.note, room - noteX, FONT_S)
      row.note = c.note
      row.noteX, row.muted, row.plain = noteX, c.muted, c.plain
      row.y = y
      y = y + #row.lines * lineH + CHECK_ROW_GAP
    else
      row.value, row.valueX, row.valueRight = c.value, c.valueRight and (room - 8) or (room - bw), c.valueRight
      row.y = y
      y = y + lineH + CHECK_ROW_GAP
    end
    if row.labelLines then
      -- Beside a button the label is centred on it; a plain fact sits on its line.
      local centred = c.press or c.number or c.toggle or c.choice or c.switch or c.pair
      row.labelY = centred and (rowTop + floor((h - #row.labelLines * lineH) / 2)) or rowTop
    end
    v.checks[i] = row
  end
  return field
end

-- The safety card a step starts with: one Yes/No question per item, the answers on
-- the right, and Start once every item is Yes. `state` is the step's own table,
-- kept across rebuilds: state[item.key] holds the answer. Returns the field to focus.
--   items      {{key =, label =}, ...}
--   startText  the button on the right, and onStart when it is pressed; nil for
--              no Start button (the way forward is the default Next)
--   notes      rows after the questions, such as {{note =, plain = true}}, or nil
function Screen:safety(state, items, startText, onStart, notes)
  local answered = state.answered
  state.answered = nil
  local rows, ready, firstOpen = {}, true, nil
  for i, item in ipairs(items) do
    local key = item.key
    if state[key] ~= true then
      ready = false
      firstOpen = firstOpen or i
    end
    rows[i] = {label = item.label, toggle = {
      function() return state[key] == true end,
      function(v)
        state[key] = v and true or false
        state.answered = i
        self.wiz.rebuild()
      end}}
  end
  for _, n in ipairs(notes or {}) do rows[#rows + 1] = n end
  local focus = (not ready) and (answered or firstOpen) or nil
  local field = self:checks(rows, focus)
  local rowField = self:row(nil, startText and {{text = startText, primary = ready, disabled = not ready, press = onStart}} or nil)
  return field or rowField
end

-- One row of buttons along the bottom, always in the same order: Back on the
-- left, the screen's own buttons, the way forward on the right.
--   back     function; nil goes to the previous step (no Back on the first)
--   specs    the screen's own buttons, or nil:
--            {{text =, press =, weight =, primary =, needsMotion =, small =}, ...}
--   forward  {text =, press =, disabled =, needsMotion =}; nil for the
--            default, wiz.forward() (Next, Save and continue, or Save and
--            finish on the last step); false for none, on a question whose
--            answers are the way forward
-- Back and a plain Next are small chevron buttons at the two ends; a way
-- forward that saves, restarts or confirms keeps its words. The screen's own
-- buttons sit between them, NAV_GAP clear. Returns the field to focus: a
-- spec with primary =, else the way forward.
function Screen:row(back, specs, forward)
  specs = specs or {}
  if back == nil and not self.wiz.isFirstStep() then back = self.wiz.previousStep end
  if forward == nil then forward = self.wiz.forward() end

  local width, height = lcd.getWindowSize()
  local h = math.max(36, floor(height * 0.15))
  local y = height - h - 4
  local room = width - self.wiz.FORM_RIGHT_PADDING
  -- The back slot is kept free even where there is no Back (the first screen
  -- of the first step), so the screen's own buttons and the step counter sit
  -- at the same place on every start screen.
  local left, right = NAV_W + NAV_GAP, room
  local focus, forwardField

  if back then
    addButton(self, {x = 0, y = y, w = NAV_W, h = h}, "nav_back", {icon = PREV_ICON, press = back}, FONT_S)
    left = NAV_W + NAV_GAP
  end
  if forward then
    local plain = forward.text == NEXT
    local w = plain and NAV_W or floor(room * FORWARD_TEXT_SHARE)
    local spec = {text = forward.text, icon = plain and NEXT_ICON or nil, press = forward.press,
      disabled = forward.disabled, needsMotion = forward.needsMotion}
    local field = addButton(self, {x = room - w, y = y, w = w, h = h}, "nav_next", spec, FONT_S)
    if not forward.disabled then forwardField = field end
    right = room - w - NAV_GAP
  end

  local specsEnd = left   -- right edge of the screen's own buttons
  if #specs > 0 then
    local total = 0
    for i = 1, #specs do total = total + (specs[i].weight or 1) end
    local free = right - left - BUTTON_GAP * (#specs - 1)
    local most = floor(room * ACTION_MAX_SHARE)
    local x = left
    for i = 1, #specs do
      local s = specs[i]
      local w = math.min(most, floor(free * (s.weight or 1) / total))
      local field = addButton(self, {x = x, y = y, w = w, h = h}, i, s, s.small and FONT_S or FONT_STD)
      if s.primary then focus = field end
      x = x + w + BUTTON_GAP
    end
    specsEnd = x - BUTTON_GAP
  end

  local v = self.view
  if v.status then
    lcd.font(FONT_S)
    local tw = lcd.getTextSize(v.status)
    local gapL = specsEnd + 8
    local gapR = (forward and (right + NAV_GAP) or room) - 8
    local cx = floor(width / 2)
    if cx - floor(tw / 2) < gapL or cx + floor(tw / 2) > gapR then cx = floor((gapL + gapR) / 2) end
    if gapR - gapL >= tw then
      v.statusX, v.statusY, v.statusH = cx, y, h
    else
      v.statusX = nil
    end
  end
  self.view.bottom = y - 4
  self:refresh()
  return focus or forwardField
end

-- Many choices: a grid of buttons filling the space between the text and
-- the row (call row() first). A grid screen has no picture. A spec with
-- values = (a form.addChoiceField list, {{text, value}, ...}), get = and
-- set = is a drop-down in its tile's place, for the choices without a tile.
-- Returns the field to focus (a spec with primary =), or nil.
function Screen:grid(specs, cols)
  local focus
  local width, height = lcd.getWindowSize()
  local v = self.view
  lcd.font(FONT_S)
  local _, th = lcd.getTextSize("Ag")
  local stop = (v.bottom or (height - 4)) - 4
  local rows = math.ceil(#specs / cols)
  -- The grid sits on the row, its height set by the screen alone, so a status
  -- line that comes or goes in the text above never moves it. Text that runs
  -- into it is cut short (paint(), which keeps the status line).
  local titleBottom = v.top + (v.title and (th + 8) or 0) + 4
  local h = math.max(GRID_MIN_H, math.min(GRID_MAX_H, floor(height * 0.12)))
  h = math.min(h, floor((stop - titleBottom - BUTTON_GAP * (rows - 1)) / rows))
  local top = stop - (rows * h + BUTTON_GAP * (rows - 1))
  -- A picture on a grid screen ends above the grid.
  v.pictureStop = top - 4
  local textBottom = titleBottom + #v.lines * th
  if textBottom > top then v.textStop = top - 2 end
  local w = math.floor((width - self.wiz.FORM_RIGHT_PADDING - BUTTON_GAP * (cols - 1)) / cols)
  for i, s in ipairs(specs) do
    local col, r = (i - 1) % cols, math.floor((i - 1) / cols)
    local rect = {x = col * (w + BUTTON_GAP), y = top + r * (h + BUTTON_GAP), w = w, h = h}
    local field
    if s.values then
      local get, set = ui.value("grid_" .. i, s.get, s.set)
      field = form.addChoiceField(nil, rect, choiceList(s.values), get, set)
      self.buttonList[#self.buttonList + 1] = {field = field, needsMotion = s.needsMotion, disabled = s.disabled}
    else
      field = addButton(self, rect, "grid_" .. i, s, FONT_S)
    end
    if s.primary then focus = field end
  end
  v.gridUsed = true
  self:refresh()
  return focus
end

-- Grey out the buttons that move something while the wizard can't.
function Screen:refresh()
  local canMove = self.wiz.canMove()
  for i = 1, #self.buttonList do
    local b = self.buttonList[i]
    if b.field and b.field.enable then
      local enabled = not b.disabled and (not b.needsMotion or canMove)
      if b.enabled ~= enabled then
        b.enabled = enabled
        b.field:enable(enabled)
      end
    end
  end
end

function Screen:paint()
  local v = self.view
  local colors = art.colors()
  local width, height = lcd.getWindowSize()
  local y = v.top
  if v.title then
    lcd.font(FONT_STD)
    local tw, th = lcd.getTextSize(v.title)
    local tx = MARGIN
    if v.titleIcon then
      art.modeIcon(v.titleIcon, MARGIN + floor(th / 2), y + floor(th / 2), th, colors.text)
      tx = MARGIN + th + 8
    end
    -- A table progress {text, accent}: the title stays plain, the text beside it
    -- takes the accent colour. A string: the title in the accent colour, the text muted.
    local progText = (type(v.progress) == "table" and v.progress.text) or (type(v.progress) == "string" and v.progress) or nil
    local progAccent = type(v.progress) == "table" and v.progress.accent == true
    lcd.font(FONT_STD)
    lcd.color((v.progress and type(v.progress) ~= "table") and colors.active or colors.text)
    lcd.drawText(tx, y, v.title, LEFT)
    if v.badge then
      -- A pill in the accent colour, dark text on it.
      lcd.font(FONT_S)
      local bw, bh = lcd.getTextSize(v.badge)
      local ph = bh + 4
      local r = floor(ph / 2)
      local px, py = tx + tw + 12, y + floor((th - ph) / 2)
      local pw = bw + 2 * r
      lcd.color(colors.active)
      lcd.drawFilledRectangle(px + r, py, pw - 2 * r, ph)
      lcd.drawFilledCircle(px + r, py + r, r)
      lcd.drawFilledCircle(px + pw - r, py + r, r)
      lcd.color(lcd.GREY(20))
      lcd.drawText(px + r, py + 2, v.badge, LEFT)
      lcd.font(FONT_STD)
    end
    tw = tw + (tx - MARGIN)
    if progText then
      -- Beside the title in the title's font; the small font when it does not fit.
      local pw = lcd.getTextSize(progText)
      if MARGIN + tw + 12 + pw > width - MARGIN then lcd.font(FONT_S) end
      lcd.color(progAccent and colors.active or colors.muted)
      local _, ph = lcd.getTextSize("Ag")
      lcd.drawText(MARGIN + tw + 12, y + floor((th - ph) / 2), progText, LEFT)
      lcd.font(FONT_STD)
    end
    y = y + th + 2
  end
  lcd.font(FONT_S)
  -- Cut short by a grid (textStop): the body loses lines from its end, the
  -- accent lines (a status or warning) are kept.
  local _, lineH = lcd.getTextSize("Ag")
  local skipFrom, skipTo = nil, nil
  if v.textStop then
    local fit = math.max(0, floor((v.textStop - y) / lineH))
    local excess = #v.lines - fit
    if excess > 0 then
      local bodyEnd = (v.accentFrom or (#v.lines + 1)) - 1
      skipTo = bodyEnd
      skipFrom = math.max(1, bodyEnd - excess + 1)
    end
  end
  for i = 1, #v.lines do
    if not (skipFrom and i >= skipFrom and i <= skipTo) then
      if v.textStop and y + lineH > v.textStop then break end
      lcd.color((v.accentFrom and i >= v.accentFrom) and colors.active or colors.text)
      lcd.drawText(MARGIN, y, v.lines[i], LEFT)
      y = y + lineH
    end
  end
  if #v.rows > 0 then
    y = y + 4
    local _, th = lcd.getTextSize("Ag")
    local room = width - 2 * MARGIN - 8
    local stop = (v.bottom or height) - th
    for i = 1, #v.rows do
      if y > stop then break end
      local row = v.rows[i]
      local value = row[2] or ""
      lcd.color(colors.muted)
      lcd.drawText(MARGIN, y, row[1], LEFT)
      local lw = lcd.getTextSize(row[1])
      local vw = lcd.getTextSize(value)
      lcd.color(row[3] and colors.active or colors.text)
      if lw + vw + 16 <= room then
        lcd.drawText(width - MARGIN - 8, y, value, RIGHT)
      else
        -- No room beside the label: on its own line, shortened to fit.
        y = y + th
        if vw > room - 16 then value = ui.fit(value, room - 16) end
        lcd.drawText(MARGIN + 16, y, value, LEFT)
      end
      y = y + th + 2
    end
  end
  local bottom = v.bottom or (height - 4)
  if v.pictureStop and v.pictureStop < bottom then bottom = v.pictureStop end
  if v.caption then
    lcd.font(FONT_XS)
    lcd.color(colors.muted)
    -- Centred under the picture, one line per "\n": the left part when checks sit beside it.
    local captionW = v.checks and (v.checksX - MARGIN) or width
    local lines, total = {}, 0
    for line in (v.caption .. "\n"):gmatch("(.-)\n") do
      local _, lh = lcd.getTextSize(line)
      lines[#lines + 1] = {text = line, h = lh}
      total = total + lh
    end
    local y0 = bottom - total
    for _, l in ipairs(lines) do
      lcd.drawText(floor(captionW / 2), y0, l.text, CENTERED)
      y0 = y0 + l.h
    end
    bottom = bottom - total
  end
  if v.status and v.statusX then
    lcd.font(FONT_S)
    local _, sh = lcd.getTextSize(v.status)
    lcd.color(colors.muted)
    lcd.drawText(v.statusX, v.statusY + floor((v.statusH - sh) / 2), v.status, CENTERED)
  end
  -- checks(): labels and values in the right half, the picture in the left.
  local pictureW = width
  if v.checks then
    lcd.font(FONT_S)
    lcd.color(colors.text)
    local _, labelH = lcd.getTextSize("Ag")
    for i = 1, #v.checks do
      local c = v.checks[i]
      if c.mark and c.mark.on then
        -- The chosen row: a green disc with a dark tick in it.
        local m = c.mark
        local r = floor(m.s / 2)
        local cx, cy = m.x + r, m.y + r
        lcd.color(colors.good)
        lcd.drawFilledCircle(cx, cy, r)
        lcd.color(lcd.RGB(16, 16, 16))
        local function p(fx, fy) return m.x + floor(m.s * fx), m.y + floor(m.s * fy) end
        local x1, y1 = p(0.27, 0.52)
        local x2, y2 = p(0.44, 0.68)
        local x3, y3 = p(0.74, 0.34)
        for k = -1, 1 do
          lcd.drawLine(x1, y1 + k, x2, y2 + k)
          lcd.drawLine(x2, y2 + k, x3, y3 + k)
        end
        lcd.color(colors.text)
      end
      if c.labelLines then
        for j = 1, #c.labelLines do lcd.drawText(v.checksX, c.labelY + (j - 1) * labelH, c.labelLines[j], LEFT) end
      end
      if c.cells then
        lcd.color(colors.text)
        for _, cell in ipairs(c.cells) do
          for j = 1, #cell.lines do lcd.drawText(cell.x, cell.labelY + (j - 1) * labelH, cell.lines[j], LEFT) end
        end
      end
      if c.value then lcd.drawText(c.valueX, c.y, c.value, c.valueRight and RIGHT or LEFT) end
      if c.sep then
        lcd.color(colors.text)
        lcd.drawText(c.sep.x, c.sep.y, ":", CENTERED)
      end
      if c.lines then
        lcd.color(c.muted and colors.muted or (c.plain and colors.text or colors.active))
        local _, lineH = lcd.getTextSize("Ag")
        for j = 1, #c.lines do lcd.drawText(c.noteX or v.checksX, c.y + (j - 1) * lineH, c.lines[j], LEFT) end
        lcd.color(colors.text)
      end
    end
    pictureW = v.checksX - MARGIN
  end
  if v.picture then
    art.draw(v.picture, 0, y + 4, pictureW, bottom - y - 6, colors)
  elseif v.drawFn then
    -- Beside a list of checks the drawing keeps to the left of them.
    v.drawFn(MARGIN, y + 4, pictureW - 2 * MARGIN, bottom - y - 6, colors)
  end
end

-- text cut to fit maxW in the current font, with "..." at the end. Only
-- reached when a row is too long, so the allocation is rare.
function ui.fit(text, maxW)
  local n = #text
  -- Cut on a character boundary: the byte after the cut must not be a UTF-8 continuation byte
  -- (0x80-0xBF), or a multi-byte character is left half on the screen.
  local function boundary(k)
    while k > 1 do
      local b = text:byte(k + 1)
      if not b or b < 0x80 or b > 0xBF then break end
      k = k - 1
    end
    return k
  end
  while n > 1 and lcd.getTextSize(text:sub(1, n) .. "...") > maxW do n = boundary(n - 1) end
  return text:sub(1, n) .. "..."
end

-- A horizontal gauge, for live values: a track from x to x + w, a mark at
-- `fraction` (0..1 along it), and optional zone marks (also 0..1).
function ui.gauge(x, y, w, h, fraction, colors, zoneFrom, zoneTo)
  lcd.color(colors.body)
  lcd.drawFilledRectangle(x, y + floor(h / 2) - 2, w, 4)
  if zoneFrom and zoneTo then
    lcd.color(colors.surface)
    local zw = math.max(2, floor(w * (zoneTo - zoneFrom)))
    lcd.drawFilledRectangle(x + floor(w * zoneFrom), y + floor(h / 2) - 3, zw, 6)
  end
  if fraction then
    if fraction < 0 then fraction = 0 elseif fraction > 1 then fraction = 1 end
    lcd.color(colors.active)
    local mx = x + floor(w * fraction)
    lcd.drawFilledRectangle(mx - 3, y, 6, h)
  end
end

-- The same stick gauge standing up, at the left of a picture: fraction 0 at the bottom, 1 at the top.
function ui.vgauge(x, y, w, h, fraction, colors, zoneFrom, zoneTo)
  lcd.color(colors.body)
  lcd.drawFilledRectangle(x + floor(w / 2) - 2, y, 4, h)
  if zoneFrom and zoneTo then
    lcd.color(colors.surface)
    local zh = math.max(2, floor(h * (zoneTo - zoneFrom)))
    lcd.drawFilledRectangle(x + floor(w / 2) - 3, y + h - floor(h * zoneTo), 6, zh)
  end
  if fraction then
    if fraction < 0 then fraction = 0 elseif fraction > 1 then fraction = 1 end
    lcd.color(colors.active)
    local my = y + h - floor(h * fraction)
    lcd.drawFilledRectangle(x, my - 3, w, 6)
  end
end

package.loaded["rfsuite.app.setup_wizard_ui"] = ui
return ui
