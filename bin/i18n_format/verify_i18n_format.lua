-- Behaviour check for lib/i18n_format.lua (#3010): a Hebrew text with two or more placeholders
-- is stored with numbered placeholders ("%2$s" is the second argument). The helper fills
-- them in the order they are drawn; every other text goes to string.format unchanged.
--
-- Run it (from the repository root):
--     lua5.4 bin/i18n_format/verify_i18n_format.lua
--
-- What it drives: the real src/rfsuite/lib/i18n_format.lua, with the texts the resolver
-- produces for the Hebrew strings of the Setup Wizard, Blackbox and Flight Log pages.

local ROOT = "."
local fmt = assert(loadfile(ROOT .. "/src/rfsuite/lib/i18n_format.lua"))()

local failed = 0
local function check(label, got, want)
  if got == want then
    print(string.format("  ok    %s", label))
  else
    failed = failed + 1
    print(string.format("  FAIL  %s: got %q, want %q", label, tostring(got), want))
  end
end

-- English and other texts without numbering: string.format, as before.
check("plain text", fmt.format("Step %d of %d", 2, 4), "Step 2 of 4")
check("literal percent", fmt.format("%d%% of %d", 5, 10), "5% of 10")
check("float spec", fmt.format("R:%0.1f", 1.25), "R:1.2")

-- Hebrew texts as the resolver writes them: numbered, in drawn order.
check("step of total (progress_fmt)", fmt.format("%2$d ךותמ %1$d", 2, 4), "4 ךותמ 2")
check("servo role (servo_role_fmt)", fmt.format(")%2$s( %1$d וורס", 3, "Tail"), ")Tail( 3 וורס")
check("used of total (used_fmt)", fmt.format("%2$s / %1$s-ב ושמתשה", "1.2 MB", "8 MB"), "8 MB / 1.2 MB-ב ושמתשה")
check("token inside a Latin run (rate_custom)", fmt.format("]%2$d/1[ תישיא םאתומ %1$s", "Fast", 3), "]3/1[ תישיא םאתומ Fast")
check("label and value pairs (live_fmt)", fmt.format("%3$0.1f:Y %2$0.1f:P %1$0.1f:R יח", 1, 2, 3), "3.0:Y 2.0:P 1.0:R יח")
check("percent inside a numbered text", fmt.format("%%%2$d ךותמ %1$d", 7, 50), "%50 ךותמ 7")
check("literal percent with one token", fmt.format("50%% של %d", 3), "50% של 3")

if failed > 0 then
  print(string.format("FAILED: %d check(s)", failed))
  os.exit(1)
end
print("ALL CHECKS PASSED")
