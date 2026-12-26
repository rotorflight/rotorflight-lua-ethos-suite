-- FRAME of the theme: the cockpit lines as code on the one background. Sizes from the 480 x 320 layout: head band with
-- notch, three fields, foot row, corners, gauge arc, ticks. A line is three points of mid tone with one point of bright
-- core and one point of glow on each side; at 800 x 480 two points of core, four of mid tone, six of glow (sizes). Everything goes through
-- M = {X, Y, sx, sy} (window) and F = {mid, core, glow, fade} (colours, cockpit.lua lineColors). The gauge carries the pointer;
-- the cockpit lines fade towards the edge on the pages, the pages' lines into the cockpit (spikes): three pictures that belong together.
local R = {}
local floor, sin, cos, rad, min = math.floor, math.sin, math.cos, math.rad, math.min

R.GREEN, R.YELLOW, R.RED = lcd.RGB(12, 228, 16), lcd.RGB(245, 224, 26), lcd.RGB(240, 35, 12)
R.GRAY, R.NEEDLE = lcd.RGB(134, 138, 145), lcd.RGB(255, 80, 80)
local MODES = {{R.GREEN, R.YELLOW, R.RED, R.GRAY, R.NEEDLE},   -- arc, zones, ticks and pointer per mode: dark as measured from the pictures; light darker so yellow and green stand on white
               {lcd.RGB(20, 170, 40), lcd.RGB(214, 170, 0), lcd.RGB(215, 30, 20), lcd.RGB(150, 154, 160), lcd.RGB(215, 30, 20)}}
function R.mode(light)                   -- cockpit.lua calls it before every background (BG.paint): the colours of the mode before any line is drawn
    light = light == true
    if R.light == light then return end
    R.light = light
    local m = MODES[light and 2 or 1]
    R.GREEN, R.YELLOW, R.RED, R.GRAY, R.NEEDLE = m[1], m[2], m[3], m[4], m[5]
end
R.BIG = {r = 101, from = -104.4, to = 104.4, ticks = {-104.4, 104.4, 49, 7, 4}, needle = {60, 88}}   -- the two gauges: arc (from, to; 0 = top, clockwise), ticks (from, to, count, long, short); green up to 78 %, yellow up to 90 %, then red
R.SMALL = {r = 47, from = -135, to = 100, ticks = {-135, 100, 29, 5, 3}, bar = 4}          -- the banks page
R.STEPS = 12                            -- most steps in which a line fades out (colours: cockpit.lua lineColors, F.fade - the same number there); a short fade takes fewer (R.stepsFor), the instruction limit pays per step (pruef wechsel_800)
R.FADE_LEFT = {{5, 394}, {55, 200}, {250, 225}, {255, 215}, {314, 120}}   -- per line of a page: the row and how far it reaches into the picture from the cockpit (furthest at the top, short at the bottom); on the left the line ends at 55 before the photo (x 0-259)
R.FADE_RIGHT = {{5, 394}, {55, 330}, {250, 225}, {255, 215}, {314, 120}}
R.FADE_SOFT = 120                    -- length of the fade at the end of a line (for short lines 80 % of the line, R.soft)
R.SPIKES = {left = {{66, 105}, {240, 60}, {262, 45}, {310, 24}}, right = {{66, 105}, {124, 60}, {136, 45}, {240, 24}}}   -- the lines of the pages that end at the edge of their page and run on in the cockpit: from the left the battery box (66, 240) and the foot chip (262, 310) of the preflight page, from the right the chips of the banks page (66, 124, 136, 240); per row, how far the line reaches into the cockpit from the edge of the screen - full at the edge, then fading, the top one the longest, left and right alike; the lines come into the middle picture from outside and fade there
function R.refresh(M)                     -- the line sizes for window M, computed once per paint (page.lua S.background, cockpit.lua paintBackground) and hung on M (M.q; no memo with M as key - otherwise Lua memory stays behind per page): 480 x 320: core 1, mid tone 3, glow 5 at the place of M; from 700 points wide (800 x 480): core 2, mid tone 4, glow 6, the place as the first column and row of the core - column x0 + (x*w+160)/480, row y0 + (y*h+80)/320 rounded down, x0/y0 the place of the window
    local w, h, x0, y0 = M.sx(480), M.sy(320), M.X(0), M.Y(0)
    local q = M.q
    if q and q.w == w and q.h == h and q.x0 == x0 and q.y0 == y0 then return q end
    if w < 600 then
        q = {w = w, h = h, x0 = x0, y0 = y0, k = 1, suffix = "", x = M.X, y = M.Y}
    elseif w < 700 then   -- 640 x 360 (X14): core 1 like 480 x 320, the place as column and row of the core like 800 x 480, pictures with the suffix _640
        q = {w = w, h = h, x0 = x0, y0 = y0, k = 1, suffix = "_640",
             x = function(v) return x0 + floor((v * w + 160) / 480) end,
             y = function(v) return y0 + floor((v * h + 80) / 320) end}
    else
        q = {w = w, h = h, x0 = x0, y0 = y0, k = 2, suffix = "_800",
             x = function(v) return x0 + floor((v * w + 160) / 480) end,
             y = function(v) return y0 + floor((v * h + 80) / 320) end}
    end
    q.fades, q.lines = {}, {}   -- the fade and line geometry per place (R.fading, R.horizontal, R.vertical, R.corner, R.slant), computed once per window: the paint only draws (instruction limit, pruef wechsel_800 and SCHRITTE_GRENZE)
    M.q = q
    return q
