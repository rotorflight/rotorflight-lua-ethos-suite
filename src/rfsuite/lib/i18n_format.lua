-- Formats a translated text with its arguments.
--
-- Most texts take their arguments in the order the text lists them, so they go straight to
-- string.format. A Hebrew text with two or more placeholders is stored in visual order
-- (resolve_i18n_tags.py, #3010): its placeholders are numbered by argument ("%2$s" is the second
-- argument) and appear in the order they are drawn. This function fills the numbered ones, and
-- every text without numbering goes to string.format.

local M = {}

function M.format(fmt, ...)
  if not string.find(fmt, "%%%d+%$") then
    return string.format(fmt, ...)
  end
  local args = {...}
  -- "%%" is a literal percent sign: protect it while the numbered placeholders are filled.
  local out = string.gsub(fmt, "%%%%", "\1")
  out = string.gsub(out, "%%(%d+)%$([%d%.]*[sdf])", function(n, spec)
    return string.format("%" .. spec, args[tonumber(n)])
  end)
  return (string.gsub(out, "\1", "%%"))
end

package.loaded["rfsuite.lib.i18n_format"] = M
return M
