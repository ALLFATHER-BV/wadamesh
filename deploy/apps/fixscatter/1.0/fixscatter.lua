-- Fix Scatter (Lua): how much the GPS position wanders while the device sits
-- still.
--
-- Leave the device in one place. Each fix is drawn as a dot around the mean of
-- all the fixes kept, north at the top. Two rings show the radius that holds
-- half of the fixes and the radius that holds 95% of them, in metres. That
-- spread is the position error of this receiver and antenna, here and now: it
-- is what GPS Status cannot show, since strong signals do not always give a
-- steady position.
--
-- The mean itself is shown too. It is a better position for a fixed node, such
-- as a repeater, than any single fix.
--
-- The Every button sets how often a fix is taken: 1, 5 or 30 seconds. The app
-- keeps the last MAXP fixes, so that is 10 minutes, 50 minutes or 5 hours.
-- Changing it, or Clear, starts over. Awake keeps the screen on: the firmware
-- stops an app's timer while the screen sleeps, and no fix is taken then.
--
-- Positions are kept as whole micro-degrees, offset from the first fix, because
-- numbers here are single precision. One micro-degree is about 0.11 m, which is
-- the finest step the figures can show.
--
-- It only reads the fix. It transmits nothing, needs no permission, and saves
-- two settings (the interval and Awake) when their buttons are pressed.
local ui, sys, timer, store = wada.ui, wada.sys, wada.timer, wada.store
local C = ui.colors
local tr = sys.tr or function(s) return s end
local app = {}

local caps = sys.caps()

local MAXP = 600                      -- fixes kept
local EVERY = { 1, 5, 30 }            -- seconds between fixes
local M_PER_UDEG = 0.11132            -- metres per micro-degree of latitude
local FAR = 1000000                   -- micro-degrees from the first fix: moved away