end

function R.stepsFor(len)               -- how many steps a fade of this length takes: bands of about 10 points, at least 3, at most R.STEPS
    local n = floor(len / 10 + 0.5)
    if n < 3 then return 3 end
    if n > R.STEPS then return R.STEPS end
    return n
end

local function sizes(M)                  -- the sizes from M, without computing (every draw call goes through here: instructions per paint, otherwise 'Max instructions count reached' at 800 x 480)
    return M.q or R.refresh(M)
end

function R.suffix(M) return sizes(M).suffix end   -- the suffix of the picture files (background, logo) of this screen size: "", "_640" or "_800"

function R.horizontal(M, F, y, x0, x1)    -- core in row y, mid tone one row above and below, outside one row of glow each (at 800 x 480 the core two rows)
    local q = sizes(M)
    local s = q.lines[y * 4000000 + x0 * 2000 + x1 * 2]
    if not s then
        local X = q.x(x0)
        s = {X, q.y(y), q.x(x1) - X}
        q.lines[y * 4000000 + x0 * 2000 + x1 * 2] = s
    end
    if R.warming then return end
    local X, Y, w, k = s[1], s[2], s[3], q.k
    lcd.color(F.glow)
    lcd.drawFilledRectangle(X, Y - 2, w, k + 4)
    lcd.color(F.mid)
    lcd.drawFilledRectangle(X, Y - 1, w, k + 2)
    lcd.color(F.core)
    lcd.drawFilledRectangle(X, Y, w, k)
end

function R.vertical(M, F, x, y0, y1)
    local q = sizes(M)
    local s = q.lines[x * 4000000 + y0 * 2000 + y1 * 2 + 1]
    if not s then
        local Y = q.y(y0)
        s = {q.x(x), Y, q.y(y1) - Y}
        q.lines[x * 4000000 + y0 * 2000 + y1 * 2 + 1] = s
    end
    if R.warming then return end
    local X, Y, h, k = s[1], s[2], s[3], q.k
    lcd.color(F.glow)
    lcd.drawFilledRectangle(X - 2, Y, k + 4, h)
    lcd.color(F.mid)
    lcd.drawFilledRectangle(X - 1, Y, k + 2, h)
    lcd.color(F.core)
    lcd.drawFilledRectangle(X, Y, k, h)
end

function R.slant(M, F, x0, y0, x1, y1)
    local q = sizes(M)
    local key = "s" .. x0 .. "|" .. y0 .. "|" .. x1 .. "|" .. y1
    local s = q.lines[key]
    if not s then
        s = {M.X(x0), M.X(x1), {}, {}}
        for d = -2, 2 do
            s[3][d + 3], s[4][d + 3] = M.Y(y0 + d), M.Y(y1 + d)
        end
        q.lines[key] = s
    end
    if R.warming then return end
    local line, X0, X1, ya, yb = lcd.drawLine, s[1], s[2], s[3], s[4]
    lcd.color(F.glow)
    for d = 1, 5 do line(X0, ya[d], X1, yb[d]) end
    lcd.color(F.mid)
    for d = 2, 4 do line(X0, ya[d], X1, yb[d]) end
    lcd.color(F.core)
    line(X0, ya[3], X1, yb[3])
end

