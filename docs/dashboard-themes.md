# Dashboard Themes Developer Guide — Comprehensive Reference

This document provides a complete technical reference for creating, customizing, and extending dashboard themes in Rotorflight. It covers theme structure, lifecycle hooks, box definitions, object types and subtypes (from the `objects` library), common properties, positioning/sizing, styling, interactivity, and examples.

---

## 1. Directory & File Structure

Rotorflight dashboard themes and objects are organized under:

```
<SCRIPTS>/rfsuite/widgets/dashboard/
├── objects/           # Reusable widget implementations (dial, gauge, image, etc.)
│   ├── dial.lua
│   ├── dial/
│   │   ├── image.lua
│   │   └── rainbow.lua
│   ├── func.lua
│   ├── func/func.lua
│   ├── gauge.lua
│   ├── gauge/
│   │   ├── arc.lua
│   │   ├── bar.lua
│   │   ├── ring.lua
│   │   └── step.lua
│   ├── image.lua
│   ├── image/
│   │   ├── image.lua
│   │   └── model.lua
│   ├── navigation.lua
│   ├── navigation/ah.lua
│   ├── text.lua
│   ├── text/
│   │   ├── apiversion.lua
│   │   ├── armflags.lua
│   │   ├── blackbox.lua
│   │   ├── clock.lua
│   │   ├── craftname.lua
│   │   ├── governor.lua
│   │   ├── pidrates.lua
│   │   ├── session.lua
│   │   ├── stats.lua
│   │   ├── telemetry.lua
│   │   ├── text.lua
│   │   └── watts.lua
│   ├── time.lua
│   └── time/
│       ├── count.lua
│       ├── flight.lua
│       └── total.lua
└── themes/            # Installed themes
    ├── default/
    │   ├── icon.png
    │   ├── init.lua       # Theme metadata (name, state scripts, configure)
    │   ├── preflight.lua  # Preflight layout
    │   ├── inflight.lua   # In-flight layout
    │   └── postflight.lua # Post-flight layout
    ├── aerc/
    ├── rt-rc/
    ├── rfstatus/
    ├── timer/
    └── ...
```

**System vs User Themes**

* **System**: `SCRIPTS:/rfsuite/widgets/dashboard/themes/<themename>/`
* **User**:   `SCRIPTS:/rfsuite.user/dashboard/<themename>/`

User themes override system themes of the same name and are safe from package updates.

---

## 2. Theme Lifecycle Hooks

Each theme may implement the following Lua modules:

* **`init.lua`** (required): returns theme metadata (e.g., `name`, `preflight`, `inflight`, `postflight`, optional `configure`, and scheduling hints).
* **`preflight.lua`** (optional): returns a layout table for preflight.
* **`inflight.lua`** (optional): returns a layout table for inflight.
* **`postflight.lua`** (optional): returns a layout table for postflight.

The dashboard tracks five phases, and themes have three layouts. `armed` (armed on the ground, before
spool-up) draws the `preflight` layout; the armed bar is its warning. `offline` (the link is gone after a
flight) draws the `postflight` layout with the flight's summary and extremes frozen, until a connection
returns or the model changes. A theme therefore does not need files of its own for them.
* **`configure.lua`** (optional): exposes a configuration UI and saves preferences.

Example **`init.lua`**:

```lua
return {
  name = "Example Theme",
  preflight = "preflight.lua",
  inflight = "inflight.lua",
  postflight = "postflight.lua",
  configure = "configure.lua",
  standalone = false
}
```

While the model is armed, the dashboard draws a red bar across the top edge with an "Armed" label
hanging from it, over the theme (Settings > General > "Armed warning"). The label hangs from the
centre. A theme that keeps a value at the top centre moves it with `armed_badge = "left"` or
`"right"` in `init.lua`; the same key in a state file (`preflight.lua`, `inflight.lua`,
`postflight.lua`) overrides `init.lua` for that state. Any other value keeps the centre. A user
theme whose state file does not load is drawn as Default, and the label takes Default's side. The
setting is about the top of the theme's boxes: full screen, a theme with a header row draws that
row on top, its centre is the logo, and the label stays in the centre. Shipped themes that set
it: AERC, AERC Nitro and KSE5 use `"left"`, DanielRC and KSE4 `"right"`, Bastion `"right"` in its
`inflight.lua` only (its preflight centre is clear). Pick the side that is clear in both armed
layouts: armed on the ground draws `preflight`, flying draws `inflight`.

Example **`preflight.lua`**:

