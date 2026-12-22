-- Armed-state menu gating policy (Issue #2302).
--
-- Owns one decision: which menu entries are `lockedWhileArmed`, i.e. which
-- lead to a flight-critical write path (an FC or ESC parameter page) and
-- should therefore be badged and refuse to navigate while the model is
-- armed. app/tool.lua marks the leaves; everything else is derived here so
-- the classification has exactly one place to be wrong.
--
-- Split out of app/tool.lua rather than kept inline there for two reasons:
-- it is pure table logic with no form/lcd/bus dependency, so it can be
-- exercised directly; and app/tool.lua is already the largest file in the
-- suite (it eagerly loadMasks every icon at load time), so policy code does
-- not belong in it.

local armed_gating = {}

-- An entry carrying `visibleWhen` is treated as UNLOCKED, without calling
-- the predicate. Visibility there is a runtime decision -- Developer depends
-- on developerModeEnabled, which is only set once the tool opens -- so
-- evaluating it during resolution would be meaningless. Treating a dynamic
-- child as "absent" is also the only direction that could wrongly *lock* a
-- menu, so the conservative reading is the safe one.
local function isStaticallyVisible(entry)
  return entry.visibleWhen == nil
end

-- An entry the pilot's user level hides (issue #2898, app/menu_data.lua's
-- minLevel) is not on the screen, so it cannot keep its menu open: a submenu
-- whose shown children are all locked is locked itself, whatever it hides.
-- Unlike visibleWhen, the level is known here, so this is decided, not guessed.
local function hiddenByLevel(entry, userLevel)
  return entry.minLevel ~= nil and entry.minLevel > userLevel
end

-- A submenu tile's lock: a hand mark wins over the derived value, so an
-- explicitly gated container stays gated even if a future child is made
-- read-only. A derived lock is flagged as such, so the next resolve() at
-- another level can lift it again instead of taking it for a hand mark.
local function applyDerivedLock(entry, menus)
  if entry.lockedWhileArmed == true and not entry.armedLockDerived then return end
  local resolved = menus[entry.menuId]
  local locked = (resolved and resolved.lockedWhileArmed == true) or nil
  entry.lockedWhileArmed = locked
  entry.armedLockDerived = locked
end

-- Recurses into a child menu first and only then folds the derived value
-- into the parent's entry -- the other order clears the flag before the
-- child has been resolved. The depth cap is a cycle guard; the real tree is
-- three levels deep, so it is never reached in practice.
local function resolveEntries(entries, menus, depth, userLevel)
  if depth > 16 then return false end
  local allLocked = true
  local anyClassified = false

  for i = 1, #entries do
    local entry = entries[i]
    if isStaticallyVisible(entry) then
      if entry.menuId then
        local sub = menus[entry.menuId]
        if sub and sub.entries then
          sub.lockedWhileArmed = resolveEntries(sub.entries, menus, depth + 1, userLevel)
        end
        -- Resolved even when the level hides the tile: a toolbar jump still
        -- opens a hidden submenu (app/menu_container.lua's openTarget) and
        -- checks this lock first.
        applyDerivedLock(entry, menus)
      end
      if not hiddenByLevel(entry, userLevel) then
        anyClassified = true
        if entry.lockedWhileArmed ~= true then allLocked = false end
      end
    else
      -- Still recurse, so a container that is hidden right now (Developer,
      -- gated on developerModeEnabled) has its own entries classified by the
      -- time it becomes visible -- otherwise opening it later would show
      -- tiles with no gating at all. The result lands on the child menu
      -- table but is deliberately NOT folded into this entry: a dynamic
      -- child must not be able to lock the menu that contains it.
      entry.lockedWhileArmed = nil
      entry.armedLockDerived = nil
      allLocked = false
      if entry.menuId then
        local sub = menus[entry.menuId]
        if sub and sub.entries then
          sub.lockedWhileArmed = resolveEntries(sub.entries, menus, depth + 1, userLevel)
        end
      end
    end
  end

  -- An empty menu (logs_menu today) has nothing to gate and must not count
  -- as "all children locked". The same holds for a menu whose children the
  -- level hides all of; app/menu_data.lua shows no such submenu tile.
  return anyClassified and allLocked
end

-- entries: the root or submenu entry list. menus: the {menuId -> {entries}}.
-- userLevel: the pilot's level, 1 Beginner to 3 Advanced (issue #2898);
-- Advanced when nil, so every entry counts.
-- Idempotent, and only ever writes the *derived* fields -- a hand-marked
-- entry keeps its mark -- so it can safely be re-run on every tool open and
-- on every level change without a reset pass (a reset would also wipe a hand
-- mark on a future root entry and silently unlock it).
function armed_gating.resolve(entries, menus, userLevel)
  return resolveEntries(entries or {}, menus or {}, 1, tonumber(userLevel) or 3) == true
end

return armed_gating