function R.corner(M, F, cx, cy, r, a0, a1)   -- a round r 4 corner around (cx, cy) as ring sectors per layer, in two halves: each half takes the radius of the arm it joins (columns translate wider than rows at 640 and 800, one circle cannot meet both arms - the step between the halves lies mid-arc, the joins are exact); centre and radii in the mapping of the lines (q.x, q.y)
    local q = sizes(M)
    local s = q.lines[-(cx * 4000000 + cy * 2000 + r)]
    if not s then
        local X, Y, k = q.x(cx), q.y(cy), q.k
        local dx = (a0 == 270 or a0 == 180) and (X - q.x(cx - r)) or (q.x(cx + r) - X)   -- the vertical arm this corner joins: on the left for tl and bl, on the right for tr and br
        local dy = (a0 == 270 or a0 == 0) and (Y - q.y(cy - r)) or (q.y(cy + r) - Y)     -- the horizontal arm: above for tl and tr, below for bl and br
        local a = (a0 == 0 or a0 == 180) and dy or dx   -- the half at a0 starts on the horizontal arm for 0 and 180, on the vertical for 90 and 270
        local b = (a == dy) and dx or dy
        s = {X, Y, (a0 + a1) / 2, a - 2, a + k + 1, a - 1, a + k, a, a + k - 1,   -- per half and layer the two radii; core a..a+k-1 like the line's core
             b - 2, b + k + 1, b - 1, b + k, b, b + k - 1}
        q.lines[-(cx * 4000000 + cy * 2000 + r)] = s
    end
    if R.warming then return end
    local sector = lcd.drawAnnulusSector
    local X, Y, m = s[1], s[2], s[3]
    lcd.color(F.glow)
    sector(X, Y, s[4], s[5], a0, m)
    sector(X, Y, s[10], s[11], m, a1)
    lcd.color(F.mid)
    sector(X, Y, s[6], s[7], a0, m)
    sector(X, Y, s[12], s[13], m, a1)
    lcd.color(F.core)
    sector(X, Y, s[8], s[9], a0, m)
    sector(X, Y, s[14], s[15], m, a1)
end

function R.rect(M, F, x, y, w, h)    -- a thin frame in the core (tank, battery)
    if R.warming then return end
    lcd.color(F.core)
    lcd.drawRectangle(M.X(x), M.Y(y), M.sx(w), M.sy(h))
end

function R.soft(far) return min(R.FADE_SOFT, floor(far * 0.8)) end   -- how long a line of the pages fades that reaches far into the picture

function R.fading(M, F, y, x0, x1, toLeft)   -- the line fades between x0 and x1: full at x1 (toLeft) or x0, nothing at the other end; steps of full rectangles on F.fade (cockpit.lua lineColors mixes them towards the background colour of the design); the geometry once per window (q.fades), the paint only draws
    local q = sizes(M)
    local key = y * 4000000 + x0 * 2000 + x1 * 2 + (toLeft and 1 or 0)
    local t = q.fades[key]
    if not t then
        local X0, X1 = q.x(x0), q.x(x1)
        local n = R.stepsFor(x1 - x0)
        local width = (X1 - X0) / n
        t = {n = n, Y = q.y(y), b = floor(width) + 1, xs = {}, cs = {}}
        for i = 0, n - 1 do
            local j = floor((i + 0.5) * R.STEPS / n) + 1   -- which of the R.STEPS colours this step takes: n = R.STEPS gives 1 to 12 as before
            t.xs[i + 1] = floor(X0 + i * width + 0.5)
            t.cs[i + 1] = toLeft and j or (R.STEPS + 1 - j)
        end
        q.fades[key] = t
    end
    local ff = F.fade
    if t.ff ~= ff then   -- the colours of this fade resolved once per colour set (a colour or mode change brings a new F.fade)
        local cv, cs = {}, t.cs
        for i = 1, t.n do
            local step, j = ff[cs[i]], i + i + i
            cv[j - 2], cv[j - 1], cv[j] = step[3], step[1], step[2]
        end
        t.ff, t.cv = ff, cv
    end
    if R.warming then return end
    local color, rect = lcd.color, lcd.drawFilledRectangle
    local xs, cv, b, k = t.xs, t.cv, t.b, q.k
    local Y2, Y1, Y0, K4, K2 = t.Y - 2, t.Y - 1, t.Y, k + 4, k + 2
    for i = 1, t.n do
        local x, j = xs[i], i + i + i
        color(cv[j - 2])
        rect(x, Y2, b, K4)
        color(cv[j - 1])
        rect(x, Y1, b, K2)
        color(cv[j])
        rect(x, Y0, b, k)
    end
end