```lua
local function themeColor(constName, fallback)
  if type(lcd.themeColor) == "function" then
    local key = _G[constName]
    if type(key) == "number" then return lcd.themeColor(key) end
  end
  return fallback
end

return {
  layout = {
    selectcolor  = themeColor("THEME_FOCUS_COLOR", lcd.RGB(255,128,0)),
    selectborder = 3,
    defaultbg    = themeColor("THEME_PRIMARY_BGCOLOR", lcd.RGB(0,0,0)),
  },
  boxes = {
    { col = 1, row = 1, type = "text", subtype = "telemetry", source = "altitude", title = "ALT", unit = "m" },
    { x_pct = 0.5, y_pct = 0.1, w_pct = 0.4, h_pct = 0.2,
      type = "gauge", subtype = "bar", source = "smartfuel", gaugemin = 0, gaugemax = 100,
      title = "Fuel", unit = "%"
    },
  }
}
```

For custom rendering in theme examples, prefer `lcd.themeColor(...)` with a fallback like the helper above instead of branching directly on `lcd.darkMode()`. That keeps examples compatible with both newer themed radios and older dark/light-only radios.

---

## 3. Box Definition: Common Fields

Each entry in the `boxes` array is a table with the following core fields:

| Field                             | Type                   | Description                                                               |
| --------------------------------- | ---------------------- | ------------------------------------------------------------------------- |
| `type`                            | string                 | Object type (see Section 4).                                              |
| `subtype`                         | string                 | Variant of the object (defaults vary per type).                           |
| **Positioning**                   |                        | *One of:*                                                                 |
| ├ `x_pct`,`y_pct`,`w_pct`,`h_pct` | number (0–1 or 0–100)  | Percentage of dashboard area (responsive).                                |
| ├ `x`,`y`,`w`,`h`                 | integer                | Pixels from top-left (absolute).                                          |
| └ `col`,`row`,`colspan`,`rowspan` | integer                | Grid cell coordinates (classic).                                          |
| **Styling**                       |                        |                                                                           |
| `color`,`bgcolor`,`titlecolor`    | color                  | Value, background, and title colors (fallback to theme defaults).         |
| `font`,`titlefont`                | font                   | Fonts for value and title.                                                |
| `padding`,`titlepadding`          | number                 | Padding around content.                                                   |
| **Labeling**                      |                        |                                                                           |
| `title`                           | string                 | Label text (if omitted, some subtypes auto-generate).                     |
| `unit`                            | string                 | Unit text appended to values.                                             |
| **Data**                          |                        |                                                                           |
| `source`                          | string                 | Telemetry field name or other data key.                                   |
| `value`                           | any                    | Static value (overrides `source`).                                        |
| `transform`                       | string/function/number | Built-in math transform or custom function for value adjustments.         |
| `novalue`                         | string                 | Text to display when data is missing (default "-").                       |
| **Interactivity**                 |                        |                                                                           |
| `onpress`                         | function               | Callback `(widget, box, x, y, cat, val)` when the box is pressed/focused. |

> **Priority:** Percent-based > Pixel-based > Grid-based. Whichever mode is detected first is used.

---

## 4. Object Types & Subtypes

The `type` field selects an object wrapper under `objects/`. Use `subtype` to choose specific implementations.

### 4.1 Text (`type = "text")`

Outputs static or telemetry-based text. Subtypes located in `objects/text/`:

| `subtype`    | Description                            | Default source    |
| ------------ | -------------------------------------- | ----------------- |
| `text`       | Static text string defined in `value`. | –                 |
| `telemetry`  | Telemetry value (`source` required).   | –                 |
| `apiversion` | Shows Rotorflight API version (auto).  | –                 |
| `craftname`  | Shows current model name (auto).       | –                 |
| `escstatus`  | Speed controller health in words, coloured by level (auto). A protocol that sends no status word (BLHeli32, Hobbywing V4, Castle; BLHeli_S and AM32 likewise, though the firmware sends their signatures only while programming) shows its name instead of NO STATUS. | – |
| `blackbox`   | Used/total Blackbox storage (auto).    | –                 |
| `governor`   | Governor state (auto).                 | –                 |
| `armflags`   | Armed status flags (auto).             | –                 |
| `session`    | Any session key (`source` required).   | e.g., `"rx_rssi"` |
| `stats`      | Session summary stats (auto).          | –                 |
| `clock`      | Clock display (auto).                  | –                 |
| `pidrates`   | PID/Rates profile display (auto).      | –                 |
| `watts`      | Voltage/Current => Power (auto).       | –                 |

The min, max and average values these objects show are recorded by the background task while the
model is in flight, once per tick, whether a dashboard is on screen or not (`lib/flight_stats.lua`).
Drawing a dashboard does not add samples.

The minimum headspeed and the minimum current are taken only while the rotor is under power, so
the spool-up and the spool-down do not set them: with the flight controller's governor state, after
2 s in ACTIVE or BYPASS; without it, after the head has turned at 100 rpm or more and been driven
(throttle at 25 % or more, or current at 1.5 A or more) for 3.5 s. Either way a reading counts 2 s
after it was taken, and only if the rotor is still under power then. So a throttle cut that the
governor state reports within 2 s of the cut does not set the minimum; a report that comes later can.
Until then these two minima read `--`. The maxima and all other values cover the whole flight.

