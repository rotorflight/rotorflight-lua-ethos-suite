# Heap budget check

`bin/heap_budget/verify_heap_budget.lua` runs as the CI job `heap-budget`. It measures how much Lua memory the suite keeps in each scene: the background task, the dashboard, the tool over the dashboard, the highest page, the menu after every page, and the tool after closing. It also checks that nothing is left behind: a second tour through all pages adds nothing, each page opened seven times in a row adds at most 1 kB over its last four visits, and ten open and close cycles add nothing.

## What the figures are

- They come from 64-bit Lua 5.4 on a PC, running the real `main.lua` against the stubs of `bin/perf/instruction_harness.lua`.
- They compare one commit with the next. They do not predict the memory of a radio.
- The Lua RAM that all Lua scripts of a radio share is 2048 kB. This value was read on an X18RS with Ethos 26.2.1 (see #2973).

## Reading a failure

A failing budget names the scene, the measured value and the budget, for example `FAIL dashboard  1270.0 of 1260 kB`. A failing "every page is opened or listed" check names the pages the tour did not open.

## Recalibrating a budget

1. From the repository root, run `lua5.4 bin/heap_budget/verify_heap_budget.lua`. Use the normal run, not `--report`. The `--report` mode prints values a few kB lower.
2. Take the measured value of the scene.
3. Set the budget to that value plus the margin agreed in the pull request. The margin is a decision of the maintainers and must be visible in the diff.
4. Run `lua5.4 bin/heap_budget/verify_heap_budget.lua --self-test`. It must end with "the planted leak was caught".
5. In the pull request body, say what grew and why.

Raising a budget is a decision. Where possible, put it in its own commit.

## Pages the tour does not open

A page is not opened when its guard refuses it, or when its `visibleWhen` hides it. Such a page must be listed in `EXPECTED_REFUSED` or `EXPECTED_HIDDEN` in the harness, each with a comment that gives the reason. Otherwise the check fails. This is what happens when a page drops out of the menu by accident.

## Not covered

- Losing the connection to the flight controller.
- Arming, and saving to the flight controller.
- The later steps of the setup wizard.
- Dashboard themes.
- The In-Flight and Post-Flight screens.
- Small amounts per visit: about 216 bytes per visit are caught, 288 bytes are not.