function R.page(M, F, left)         -- the five lines of a page: from the cockpit into the picture, then fading
    for _, l in ipairs(left and R.FADE_LEFT or R.FADE_RIGHT) do
        local y, far = l[1], l[2]
        local soft = R.soft(far)
        if left then
            R.horizontal(M, F, y, 480 - far + soft, 480)
            R.fading(M, F, y, 480 - far, 480 - far + soft, true)
        else
            R.horizontal(M, F, y, 0, far - soft)
            R.fading(M, F, y, far - soft, far, false)
        end
    end
end

function R.notch(M, F)                 -- the notch with its rise and roundings, as strokes
    R.slant(M, F, 141, 50, 175, 40)
    R.horizontal(M, F, 40, 175, 306)
    R.slant(M, F, 306, 40, 341, 50)
    R.slant(M, F, 141, 50, 125, 56)
    R.corner(M, F, 125, 60, 4, 270, 360)
    R.corner(M, F, 354, 60, 4, 0, 90)
    R.slant(M, F, 341, 50, 354, 56)
end

function R.spikes(M, F)                -- the spikes (R.SPIKES): the lines of the pages come into the cockpit from the edge of the screen, full at the edge, and fade like the lines on the pages
    for _, s in ipairs(R.SPIKES.left) do R.fading(M, F, s[1], 0, s[2], false) end
    for _, s in ipairs(R.SPIKES.right) do R.fading(M, F, s[1], 480 - s[2], 480, true) end
end

function R.cockpit(M, F)               -- the whole frame of the cockpit, open on the left and right (the lines run to the edge and on along the pages)
    local function corner(cx, cy, a0, a1) R.corner(M, F, cx, cy, 4, a0, a1) end
    R.horizontal(M, F, 5, 0, 480)
    R.notch(M, F)   -- the head band has no line at the bottom beside the middle field; the notch: from (141,50) up to 40, 175-306, down to (341,50)
    R.spikes(M, F)   -- the lines of the pages that come into the cockpit
    R.horizontal(M, F, 55, 0, 112)   -- the left field (to x 116) and the right one (from 363), r 4 corners
    corner(112, 59, 0, 90)
    R.vertical(M, F, 116, 59, 246)
    corner(112, 246, 90, 180)
    R.horizontal(M, F, 250, 0, 112)
    R.horizontal(M, F, 55, 367, 480)
    corner(367, 59, 270, 360)
    R.vertical(M, F, 363, 59, 246)
    corner(367, 246, 180, 270)
    R.horizontal(M, F, 250, 367, 480)
    R.vertical(M, F, 121, 60, 246)   -- the middle field (x 121-358): from the notch with an r 4 rounding into the side line, the bend on the top edge of the side fields; at the bottom at 250 like the side fields, the foot row lies at 255
    corner(125, 246, 180, 270)
    R.horizontal(M, F, 250, 125, 354)
    corner(354, 246, 90, 180)
    R.vertical(M, F, 358, 60, 246)
    R.horizontal(M, F, 255, 0, 113)   -- the foot row (y 255-314): three fields, open on the left and right, r 4 corners
    corner(113, 259, 0, 90)
    R.vertical(M, F, 117, 259, 310)
    corner(113, 310, 90, 180)
    R.horizontal(M, F, 314, 0, 113)
    R.horizontal(M, F, 255, 125, 354)
    corner(125, 259, 270, 360)
    R.vertical(M, F, 121, 259, 310)
    corner(125, 310, 180, 270)
    R.horizontal(M, F, 314, 125, 354)
    corner(354, 259, 0, 90)
    R.vertical(M, F, 358, 259, 310)
    corner(354, 310, 90, 180)
    R.horizontal(M, F, 255, 366, 480)
    corner(366, 259, 270, 360)
    R.vertical(M, F, 362, 259, 310)
    corner(366, 310, 180, 270)
    R.horizontal(M, F, 314, 366, 480)
    R.rect(M, F, 136, 267, 20, 35)   -- the battery at the bottom (the cockpit draws its bars); the tank bars stand free, without a box
    if R.warming then return end
    lcd.color(F.core)
    lcd.drawFilledRectangle(M.X(142), M.Y(263), M.sx(8), M.sy(4))
end

function R.warm(M, F)                  -- every table of the cockpit frame for this window, computed without drawing: the stage paint calls it with the background, the next paint only draws (rule of 2026-11-28: tables per window belong in a paint that draws only the background)
    R.warming = true
    R.cockpit(M, F)
    R.warming = false