**Common Parameters:**

* `value` (for `text` subtype)
* `source`: Telemetry field name (e.g., `"volt"`, `"current"`, `"rpm"`, `"smartfuel"`, `"watts"`, `"esc_load"`). For `"esc_load"`, it displays the current as a percentage of the speed controller's own limit (reads `--` until a limit is configured).
* `decimals`, `unit`, `font`, `textcolor`, `title`, `titlefont`, `titlecolor`, `align`, `padding`, `novalue`, `transform`.

**Example:**

```lua
{ type = "text", subtype = "telemetry", source = "volt", title = "VOLTAGE", unit = "V" }
{ type = "text", subtype = "telemetry", source = "esc_load", title = "ESC LOAD", unit = "%" }
```

### 4.2 Gauge (`type = "gauge")`

Bar, ring, and arc gauges under `objects/gauge/`:

| `subtype` | Widget     | Key Parameters                                                                         |
| --------- | ---------- | -------------------------------------------------------------------------------------- |
| `bar`     | Bar gauge  | `gaugemin`, `gaugemax`, `gaugeorientation`, `thresholds`, `battery`, `batterysegments` |
| `ring`    | Ring gauge | Circular ring with fill `%`                                                            |
| `arc`     | Arc gauge  | `startAngle`, `sweep`, `arcThickness`, `arcColor`, `arcBgColor`, `thresholds`          |

