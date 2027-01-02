# Heap budget check

`bin/heap_budget/verify_heap_budget.lua` runs as the CI job `heap-budget`. It measures how much Lua memory the suite keeps in each scene: the background task, the dashboard, the tool over the dashboard, the highest page, the menu after every page, the tool after closing, and the dashboard behind a flight. It also checks that nothing is left behind: a second tour through all pages adds at most 8 kB, each page opened seven times in a row adds at most 1 kB over its last four visits, and ten open and close cycles add at most 2 kB.

## What the figures are

- They come from 64-bit Lua 5.4 on a PC, running the real `main.lua` against the stubs of `bin/perf/instruction_harness.lua`.
- They compare one commit with the next. They do not predict the memory of a radio.
- The Lua RAM that all Lua scripts of a radio share is 2048 kB. This value was read on an X18RS with Ethos 26.2.1 (see #2973).
- Lua doubles its string table in one step, and a second tour can cross such a step without leaking anything. The limit of the second tour (8 kB) is set above the step measured here. The step depends on the number of strings in the program, so it can change with the code. If the second-tour check fails with growth that no page explains, look at the string table first.
- A scene budget can take such a step too. New names and constants anywhere in code that is loaded at boot push the number of distinct strings over a power of two, and the scene grows by about 32 kB at once, without a leak (about half of it on a radio's 32-bit Lua). In #2973 the scene "background task, connected" grew from 904.4 to 941.4 kB this way, although the background task did not change. To tell a step from real growth, add unused unique strings to the same file on the base commit, for example a table of 250 short strings: if the base commit takes the same step, the growth is the string table. #2986 is about making the checks independent of these steps.

## Reading a failure

A failing budget names the scene, the measured value and the budget, for example `FAIL dashboard  1270.0 of 1260 kB`. A failing "every page is opened or listed" check names the page files that the tour neither opened nor listed. A failing "every listed page matches the tour" check names list entries that the tour no longer matches.

## Recalibrating a budget

1. Use Lua 5.4.6, the `lua5.4` package the CI job installs. From the repository root, run `lua5.4 bin/heap_budget/verify_heap_budget.lua`. Use the normal run, not `--report`: `--report` skips the checks, and the checks create strings, so its values can differ from a normal run by several kB.
2. Take the measured value of the scene.
3. Set the budget to that value plus the margin agreed in the pull request. The margin is a decision of the maintainers and must be visible in the diff.
4. Run `lua5.4 bin/heap_budget/verify_heap_budget.lua --self-test`. It must end with "the planted leak was caught".
5. In the pull request body, say what grew and why.

Raising a budget is a decision. Where possible, put it in its own commit.

Take the figures with Lua 5.4.6 only. Lua 5.4.8 measures differently: a review run on Windows read the scenes 3 to 7 kB lower than the CI job, so a budget taken from it would be tighter than meant.

## Pages the tour does not open

A page is not opened when its guard refuses it, or when its `visibleWhen` hides it. A page file that no menu entry names is not reached by the tour either. Such a page must be listed in `EXPECTED_REFUSED`, `EXPECTED_HIDDEN` or `NOT_IN_MENU` in the harness, each with a comment that gives the reason; the setup wizard steps are listed by prefix. Otherwise the check fails, so a page that drops out of the menu by accident is reported. A list entry that the tour no longer matches fails the check as well, for example when a refused page opens again.

The Developer menu is opened by the tour: the harness turns developer mode on before it walks the menus.

## Not covered

- Losing the connection to the flight controller.
- Saving to the flight controller.
- A bytecode pass that runs to its end (#2977). The check has no folder to list, so the pass is let go of at once, without ever holding the paths of the sources. `bin/luac_release` covers the release.
- What the Tune Advisor capture loads behind a flight (`tasks/tune_history.lua`, its codec and the history store, #2976) is in the last scene only, "dashboard behind a flight". Writing the flight to the card is a stub there.
- The later steps of the setup wizard.
- Dashboard themes.
- The In-Flight and Post-Flight screens.
- Small growth per visit: the per-page check allows 1 kB over the last four visits, which is 256 bytes per visit. Growth above 256 bytes per visit is caught, growth of 256 bytes per visit or less is not.

## Layout sensitivity of the checks (#2986)

Measured on the PC with Lua 5.4.6 on commit `03d72847` (before #3020) by adding unused, unique string constants to `app/tool.lua`, with the rest of the code unchanged. Six layouts, from 0 to 60 extra strings:

| extra strings | background task, connected | second tour adds | ten opens and closes add |
| --- | --- | --- | --- |
| 0 | 906.0 kB | +5.5 kB | +0.0 kB |
| 10 | 906.0 kB | +5.5 kB | +0.0 kB |
| 20 | 938.0 kB | +5.5 kB | -1.5 kB |
| 30 | 938.0 kB | +5.5 kB | +0.0 kB |
| 40 | 938.0 kB | +5.5 kB | -1.5 kB |
| 60 | 938.0 kB | +5.5 kB | +0.0 kB |

- The absolute scene values step by 32 kB, once, between 10 and 20 extra strings. They stay flat from 20 to 60.
- The second-tour growth did not move with that step in these six layouts. It does depend on the harness itself: after the per-page window below was added, the same code on Windows Lua 5.4.6 read +7.0 kB, against +5.5 kB before. The second tour keeps its limit of 8 kB, but a change to the harness moves it.
- The background scene keeps its step. Its limit has to cover one step, as set in `verify_heap_budget.lua`.

### Lua 5.4.8 (#2986)

Built from the lua.org source on WSL (Debian, `make linux`). The interpreter sources match the GitHub tag `v5.4.8` byte for byte, except `luac.c`, which the GitHub archive does not carry and which the interpreter does not use.

- With the harness as it was, "no page leaves more behind on every visit" failed on `app/pages/setup_wizard.lua` with +1.3 kB against a limit of 1 kB, on both runs. The same layouts on 5.4.6 pass. The value does not depend on the number of strings.
- Measured on `setup_wizard` after visits 2, 6, 10 and 14 in one run: 1788.1, 1789.2, 1789.3, 1789.3 kB on 5.4.8 (the jump is the first few visits settling, then flat), against 1796.1 kB flat on 5.4.6. No growth that continues, so this is not a leak.
- The harness now looks at four more visits when a page grows in the first window (visits 3 to 7). A page that settles later passes; a page that keeps growing still fails. With it, 5.4.8 passes 18 of 18, and the self-test still catches the planted leak. Under 5.4.8 the second tour reads +0.3 kB and the background task 935.5 kB.
- Open: the comparison of all layouts under 5.4.8 beyond the single setup-wizard run above.