end

local function circular(M)                   -- the gauge is a circle: the smaller of width and height applies in both directions; 480 x 320 is 1 : 1, 640 x 360 and 800 x 480 are stretched wider than high
    local bx, by = M.sx(1000), M.sy(1000)
    if bx <= by then return 1, bx / by, M.sx end
    return by / bx, 1, M.sy
end

local TICKS = {}                       -- the ticks per gauge and place, ready in window pixels, computed once
local function ticks(M, kind, cx, cy)
    local X, Y = M.X(cx), M.Y(cy)
    local key = kind.r .. "|" .. X .. "|" .. Y .. "|" .. M.sx(1000) .. "|" .. M.sy(1000)
    local t = TICKS[key]
    if t then return t end
    local from, to, n, long, short = kind.ticks[1], kind.ticks[2], kind.ticks[3], kind.ticks[4], kind.ticks[5]
    local ra = kind.r - 4
    local kx, ky = circular(M)
    t = {}
    for i = 0, n - 1 do
        local a = rad(from + i * (to - from) / (n - 1))
        local l = (i % 4 == 0) and long or short
        local dx, dy = sin(a) * kx, -cos(a) * ky
        t[#t + 1] = {M.X(cx + dx * ra), M.Y(cy + dy * ra), M.X(cx + dx * (ra - l)), M.Y(cy + dy * (ra - l))}
    end
    TICKS[key] = t
    return t
end
function R.prepare(M, kind, cx, cy) ticks(M, kind, cx, cy) end   -- the ticks of a gauge for window M ahead of its first paint: computed with the background, the first full paint in a new window carries that much less

local function sector(X, Y, ri, ro, a0, a1)   -- a ring sector from a0 to a1 degrees, also across 0 (Ethos counts 0 to 360)
    if a1 <= a0 then return end
    if a0 < 0 then a0 = a0 + 360 end
    if a1 <= 0 then a1 = a1 + 360 end
    if a0 < a1 then
        lcd.drawAnnulusSector(X, Y, ri, ro, a0, a1)
    else
        lcd.drawAnnulusSector(X, Y, ri, ro, a0, 360)
        if a1 > 0 then lcd.drawAnnulusSector(X, Y, ri, ro, 0, a1) end
    end
end

function R.gauge(M, F, kind, cx, cy, share)   -- a gauge of the kind R.BIG or R.SMALL: ticks, the arc green-yellow-red, the value (share 0..1 of the arc, nil = none) as a pointer (BIG) or as a bar inside the arc (SMALL)
    lcd.color(R.GRAY)
    local t = ticks(M, kind, cx, cy)
    for i = 1, #t do
        local s = t[i]
        lcd.drawLine(s[1], s[2], s[3], s[4])
    end
    local X, Y, r = M.X(cx), M.Y(cy), kind.r
    local kx, ky, rs = circular(M)
    local ri, ro = rs(r - 1), rs(r + 1)
    local from, to = kind.from, kind.to
    local greenTo, yellowTo = from + (to - from) * 0.78, from + (to - from) * 0.90
    lcd.color(R.GREEN)
    sector(X, Y, ri, ro, from, greenTo)
    lcd.color(R.YELLOW)
    sector(X, Y, ri, ro, greenTo, yellowTo)
    lcd.color(R.RED)
    sector(X, Y, ri, ro, yellowTo, to)
    if share == nil then return end
    if share < 0 then share = 0 elseif share > 1 then share = 1 end
    local a = from + (to - from) * share
    if kind.needle then
        local base, tip = kind.needle[1], kind.needle[2]
        local w, w1, w2 = rad(a), rad(a - 7), rad(a + 7)
        local xs, ys = M.X(cx + tip * sin(w) * kx), M.Y(cy - tip * cos(w) * ky)
        lcd.color(R.NEEDLE)
        if type(lcd.drawFilledTriangle) == "function" then
            lcd.drawFilledTriangle(M.X(cx + base * sin(w1) * kx), M.Y(cy - base * cos(w1) * ky), M.X(cx + base * sin(w2) * kx), M.Y(cy - base * cos(w2) * ky), xs, ys)
        else
            lcd.drawLine(X, Y, xs, ys)
        end
    elseif kind.bar then
        local outer = r - 4 - kind.ticks[4] - 2   -- inside the ticks
        lcd.color(F.mid)
        sector(X, Y, rs(outer - kind.bar), rs(outer), from, a)
    end
end

return R