A `bar` whose `source` drops out **before the flight** shows the loading dots (`.`, `..`, `...`), not its last value: on the bench a bar frozen at 85% is a wrong number, and the pilot has to see that the source is gone (#2534).

Once a flight is under way the last reading is **held**, in flight as well as in postflight. A momentary telemetry gap -- one missed appId, one dropped frame behind an obstacle -- must not blank a gauge the pilot is flying on, and must not discard the reading it had. A disconnect after take-off counts as offline (`lib/flight_stats.lua`), so the reading is held while the link is away. When the link returns, the phase starts over at preflight.

**Shared Gauge Parameters:**

* `source` / `value`, `unit`, `transform`, `decimals`, `font`.
* `bgcolor`, `fillcolor`, `gaugecolor`, `gaugebgcolor`.
* `title`, `titlepos`, `titlealign`, `titlecolor`, `padding`.
* `thresholds`: array of `{ value, fillcolor, textcolor }`. A text `value` must equal the displayed
  text exactly. A governor box displays its state untranslated in every language (`OFF`, `IDLE`,
  `SPOOLUP`, `RECOVERY`, `ACTIVE`, `THR OFF`, `LOST HS`, `AUTOROT`, `BAILOUT`, `DISABLED`,
  `DISARMED`, `PASSTHRU`), so write its thresholds as those names, not as
  `@i18n(widgets.governor.*)@` markers, which are translated (issue #2842). An armflags box displays
  the translated `@i18n(widgets.governor.ARMED)@` / `DISARMED`, so its thresholds keep the markers.

**Simple Shortcuts:**

* `type = "fuelgauge"` ⇒ preconfigured fuel bar.
* `type = "voltagegauge"` ⇒ preconfigured voltage bar.
* `type = "arcgauge"` ⇒ alias for `{ type = "gauge", subtype = "arc" }`.

**Example:**

```lua
{ type = "gauge", subtype = "arc", source = "volt",
  gaugemin = 9, gaugemax = 12.6,
  arcThickness = 14, startAngle = 225, sweep = 270,
  title = "VOLTAGE", unit = "V", titlepos = "bottom" }
```

### 4.3 Image (`type = "image")`

Displays images or model icons (`objects/image/`):

| `subtype` | Description                       | Key Params                                                     |
| --------- | --------------------------------- | -------------------------------------------------------------- |
| `image`   | Custom image from `value`/`path`. | `value` (path), `aspect`, `align`, `imagewidth`, `imageheight` |
| `model`   | Shows current model’s icon.       | `imagewidth`, `imageheight`                                    |

**Example:**

```lua
{ type = "image", subtype = "image", value = "icons/altitude.png", x=10, y=10, w=32, h=32 }
```

### 4.4 Dial (`type = "dial")`

Analog dial widgets (`objects/dial/`):

| `subtype` | Description                    | Key Params                                                                  |
| --------- | ------------------------------ | --------------------------------------------------------------------------- |
| `image`   | Dial with custom image assets. | `dial`, `min`, `max`, `needlecolor`, `needlestartangle`, `needlesweepangle` |
| `rainbow` | Color-gradient dial.           | `min`, `max`, `rainbow` color stops, etc.                                   |

**Example:**

```lua
{ type = "dial", subtype = "image", source = "rpm", dial = "assets/dial1",
  min = 0, max = 8000, needlecolor = "red" }
```

### 4.5 Time (`type = "time")`

Displays flight timer or clock (`objects/time/`):

| `subtype` | Description                       | Key Params                          |
| --------- | --------------------------------- | ----------------------------------- |
| `flight`  | Elapsed flight time (mm\:ss).      | `font`, `title`                     |
| `count`   | Flight count (from model prefs).  | `font`, `title`                     |
| `total`   | Total flight time.                | `font`, `title`                     |

**Example:**

```lua
{ type = "time", subtype = "flight", x_pct=0.8, y_pct=0.05,
  title = "TIMER" }
```

### 4.6 Navigation (`type = "navigation")`

Navigation-style widgets under `objects/navigation/`:

| `subtype` | Description                 |
| --------- | --------------------------- |
| `ah`      | Attitude horizon display.   |

### 4.7 Function (`type = "func")`

Custom drawing logic (`objects/func/func.lua`):

* **`box.wakeup(box, telemetry)`**: return a cache table.
* **`box.paint(x, y, w, h, box, cache, telemetry)`**: full custom rendering.

**Example:**

```lua
{ type = "func", paint = function(x,y,w,h,box,cache,t)
    lcd.drawText(x,y, string.format("%.1fV", t["volt"]))
end }
```

---

## 5. Interactivity & Navigation

* **Selectable Boxes:** any box with `onpress` becomes focusable.
* **Navigation Controls:**

  * Rotary/keyboard: left/right to move focus; Enter to activate.
  * Touch: tap to focus and activate.
* **Custom Highlight:** in `layout`:

  ```lua
  layout.selectcolor  = lcd.RGB(0,200,255)
  layout.selectborder = 2
  ```

* **State event handler:** a state layout may carry `event = function(widget, category, value, x, y)`.
  The dashboard hands it every touch after its own controls (toolbar, battery picker, info panel) and
  before the swipe gestures; return `true` to consume the touch, anything else lets the dashboard go on
  with it. While the toolbar or the info panel is open the touch stays with the dashboard, and an error
  raised by the handler is printed to the log and treated as not consumed. A theme without the field is
  unaffected. NovaFly RC uses it to move between its three screens and for its colour long press.

---

## 6. Tips & Best Practices

* **Responsive Layout:** prefer percent-based (`*_pct`) for cross-resolution.
* **Performance:** minimize heavy custom `func` paint logic. Ethos stops any Lua callback that runs 20000 instructions ("Max instructions count reached"); the dashboard then finishes the frame on the next tick, so the pilot sees a stalled or partial frame. A full paint costs roughly 2.5k fixed plus ~300 per box (more on the first paint after a connect, when every box is being set up), so a page past about 35 boxes runs close to the limit -- `kevd`'s postflight page, with 36, is the densest shipped. Check a new or changed theme with `lua5.4 bin/perf/measure_dashboard_instructions.lua <theme> <state>` (add a tick number to see where the instructions go); `bin/perf/verify_instruction_budget.lua` runs every theme in CI and fails any callback at or over the limit.
* **Modularity:** reuse objects in `objects/`; contribute new subtypes by adding `.lua` in the appropriate folder.
* **Defaults:** omit fields to pick theme or object defaults.

---

*This guide reflects the latest objects library (2024–2025) and should serve as the definitive reference for dashboard theme development.*

## Bastion

Bastion is a graphite and cyan dashboard theme designed for the X20 Pro
(800×480). It requires at least 784×294 pixels and is hidden in both theme
pickers on smaller screens, including 480×320 and 472×191 radios.

Select it under *System → Settings → Dashboard → Themes*, and configure its
instrument limits under *System → Settings → Dashboard → Settings*. The saved
selection is `system/bastion`; instrument thresholds use the `dashboard.bastion`
section of `SCRIPTS:/rfsuite.user/settings.ini`.

See the [complete theme guide](dashboard/bastion.md) and its three phase previews.

## NovaFly RC

NovaFly RC is the NovaFly cockpit as a dashboard theme for 480 × 320,
640 × 360 and 800 × 480 radios: three screens side by side - preflight,
cockpit and the active bank - moved with a sideways swipe, in nine colours,
dark or light. The theme only reads; it writes nothing to the flight
controller.

Select it under *System → Settings → Dashboard → Themes*, and choose the
colour and the mode under *System → Settings → Dashboard → Settings*. The
saved selection is `system/novafly`; colour and mode are kept in the
`dashboard.novafly` section of `SCRIPTS:/rfsuite.user/settings.ini`.

See the [screen captures](dashboard-themes/README.md#novafly-rc).
