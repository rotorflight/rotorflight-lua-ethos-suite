-- Shared "profile-scoped MSP editor page" machinery.
--
-- Extracted after app/pages/pids.lua and app/pages/pid_controller.lua
-- were built as near-verbatim hand copies of the identical pattern --
-- deliberately, so the actually-shared shape would come from two real
-- examples instead of being guessed at from one (see AGENTS.md's "Shared
-- page machinery" note for that reasoning). What follows is the distilled
-- result: several of these behaviors only exist because a live device
-- exposed a real bug in an earlier, simpler version -- see each method's
-- comment for the specific story rather than re-deriving it from scratch.
--
-- Owns: the loading/saving dialog (a nil-safe form.openProgressDialog
-- wrapper -- form.openProgressDialog() can return nil, which used to
-- crash), the handles of the message modals so dispose() can close them
-- (openMessageDialog()), busy-state on the header's Save/Reload buttons,
-- the full
-- load/save/reload/confirm cycle, the profile-switch-triggered
-- auto-reload (deferred to the page's own wakeup tick, since
-- form.openProgressDialog() only works reliably called from there, not
-- from a bus-subscriber callback nested inside the background task's own
-- wakeup), and long-press-ENTER-to-save (also deferred to that same
-- wakeup tick, and ordered so system.killEvents(KEY_ENTER_BREAK) has a
-- full cycle to take effect before any confirmation dialog exists to
-- receive a stray keypress).
--
-- Does NOT own: the field list, the row/grid layout, or which MSP codec
-- module is used -- those stay page-specific. A page using this:
--   1. local runtime = pageRuntime.new({...})
--   2. runtime:buildChrome()                    -- header, events, wakeup, bus
--   3. build its own fields against runtime.data[key], calling
--      runtime:registerField(key, widget) for each
--   4. runtime:loadInitial()
--
-- Self-caches via package.loaded (same mechanism lib/bus.lua uses) --
-- every one of the nine pages reloads this ~500-line file fresh via
-- loadfile() on every single open, but PageRuntime itself is just a
-- class table (methods only); all real state lives in the fresh instance
-- PageRuntime.new() returns each call, so re-parsing/re-executing this
-- whole chunk on every navigation was pure waste with no correctness
-- benefit. Added after a live memory investigation confirmed the *bulk*
-- of this rebuild's observed RAM growth is an Ethos platform trait (the
-- `form` widget system itself retaining something per created button/
-- field, outside Lua's own GC reachability -- confirmed by checking that
-- rotorflight-lua-ethos-suite shows the same symptom under the same
-- rebuild-every-navigation pattern) that no script-side change can
-- eliminate -- but redundant reloading of a whole 500-line stateless
-- module on every page open is a separate, real, avoidable cost this
-- rebuild's own code controls. See AGENTS.md's "Memory stats printing"
-- section for the full trace.
if package.loaded["rfsuite.app.page_runtime"] then
  return package.loaded["rfsuite.app.page_runtime"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local pageModules = requireModule("app/page_modules.lua")
local bus = requireModule("lib/bus.lua")
local eeprom = requireModule("lib/msp_eeprom.lua")
local reboot = requireModule("lib/msp_reboot.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local memstats = requireModule("lib/memstats.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local debugLog = requireModule("lib/debug_log.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")

-- Generic dialog/progress text, matching rotorflight-lua-ethos-suite's own
-- actual strings (app/tasks.lua's triggerSaveDialogs()/triggerReloadDialogs(),
-- app/lib/ui.lua's progressDisplay() defaults) rather than a bespoke
-- per-page message -- self-caught rationalization: earlier versions of
-- this rebuild had each page supply its own save/reload confirmation text
-- ("Save PIDs to the flight controller?", "Save PID Controller settings to
-- the flight controller?", ...), which is exactly the kind of pointless
-- duplication the original doesn't have -- it shows the same confirmation
-- for every page's Save, and the same for every page's Reload. i18n tags
-- are resolved by a build-time text substitution (see
-- .vscode/scripts/resolve_i18n_tags.py), not at Lua runtime.
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"
local MSG_RELOAD_TITLE = "@i18n(reload)@"
local MSG_RELOAD_BODY = "@i18n(app.msg_reload_settings)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_LOADING_TITLE = "@i18n(app.msg_loading)@"
local MSG_LOADING_BODY = "@i18n(app.msg_loading_from_fbl)@"
local MSG_SAVING_TITLE = "@i18n(app.msg_saving)@"
local MSG_SAVING_BODY = "@i18n(app.msg_saving_settings)@"
local MSG_SAVE_FAILED_TITLE = "@i18n(app.msg_save_failed_title)@"
local MSG_SAVE_FAILED_BODY = "@i18n(app.msg_save_failed_body)@"
-- #2679: a save whose writes went out but whose EEPROM commit failed: the FC may already run the new values.
local MSG_SAVE_FAILED_RUNNING_BODY = "@i18n(app.msg_save_failed_running_body)@"
local BTN_RESTART_FC = "@i18n(app.btn_restart_fc)@"
local MSG_LOAD_FAILED_TITLE = "@i18n(app.msg_load_failed_title)@"
local MSG_LOAD_FAILED_BODY = "@i18n(app.msg_load_failed_body)@"
-- EEPROM_WRITE is rejected by the FC while armed -- not a real failure, the
-- change already sits in RAM and commits on disarm. Matches the original
-- suite's own trap (app/tasks.lua's armedSaveWarning(), fed by
-- lib/utils.lua's "armed_blocked" reason from queueEepromWrite()): shown
-- instead of MSG_SAVE_FAILED_* when the EEPROM write fails while
-- self.isArmed is true (see performSave()'s errorHandler below).
--
-- #2303: shown as a non-blocking header banner, not a modal dialog. The
-- per-page MSP_SET_* writes already landed and the FC commits them on disarm,
-- so there is nothing for the pilot to acknowledge -- while the old modal
-- seized the whole form until it was dismissed, mid-flight. The text is the
-- short title of that dialog; the sentence the dialog added ("your changes are
-- safe and will be written to flash when you disarm") does not fit a one-line
-- footer and no longer has to, because nothing is now waiting on the press.
local MSG_SAVE_ARMED_BANNER = "@i18n(app.msg_save_not_commited)@"
local MSG_SAVE_ARMED_TITLE = "@i18n(app.msg_save_not_commited)@"
local MSG_SAVE_ARMED_BODY = "@i18n(app.msg_please_disarm_to_save_warning)@"
-- Shown while a page whose save restarts the flight controller waits for it to
-- come back -- see beginRebootWait()/updateRebootWait() below. The EEPROM write
-- and the MSP_REBOOT that follow a save are already committed and sent by the
-- time this is on screen, so it only reports the restart, it does not ask.
local MSG_RESTARTING_TITLE = "@i18n(app.msg_restarting)@"
local MSG_RESTARTING_BODY = "@i18n(app.msg_restarting_fc)@"
-- Give-up bound for the reconnect wait, not a wait duration: the page leaves
-- the moment the flight controller answers again, so this is only ever spent in
-- full on a board that does not come back (including one that was switched
-- off). Matches rotorflight-lua-edgetx-suite's own save pipeline, whose probe
-- bound is also 20 s (tasks/msp/save_pipeline.lua's RECONNECT_TIMEOUT_SECONDS).
local REBOOT_TIMEOUT_SECONDS = 20

-- Restarts a save asked for and that were not seen, by flight controller (its
-- MCU id) and page (issue #2863). A save takes what it wrote as the page's clean
-- data before it decides on the restart, so when the restart is then skipped
-- (armed or unconfirmed) or not seen (the wait gave up, or the page closed
-- during it), page and board both look settled while the settings the board
-- takes at start-up are stored but not in effect. An entry here keeps the
-- restart owed: Save stays available on that page for that board, and the next
-- save restarts even with no change. Only a restart of that board that is seen
-- (finishRebootWait(true), after a save or after Restart FC) ends it. Switching
-- the board off and on by hand is not seen, so it costs one more restart -- the
-- safe side of not knowing. A board that has not given its MCU id keeps nothing.
--
-- State on purpose, and in package.loaded rather than a module local: this
-- module is released on app close (app/tool.lua), but an owed restart must
-- outlive both the page and the tool session. One boolean per page and board;
-- a save adds nothing. Created only when a restart is actually owed.
local OWED_RESTARTS_KEY = "rfsuite.shared.owed_restarts"

local function owedRestartsTable(create)
  local t = package.loaded[OWED_RESTARTS_KEY]
  if t == nil and create then
    t = {}
    package.loaded[OWED_RESTARTS_KEY] = t
  end
  return t
end

local function restartOwed(board, page)
  local t = board and owedRestartsTable(false)
  local pages = t and t[board]
  return (pages and pages[page] == true) or false
end

local function oweRestart(board, page)
  if not board or not page then return end
  local t = owedRestartsTable(true)
  local pages = t[board]
  if not pages then
    pages = {}
    t[board] = pages
  end
  pages[page] = true
end

-- The MSP_STATUS field naming the profile a page's data belongs to, by
-- profileField (issue #2809). The FC writes a profile-scoped record into
-- whichever profile is active when the write arrives, so before each write of
-- such a page the FC is asked which profile is active (the telemetry value can
-- lag or be absent). Pages with another profileField ("none", "batteryProfile")
-- are not checked: MSP_STATUS does not carry the battery profile.
local STATUS_PROFILE_FIELD = {
  pidProfile = "current_pid_profile_index",
  rateProfile = "current_control_rate_profile_index",
}
-- MSP_STATUS bytes up to current_control_rate_profile_index (lib/msp_status.lua)
local STATUS_MIN_BYTES = 26
-- Attempts per checked write, as many as the MSP queue's own (1 + 5 retries)
local CHECKED_WRITE_ATTEMPTS = 6
-- The queue reasons a checked write is resent for: the FC did not answer. Any
-- other reason ends the save -- "cleared" in particular is the session dropping
-- queued work (on arming, or a reconnect), which must not be sent again.
local RESEND_REASONS = {max_retries = true, timeout = true}

-- msg.sent is set by the queue only once a frame was handed to the transport,
-- not when mspSendRequest() merely armed the TX buffer: a reboot dropped before
-- that handoff must stay owed, while one handed off and never acknowledged
-- still counts as sent (#2863).
local function rebootNotSent(msg, reason)
  if reason == "queue_full" or reason == "invalid_request" then return true end
  if (reason == "cleared" or reason == "expired" or reason == "queue_error")
      and not (msg and msg.sent) then
    return true
  end
  return false
end

local PageRuntime = {}
PageRuntime.__index = PageRuntime

local function clearTable(t)
  if not t then return end
  for k in pairs(t) do
    t[k] = nil
  end
end

local function cloneValue(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do
    out[k] = cloneValue(v)
  end
  return out
end

local function sameValue(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not sameValue(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- config: {
--   pageTitle,                  -- e.g. "PIDs" -- shown in the header only (dialogs are all generic, see below)
--   logTag,                     -- e.g. "pids" -- debug print prefix; defaults to pageTitle
--   mspModule,                  -- single-source pages: buildReadMessage(onData,onError) / buildWriteMessage(data,onWritten,onError)
--   sources,                    -- multi-source pages instead of mspModule: {{key=, mspModule=}, ...} -- see below.
--   validateRead,               -- optional, single-source: validateRead(values) -> ok, reason. A refused reply is a failed read.
--                               -- A source's mspModule may omit buildWriteMessage entirely if it's
--                               -- genuinely read-only (e.g. lib/msp_status.lua) -- performSave() skips
--                               -- writing that source rather than erroring.
--   opts,                       -- page.open(opts)'s own argument (onBack/setEventHandler/setWakeupHandler/setCleanupHandler)
--   profileField,               -- which "session.update" field drives the auto-reload; defaults "pidProfile"
--   unloadPackageKeys,          -- optional package.loaded keys for page-owned modules to drop on dispose
--   initialData,                 -- optional single-source data already read before field construction.
--                               -- Used by ESC forward pages so unsupported model-specific fields are
--                               -- never built in the first place. Such an editor stays with the board
--                               -- it was built for (bindsControls below).
--   initialMcuId,               -- optional; the board initialData was read from (#2869), nil if none
--                               -- was confirmed when the read was issued.
--   bindsControls,              -- optional; true for a page that builds controls from its first read
--                               -- and cannot rebuild them (app/pages/configuration.lua). Implied by
--                               -- initialData. Such a page stays with the board it was read from (#2869).
--   onLoaded,                   -- optional; called every time loadData() succeeds (first load, manual
--                               -- Reload, and the automatic profile-switch reload alike) -- for a page's
--                               -- own UI that needs to react to freshly-loaded data beyond what a
--                               -- registered field's getter already covers (e.g. app/pages/rates.lua's
--                               -- rate-table-name status line, a plain static text with no getter of its
--                               -- own for Ethos to call). Deliberately NOT the same thing as relying on
--                               -- some other field's getter running as a side effect -- self-caught bug,
--                               -- found live: that only actually ran once a field was interacted with,
--                               -- not the instant data arrived, since Ethos doesn't necessarily re-invoke
--                               -- every field's getter just because loadData() re-enabled them.
--   beforeSave,                 -- optional; called at the start of performSave(), after the pilot
--                               -- confirms but before any MSP_SET_* write is built. Returning false
--                               -- aborts the save (the page reports the failure itself).
--   extraSaveMessage,           -- optional text appended to the generic save confirmation body.
--   eepromWrite,                 -- optional; defaults true. Set false for direct targets whose original
--                               -- page writes its own non-FC storage and does not request MSP_EEPROM_WRITE.
--   onTool,                     -- optional; enables the header Tool button and runs page-specific
--                               -- actions from the app tool's own callback context.
--   toolIcon,                   -- optional mask path for the Tool button (default app/gfx/nav/tool.png).
--   toolAvailable,              -- optional function(runtime) -> bool; false keeps Tool disabled even when
--                               -- loaded. Call updateToolEnabled() when its answer changes.
--   onWakeup,                  -- optional; called from the page_runtime wakeup handler after its own
--                               -- deferred dialog/reload work.
--   onPaint,                    -- optional; called from app/tool.lua's paint callback while page is open.
--   onDispose,                  -- optional; called from dispose() before fields/data are cleared.
--   onSaved,                    -- optional; called once, after performSave()'s write(s) (+ EEPROM
--                               -- commit, if eepromWrite) have actually succeeded -- for a page whose
--                               -- data is also cached elsewhere (e.g. tasks/session.lua's
--                               -- session.batteryConfig, read once at connect and never re-polled)
--                               -- that needs telling to refetch rather than keep serving a now-stale
--                               -- copy for the rest of the connection. Not called on a save error or
--                               -- an armed-FC EEPROM rejection.
--   rebootIfChanged,            -- optional; true (single-source page) or a list of source keys: the
--                               -- save restarts the FC, as rebootAfterSave does, when it changes a value
--                               -- of that data. For settings the firmware takes only at start-up
--                               -- (e.g. MSP_SET_GOVERNOR_CONFIG, #2780). Compared after beforeSave, with
--                               -- the data as it was read, so a save that writes back what was read
--                               -- does not restart.
--   rebootAfterSave,            -- optional; if true, performSave() publishes lib/msp_reboot.lua's
--                               MSP_REBOOT write right after the EEPROM write acks, matching
--                               rotorflight-lua-ethos-suite's own rebootFc() (called from the same
--                               spot). Skipped if self.isArmed == true (see onSessionUpdate() below,
--                               and lib/msp_reboot.lua's own comment for why this is the only safety
--                               gate on that command) -- the save itself (and its EEPROM commit)
--                               still completes either way; only the automatic reboot is withheld,
--                               same as the original's own validateWrite() blocking just the REBOOT
--                               API call, not the rest of the save. May also be a function returning
--                               true/false for pages whose reboot need is data-dependent.
--                               A withheld restart, or one that is not seen, stays owed: the
--                               page's next save restarts even with no change (see owedRestarts).
--                               That save on a clean page sends the restart alone, with no page
--                               write and no EEPROM write (see performSave()).
--                               When a reboot DOES happen the page no longer closes its dialog and
--                               reports the save done: it holds a "Restarting..." dialog until the
--                               link drops and the FC answers a fresh handshake, then re-reads
--                               (see beginRebootWait()/updateRebootWait()/finishRebootWait()). The
--                               reboot itself stays fire-and-forget on the wire -- see
--                               lib/msp_reboot.lua -- only the UI waits. Note the policy this
--                               encodes: Rotorflight 2 applies governor/PID/filter/rate writes in
--                               RAM immediately, so only hardware-driver and core-structure
--                               changes (ports, radio config, board alignment, loop rate, the
--                               mixer's own structural changes) should set this true.
--   isMspPage,                  -- optional boolean; if true, save gating additionally
--                               -- blocks when the model is armed (self.isArmed == true).
--   localSettings,              -- optional boolean; #2303. True for a page whose save only
--                               -- writes the radio's own storage and never touches the FC, so
--                               -- the armed gate does not apply even when isMspPage is set.
-- }
-- No per-page save/reload confirmation text -- confirmSave()/confirmReload()
-- always show the same generic dialog for every page, matching the
-- original suite (see the MSG_* constants above).
--
-- Single- vs multi-source data shape: a page passing plain `mspModule`
-- (one MSP command) gets a *flat* `runtime.data[fieldKey]`, same as
-- before multi-source support existed -- app/pages/pids.lua and
-- app/pages/pid_controller.lua both rely on this and needed no changes
-- when this was added. A page passing `sources` (multiple MSP commands
-- combined into one page, e.g. app/pages/tail_rotor.lua reading both
-- PID_PROFILE and GOVERNOR_PROFILE, matching the original's own
-- profile_tailrotor module) gets a *nested* `runtime.data[sourceKey][fieldKey]`
-- instead, one sub-table per source -- there is no plausible field-name
-- collision to hide by flattening, and staying nested keeps it obvious
-- which MSP command a field's write actually lands on.
--
function PageRuntime.new(config)
  local self = setmetatable({}, PageRuntime)
  self.pageTitle = assert(config.pageTitle)
  self.logTag = config.logTag or config.pageTitle
  self.sources = config.sources or {{key = "default", mspModule = assert(config.mspModule)}}
  self.singleSource = (#self.sources == 1) and not config.sources
  -- optional, single-source pages: validateRead(values) -> ok, reason. A reply it
  -- refuses is a failed read. Multi-source pages set validate on their own sources.
  self.validateRead = config.validateRead
  self.opts = assert(config.opts)
  -- The handler in the host's cleanup slot that this runtime took over, set by buildChrome() (#3030).
  self.cleanupParent = nil
  self.profileField = config.profileField or "pidProfile"
  self.unloadPackageKeys = config.unloadPackageKeys
  self.onLoaded = config.onLoaded
  self.beforeSave = config.beforeSave
  self.extraSaveMessage = config.extraSaveMessage
  self.eepromWrite = config.eepromWrite ~= false
  self.onTool = config.onTool
  self.toolIcon = config.toolIcon
  self.toolAvailable = config.toolAvailable
  self.onWakeup = config.onWakeup
  self.onPaint = config.onPaint
  self.onDispose = config.onDispose
  self.onSaved = config.onSaved
  self.rebootAfterSave = config.rebootAfterSave
  self.rebootIfChanged = config.rebootIfChanged
  self.isMspPage = config.isMspPage
  -- A page that writes every change to the flight controller as it is made has nothing to save
  -- when Back is pressed, so it does not ask (issue #2504).
  self.liveWrite = config.liveWrite == true
  -- #2303: true for a page whose save only writes the radio's own storage
  -- (lib/settings_store.lua) and never requests MSP_EEPROM_WRITE, so the FC
  -- armed gate in canSave() does not apply to it. Off by default -- every page
  -- built on this runtime is an FC/ESC editor unless it says otherwise.
  self.localSettings = config.localSettings == true
  self.initialData = config.initialData
  self.initialMcuId = config.initialMcuId
  -- An editor built from data read for one board (initialData, the vendor ESC editors, or a page
  -- that builds its fields once from its first read and says so with bindsControls) has its
  -- controls built from that data: fields, visibility, limits and choices. Replacing the data after
  -- a board change would keep those controls, so such a page never reloads for another board. It
  -- stays with the board it was built for: Save is refused for any other board, and Reload works
  -- only while that board answers (see updateReloadEnabled()).
  self.bindsControls = config.bindsControls == true or config.initialData ~= nil
  -- Kept in sync from every "session.update" (see onSessionUpdate()
  -- below) purely for rebootAfterSave's own safety gate -- nil until the
  -- first update arrives (or if the "armflags" telemetry sensor has never
  -- resolved), treated the same as "not armed" by that gate, matching
  -- the original's own resolveArmedState() fallback.
  self.isArmed = nil
  -- Latch from tasks/session.lua (#2548): true once the model was seen armed
  -- and no fresh answer has said disarmed since. Read with isArmed through
  -- armedOrUnconfirmed() below.
  self.armedUnconfirmed = false
  -- Connection state and the handshake's apiVersion flag, kept from every
  -- "session.update" for the reboot wait (updateRebootWait()): a save that
  -- restarts the FC holds its page until the link drops and comes back. Both
  -- nil until the first update arrives, which updateRebootWait() reads as
  -- "nothing observed yet" rather than as a drop or a reconnect.
  self.connected = nil
  self.handshakeApiVersion = nil
  -- The connected board's MCU id once this connection's handshake has read it,
  -- else nil: the key of an owed restart (see owedRestarts above).
  self.mcuId = nil
  -- The board a published restart was sent to; a seen restart settles its
  -- owed restarts (finishRebootWait()).
  self.rebootBoard = nil
  -- Set by performSave()'s committed path when the reboot was published,
  -- consumed by the wakeup handler in buildChrome() -- the dialog it opens
  -- (beginRebootWait()) must not open from the MSP callback chain, same as
  -- every other dialog in this file. See REBOOT_TIMEOUT_SECONDS above.
  self.pendingReboot = false
  self.rebootWait = nil

  -- MSP_API_VERSION's minor, from the snapshot tasks/session.lua already publishes
  -- on "session.update" (see its flush()). nil until the first update arrives.
  --
  -- Here so that a page can ask what the FC speaks without reaching into
  -- tasks/session.lua: nothing outside tasks/ is given a reference to that module's
  -- private session table BY DESIGN (see the note at tasks/session.lua:14), and no
  -- page requires a tasks/* module -- there is no precedent for it in the suite, and
  -- the bus is how every other subsystem learns about connection state. So this is a
  -- number copied out of a snapshot the page was already being handed.
  --
  -- Used so far by exactly one thing: app/pages/esc_motors_throttle.lua, to keep
  -- SRXL2 out of the Throttle Protocol list on a FC older than API 12.10.
  -- lib/msp_motor_config.lua's choicesFor() treats nil as "offer the smaller list".
  self.apiVersionMinor = nil

  -- Self-caught bug, found live: for multi-source pages, self.data[key]
  -- sub-tables didn't exist until that source's first read completed --
  -- but Ethos calls a just-built field's getValue() on its very first
  -- paint, before loadInitial() has gotten anywhere, so
  -- field_layout.lua's dataTable(runtime, spec) indexed a still-nil
  -- self.data["pid"]/self.data["governor"] and crashed ("attempt to
  -- index a nil value") on every field, repeatedly, until that source's
  -- read actually landed. Pre-creating an empty sub-table per source
  -- here means dataTable() always has a real table to index into --
  -- fields just read/display nil (blank/zero) until real data arrives,
  -- same as a single-source page's fields do before its own first read.
  self.data = {}
  if not self.singleSource then
    for _, source in ipairs(self.sources) do
      self.data[source.key] = {}
    end
  end
  if self.singleSource and self.initialData then
    self.data = self.initialData
  end
  self.dataRef = {data = self.data}
  self.controlRef = {runtime = self}
  self.loaded = false
  -- True once any registered field's setter has run since the last
  -- successful load/save -- gates the header Save button so it only
  -- lights up once the pilot has actually changed something, matching
  -- rotorflight-lua-ethos-suite's own save_dirty_only behavior. See
  -- markDirty()/setDirty()/updateSaveEnabled() below and
  -- app/field_layout.lua's buildField(), which is what actually calls
  -- markDirty() for every field this runtime owns.
  self.dirty = false
  self.cleanData = nil
  self.busy = false
  self.fields = {}
  self.activeDialog = nil
  -- Handles of the message modals this page has opened, so dispose() has
  -- something to close -- see openMessageDialog()'s own comment. Created
  -- lazily there, so a page that never confirms anything never allocates it.
  self.messageDialogs = nil
  self.headerHandle = nil
  self.lastProfile = nil
  -- The profile the data currently behind this page was read for -- captured
  -- when the read was issued, not when it finished (see loadData()'s
  -- profileAtReadStart). nil until the first loadData() completes, so the
  -- initial session.update replay (see lib/bus.lua's subscribe()) only
  -- anchors lastProfile without triggering a spurious reload before the page
  -- has loaded once.
  self.loadedProfile = nil
  -- The board the data behind this page was read from (#2869): a page left open
  -- over a lost link must not save its values to another board. self.mcuId is the
  -- board answering now.
  self.loadedMcuId = nil
  -- The firmware's API minor the data was read with, captured with loadedMcuId when the
  -- read was issued. self.apiVersionMinor is nil while the link is down, so a page that
  -- acts on the data it holds (the telemetry Default button, #3056) reads this one.
  self.loadedApiVersionMinor = nil
  -- A reload the board change asked for. Kept apart from pendingReload: the wakeup asks
  -- boardNeedsReload() again before it acts, so a board that answers again while a dialog
  -- delays the reload no longer triggers one.
  self.pendingBoardReload = false
  -- Set by onSessionUpdate/the event handler, consumed by the wakeup
  -- handler wired in buildChrome() -- see that method's comment for why
  -- neither flag's actual dialog can open synchronously from where it's set.
  self.pendingReload = false
  self.pendingSaveConfirm = false
  -- Set by performSave()'s own write/EEPROM error handlers, consumed by
  -- the wakeup handler alongside pendingReload/pendingSaveConfirm --
  -- opening the failure dialog straight from those handlers would be the
  -- same class of bug documented on showDialog()/confirmSave() above:
  -- they fire from the MSP queue's own callback chain (nested inside the
  -- background task's wakeup), not this page's. Holds the failure reason
  -- string (or true if none was given) until the wakeup tick opens the
  -- dialog.
  self.pendingSaveError = nil
  -- Same idea, set instead of pendingSaveError when the EEPROM write fails
  -- while self.isArmed is true -- see MSG_SAVE_ARMED_*'s own comment above.
  self.pendingSaveArmed = false
  -- Set by loadData()'s error branch, consumed by the wakeup handler
  -- to display an error modal when initial read or reload fails.
  self.pendingLoadError = false
  -- Same idea, for onLoaded (see its own config comment above) -- set by
  -- loadData()'s success branch, consumed by the wakeup handler alongside
  -- pendingReload/pendingSaveConfirm. See that handler's own comment for
  -- why onLoaded doesn't just get called directly from loadData().
  self.pendingOnLoaded = false
  self.pendingUiActions = {}
  self.disposed = false

  -- Diagnostic checkpoint, paired with goBack()'s own "<logTag> exit"
  -- print: a live log showed the *exit* figure creeping up release over
  -- release even across repeat visits to the very same page, surviving a
  -- real collectgarbage("collect") at app.close() -- something is being
  -- retained, not just GC noise. This print, taken the instant a brand
  -- new PageRuntime exists (before buildChrome()/any fields), isolates
  -- "did the previous visit to this exact page leave anything behind" --
  -- compare this number against that same page's own last "exit" print
  -- from its prior visit.
  memstats.print(self.logTag .. " open")

  return self
end

function PageRuntime:log(msg)
  debugLog.print("[" .. (self.logTag or "page") .. "] " .. msg)
end

function PageRuntime:queueUiAction(action)
  if self.disposed or not action then return end
  self.pendingUiActions[#self.pendingUiActions + 1] = action
end

function PageRuntime:runPendingUiActions()
  local actions = self.pendingUiActions
  if not actions or #actions == 0 then return end
  self.pendingUiActions = {}
  for i = 1, #actions do
    if self.disposed then return end
    actions[i]()
  end
end

-- Small animated dialog shown while an MSP round-trip (read or save) is
-- in flight. Purely cosmetic -- but see the nil-guard below, which is not.
--
-- Self-caught bug, found live: form.openProgressDialog() can return nil
-- -- observed right as a profile-switch-triggered reload started, exact
-- trigger conditions unconfirmed. Without this guard, the unconditional
-- dialog:value() calls crashed with "attempt to index a nil value (local
-- 'dialog')" -- and since that happened inside showDialog(), called
-- *before* the actual msp.request publish in loadData(), the read never
-- even got sent, leaving the just-disabled fields dimmed forever with no
-- request in flight to ever re-enable them.
function PageRuntime:openLoadingDialog(title, message)
  local logTag = self.logTag
  local dialog = progressDialog.open({
    title = title,
    message = message,
    speed = progressDialog.SPEED.DEFAULT,
  })
  if not dialog then
    debugLog.print("[" .. logTag .. "] openLoadingDialog: form.openProgressDialog returned nil -- continuing without the loading animation")
    return nil
  end
  return dialog
end

function PageRuntime:showDialog(title, message)
  self.activeDialog = self:openLoadingDialog(title, message)
  self:updateSaveEnabled()
end

-- Closes whichever dialog (read or save) is currently open, if any, and
-- re-focuses a button -- Ethos has a bug where the form loses focus
-- entirely once a form.openProgressDialog closes, so something must
-- always be re-focused afterwards (see app/header.lua's focus* fns).
-- `focusFn` should be whichever button the pilot actually pressed to
-- trigger this dialog; when nothing specific triggered it (the page's
-- initial load), it defaults to focusMenu.
--
-- Reachable on two paths: the live one, where a read or save finished and the
-- page is still up (loadData()/performSave()'s finish callbacks), and the
-- teardown one -- dispose() sets self.disposed at the top of its own body and
-- only calls this at the end, so everything below sees disposed == true there.
--
-- That difference decides what is safe to touch. dispose() is reached from
-- app/tool.lua's close() via buildChrome()'s setCleanupHandler, which is
-- precisely the context app/tool.lua's own close() documents: "on real Ethos
-- the tool close callback can run after form mutation has already been
-- forbidden". updateSaveEnabled() ends in the header's saveButton:enable() and
-- the focus call in menuButton:focus() (app/header.lua:190-202), so both are
-- form writes and neither belongs on the teardown path -- hence the early
-- return below rather than a pcall around them. Only the dialog itself is
-- still closed there, because leaving a progress dialog on screen while the
-- page underneath it disappears is the worse of the two.
function PageRuntime:closeDialog(focusFn)
  local dialog = self.activeDialog
  if not dialog then return end
  self.activeDialog = nil
  pcall(function()
    dialog:value(100)
    dialog:close()
  end)
  if self.disposed then return end
  self:updateSaveEnabled()
  if focusFn then
    focusFn()
  elseif self.headerHandle then
    self.headerHandle.focusMenu()
  end
end

-- form.openDialog() hands back a handle nobody else owns, and without storing
-- it a modal outlives the page: Back or a tool close leaves "Save to FC?" on
-- screen over a page that is gone, with an OK button whose action reaches a
-- disposed runtime, returns true and does nothing (confirmSave()'s own button
-- action, below) -- no way out but the dialog's own OK.
--
-- Stored and closed duck-typed on purpose. Ethos' own guidance is to keep the
-- reference and close it on page exit, but no call site in this suite has ever
-- kept one, so nothing in-repo proves what the return value is on a radio. If
-- a radio hands back something without :close, closeMessageDialogs() skips it
-- and the behaviour is exactly what it is today -- this cannot make the
-- orphan case worse, only better where the handle is closable.
-- A modal closed without a button stays in the list until dispose(); a second
-- :close() on a closed handle is swallowed by the pcall below.
--
-- A dialog answered by one of its buttons leaves the list, and its button lets go of the
-- action: Ethos keeps dialog callbacks past their dialog, so each save would otherwise hold
-- one more handle and its closures for as long as the page stays open.
function PageRuntime:openMessageDialog(args)
  local dialogs = self.messageDialogs
  if not dialogs then
    dialogs = {}
    self.messageDialogs = dialogs
  end
  local handle
  for _, button in ipairs(args.buttons or {}) do
    local action = button.action
    button.action = function()
      if not action then return true end
      local run = action
      local result = run()
      if result == true then
        action = nil
        for i = #dialogs, 1, -1 do
          if dialogs[i] == handle then table.remove(dialogs, i) end
        end
        handle = nil
      end
      return result
    end
  end
  handle = form.openDialog(args)
  dialogs[#dialogs + 1] = handle
  return handle
end

-- dispose() only. Drops the list before closing anything, so a handle is
-- never closed twice even if a close() callback re-enters.
function PageRuntime:closeMessageDialogs()
  local dialogs = self.messageDialogs
  self.messageDialogs = nil
  if not dialogs then return end
  for _, handle in ipairs(dialogs) do
    if type(handle) == "table" and type(handle.close) == "function" then
      pcall(function() handle:close() end)
    end
  end
end

-- Save and Reload both touch the same `data`/field state, so only one may
-- run at a time -- disable both while either is in flight.
function PageRuntime:setBusy(busy)
  if self.disposed then return end
  self.busy = busy and true or false
  if not self.headerHandle then return end
  self:updateSaveEnabled()
  self:updateToolEnabled()
  self:updateReloadEnabled()
end

-- #2548: a nil isArmed means "not known yet", not "disarmed". After a disconnect
-- it is nil until the arm flags are read again, and a gate on `isArmed == true`
-- alone would open in that window. Same latch as tasks/session.lua's
-- armedOrUnconfirmed(), carried on the session snapshot as armedUnconfirmed.
local function armedOrUnconfirmed(runtime)
  if runtime.isArmed == true then return true end
  return runtime.isArmed == nil and runtime.armedUnconfirmed == true
end

-- For pages that write to the FC outside Save (a live trim, say): the same
-- gate Save uses.
function PageRuntime:armedOrUnconfirmed()
  return armedOrUnconfirmed(self)
end

-- Tool is only ever enabled once the page has a completed load, the same
-- gate Save uses, and is not mid-operation (busy). A page's onTool edits
-- the values it has not read yet otherwise (see issue #2553). Only pages
-- that pass an onTool have a Tool button to drive.
function PageRuntime:updateToolEnabled()
  if self.disposed or not self.headerHandle or not self.onTool then return end
  self.headerHandle.setToolEnabled(self.loaded == true and not self.busy
    and (not self.toolAvailable or self.toolAvailable(self) == true))
end

-- #2869: the data behind a page belongs to the flight controller it was read
-- from. True unless both ids are known and equal: no board answers now (link
-- down, handshake under way), or the data was read before any board was
-- identified. Save waits for the board to identify itself, and a link that
-- comes back to the same board matches again, so its edits are kept.
-- localSettings pages save to the radio, not to a board.
local function flightControllerMismatch(runtime)
  if runtime.localSettings then return false end
  return runtime.loadedMcuId == nil or runtime.mcuId == nil
    or runtime.loadedMcuId ~= runtime.mcuId
end

-- Reload is off while busy. A page that binds its controls to its data (bindsControls)
-- keeps Reload only for the board it was read from (#2869): another board's data would
-- land under controls built for the first one, so a change of board means leaving and
-- opening the page again. With no board answering there is nothing to reload from, and
-- a read sent then could be answered by another board. Data read before any board was
-- identified may be reloaded once one is: that read binds it.
function PageRuntime:canReload()
  if self.busy then return false end
  if self.bindsControls and not self.localSettings then
    return self.mcuId ~= nil and (self.loadedMcuId == nil or self.loadedMcuId == self.mcuId)
  end
  return true
end

function PageRuntime:updateReloadEnabled()
  if self.disposed or not self.headerHandle then return end
  self.headerHandle.setReloadEnabled(self:canReload())
end

-- Bounded page save predicate: saving is only permitted when data has been
-- fully and successfully loaded from the FC, unsaved modifications exist,
-- no background read/save/dialog is active, the page is not armed-gated, and
-- the board answering is the one the data was read from.
function PageRuntime:canSave()
  if self.disposed then return false end
  if self.isMspPage and not self.localSettings and armedOrUnconfirmed(self) then
    return false
  end
  if flightControllerMismatch(self) then return false end
  return self.loaded == true
    and (self.dirty == true or self:restartOwed())
    and not self.busy
    and not self.activeDialog
end

-- Whether the board asks for a reload (#2869). A confirmed change of board does, and
-- so does data read before any board was identified, once a board is confirmed and
-- the page has no edits to lose: that reload binds the data to the board. Edits on
-- such data stay; Save waits for a manual Reload. A page built from data
-- (bindsControls) never reloads for a board. Called when the change is seen and
-- again by the wakeup before it acts.
function PageRuntime:boardNeedsReload()
  if not self.loaded or self.localSettings or self.bindsControls then return false end
  if self.mcuId == nil then return false end
  if self.loadedMcuId == nil then return self.dirty ~= true end
  return self.loadedMcuId ~= self.mcuId
end

-- True while a restart an earlier save of this page asked for has not been
-- seen on the connected board (#2863): its save restarts even with no change.
function PageRuntime:restartOwed()
  return restartOwed(self.mcuId, self.logTag)
end

-- Save is only ever enabled once the page has a completed load, isn't
-- mid save/reload, and has unsaved changes or a restart owed -- see
-- self.dirty's own comment in PageRuntime.new() and owedRestarts.
function PageRuntime:updateSaveEnabled()
  if self.disposed or not self.headerHandle then return end
  self.headerHandle.setSaveEnabled(self:canSave())
end

-- Called by every field this runtime owns (see app/field_layout.lua's
-- buildField()) the moment its setter actually runs -- i.e. only on a
-- real pilot edit, never during initial field construction/population,
-- since Ethos only invokes a field's setter on user interaction, not
-- when the field is built or its getter is polled for display.
function PageRuntime:markDirty()
  -- Noted also while a save runs: the mixer pages keep their values apart from the page's data until
  -- beforeSave, so a value set during the save is not in the data that refreshDirty() compares (#2935).
  self.editedWhileSaving = true
  if self.disposed or self.dirty then return end
  self.dirty = true
  self:updateSaveEnabled()
end

function PageRuntime:captureCleanData()
  if self.disposed then return end
  self.cleanData = cloneValue(self.data)
end

function PageRuntime:refreshDirty()
  if self.disposed then return end
  local dirty = true
  if self.cleanData ~= nil then
    dirty = not sameValue(self.data, self.cleanData)
  end
  if self.dirty == dirty then return end
  self.dirty = dirty
  self:updateSaveEnabled()
end

-- Explicit reset, used once a load/save actually lands the page's data
-- in sync with the flight controller again (see loadData()'s success
-- branch and performSave()'s writeSource() success branches below).
function PageRuntime:setDirty(dirty)
  if self.disposed then return end
  self.dirty = dirty and true or false
  self:updateSaveEnabled()
end

-- Call once per field the page builds, right after creating it. Starts
-- disabled -- loadInitial()'s first read enables it once real data exists.
function PageRuntime:registerField(key, field)
  if self.disposed then return end
  field:enable(false)
  self.fields[key] = field
end

-- Reads every source in self.sources, one at a time (the MSP queue is a
-- single-flight FIFO anyway -- see tasks/msp/queue.lua -- so sequential
-- chaining costs nothing real and avoids ever having to reconcile two
-- concurrent in-flight reads' success/failure ordering). Single-source
-- pages (plain `mspModule`) still see a flat `self.data`, unchanged from
-- before multi-source support existed; multi-source pages get
-- `self.data[source.key]` per source -- see PageRuntime.new()'s comment.
-- The loading dialog is always the same generic MSG_LOADING_*, whether
-- this is the page's very first read, a manual Reload, or the automatic
-- profile-switch reload -- previously each of those three passed its own
-- custom message ("Reading from flight controller...", "Re-reading...",
-- "Profile changed -- reloading..."), which is the same needless
-- per-call duplication confirmSave()/confirmReload() used to have.
function PageRuntime:loadData(focusFn)
  if self.disposed then return end

  self:setBusy(true)
  self.loaded = false
  self:updateToolEnabled()
  for _, field in pairs(self.fields) do
    field:enable(false)
  end
  self:showDialog(MSG_LOADING_TITLE, MSG_LOADING_BODY)

  -- Captured here, before the first MSP request is issued, and not in the
  -- success branch below. A profile switch that lands while this read is in
  -- flight advances self.lastProfile, so anchoring afterwards names the profile
  -- the page is NOT showing -- and the anchor is the whole mechanism: once it
  -- equals lastProfile, onSessionUpdate() below sees nothing to reload.
  local profileAtReadStart = self.lastProfile
  -- The same for the board (#2869): the reply belongs to the board that answered
  -- when the read was issued.
  local mcuAtReadStart = self.mcuId
  -- The same for the firmware's API minor: it is cleared while the link is down, so the
  -- value the data was read with is taken now (#3056).
  local apiVersionAtReadStart = self.apiVersionMinor

  local self_ = self

  -- A read that fails, or whose reply the page refuses, leaves the page unloaded.
  local function failRead(key, reason)
    self_:queueUiAction(function()
      self_:log("loadData: read FAILED (" .. key .. "): " .. tostring(reason))
      -- Strict safety guard: if any source read fails or times out, the page
      -- MUST NOT be considered loaded. Keep fields disabled and disallow saving
      -- to prevent writing unpopulated/default values to the FC.
      self_.loaded = false
      for _, field in pairs(self_.fields) do
        field:enable(false)
      end
      self_:setBusy(false)
      self_:closeDialog(focusFn)
      self_.pendingLoadError = true
    end)
  end

  local function readSource(index)
    if self_.disposed then return end
    if index > #self_.sources then
      self_:queueUiAction(function()
        self_:log("loadData: read succeeded")
        self_.loaded = true
        -- The profile this data actually came from -- see
        -- profileAtReadStart's own comment and loadedProfile's declaration.
        self_.loadedProfile = profileAtReadStart
        self_.loadedMcuId = mcuAtReadStart
        self_.loadedApiVersionMinor = apiVersionAtReadStart
        for _, field in pairs(self_.fields) do
          field:enable(true)
        end
        -- Freshly-read data matches the flight controller again -- clears
        -- any dirty state left over from edits abandoned by a manual
        -- Reload, or from the automatic profile-switch reload discarding
        -- whatever was on-screen for the old profile.
        self_:captureCleanData()
        self_:setDirty(false)
        self_:setBusy(false)
        self_:closeDialog(focusFn)
        if self_.onLoaded then
          self_.pendingOnLoaded = true
        end
        -- The profile moved while this read was in flight. onSessionUpdate()
        -- could not arm the reload itself: it needs loadedProfile to be set and
        -- loaded to be true, and during this window both were false. Arming the
        -- same flag here closes that gap, and the wakeup tick picks it up in the
        -- same pass -- loaded is true and the dialog is closed by now, which is
        -- exactly what that dispatch tests for. The stale values above are
        -- therefore never painted: the re-read re-disables the fields before
        -- the frame is drawn.
        if self_.lastProfile ~= profileAtReadStart then
          self_:log("profile moved during the read: " .. tostring(profileAtReadStart)
            .. " -> " .. tostring(self_.lastProfile) .. " -- reloading")
          self_.pendingReload = true
        end
        -- The same for the board (#2869): another one answered during the read.
        -- canSave() already refuses the stale values until the re-read.
        if self_:boardNeedsReload() then
          self_:log("flight controller changed during the read: " .. tostring(mcuAtReadStart)
            .. " -> " .. tostring(self_.mcuId) .. " -- reloading")
          self_.pendingBoardReload = true
        end
      end)
      return
    end

    local source = self_.sources[index]
    self_:log("loadData: publishing msp.request (read " .. source.key .. ")")
    bus.publish("msp.request", source.mspModule.buildReadMessage(function(values)
      if self_.disposed then return end
      -- A page may refuse a reply it does not know (for example a codec whose
      -- signature does not match the device). The refused reply never reaches
      -- the page's data: it is a failed read, exactly as a read error is.
      --
      -- Two places to look, picked in an if rather than in one expression: a
      -- single-source page passes validateRead, a multi-source page gives each
      -- of its own sources a validate. ("a and b or c" would read the same here,
      -- but only because a single-source page's source can never carry one.)
      local validate
      if self_.singleSource then
        validate = self_.validateRead
      else
        validate = source.validate
      end
      if validate then
        local ok, why = validate(values)
        if not ok then
          failRead(source.key, why or "reply refused")
          return
        end
      end
      if self_.singleSource then
        self_.data = values
        self_.dataRef.data = values
      else
        self_.data[source.key] = values
      end
      readSource(index + 1)
    end, function(reason)
      if self_.disposed then return end
      failRead(source.key, reason)
    end))
  end

  readSource(1)
end

-- The actual MSP write(s) (+ a single EEPROM commit at the end, not one
-- per source -- an EEPROM write commits everything at once regardless of
-- how many MSP commands changed), split out from confirmSave() so the
-- confirmation prompt sits in front of it rather than being folded into
-- the same closure. `self.data` (or `self.data[source.key]`) is whatever
-- loadData() last read -- fields the page never displays round-trip
-- unchanged rather than being clobbered to 0, as long as each source's
-- MSP module always encodes/decodes its full wire struct (see e.g.
-- lib/msp_pid_profile.lua).
function PageRuntime:performSave(focusFn)
  if self.disposed or not self:canSave() then return end

  -- Returning false from beforeSave refuses the whole save: nothing is written,
  -- the page stays dirty, and beforeSave has already told the pilot why (#2545).
  if self.beforeSave and self.beforeSave(self) == false then
    return
  end

  -- rebootIfChanged: worked out now, while cleanData still holds what was read
  -- (commitSave() replaces it before rebootRequested() runs)
  local changedReboot = false
  if self.rebootIfChanged == true then
    changedReboot = self.cleanData == nil or not sameValue(self.data, self.cleanData)
  elseif type(self.rebootIfChanged) == "table" then
    for _, key in ipairs(self.rebootIfChanged) do
      local clean = self.cleanData and self.cleanData[key]
      if clean == nil or not sameValue(self.data[key], clean) then
        changedReboot = true
        break
      end
    end
  end

  -- The board this save writes to, and whether an earlier save of this page
  -- still owes it a restart (#2863, see owedRestarts)
  local board = self.mcuId
  local page = self.logTag
  local owedReboot = restartOwed(board, page)

  self:setBusy(true)
  self:showDialog(MSG_SAVING_TITLE, MSG_SAVING_BODY)

  local self_ = self

  local function closeSave()
    if self_.disposed then return end
    self_:setBusy(false)
    self_:closeDialog(focusFn)
  end

  local function finishSave()
    if self_.disposed then return end
    self_:queueUiAction(closeSave)
  end

  -- Only consulted from the committed save path (never on failure -- matches
  -- the original's own saveDone(), which is what calls rebootFc(), never
  -- saveFailed()). Skips the reboot (but still lets the rest of the save
  -- stand -- the EEPROM commit already happened) while the model is armed or
  -- unconfirmed (#2548); see rebootAfterSave's own config comment and
  -- lib/msp_reboot.lua for the firmware's own gate on the same command.
  local function rebootRequested()
    local shouldReboot = self_.rebootAfterSave
    if type(shouldReboot) == "function" then
      shouldReboot = shouldReboot(self_)
    end
    shouldReboot = shouldReboot or changedReboot or owedReboot
    if not shouldReboot then return false end
    -- Owed from here until a restart of this board is seen: skipped below, or
    -- sent and not seen, the next save of this page restarts it (#2863).
    oweRestart(board, page)
    if armedOrUnconfirmed(self_) then
      self_:log("performSave: rebootAfterSave skipped (armed or unconfirmed); the restart stays owed")
      return false
    end
    return true
  end

  -- Publishes the restart once; true when it is on its way.
  local restartSent = false
  local function restartIfRequested()
    if restartSent then return true end
    if not rebootRequested() then return false end
    self_:log("performSave: publishing MSP_REBOOT")
    local rebootMsg
    rebootMsg = reboot.buildWriteMessage(function()
      self_:log("performSave: MSP_REBOOT acked")
    end, function(reason)
      self_:log("performSave: MSP_REBOOT failed: " .. tostring(reason))
      if rebootNotSent(rebootMsg, reason) then
        self_:abortPendingReboot(focusFn)
      end
    end)
    restartSent = true
    self_.rebootBoard = board
    self_.pendingReboot = true
    bus.publish("msp.request", rebootMsg)
    return self_.pendingReboot == true or self_.rebootWait ~= nil
  end

  -- The committed half of the save, shared by the EEPROM and no-EEPROM paths:
  -- the write(s) succeeded, so snapshot the clean data and, if this page
  -- restarts the FC, publish MSP_REBOOT.
  --
  -- On a reboot the save dialog is deliberately NOT closed here. It is turned
  -- into the "Restarting..." dialog by the wakeup handler and the page is held
  -- until the link is back (beginRebootWait()/updateRebootWait()). That replaces
  -- the old fire-and-forget, which closed the dialog and reported the save
  -- finished while the board was still booting: the pilot could not tell "saved"
  -- from "rebooting", and a page left open kept showing the pre-restart values.
  -- What each source's write sent, taken as its payload is built (#2935): a value the pilot
  -- changes later in the save is not part of it, and still counts as unsaved. Keyed by source
  -- index; a retried write takes its snapshot again.
  local sentBySource = {}
  self_.editedWhileSaving = nil

  local function outcomeSet(source)
    local set = {}
    local fields = source and source.mspModule and source.mspModule.OUTCOME_FIELDS or {}
    for _, key in ipairs(fields) do set[key] = true end
    return set
  end

  -- The saved state of one source: what its write sent. The keys its write or reply wrote back
  -- (the codec's OUTCOME_FIELDS, and any key the page has that the write did not send) take
  -- the page's value: that is the FC's answer, not a change the pilot made.
  local function savedSource(sent, live, outcome)
    if sent == nil then return cloneValue(live) end
    local clean = sent  -- a private copy taken when the write was built; used only here
    if type(live) == "table" then
      for key, value in pairs(live) do
        if clean[key] == nil or outcome[key] then clean[key] = cloneValue(value) end
      end
    end
    for key in pairs(outcome) do
      if type(live) ~= "table" or live[key] == nil then clean[key] = nil end
    end
    return clean
  end

  local function savedState()
    if self_.singleSource then
      return savedSource(sentBySource[1], self_.data, outcomeSet(self_.sources[1]))
    end
    local clean = cloneValue(self_.data)
    for index, source in ipairs(self_.sources) do
      if sentBySource[index] ~= nil then
        clean[source.key] = savedSource(sentBySource[index], self_.data[source.key], outcomeSet(source))
      end
    end
    return clean
  end

  local function commitSave()
    if not self_.disposed then self_.cleanData = savedState() end
    -- Dirty against the saved state: a change made during the save stays unsaved (#2935).
    self_:refreshDirty()
    if self_.editedWhileSaving then self_:setDirty(true) end
    self_:updateSaveEnabled()
    if self_.onSaved then self_.onSaved(self_) end
    if restartIfRequested() then return end
    closeSave()
  end

  -- The FC has acknowledged everything, so whatever goes wrong from here on is this script's own
  -- problem, not a failed save. commitSave() therefore runs from the page's wakeup and not inside
  -- the MSP queue's reply callback: an error there (out of memory, "Max instructions count
  -- reached") reaches the message's errorHandler as "callback_error", and the pilot was told
  -- "Save failed" about values that were stored.
  --
  -- pendingCommit holds it until it has run: dispose() runs it when the page closes first, because
  -- the restart is owed either way. An error in the page's own work does not cancel the restart.
  local function runCommit()
    if not self_.pendingCommit then return end
    self_.pendingCommit = nil
    local ok, err = pcall(commitSave)
    if ok then return end
    print("[" .. (self_.logTag or "page") .. "] saved, but the page could not finish: " .. tostring(err))
    local restartOk, restarting = pcall(restartIfRequested)
    if restartOk and restarting then return end
    finishSave()
  end

  local function onAllWritten()
    self_.pendingCommit = runCommit
    -- A page closed mid-save has no wakeup left to run it.
    if self_.disposed then
      runCommit()
      return
    end
    self_:queueUiAction(runCommit)
  end

  -- Set once a source's write is acknowledged: from then on the FC may already run the new values.
  local wroteAny = false

  -- A save that sends a write must stop, unsent, once the active profile is
  -- not the one the data was read from (issue #2809): the write would land in
  -- the other profile. statusField is nil for a page that is not checked.
  local statusField = STATUS_PROFILE_FIELD[self.profileField]
  -- The profile the writes must find: the one the data was read for, from
  -- telemetry. Without it (no profile sensor, or the simulator, whose MSP_STATUS
  -- fixture is not its telemetry profile) the FC's answer before the first write
  -- is taken, and every later write must find the same.
  local expectedProfile = nil
  if statusField and system.getVersion().simulation ~= true then expectedProfile = self.loadedProfile end

  -- Set when a checked write went unanswered: the FC may have acted on it.
  local unanswered = false

  -- switched: the profile moved, so the data behind the page is not the
  -- active profile's. It is read again once the failure dialog closes, so
  -- another Save cannot send it (without a telemetry profile nothing else
  -- would tell the page).
  local function stopSave(reason, switched)
    self_:log("performSave: STOPPED: " .. tostring(reason))
    self_.pendingSaveError = reason
    self_.pendingSaveRunning = (wroteAny or unanswered) or nil
    if switched then self_.pendingReload = true end
    finishSave()
  end

  -- Telemetry already shows the switch
  local function telemetryMoved()
    return self_.loadedProfile ~= nil and self_.lastProfile ~= self_.loadedProfile
  end

  -- Narrows the window to the time between the FC's answer and the write
  -- reaching it; it cannot close it, since nothing makes the two one step.
  local function checkProfile(onSame)
    if self_.disposed then return end
    if telemetryMoved() then
      stopSave("profile changed", true)
      return
    end
    local statusMsp = requireModule("lib/msp_status.lua")
    local message = statusMsp.buildReadMessage(function(status)
      if self_.disposed then return end
      local active = status[statusField] + 1
      if expectedProfile == nil then expectedProfile = active end
      -- telemetry is checked again: it may have moved while the request was out
      if active ~= expectedProfile or telemetryMoved() then
        stopSave("profile changed", true)
        return
      end
      onSame()
    end, function(reason)
      if self_.disposed then return end
      stopSave("status " .. tostring(reason))
    end)
    local decode = message.processReply
    message.processReply = function(msg, buf)
      if type(buf) ~= "table" or #buf < STATUS_MIN_BYTES then
        if not self_.disposed then stopSave("short status") end
        return
      end
      decode(msg, buf)
    end
    bus.publish("msp.request", message)
  end

  local function writeSource(index, attempt)
    if self_.disposed then return end
    attempt = attempt or 1
    if index > #self_.sources then
      if not self_.eepromWrite then
        onAllWritten()
        return
      end
      local stored = false
      bus.publish("msp.request", eeprom.buildWriteMessage(function()
        stored = true
        onAllWritten()
      end, function(reason)
        -- The queue also comes here when the callback above raised
        if stored then
          onAllWritten()
          return
        end
        self_:log("performSave: EEPROM_WRITE failed: " .. tostring(reason))
        if self_.isArmed == true then
          self_.pendingSaveArmed = true
        else
          self_.pendingSaveError = reason or true
          self_.pendingSaveRunning = wroteAny or nil
        end
        finishSave()
      end))
      return
    end

    local source = self_.sources[index]
    -- A source whose mspModule has no buildWriteMessage at all (e.g.
    -- lib/msp_status.lua -- MSP_STATUS is genuinely read-only, firmware
    -- has no MSP_SET_STATUS) is skipped rather than written -- lets a
    -- multi-source page mix writable and read-only sources (e.g.
    -- app/pages/configuration.lua reading MSP_STATUS just for the live
    -- gyro rate its own PID-loop-speed choice field's labels need)
    -- without page_runtime.lua needing a separate "read-only source"
    -- config flag; a codec simply not defining the write half already
    -- says everything needed.
    if not source.mspModule.buildWriteMessage then
      writeSource(index + 1)
      return
    end

    local values = self_.singleSource and self_.data or self_.data[source.key]

    -- A codec may decline to build a message. lib/msp_governor_profile.lua
    -- does exactly that when its table is missing a field, because the
    -- alternative -- encode()'s old `data[name] or 0` -- produces a struct of
    -- zeros that the firmware cannot tell from a deliberate one: headspeed 0
    -- and max throttle 0 are in range, the write lands, and the pilot's
    -- governor settings are gone with nothing reported. A nil message is
    -- therefore a REFUSED write, not a message with no payload, and it is
    -- handled here rather than published: no build step and no package step
    -- reaches this, and it applies to every codec, not only this one.
    local message, missing = source.mspModule.buildWriteMessage(values, function()
      if self_.disposed then return end
      wroteAny = true
      writeSource(index + 1)
    end, function(reason)
      if self_.disposed then return end
      -- A checked write is resent from here, after the profile is checked
      -- again: the queue's own resend could reach a profile selected since.
      if statusField and RESEND_REASONS[reason] and attempt < CHECKED_WRITE_ATTEMPTS then
        self_:log("performSave: write unanswered (" .. tostring(source.key) .. "), checking the profile again")
        unanswered = true
        writeSource(index, attempt + 1)
        return
      end
      self_:log("performSave: write FAILED (" .. tostring(source.key) .. "): " .. tostring(reason))
      self_.pendingSaveError = reason or true
      self_.pendingSaveRunning = wroteAny or nil
      finishSave()
    end)

    -- What this write sends: taken once the codec has built it, as the codec writes its outcome into
    -- the same table (see savedState above). Taken before, the copy lacked that outcome and the read
    -- position the codec leaves in the ESC's raw block, so a save that was sent stayed unsaved (AM32,
    -- Goosky and Bluejay; #2935).
    sentBySource[index] = cloneValue(values)

    if not message then
      self_:log("performSave: write REFUSED (" .. tostring(source.key)
        .. "): the codec declined to build a payload (missing "
        .. tostring(missing) .. ")")
      self_.pendingSaveError = "incomplete " .. tostring(source.key) .. " data"
      self_.pendingSaveRunning = wroteAny or nil
      finishSave()
      return
    end

    if not statusField then
      bus.publish("msp.request", message)
      return
    end
    -- Sent once by the queue (see the error handler above)
    message.maxRetries = 0
    checkProfile(function()
      bus.publish("msp.request", message)
    end)
  end

  -- A clean page's Save only retries the restart it owes (#2874). canSave() enables
  -- Save on a clean page for that alone, and writing the page again would commit to
  -- EEPROM whatever other pages have changed in RAM since. So no page values are
  -- written and MSP_EEPROM_WRITE is not sent; the restart goes out on its own.
  if self.dirty ~= true then
    if not restartIfRequested() then closeSave() end
    return
  end

  writeSource(1)
end

-- Opens the "Restarting flight controller..." dialog and records the wait
-- state. Called from the wakeup handler, not from the MSP callback that set
-- pendingReboot -- form.openProgressDialog() only works reliably from the app
-- tool's own tick (see onSessionUpdate()'s and buildChrome()'s own comments).
--
-- The saving dialog is closed first on purpose: the save has already committed
-- and the flight controller has already been told to restart, so leaving
-- "Saving..." under the restart would name the wrong phase.
function PageRuntime:beginRebootWait()
  if self.disposed then return end
  self:closeDialog(self.headerHandle and self.headerHandle.focusSave)
  self:showDialog(MSG_RESTARTING_TITLE, MSG_RESTARTING_BODY)
  self.rebootWait = {
    startedAt = os.clock(),
    sawDisconnect = false,
  }
  self:log("reboot: waiting for the flight controller to drop")
end

-- Drives the reconnect wait from the page's own wakeup tick. Two edges are
-- required: the link must be seen to drop, and it must come back with a fresh
-- handshake, before the page re-reads. Requiring the drop is what keeps a board
-- that never rebooted -- or a save that was actually refused -- from being
-- reported as restarted; the newer signal, handshakeApiVersion, is the FC
-- answering MSP again (tasks/session.lua's API_VERSION read), the Ethos
-- equivalent of the EdgeTX pipeline's post-reboot probe.
--
-- The timeout is a give-up bound so a board that never comes back cannot leave
-- the dialog standing for the rest of the session; it is not how long a normal
-- reboot takes.
--
-- Accepted residual risk (#2875): the reconnect proves that the board is
-- reachable and is the same board, not that it restarted. A reboot whose frame
-- was handed to the transport but never acted on, followed by a link drop and
-- a same-board reconnect inside the wait, settles the owed restart here, and the
-- page reloads with the new settings still inactive. Nothing closes that gap
-- yet: the firmware offers no value that changes only across a reboot (MSP_STATUS
-- has no boot or uptime counter), and the MSP_REBOOT reply is routinely lost on
-- a real restart (lib/msp_reboot.lua), so neither can serve as evidence. Revisit
-- when the firmware reports such a counter.
function PageRuntime:updateRebootWait()
  local wait = self.rebootWait
  if not wait or self.disposed then return end

  if not wait.sawDisconnect then
    if self.connected == false then
      wait.sawDisconnect = true
      self:log("reboot: link dropped; waiting for the flight controller to come back")
    elseif self.connected == true and self.handshakeApiVersion == false then
      -- The drop edge was missed (the background task polls the link every
      -- 0.05 s, the reset can be shorter), but the handshake was cleared: the
      -- suite did process the disconnect, so the board did go down.
      wait.sawDisconnect = true
      self:log("reboot: handshake reset observed; waiting for the flight controller to come back")
    end
  end

  local sameBoard = (self.rebootBoard == nil) or (self.mcuId == self.rebootBoard)
  if wait.sawDisconnect and self.connected == true and self.handshakeApiVersion == true and sameBoard then
    self:finishRebootWait(true)
    return
  end

  if (os.clock() - wait.startedAt) >= REBOOT_TIMEOUT_SECONDS then
    self:log("reboot: timed out waiting for the flight controller to come back")
    self:finishRebootWait(false)
  end
end

-- Ends the wait and re-reads the page. Either outcome closes the dialog and
-- reloads: on success the FC is back and the read returns the post-restart
-- values; on a timeout the reload's own failure path shows the load-failed
-- dialog instead of leaving the restart dialog open forever. Either way the
-- page ends up holding values read after the restart, never before it.
--
-- Only a seen restart settles what the board was owed, on every page (#2863).
-- When the restarted board's MCU id is known (self.rebootBoard), wait until
-- the reconnecting handshake confirms that same board (bounded by the timeout),
-- so another board answering within the window cannot settle it.
function PageRuntime:finishRebootWait(ok)
  self.rebootWait = nil
  self.pendingReboot = false
  local board = self.rebootBoard
  self.rebootBoard = nil
  if ok and board then
    local owed = owedRestartsTable(false)
    if owed then
      owed[board] = nil
      if next(owed) == nil then package.loaded[OWED_RESTARTS_KEY] = nil end
    end
  end
  if self.disposed then return end
  if ok then
    self:log("reboot: flight controller is back; reloading")
  else
    debugLog.print("[" .. (self.logTag or "page") .. "] reboot: giving up waiting; reloading")
  end
  self:closeDialog(self.headerHandle and self.headerHandle.focusMenu)
  self:loadData(self.headerHandle and self.headerHandle.focusReload)
end

-- Mirrors the original suite's app/tasks.lua:288-314 (`save_confirm`
-- preference, Settings -> General -> Safety Prompts): before actually
-- writing to the flight controller, confirm with the pilot. Defaults true
-- (see lib/settings_store.lua's DEFAULTS.general.save_confirm) so this
-- stays unconditional -- the original's own default expectation for
-- something that writes flight-critical FC memory -- unless a pilot
-- explicitly opts out. Title/message/button labels are the same generic
-- MSG_SAVE_*/BTN_* for every page -- see the constants' own comment above
-- for why per-page text was dropped.
function PageRuntime:confirmSave(focusFn)
  if self.disposed or not self:canSave() then return end

  if not settingsStore.saveConfirmEnabled(settingsStore.load()) then
    self:performSave(focusFn)
    return
  end

  local controlRef = self.controlRef
  local message = MSG_SAVE_BODY
  if self.extraSaveMessage then
    message = message .. "\n\n" .. self.extraSaveMessage
  end
  self:openMessageDialog({
    title = MSG_SAVE_TITLE,
    message = message,
    buttons = {
      {label = BTN_OK, action = function()
        local runtime = controlRef and controlRef.runtime
        if not runtime or runtime.disposed then return true end
        runtime:performSave(focusFn)
        return true
      end},
      {label = BTN_CANCEL, action = function() return true end},
    },
    wakeup = function() end,
    paint = function() end,
  })
end

-- Shown from the wakeup tick when any source read in loadData() fails or
-- times out. Alerts the pilot that configuration data could not be fetched
-- and settings cannot be saved until data is successfully reloaded.
function PageRuntime:showLoadError(focusFn)
  if self.disposed then return end

  self:openMessageDialog({
    title = MSG_LOAD_FAILED_TITLE,
    message = MSG_LOAD_FAILED_BODY,
    buttons = {
      {label = BTN_OK, action = function()
        if focusFn then focusFn() end
        return true
      end},
    },
    wakeup = function() end,
    paint = function() end,
  })
end

-- Shown from the wakeup tick (see pendingSaveError's own comment above)
-- when any write in performSave()'s chain -- a source's MSP_SET_* or the
-- final EEPROM_WRITE -- comes back with an error instead of an ack.
-- Previously that failure just closed the saving dialog with nothing
-- shown to the pilot: the FC could reject EEPROM_WRITE outright and the
-- save would silently no-op. Armed-FC rejections are routed to
-- showSaveArmed() below instead, since that's not actually a failure.
-- running: the writes went out before the EEPROM commit failed, so the FC may already run the new
-- values until it restarts. Then the dialog says so and offers the restart (#2679); a restart is
-- not offered while armed or unconfirmed (#2548).
function PageRuntime:showSaveError(focusFn, running)
  if self.disposed then return end

  if running then
    local buttons = {}
    if not armedOrUnconfirmed(self) then
      buttons[#buttons + 1] = {label = BTN_RESTART_FC, action = function()
        self:restartAfterFailedSave()
        return true
      end}
    end
    buttons[#buttons + 1] = {label = BTN_OK, action = function()
      if focusFn then focusFn() end
      return true
    end}
    self:openMessageDialog({
      title = MSG_SAVE_FAILED_TITLE,
      message = MSG_SAVE_FAILED_RUNNING_BODY,
      buttons = buttons,
      wakeup = function() end,
      paint = function() end,
    })
    return
  end

  self:openMessageDialog({
    title = MSG_SAVE_FAILED_TITLE,
    message = MSG_SAVE_FAILED_BODY,
    buttons = {
      {label = BTN_OK, action = function()
        if focusFn then focusFn() end
        return true
      end},
    },
    wakeup = function() end,
    paint = function() end,
  })
end

-- Cancels a pending or active reboot wait when MSP_REBOOT failed before being
-- sent (e.g. queue_full, invalid_request, or cleared while still queued).
function PageRuntime:abortPendingReboot(focusFn)
  self.pendingReboot = false
  self.rebootBoard = nil
  if self.disposed then return end
  self:queueUiAction(function()
    if self.disposed then return end
    if self.rebootWait then
      self:finishRebootWait(false)
      return
    end
    self:setBusy(false)
    self:closeDialog(focusFn or (self.headerHandle and self.headerHandle.focusSave))
    self:updateSaveEnabled()
  end)
end

-- Publishes the restart the committed save would have sent; the wakeup then waits for the board
-- to come back, as after a save with a reboot.
function PageRuntime:restartAfterFailedSave()
  if self.disposed or armedOrUnconfirmed(self) then return end
  self:setBusy(true)
  self:log("restart after a failed save: publishing MSP_REBOOT")
  local rebootMsg
  rebootMsg = reboot.buildWriteMessage(function()
    self:log("restart after a failed save: MSP_REBOOT acked")
  end, function(reason)
    self:log("restart after a failed save: MSP_REBOOT failed: " .. tostring(reason))
    if rebootNotSent(rebootMsg, reason) then
      self:abortPendingReboot()
    end
  end)
  self.rebootBoard = self.mcuId
  self.pendingReboot = true
  bus.publish("msp.request", rebootMsg)
end

-- Shown from the wakeup tick instead of showSaveError() when the EEPROM
-- write failed while self.isArmed was true. Not a real failure -- the
-- FC firmware rejects EEPROM_WRITE outright while armed (flight-critical
-- memory), but the values just written via MSP_SET_* already sit in RAM
-- and commit for real on disarm. Matches the original suite's own
-- armedSaveWarning() trap (app/tasks.lua).
--
-- #2303: a non-blocking header banner, not a modal. See MSG_SAVE_ARMED_BANNER's
-- own comment. It is reached from the same wakeup tick as before, which is what
-- this runtime already requires for opening UI from an MSP callback chain.
function PageRuntime:showSaveArmed(focusFn)
  if self.disposed then return end
  if focusFn then focusFn() end
  if self.headerHandle and self.headerHandle.showBanner then
    self:log("save not committed: EEPROM rejected while armed -- banner shown")
    self.headerHandle.showBanner(MSG_SAVE_ARMED_BANNER)
  end
end

-- Mirrors the original's `reload_confirm` preference (app/tasks.lua:414-
-- 441, Settings -> General -> Safety Prompts) the same way confirmSave()
-- mirrors `save_confirm` -- see its own comment for the default-true
-- reasoning. Only ever called for the *manual* on-screen Reload button
-- (see buildChrome()) -- the original distinguishes a prompted
-- `triggerReload` from a silent `triggerReloadNoPrompt` used by automatic
-- paths, and this runtime's own automatic profile-switch reload
-- (pendingReload, see the wakeup handler in buildChrome()) is exactly
-- that silent case -- it must not stop and wait on a dialog the pilot
-- never asked for.
function PageRuntime:confirmReload(focusFn)
  if self.disposed then return end

  if not settingsStore.reloadConfirmEnabled(settingsStore.load()) then
    self:loadData(focusFn)
    return
  end

  local controlRef = self.controlRef
  self:openMessageDialog({
    title = MSG_RELOAD_TITLE,
    message = MSG_RELOAD_BODY,
    buttons = {
      {label = BTN_OK, action = function()
        local runtime = controlRef and controlRef.runtime
        if not runtime or runtime.disposed then return true end
        -- The board can change while this dialog is open (canReload()).
        if runtime.bindsControls and not runtime:canReload() then return true end
        runtime:loadData(focusFn)
        return true
      end},
      {label = BTN_CANCEL, action = function() return true end},
    },
    wakeup = function() end,
    paint = function() end,
  })
end

-- Mirrors the original's wakeup() (title suffix): "<pageTitle> #<profile>"
-- once the active profile is known.
function PageRuntime:updateTitle()
  if self.disposed or not self.headerHandle then return end
  if self.lastProfile ~= nil then
    self.headerHandle.setTitle(self.pageTitle .. " #" .. self.lastProfile)
  else
    self.headerHandle.setTitle(self.pageTitle)
  end
end

-- Mirrors the original's refreshOnProfileChange: reload once the active
-- profile actually changes out from under an already-loaded page. Skipped
-- while a save/reload is already in flight (activeDialog ~= nil) -- it'll
-- be caught on the next session.update once that clears, same as
-- app/tasks.lua's own profileRateChangeDetection() skipping while
-- app.dialogs.saveDisplay/progressDisplay is set.
--
-- Self-caught bug, found live: this used to call loadData() directly from
-- here. This handler runs synchronously inside tasks/session.lua's
-- bus.publish("session.update", ...), i.e. nested inside the *background
-- task's* own wakeup call stack -- not this page's. Plain field/title
-- updates (`:value()`, `:enable()`) worked fine from there (confirmed
-- live), but form.openProgressDialog() specifically returned nil every
-- time when called from that context. So this only sets a flag now; the
-- actual loadData() call happens from the wakeup handler wired in
-- buildChrome(), which the app tool only calls as part of *its own*
-- registered wakeup -- the proper context for spawning new UI.
function PageRuntime:onSessionUpdate(update)
  if self.disposed then return end

  self.isArmed = update.isArmed
  self.armedUnconfirmed = update.armedUnconfirmed == true
  -- See the declaration above: tasks/session.lua's snapshot carries it, and the
  -- subscription this handler already exists for is the only sanctioned way in.
  self.apiVersionMinor = update.apiVersionMinor
  -- The connection these values belong to. A save takes it before its writes (beforeSave) and
  -- names it when it is done, so a save finished on a later connection can be told apart.
  self.connectionEpoch = update.connectionEpoch
  -- The reboot wait's two signals (see updateRebootWait()): whether the link is
  -- up, and whether the FC is answering MSP again. handshake is copied as
  -- booleans by tasks/session.lua's flush(), so `== true` is the whole test;
  -- a nil handshake (a snapshot from before the first handshake) reads false.
  self.connected = update.connected
  local handshake = update.handshake
  self.handshakeApiVersion = (type(handshake) == "table") and (handshake.apiVersion == true) or false
  -- Only an id this connection's handshake has read: the snapshot's mcuId can
  -- still be the one from before a reconnect (tasks/session.lua).
  local previousMcuId = self.mcuId
  if type(handshake) == "table" and handshake.mcuId == true then
    self.mcuId = update.mcuId
  else
    self.mcuId = nil
  end
  self:updateSaveEnabled()
  -- Reload of a page bound to its board follows the board answering (updateReloadEnabled()).
  if self.bindsControls and self.mcuId ~= previousMcuId then
    self:updateReloadEnabled()
  end

  local previous = self.lastProfile
  self.lastProfile = update[self.profileField]
  self:updateTitle()

  if self.lastProfile ~= previous then
    self:log("session.update " .. self.profileField .. " " .. tostring(previous)
      .. " -> " .. tostring(self.lastProfile) .. " (loadedProfile="
      .. tostring(self.loadedProfile) .. ", loaded=" .. tostring(self.loaded)
      .. ", activeDialog=" .. tostring(self.activeDialog ~= nil) .. ")")
  end

  if self.lastProfile ~= nil and self.loadedProfile ~= nil
      and self.lastProfile ~= self.loadedProfile
      and self.loaded and not self.activeDialog then
    self:log("reload pending: profile " .. tostring(self.loadedProfile)
      .. " -> " .. tostring(self.lastProfile))
    self.pendingReload = true
  end

  -- #2869: another board answers now, or the board the data was read before is
  -- identified. Not gated on activeDialog: the wakeup waits for the dialog to close
  -- and asks boardNeedsReload() again then. A board that is not known now (nil)
  -- reloads nothing; canSave() holds Save.
  if self:boardNeedsReload() then
    self:log("reload pending: flight controller " .. tostring(self.loadedMcuId)
      .. " -> " .. tostring(self.mcuId))
    self.pendingBoardReload = true
  end
end

-- Every page (all nine, including app/pages/pids.lua) funnels through
-- here to leave -- Back key/EXIT key/on-screen Menu button all end up
-- calling this same method (see buildChrome() and header.lua's onBack
-- below) -- so it's the one place to see a "this module is exiting" RAM
-- snapshot for any of them, without touching each page individually.
-- Back with unsaved changes asks first (issue #2504). Stay keeps the page; Discard leaves it;
-- Save saves and keeps it open, so a second Back leaves once the save has gone through.
function PageRuntime:hasUnsavedChanges()
  return not self.disposed and not self.liveWrite and self.loaded == true and self.dirty == true
end

function PageRuntime:goBack()
  if self.busy or self.activeDialog then return end
  if not self:hasUnsavedChanges() then
    self:leave()
    return
  end
  self:openMessageDialog(leaveConfirm.args({
    canSave = self:canSave(),
    armed = armedOrUnconfirmed(self),
    save = function() self:performSave(nil) end,
    discard = function() self:leave() end,
    focus = function()
      if self.headerHandle and self.headerHandle.focusSave then
        self.headerHandle.focusSave()
      end
    end,
  }))
end

function PageRuntime:leave()
  local logTag = self.logTag or "page"
  memstats.print(logTag .. " exit")
  local onBack = self.opts and self.opts.onBack
  self:dispose()
  if onBack then
    onBack()
  end
  collectgarbage("collect")
  memstats.print(logTag .. " after back")
end

function PageRuntime:dispose()
  if self.disposed then return end
  self.disposed = true

  if self.sessionHandler then
    bus.unsubscribe("session.update", self.sessionHandler)
  end
  if self.opts and self.opts.setWakeupHandler then
    self.opts.setWakeupHandler(nil)
  end
  if self.opts and self.opts.setEventHandler then
    self.opts.setEventHandler(nil)
  end
  if self.opts and self.opts.setPaintHandler then
    self.opts.setPaintHandler(nil)
  end
  if self.opts and self.opts.setCleanupHandler then
    -- Hand the slot back to the page that had it before this runtime (#3030); nil when none.
    self.opts.setCleanupHandler(self.cleanupParent)
  end
  -- Modals first: they are what the pilot is looking at, and unlike the
  -- progress dialog below they are the ones nothing else would ever close.
  self:closeMessageDialogs()
  self:closeDialog()

  -- A save the FC has acknowledged but the page has not finished: its restart is still owed, and
  -- onSaved and the data it reads are still here.
  if self.pendingCommit then self.pendingCommit() end

  if self.onDispose then
    self.onDispose(self)
  end

  local fieldLayout = package.loaded["rfsuite.app.field_layout"]
  if fieldLayout and fieldLayout.releaseRuntime then
    fieldLayout.releaseRuntime(self)
  end

  if self.fields then
    for _, field in pairs(self.fields) do
      if field and field.enable then
        pcall(function() field:enable(false) end)
      end
    end
    clearTable(self.fields)
  end

  local oldData = self.data
  self.data = {}
  if self.dataRef then
    self.dataRef.data = self.data
  end
  if oldData then
    if self.singleSource then
      clearTable(oldData)
    elseif self.sources then
      for _, source in ipairs(self.sources) do
        self.data[source.key] = {}
        clearTable(oldData[source.key])
      end
      clearTable(oldData)
    end
  end

  self.sources = nil
  self.opts = nil
  self.headerHandle = nil
  self.sessionHandler = nil
  self.activeDialog = nil
  self.messageDialogs = nil
  self.onLoaded = nil
  self.beforeSave = nil
  self.onTool = nil
  self.toolIcon = nil
  self.toolAvailable = nil
  self.onWakeup = nil
  self.onPaint = nil
  self.onDispose = nil
  self.onSaved = nil
  self.loaded = false
  self.dirty = false
  self.cleanData = nil
  self.busy = false
  self.lastProfile = nil
  self.loadedProfile = nil
  self.loadedMcuId = nil
  self.loadedApiVersionMinor = nil
  self.initialData = nil
  self.initialMcuId = nil
  self.pendingReload = false
  self.pendingBoardReload = false
  self.pendingSaveConfirm = false
  self.pendingSaveError = nil
  self.pendingSaveArmed = false
  self.pendingLoadError = false
  self.pendingOnLoaded = false
  self.pendingReboot = false
  self.rebootWait = nil
  self.rebootBoard = nil
  self.connected = nil
  self.handshakeApiVersion = nil
  self.mcuId = nil
  if self.pendingUiActions then
    clearTable(self.pendingUiActions)
    self.pendingUiActions = nil
  end
  if self.controlRef then
    self.controlRef.runtime = nil
    self.controlRef = nil
  end
  self.dataRef = nil

  if self.unloadPackageKeys then
    pageModules.release(self.unloadPackageKeys)
    self.unloadPackageKeys = nil
  end

  memstats.print((self.logTag or "page") .. " disposed")
end

-- Builds the header (Menu/Save/Reload/Tool row), wires the physical Back
-- key + long-press-ENTER-to-save event handling, wires the per-tick
-- wakeup handler that consumes pendingReload/pendingSaveConfirm, and
-- subscribes to "session.update" for the profile-switch auto-reload.
--
-- Call once, right after the page's own form.clear() and before building
-- any of its own fields -- loadInitial() (called after those fields are
-- registered) is what actually kicks off the first read.
function PageRuntime:buildChrome()
  local opts = self.opts
  local controlRef = self.controlRef

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      local runtime = controlRef.runtime
      if not runtime then return false end
      -- Mirrors the original's app/app.lua:390-417: a long-press of the
      -- physical ENTER/rotary key saves, exactly like pressing the
      -- on-screen Save button, from anywhere on the page. Consumes the
      -- event either way so Ethos's own default long-press behavior on
      -- whatever field happens to have focus never fires instead.
      --
      -- Self-caught bug, found live: this used to call confirmSave()
      -- (opens form.openDialog) directly, right here, before
      -- system.killEvents(KEY_ENTER_BREAK) -- so the dialog (and its
      -- focused OK button) existed *before* the kill had any chance to
      -- take effect, and the still-in-flight release of the physical key
      -- (it's still physically down when KEY_ENTER_LONG fires) landed on
      -- OK and auto-confirmed the save the instant the dialog appeared.
      -- The original never makes this mistake because it never opens its
      -- confirmation dialog synchronously from inside event() at all --
      -- only kills the event and sets a flag there; the dialog opens
      -- later, from a separate task tick. Mirrored here: this only kills
      -- the event and sets pendingSaveConfirm; confirmSave() itself runs
      -- from the wakeup handler below, same as pendingReload.
      if value == KEY_ENTER_LONG then
        system.killEvents(KEY_ENTER_BREAK)
        if runtime:canSave() then
          runtime.pendingSaveConfirm = true
        end
        return true
      end
      if not closeKey.shouldHandleClose(category, value) then return false end
      runtime:goBack()
      return true
    end)
  end

  self.headerHandle = header.build(self.pageTitle, {
    onBack = function()
      local runtime = controlRef.runtime
      if runtime then runtime:goBack() end
    end,
    onSave = function()
      local runtime = controlRef.runtime
      if not runtime or not runtime:canSave() then return end
      runtime:confirmSave(runtime.headerHandle.focusSave)
    end,
    onReload = function()
      local runtime = controlRef.runtime
      if runtime and runtime:canReload() and not runtime.activeDialog then
        runtime:confirmReload(runtime.headerHandle.focusReload)
      end
    end,
    onTool = self.onTool and function()
      local runtime = controlRef.runtime
      if runtime and runtime.onTool then
        -- Plain call, not runtime:onTool(): every page's onTool is
        -- function(focusFn), so a method call handed it the runtime table
        -- as focusFn and the first focusFn() ("focusFn is not callable")
        -- threw from closeDialog() or the dialog's Cancel button.
        runtime.onTool(runtime.headerHandle.focusTool)
      end
    end or nil,
    toolIcon = self.toolIcon,
  })
  self:setBusy(true)

  -- Placed after headerHandle exists: bus.subscribe() replays the last
  -- "session.update" synchronously (see lib/bus.lua), and updateTitle()
  -- needs headerHandle to already be valid when that replay fires.
  self.sessionHandler = function(update)
    local runtime = controlRef.runtime
    if runtime then
      runtime:onSessionUpdate(update)
    end
  end
  bus.subscribe("session.update", self.sessionHandler)

  -- Consumes pendingReload/pendingSaveConfirm/pendingOnLoaded from the app
  -- tool's own wakeup -- the context form.openProgressDialog()/
  -- form.openDialog() actually need, unlike the bus-callback chain or the
  -- event handler itself, either of which opening a dialog synchronously
  -- caused real, live-caught bugs (see the comments above and in
  -- onSessionUpdate()). pendingOnLoaded joined the two flags here as a
  -- precaution after a live report that app/pages/rates.lua's profile-
  -- switch reload wasn't firing (title suffix updates confirmed working,
  -- so onSessionUpdate()/pendingReload/the wakeup dispatch itself are
  -- fine) -- the same page's onLoaded was, until this change, the one
  -- caller in this file doing something other than plain :value()/
  -- :enable() from a nested bus-callback context (its
  -- :minimum()/:maximum() bounds re-application, see lib/rate_curve_scale.lua),
  -- and this file already has two confirmed-live precedents for "some
  -- Ethos calls need the tool's own tick, not this nested one" (the
  -- dialog functions above). Deferring onLoaded the same way costs
  -- nothing (one wakeup tick, imperceptible) whether or not that's the
  -- exact mechanism -- **not yet independently confirmed as the actual
  -- root cause**, since nothing here proves the two symptoms (reload not
  -- firing, onLoaded being the one non-value()/enable() nested call) are
  -- actually connected rather than coincidental.
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      local runtime = controlRef.runtime
      if not runtime or runtime.disposed then return end
      runtime:runPendingUiActions()
      -- A save that restarts the FC: open the restart dialog once, then poll
      -- the reconnect wait each tick until it ends. Both run before the flags
      -- below, and those are all gated on `not activeDialog`, so the restart
      -- dialog owns the screen for the whole wait. See finishRebootWait() for
      -- why the wait ends in a normal loadData().
      if runtime.pendingReboot and not runtime.rebootWait then
        runtime.pendingReboot = false
        runtime:beginRebootWait()
      end
      if runtime.rebootWait then
        runtime:updateRebootWait()
        if runtime.disposed then return end
      end
      if (runtime.pendingReload or runtime.pendingBoardReload) and runtime.loaded and not runtime.activeDialog then
        local profileReload = runtime.pendingReload
        -- A board reload is asked again here: a dialog may have held it while the
        -- board came back (#2869), and then nothing needs reloading.
        local boardReload = runtime.pendingBoardReload and runtime:boardNeedsReload()
        runtime.pendingReload, runtime.pendingBoardReload = false, false
        if profileReload then
          runtime:log("wakeup: running deferred profile-change reload")
          runtime:loadData()
        elseif boardReload then
          runtime:log("wakeup: running deferred flight-controller reload")
          runtime:loadData()
        end
      end
      if runtime.pendingSaveConfirm then
        runtime.pendingSaveConfirm = false
        if runtime:canSave() then
          runtime:confirmSave(runtime.headerHandle.focusSave)
        end
      end
      if runtime.pendingLoadError and not runtime.activeDialog then
        runtime.pendingLoadError = false
        runtime:showLoadError(runtime.headerHandle and runtime.headerHandle.focusReload)
      end
      if runtime.pendingSaveError and not runtime.activeDialog then
        local running = runtime.pendingSaveRunning
        runtime.pendingSaveError, runtime.pendingSaveRunning = nil, nil
        runtime:showSaveError(runtime.headerHandle and runtime.headerHandle.focusSave, running)
      end
      if runtime.pendingSaveArmed and not runtime.activeDialog then
        runtime.pendingSaveArmed = false
        runtime:showSaveArmed(runtime.headerHandle and runtime.headerHandle.focusSave)
      end
      -- The header banner (#2303) closes itself on a clock, but a radio does
      -- not repaint when a timer elapses: update() reports the one transition
      -- so this tick can ask for the clearing frame. Silent while a banner is
      -- open and after it is gone.
      if runtime.headerHandle and runtime.headerHandle.updateBanner
          and runtime.headerHandle.updateBanner() then
        if lcd and lcd.invalidate then lcd.invalidate() end
      end
      if runtime.pendingOnLoaded then
        runtime.pendingOnLoaded = false
        if runtime.onLoaded then
          runtime.onLoaded()
        end
        if not runtime.dirty then
          runtime:captureCleanData()
        end
      end
      if runtime.onWakeup then
        runtime.onWakeup(runtime)
      end
    end)
  end

  -- Installed whenever the host offers it, not only for pages with their own
  -- onPaint: the header's non-blocking banner (#2303) is drawn from here, and a
  -- page with no onPaint would otherwise have no paint tick of its own.
  if opts.setPaintHandler then
    opts.setPaintHandler(function()
      local runtime = controlRef.runtime
      if not runtime or runtime.disposed then return end
      if runtime.headerHandle and runtime.headerHandle.paintBanner then
        runtime.headerHandle.paintBanner()
      end
      if runtime.onPaint then
        runtime.onPaint(runtime)
      end
    end)
  end

  if opts.setCleanupHandler then
    -- The setter returns the handler it replaces: the page that opened this one on the same
    -- options keeps its own teardown (#3030). On close that teardown runs after this runtime's
    -- dispose, and the slot is not refilled by the hand-back below.
    local parent
    parent = opts.setCleanupHandler(function()
      local runtime = controlRef.runtime
      if runtime then runtime.cleanupParent = nil end
      local disposeOk, disposeErr = true, nil
      if runtime then disposeOk, disposeErr = pcall(runtime.dispose, runtime) end
      -- The parent's teardown runs even when this dispose raised; the first error is re-raised.
      local parentOk, parentErr = true, nil
      if parent then parentOk, parentErr = pcall(parent) end
      if not disposeOk then error(disposeErr, 0) end
      if not parentOk then error(parentErr, 0) end
    end)
    self.cleanupParent = parent
  end
end

-- Call once, after all of the page's own fields have been built and
-- registered via registerField() -- kicks off the very first read.
--
-- Diagnostic checkpoint, paired with PageRuntime.new()'s "<logTag> open"
-- print: a live log showed plain menu/tile screens (header + buttons
-- only) leaking a small, steady ~11-14KB per cycle, while every page with
-- actual form.addNumberField()/form.addChoiceField() fields leaked
-- ~40-75KB -- pointing at field construction specifically, not general
-- page/header overhead (every screen, menus included, builds the same
-- header). This print, taken right after buildChrome() + every field is
-- registered but before the first MSP round-trip starts, isolates that:
-- compare it against this same visit's own "<logTag> open" to see the
-- pure chrome+field-construction cost, and against "<logTag> exit" to see
-- the cost of the MSP round-trip/dialog/idle-on-page time separately.
function PageRuntime:loadInitial()
  memstats.print(self.logTag .. " fields built")
  if self.initialData then
    self.loaded = true
    -- self.lastProfile, not a captured value: no read is in flight here, the
    -- page was handed a finished table, so the profile active now is the one it
    -- was built from. loadData() needs the capture precisely because there the
    -- two can differ.
    self.loadedProfile = self.lastProfile
    -- The board the data was read from, as the read was issued (#2869). Not
    -- self.mcuId: the data may have been read before another board answered.
    self.loadedMcuId = self.initialMcuId
    self.initialMcuId = nil
    for _, field in pairs(self.fields) do
      field:enable(true)
    end
    self:captureCleanData()
    self:setDirty(false)
    self:setBusy(false)
    self.pendingOnLoaded = self.onLoaded ~= nil
    self.initialData = nil
    return
  end
  self:loadData()
end

package.loaded["rfsuite.app.page_runtime"] = PageRuntime
return PageRuntime