local function text_h(size) return ui.text_h and ui.text_h(size) or (size + 4) end
local function text_w(s, size)
  return ui.text_w and ui.text_w(s, size) or (#s * size * 6 // 10)
end

-- ---- state ---------------------------------------------------------------------
local W, H
local every_i = 1
local awake = false
local ref_lat, ref_lon, kx        -- first fix (micro-degrees), east-west scale
local dn, de = {}, {}             -- offsets from the first fix, micro-degrees
local n, head = 0, 0              -- fixes kept, slot of the newest
local total = 0                   -- fixes taken since the start
local t_first                     -- millis of the first fix kept in this run
local last_time                   -- satellite time of the last fix taken
local last_take = 0               -- millis of the last fix taken
local sats = 0
local have_fix = false
local dirty = true
local last_paint = 0
local paint_ms = 1000

local cv, S                       -- canvas and its side
local lines = {}                  -- labels by key
local dist = {}                   -- scratch, metres from the mean

local UNIT = {}                   -- unit circle, for the rings
for i = 0, 32 do
  local a = i * 2 * math.pi / 32
  UNIT[i] = { math.cos(a), math.sin(a) }
end

local function clear_points()
  dn, de = {}, {}
  n, head, total = 0, 0, 0
  ref_lat, ref_lon, kx = nil, nil, nil
  t_first, last_time = nil, nil
  dirty = true
end

local function take(g, now)
  if g.time and g.time == last_time then return end   -- the receiver has no new fix yet
  last_time = g.time
  local lat, lon = g.lat_e6, g.lon_e6
  if not lat or not lon then return end
  if ref_lat and (math.abs(lat - ref_lat) > FAR or math.abs(lon - ref_lon) > FAR) then
    clear_points()                                    -- carried somewhere else
  end
  if not ref_lat then
    ref_lat, ref_lon = lat, lon
    kx = math.cos(math.rad(lat / 1000000))
    t_first = now
  end
  head = head % MAXP + 1
  dn[head], de[head] = lat - ref_lat, lon - ref_lon
  if n < MAXP then n = n + 1 end
  total = total + 1
  sats = g.sats or 0
  dirty = true
end

-- ---- figures -------------------------------------------------------------------
local function fmt_m(v)
  if v < 10 then return string.format("%.1f m", v) end
  return string.format("%d m", math.floor(v + 0.5))
end

local function fmt_e6(v)
  local s = v < 0 and "-" or ""
  v = math.abs(v)
  return string.format("%s%d.%06d", s, v // 1000000, v % 1000000)
end

local function fmt_span(sec)
  if sec < 120 then return string.format(tr("%d s"), sec) end
  if sec < 7200 then return string.format(tr("%d min"), sec // 60) end
  return string.format(tr("%.1f h"), sec / 3600)
end

-- A round plot radius of at least v metres: 1, 2, 5, 10, 20, 50, ...
local function nice(v)
  local r = 1
  while true do
    if r >= v then return r end
    if 2 * r >= v then return 2 * r end
    if 5 * r >= v then return 5 * r end
    r = r * 10
    if r > 100000 then return r end
  end
end

local function set(key, s, color)
  local l = lines[key]
  if not l then return end
  l:set(s)
  if color and l.color then l:color(color) end
end

local function ring(cx, cy, r, color)
  if r < 1 then return end
  local px, py = math.floor(cx + r + 0.5), cy
  for i = 1, 32 do
    local u = UNIT[i]
    local x = math.floor(cx + u[1] * r + 0.5)
    local y = math.floor(cy + u[2] * r + 0.5)
    cv:line(px, py, x, y, color)
    px, py = x, y
  end
end

local function paint(now)
  dirty = false
  last_paint = now

  -- Mean of the offsets, then each fix's distance from it in metres.
  local sn, se = 0, 0
  for i = 1, n do sn = sn + dn[i]; se = se + de[i] end
  local mn, me = 0, 0
  if n > 0 then mn, me = sn / n, se / n end
  local ke = M_PER_UDEG * (kx or 1)
  local dmax = 0
  for i = 1, n do
    local a, b = (dn[i] - mn) * M_PER_UDEG, (de[i] - me) * ke
    local d = math.sqrt(a * a + b * b)
    dist[i] = d
    if d > dmax then dmax = d end
  end
  for i = n + 1, #dist do dist[i] = nil end
  table.sort(dist)

  local r50, r95
  if n >= 5 then
    r50 = dist[math.ceil(n * 0.5)]
    r95 = dist[math.ceil(n * 0.95)]
  end

  -- Text.
  if n == 0 then
    set("fix", have_fix and tr("Fixes: 0") or tr("Waiting for a fix"), C.sub)
  else
    local span = (total - 1) * EVERY[every_i]
    if total > n then span = (n - 1) * EVERY[every_i] end
    local s = string.format(tr("Fixes: %d (%s)"), n, fmt_span(span))
    if not have_fix then s = s .. " " .. tr("no fix now") end
    set("fix", s, have_fix and C.text or (C.warn or C.accent))
  end
  set("r50", r50 and (tr("50%: ") .. fmt_m(r50)) or tr("50%: -"), C.good)
  set("r95", r95 and (tr("95%: ") .. fmt_m(r95)) or tr("95%: -"), C.warn or C.accent)
  set("max", n > 1 and (tr("Max: ") .. fmt_m(dmax)) or tr("Max: -"))
  set("sats", string.format(tr("Sats: %d"), sats))
  if n > 0 then
    set("lat", tr("Lat ") .. fmt_e6(ref_lat + math.floor(mn + 0.5)))
    set("lon", tr("Lon ") .. fmt_e6(ref_lon + math.floor(me + 0.5)))
  else
    set("lat", tr("Lat -"))
    set("lon", tr("Lon -"))
  end

  -- Plot.
  if not cv then return end
  local line_c = C.border or C.sub
  local c0 = S // 2
  local R = S // 2 - 2
  cv:fill(C.panel)
  cv:line(c0 - R, c0, c0 + R, c0, line_c)
  cv:line(c0, c0 - R, c0, c0 + R, line_c)
  ring(c0, c0, R, line_c)

  -- The edge of the plot: room for the 95% ring, or for every fix while there
  -- are too few for a ring.
  local edge = nice(math.max(1, r95 and r95 * 1.5 or dmax))
  local k = R / edge
  if r95 then ring(c0, c0, r95 * k, C.warn or C.accent) end
  if r50 then ring(c0, c0, r50 * k, C.good) end

  local dot = math.max(1, S // 120)
  for i = 1, n do
    local a, b = (dn[i] - mn) * M_PER_UDEG, (de[i] - me) * ke
    local d = math.sqrt(a * a + b * b)
    if d > edge then a, b = a * edge / d, b * edge / d end   -- off the plot: on its edge
    local x = math.floor(c0 + b * k + 0.5)
    local y = math.floor(c0 - a * k + 0.5)
    if i == head then
      cv:circle(x, y, dot + 1, C.accent)
    else
      cv:rect(x - dot + 1, y - dot + 1, 2 * dot - 1, 2 * dot - 1, C.text)
    end
  end

  cv:text(c0 + 2, 1, "N", C.sub, 12)
  cv:text(2, S - text_h(12) - 1, fmt_m(edge), C.sub, 12)
end

-- ---- layout --------------------------------------------------------------------
local ORDER = { "fix", "r50", "r95", "max", "sats", "lat", "lon" }

local function every_text()
  return string.format(tr("Every %d s"), EVERY[every_i])
end
local function awake_text()
  return awake and tr("Awake: on") or tr("Awake: off")
end

local rebuild

local function build()
  if ui.clear then ui.clear() end
  if ui.scroll then ui.scroll(false) end
  local LH = text_h(12)
  local M = math.max(1, math.min(W, H) // 50)
  local G = math.max(1, LH // 4)
  local PAD = math.max(1, LH // 3)
  local BH = LH + 2 * PAD
  lines, cv = {}, nil

  if not sys.gps then
    local l = ui.label(tr("This board gives apps no GPS fix."), M, M, 12, C.bad)
    l:width(W - 2 * M)
    return
  end

  -- Buttons flow left to right and wrap to a new row when the next one does not
  -- fit. Each is as wide as its longest text, measured at the button font.
  -- Awake is left out where the firmware has no keep_awake. A press rebuilds
  -- the page, which is how a button's text changes.
  local function width_of(...)
    local w = 0
    for _, t in ipairs({ ... }) do w = math.max(w, text_w(t, 16)) end
    return math.min(W - 2 * M, w + 2 * PAD)
  end
  local x, y = M, M
  local function button(t, w, fn)
    if x > M and x + w > W - M then x, y = M, y + BH + G end
    ui.button(t, x, y, w, BH, fn)
    x = x + w + G
  end
  button(every_text(), width_of(string.format(tr("Every %d s"), 30)), function()
    every_i = every_i % #EVERY + 1
    store.set("every", every_i)
    clear_points()
    rebuild()
  end)
  button(tr("Clear"), width_of(tr("Clear")), function() clear_points() end)
  if sys.keep_awake then
    button(awake_text(), width_of(tr("Awake: on"), tr("Awake: off")), function()
      awake = not awake
      store.set("awake", awake and 1 or 0)
      sys.keep_awake(awake)
      rebuild()
    end)
  end
  y = y + BH + G

  -- The plot is a square. Beside the text on a wide page, below it on a tall one.
  local availh = H - M - y
  local colw = text_w("Lon -179.123456", 12) + PAD
  local side = W - 2 * M - availh - G >= colw
  local function label(key, x, ly, w)
    local l = ui.label("", x, ly, 12, C.text)
    l:width(w)
    lines[key] = l
  end

  local px, py
  if side then
    S = availh
    px, py = M, y
    local x = M + S + G
    local w = W - M - x
    local rows = math.min(#ORDER, availh // LH)
    for i = 1, rows do label(ORDER[i], x, y + (i - 1) * LH, w) end
  else
    -- Two columns of text where they fit, else one; as few rows as leave the
    -- plot at least half of the height.
    local cw = W - 2 * M
    local cols = (cw - G) // 2 >= colw and 2 or 1
    local rows = math.ceil(#ORDER / cols)
    while rows > 1 and availh - rows * LH - G < availh // 2 do rows = rows - 1 end
    local w = (cw - (cols - 1) * G) // cols
    for i = 1, math.min(#ORDER, rows * cols) do
      local col, row = (i - 1) // rows, (i - 1) % rows
      label(ORDER[i], M + col * (w + G), y + row * LH, w)
    end
    y = y + rows * LH + G
    S = math.min(cw, H - M - y)
    px, py = M + (cw - S) // 2, y
  end

  if ui.canvas and S >= 4 * LH then
    cv = ui.canvas(S, S)
    cv:pos(px, py)
  end
end

rebuild = function()
  build()
  paint(sys.millis())
end

-- ---- app callbacks -------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  every_i = store.get("every", 1)
  if type(every_i) ~= "number" or not EVERY[every_i] then every_i = 1 end
  awake = store.get("awake", 0) == 1
  paint_ms = caps.epaper and 5000 or 1000
  build()
  if not sys.gps then return end
  if awake and sys.keep_awake then sys.keep_awake(true) end
  timer.every(1000)
  paint(sys.millis())
end

function app.on_tick()
  if not sys.gps then return end
  local now = sys.millis()
  local ok, g = pcall(sys.gps)
  if not ok then g = nil end
  local had = have_fix
  have_fix = g and true or false
  if had ~= have_fix then dirty = true end
  if g and (total == 0 or now - last_take >= EVERY[every_i] * 1000 - 500) then
    last_take = now
    take(g, now)
  end
  if dirty and now - last_paint >= paint_ms then paint(now) end
end

function app.on_close()
  if sys.keep_awake then sys.keep_awake(false) end
end

return app
