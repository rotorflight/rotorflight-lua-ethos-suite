---
title: Themes
sidebar_label: Themes
sidebar_position: 10
---

# Themes

Choose the dashboard appearance globally or override each flight phase for a
connected controller under **System → Settings → Dashboard → Themes**.

Global choices work offline while the Suite background task runs. Model
overrides require a connected controller with a known MCU ID. **Use same
theme** copies the preflight choice to inflight and postflight; otherwise each
phase can be selected separately. **Disabled** on a model field uses the
corresponding global selection.

## User themes

You can add your own themes as well as the shipped ones. Put each theme in a
folder of its own under `SCRIPTS:/rfsuite.user/dashboard/`, for example
`SCRIPTS:/rfsuite.user/dashboard/mytheme/init.lua`, with no `themes` folder in
between. A suite update does not touch this folder, so your themes are kept.

- A folder counts as a theme when it holds an `init.lua`. It is listed after
  the shipped themes, under its folder name, in every theme field on this page.
  The folder name can use letters, digits, `-`, `_` and `.`, but no spaces.
- The list is read again each time this page opens, so a theme you copy to the
  radio over USB shows up without a restart.
- A user theme is stored as `user/<folder>`. A shipped theme is stored as
  `system/<folder>`, so a copy named like a shipped theme is a separate choice.
- To start a new theme, copy a shipped theme's folder from
  `SCRIPTS:/rfsuite/widgets/dashboard/themes/` and rename it. A theme has an
  `init.lua` and one file for each flight phase (`preflight.lua`,
  `inflight.lua`, `postflight.lua`). It can also have a `configure.lua`, which
  gives it its own tile in [Dashboard Settings](settings.md), and an
  `icon.png` for that tile.
- If a user theme cannot be loaded, the dashboard shows **Default** in its
  place. That happens when its folder is gone, its `init.lua` or a phase file
  has an error, or a phase file is missing. The choice stays saved, so the
  theme comes back when you fix or restore the folder. This page shows a
  stored theme whose folder is gone as `<folder> (not installed)` (a folder name longer than five characters is cut to five and `...`) instead of
  **Default**, and saving the page keeps the stored choice until you pick
  another theme. The error is written to the Lua log as
  `[dashboard] user theme ... not loaded, using Default`.
- A theme can name the version of the
  [theme contract](../../../dashboard-theme-contract.md) it is written for. If
  that is newer than the installed Suite's, choosing the theme opens a message:
  "This theme is written for a newer RFSuite. Some of it may not work." The
  choice is kept. The dashboard shows the theme and says the same once, along
  its bottom edge, while the model is disarmed.
- `@i18n(...)@` tags are not translated in user themes. Write titles as the
  plain text you want shown.

## Bastion

This package registers **Bastion** as `system/bastion`. It supports 800 × 480
full-screen and 784 × 294 compact layouts, and is hidden below 784 × 294 in
both the theme picker and configuration grid. See the
[Bastion guide](../../../dashboard/bastion.md) and
[phase previews](../../../dashboard-themes/Bastion/README.md).

## KSE4 and KSE5

**KSE4** (`system/kse4`) and **KSE5** (`system/kse5`) follow the layouts of
Kyle Stacy's [KSE dashboards](https://github.com/kylestacy2/KSE-Dashboards).
They draw every tile in the Ethos theme's colours, so the radio's theme picks
the palette.

Each theme has its own preflight, inflight and postflight screen.

**KSE4** is a tile dashboard.

- **Preflight**: model image and flight count, a large headspeed tile beside
  the flight timer, and a strip with current, pack voltage, BEC voltage and ESC
  temperature. The bottom row has the governor and a battery or fuel bar.
- **Inflight**: large headspeed and timer tiles, a strip with current, cell
  voltage, ESC temperature and throttle, then the governor and the fuel bar.
- **Postflight**: flight time, consumed mAh and remaining fuel across the top,
  then the flight's peaks and lows: maximum headspeed, current, power,
  throttle and ESC temperature, and minimum cell voltage, BEC voltage and link.

**KSE5** is a ring dashboard.

- **Preflight**: four rings for battery or fuel, headspeed, current and ESC
  temperature. Below them are the model image, the flight count, and tiles for
  the governor, BEC voltage, cell voltage and consumed mAh.
- **Inflight**: a large battery or fuel ring, smaller headspeed and ESC
  temperature rings with the timer and governor below them, and a row with
  current, cell voltage, BEC voltage and throttle.
- **Postflight**: rings for the lowest fuel and the highest headspeed, current
  and ESC temperature, then flight time, consumed mAh, minimum cell and BEC
  voltage, maximum power and minimum link.

Set the full-scale headspeed, current and ESC temperature of the KSE5 rings in
[Dashboard Settings](settings.md). Postflight figures fill in once a flight has
been recorded.

See the [phase previews](../../../dashboard-themes/README.md#kse4).

## Save and reload

Save confirms and writes global choices to `SCRIPTS:/rfsuite.user/settings.ini`
and model overrides to `SCRIPTS:/rfsuite.user/models/<MCU ID>.ini`. These are
local radio files; no flight-controller EEPROM write is made. Reload discards
unsaved selection changes.

Use [Dashboard Settings](settings.md) for the theme's instrument thresholds.
A per-model appearance does not create separate per-model thresholds.

Install the complete matching Suite build containing this theme's registrations,
then restart scripts or the radio. This explicitly registered package does not
assume the automatic discovery available separately in `radio-all-themes`.

In KSE4 and KSE5, the Postflight Smart Fuel statistic uses the Fuel Remaining title for both Electric and Nitro models.
