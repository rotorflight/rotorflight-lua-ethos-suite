# The contract for dashboard themes

A dashboard theme of a pilot's own lies in `SCRIPTS:/rfsuite.user/dashboard/<folder>/`. Without a contract it reaches
into the suite's own files, and a change there can break it. A theme that declares the contract is handed one table,
`suite`, with everything it may rely on. This page is that promise. Boxes and layouts are described in
[dashboard-themes.md](dashboard-themes.md).

## Declaring it

`init.lua` names the version the theme is written for:

```lua
return {
  name = "My Theme",
  contract = 1,
  preflight = "ground.lua",
  inflight = "flight.lua",
  postflight = "ground.lua",
  configure = "configure.lua",
}
```

Every other file of the theme takes `suite` in its first line:

```lua
local suite = ...
local parts = suite.load("parts.lua")
```

`contract = 1` (or `["contract"] = 1`) stands in `init.lua` itself, not in a file it loads. `init.lua` is handed nothing. A theme without `contract` is loaded as before and is handed nothing either.

The number rises when a theme can rely on something more or on something else. A suite goes on serving every lower
number. Something that is to go is announced here a release before it does. `suite.contract` is the number of the
installed suite, so a theme can ask for it before it uses something newer.

A theme that declares a higher number than the suite has is run all the same, with the `suite` there is. What is newer is
`nil` in it. The pilot is told: *"This theme is written for a newer RFSuite. Some of it may not work."* That stands where the
theme is chosen, and once along the bottom of a dashboard that has shown it, or Default in its place, for ten seconds,
while the model is known to be disarmed. A dashboard too narrow for it says "Theme for a newer RFSuite". The log
names both numbers. See [When something goes wrong](#when-something-goes-wrong) for a theme that fails by it.

## What `suite` holds

| `suite.` | What it is |
| --- | --- |
| `contract` | The version of the contract this suite keeps. |
| `path` | The theme as the settings name it: `user/<folder>`, or `system/<folder>` for a theme shipped with the suite. |
| `dir` | The theme's folder, ending in `/`. |
| `load(file)` | What the file returned. It is run with the same `suite`, and what it returned is kept for all phases until the theme is loaded anew. A file that is missing or fails raises here and is not kept. A file that returns nothing is run at each call. |
| `run(file, ...)` | What the file returned, run anew and not kept. It is handed `suite` and whatever else is given. For a page that is let go when it closes. |
| `image(file)` | On the dashboard only. A picture from the theme's folder, or from a full path such as `suite.logo("dark")`. See [Pictures](#pictures). |
| `logo(scheme)` | The full path of the Rotorflight logo for a `"light"` or a `"dark"` ground. |
| `state` | What the helicopter and the radio are doing. See [State](#state). |
| `getSensor(name)` | A reading and its unit, for example `local volts, unit = suite.getSensor("voltage")`. `nil` while nothing was read and without a link. Temperatures come in the pilot's unit. `link` comes in dB or in percent, as the receiver sends it, so show its unit. |
| `getSensorStats(name)` | A table with `min`, `max` and `avg` of the last flight. It holds until the next one is in the air or another link is up. A link that is back within 30 seconds of a flight can still be the same flight, and keeps it. `nil` for a name it does not know, and for `esc_load` until that was taken. Each of the three is `nil` until it was taken: the lowest headspeed and current are taken only under power. Read the table at once and do not keep it. |
| `getLanding()` | A table with `voltage` and, where the count is known, `cells` as they were at the landing, or `nil`. |
| `getPreference(key)` | A setting of the theme, `nil` where the pilot has saved none. |
| `savePreference(key, value)` | In the `write` of `configure.lua` only. Let a key begin with a letter and have letters, digits and `_` only: others can be lost. |
| `themeColors()` | The colours of the suite's own boxes for the radio's theme, among them `textcolor`, `titlecolor`, `bgcolor`, `panelbg`, `fillcolor`, `fillwarncolor`, `fillcritcolor` and `fillbgcolor`. |
| `resolveThemeColor(key, color)` | `color` where it is a number, a table `{red, green, blue}` or the name of a colour, nothing where it is `"transparent"`, else the one of these named `key`. |
| `resolveFont(name, fallback)` | A font by its name, `"FONT_L"`. |
| `isFullScreen(w, h)` | `true` where a window of about this size is the whole screen, `false` where it is the part below the title bar, `nil` for any other size. |
| `drawArc(cx, cy, radius, thickness, startAngle, endAngle, color)` | An arc, in degrees, clockwise from the top. |
| `drawBoxBackground(x, y, w, h, color)` | A filled box, nothing without a colour. |
| `standardHeaderLayout()`, `standardHeaderBoxes()` | The header of the shipped themes, for `header_layout` and `header_boxes`. |

`getSensor` knows `voltage`, `cell_voltage`, `current`, `watts`, `consumption`, `fuel`, `rpm`, `tailspeed`,
`throttle_percent`, `esc_load`, `temp_esc`, `temp_mcu`, `bec_voltage`, `altitude`, `link`, `rssi`, `vfr`, `governor` (the
number of its state), `pid_profile`, `rate_profile` and `battery_profile`, where the flight controller or the receiver
sends them. `getSensorStats` knows the measured ones. The three profiles count from 1. On ExpressLRS `link` is the signal
strength and `rssi` the link quality in percent, or the signal strength too where the firmware is too old to send the quality.

Other parts of the suite can be reached from Lua, but they change without notice. A theme does not talk to the flight
controller: its settings belong to the suite's pages, which know when it may be written.

## State

`suite.state` is one table for the whole time. The dashboard brings it up to date before it calls the theme. On the
theme's settings page only `scheme`, `units` and `fuelLevels` say something.

| `suite.` | What it holds |
| --- | --- |
| `state.flightMode` | `"preflight"`, `"armed"` (armed, not flown yet), `"inflight"`, `"postflight"` or `"offline"` (landed, and the link is gone). |
| `state.rfConnected` | `true` while the flight controller is connected. |
| `state.armed`, `state.armedSeen` | Whether the model is armed, as last read. While `armedSeen` is `false` nothing was read on this connection, and `armed` being `false` says nothing. |
| `state.flightSeconds` | The flight timer. It adds up all flights since the link came up. |
| `state.lastFlightSeconds`, `state.totalFlightSeconds`, `state.flights` | What the flight timer showed at the last landing, all flights together, and their number. Behind a second flight on one pack the first of them is the time of both. |
| `state.craftName`, `state.mcuId` | The name and the id of the flight controller, `nil` until read. A theme that remembers something for a helicopter keeps it by `mcuId`. |
| `state.batteryCapacity`, `state.batteryCellCount` | The capacity of the active battery profile in mAh and the number of cells, `nil` until read. |
| `state.fuelLevels` | `low` and `critical`, in percent: at and below them a theme shows the battery yellow and red. 30 and 15. |
| `state.scheme` | `"dark"` or `"light"`, as the radio's theme is. |
| `state.units.temperature` | `"C"` or `"F"`, as set on *Settings* → *General*. |

**Without a link** the name, the id, the flight timer, the times and the number of flights stay as they were read last, so
behind a landing a theme can go on showing them. A flight whose link does not come back is in the flight timer, not yet in
`lastFlightSeconds` and `totalFlightSeconds`. As soon as a link is up they are what is read of that helicopter, `nil` and 0
until then. Only a link that is back within 30 seconds of a flight keeps them until the id is read again. A restart of the
radio forgets them. `rfConnected` says whether a helicopter is connected.

**A link lost in flight** is not a landing. `flightMode` stays `"inflight"` and `rfConnected` is `false`. That holds for every
model that was armed when the link went, also one that had not taken off, until its arm state is read again. The dashboard
draws the file for `postflight` then, or the one for `preflight` where the model had not taken off, so both files look for
this case:

```lua
if suite.state.flightMode == "inflight" and not suite.state.rfConnected then
  -- the link is lost and the model was armed when it went
end
```

There is one helicopter, so two dashboards read the same `suite.state`. They also share what a theme remembers in its
files, an open page for example. A theme forgets that when it is loaded anew: when the suite's tool is opened, a setting is saved, the radio's own
theme changes or a helicopter with another theme connects.

## Drawing

A theme can describe its screen with the suite's boxes, or draw it with a box of the type `func`:

```lua
return {
  boxes = {{
    type = "func", col = 1, row = 1,
    paint = function(x, y, w, h)
      lcd.color(suite.state.scheme == "dark" and lcd.RGB(16, 18, 22) or lcd.RGB(240, 243, 246))
      lcd.drawFilledRectangle(x, y, w, h)
    end,
  }},
}
```

Ethos stops a paint after 20000 instructions. From Ethos 26.2 on nothing behind that point runs, not even behind a
`pcall`. So load files before you draw and keep what is expensive to work out. A paint that gets no further
in three tries in a row is given up, and the Default theme takes its place in all phases until the
theme is loaded anew. A paint that is stopped in the toolbar, the info panel or the battery choice over the theme
does not count: it is tried again until that is closed.

While the model is armed, the suite draws a red line along the top edge and hangs its "Armed" label from it, over the theme,
unless the pilot has switched that off. The label is in the middle. `armed_badge = "left"` or `"right"` in `init.lua` or in
the file of a phase moves it, so that it does not cover a logo or a value there. Under a header row it stays in the middle.

Read the values in `paint`. A box's `wakeup` is not called behind every change, so what it noted can be old, behind a lost
link for example. Use it to measure and to load files.

The dashboard is painted when a value has changed. A theme that moves by itself calls `lcd.invalidate()` in its paint.

## Pictures

Ask for a picture each time you draw it, and do not keep it yourself. `suite.image(file)` loads it the first time and
keeps it for you, as long as there is room. It returns `nil` where the file is missing, is larger than 250 KiB or finds no room:

```lua
paint = function(x, y, w, h)
  local background = suite.image("background.png")
  if background then lcd.drawBitmap(x, y, background, w, h) end
end
```

A picture takes two bytes for each pixel, whatever the size of its file, and all scripts of the radio share 2.5 MB. That
is three pictures of 800x480. If a picture finds no room, every picture that no dashboard on the screen asked for in its
last paint is given back, whatever theme it is of, and the dashboards are painted again. If there is no room then either, the picture is tried again
by the first paint five seconds later.

## Taps and swipes

A layout can have two functions beside its boxes:

```lua
return {
  boxes = boxes,
  tap = function(x, y, w, h) detail = not detail end,
  swipe = function(direction) page = direction == "left" and 2 or 1 end,
}
```

`tap` is handed the place where the finger came down, in the window, and the width and height of the window.
`swipe` is handed `"left"` or `"right"` as soon as the finger has moved 50 pixels to that side, and further than up or down. Both are called just after the touch, in the dashboard's `wakeup`, so
`suite.load` may be used in them. The dashboard is painted again behind them. A touch is dropped when another layout is on
the screen by then.

- A tap or a swipe does not make the suite ask `boxes` or `layout` again where they are functions. Draw a page that a tap
  turns in a box of the type `func`.
- `touch = "fullscreen"` in the layout: the theme takes taps and sideways swipes in full screen alone, where
  `suite.isFullScreen(w, h)` answers `true`. In any other window they stay with Ethos, as if the layout had neither
  function: a tap opens Ethos' menu, a sideways swipe changes the screens.
- Swipes up and down belong to the suite, and so does a touch that begins as one. A theme does not see them, and nothing while the toolbar, the info panel or the
  battery choice is open.
- Over a layout with `swipe`, a sideways swipe no longer changes the screens of Ethos. The PAGE key does.
- Over a layout with `tap`, a tap no longer opens Ethos' menu for the widget. The radio's keys still do.

## Settings

The file is always called `configure.lua`. It returns `configure`, which adds its fields to the page, and `write`, which
is called when the pilot saves:

```lua
local suite = ...
local headspeed

return {
  configure = function()
    headspeed = tonumber(suite.getPreference("headspeed")) or 2000
    form.addNumberField(form.addLine("Headspeed"), nil, 500, 4000,
      function() return headspeed end, function(value) headspeed = value end)
  end,
  write = function() suite.savePreference("headspeed", headspeed) end,
}
```

The page is *Settings* → *Dashboard* → *Settings*. The dashboard loads the theme anew when they are saved.

## When something goes wrong

- In a theme of the pilot's own, a file for a phase that is missing or fails while it loads: the Default theme is drawn in that phase until the theme is
  loaded anew. If `init.lua` fails, in all of them.
- `boxes`, `layout` or another part of a layout that is a function and fails: the Default theme is drawn in that phase, as above.
- An error in a box, in `tap` or in `swipe` ends that call alone. In a theme for a higher number than the suite has, an
  error in a box that fills half of the window or more gives the phase to the Default theme, because next to nothing would be
  left on the screen.
- A `configure.lua` that fails while it loads does not open, and the pilot is told. If its `configure` fails, the page ends
  there and cannot be saved. If its `write` fails, nothing is saved, what it had set is taken back, and the pilot is told.

The reason is printed to the log of Ethos.
