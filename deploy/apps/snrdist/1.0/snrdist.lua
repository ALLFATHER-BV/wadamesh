-- SNR Dist (Lua): signal against distance, for the nodes this radio hears itself.
--
-- Each node is a dot: its distance from here across, its average SNR up. A
-- dashed line marks the SNR the current spreading factor can still decode. With
-- enough nodes a trend line is drawn through them, so a node well below it does
-- worse than others at its distance: an obstacle, a poor antenna, low power.
--
-- What counts as heard directly:
--   * an advert that arrives with no hops, straight from its sender. It carries
--     the sender's key, so the node is certain. Drawn as a full dot.
--   * a relayed flood, whose signal is that of the last repeater on its path.
--     The path holds only a hash of that repeater's key (1 to 4 bytes), so it is
--     used when exactly one repeater or room among the contacts matches. A
--     repeater that is not a contact can share the hash, so a node known only
--     this way is drawn as a ring, until an advert confirms it.
--
-- Positions: a node's comes from its contact. This device's is the live GPS fix
-- when there is one, otherwise the position set for the node. A node is plotted
-- only when both are known. The average starts over when the distance to the
-- node changes by a tenth (and at least MOVE_M), so a moving device does not mix
-- the signals of different places.
--
-- The trend is a least-squares line of SNR over the logarithm of the distance,
-- which is how a signal falls off; it needs TREND_N nodes spread over at least a
-- factor of two. SNR levels off at about +10 dB for near nodes, so it is a guide
-- for comparing nodes and not a prediction.
--
-- Receive-only: it never transmits and saves nothing. Keys are used to match
-- nodes while the app is open and are not shown, stored or sent.
--
-- Bounds: the MAXN nodes heard most recently, and the key prefix, name and
-- position of the first MAXR repeater and room contacts. Contacts are read PAGE
-- per step. Frames that arrive before the first pass is done wait for it.
--
-- Input: the controls are firmware buttons, so every board reaches them. On a
-- board with a touch screen a tap picks the nearest dot, and a swipe (or the
-- trackball or arrow keys) steps through the nodes. A board without touch gets
-- no on_input, because the firmware would then hand its keys to the app and they
-- could no longer reach the buttons.
local ui, sys, mesh, timer, geo = wada.ui, wada.sys, wada.mesh, wada.timer, wada.geo
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local GRID = C.border or C.sub
local app = {}

local MAXN = 150                       -- nodes kept; the one heard longest ago goes first
local MAXR = 800                       -- repeater and room contacts kept to match hashes
local MAXP = 60                        -- frames that can wait for the first contact pass
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 30000                -- shortest gap between two contact passes
local MOVE_M = 100                     -- a smaller change of distance is not a move
local NEAR_KM = 0.01                   -- nearer than this is plotted here
local TREND_N = 5                      -- nodes needed for a trend
local BELOW_DB = 6                     -- this far under the trend is marked
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local ADV = 4                          -- MeshCore payload type of an advert
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local tab, order, count = {}, {}, 0    -- the nodes: by key prefix, and as a list
local pts, np = {}, 0                  -- the nodes with a distance, nearest first
local dirty = true
local sel                              -- the node picked
local log_x = true                     -- distance axis: logarithmic or linear
local limit                            -- SNR floor of the current spreading factor
local have_pos = false                 -- this device knows where it is
local ta, tb                           -- trend: SNR = ta + tb * log10(km)
local byfirst, nrep = {}, 0            -- first key byte (2 hex) -> { {pk, name, lat, lon}, ... }
local loaded, scanning, need_scan, scan_end = false, false, false, 0
local pend = {}                        -- frames waiting for the first contact pass
local cv, cvx, cvy, cvw, cvh           -- the plot and its place on the page
local sum_l, sum_w, empty_l, info1, info2
local touch_board = false
local down_x, down_y
local is_tap = false                   -- a touch is in progress and no swipe came with it
local touching, touch_ms, swipe_ms = false, nil, nil

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

local function fmt_km(km)
  if km < 9.995 then return string.format("%.2f km", km) end
  return string.format("%.1f km", km)
end

-- Shorten s to fit w pixels, cutting on a UTF-8 character boundary. A label with
-- a width wraps instead of clipping, so single lines clip their own text.
local function fit(s, w, size)
  if text_w(s, size) <= w then return s end
  local n = #s
  while n > 1 do
    n = n - 1
    while n > 1 and ((s:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
    local t = s:sub(1, n) .. ".."
    if text_w(t, size) <= w then return t end
  end
  return s:sub(1, 1)
end

local function log10(x) return math.log(x, 10) end

-- ---- positions ------------------------------------------------------------
-- Where this device is: the live fix, or else the position set for the node.
-- Nothing when neither is known (a position of 0, 0 is "not set").
local function my_pos()
  if sys.gps then
    local ok, g = pcall(sys.gps)
    if ok and type(g) == "table" and g.lat and g.lon then return g.lat, g.lon end
  end
  local ok, s = pcall(mesh.self)
  if ok and type(s) == "table" and s.lat and s.lon and not (s.lat == 0 and s.lon == 0) then
    return s.lat, s.lon
  end
end

-- The distance and bearing to a node from where it was last heard. Returns true
-- when the node turns out to be at a different distance than before.
local function measure(e)
  if not (e.plat and e.clat) or not geo then return false end
  local ok, d = pcall(geo.distance, e.plat, e.plon, e.clat, e.clon)
  if not ok or type(d) ~= "number" then return false end
  local old = e.dist
  if old and math.abs(d - old) < math.max(MOVE_M, old / 10) then return false end
  e.dist = d
  e.km = math.max(NEAR_KM, d / 1000)
  local okb, b = pcall(geo.bearing, e.plat, e.plon, e.clat, e.clon)
  e.brg = okb and type(b) == "number" and b or nil
  dirty = true
  return old ~= nil
end

-- ---- the nodes -------------------------------------------------------------
-- The entry for a key prefix, made if needed. A full list drops the node heard
-- longest ago.
local function entry(pk, t)
  local e = tab[pk]
  if e then return e end
  if count >= MAXN then
    local vi = 1
    for i = 2, count do
      if order[i].last < order[vi].last then vi = i end
    end
    local v = table.remove(order, vi)
    tab[v.pk] = nil
    count = count - 1
    if sel == v then sel = nil end
  end
  e = { pk = pk, n = 0, sum = 0, last = t }
  tab[pk] = e
  count = count + 1
  order[count] = e
  return e
end

-- The one repeater or room contact a path hash can stand for, if it is only one.
local function by_hash(h)
  local l = byfirst[h:sub(1, 2)]
  local found
  if l then
    for i = 1, #l do
      if l[i].pk:sub(1, #h) == h then
        if found then return nil end
        found = l[i]
      end
    end
  end
  return found
end

-- One received frame, heard at time t with this device at la, lo.
local function record(p, t, la, lo)
  if type(p.snr) ~= "number" then return end
  local e
  local hops = p.hops or 0
  if hops == 0 then
    if p.type ~= ADV or not p.pubkey then return end
    e = entry(p.pubkey:lower(), t)
    if not e.adv then e.adv = true; dirty = true end
    if not e.name then need_scan = true end   -- its name and position, if it is a contact
  else
    if p.route ~= 0 and p.route ~= 1 then return end
    local h = p.last_hop
    -- firmware without last_hop: the end of the path, when the path is whole
    if not h and type(p.path) == "table" and #p.path == hops then h = p.path[hops] end
    if type(h) ~= "string" or #h < 2 then return end
    local r = by_hash(h:lower())
    if not r then return end
    e = entry(r.pk, t)
    e.name = r.name
    if r.lat then e.clat, e.clon = r.lat, r.lon end
  end
  if la then
    e.plat, e.plon = la, lo
    if measure(e) then e.n, e.sum, e.lo, e.hi = 0, 0, nil, nil end
  end
  e.n = e.n + 1
  e.sum = e.sum + p.snr
  e.avg = e.sum / e.n
  if not e.lo or p.snr < e.lo then e.lo = p.snr end
  if not e.hi or p.snr > e.hi then e.hi = p.snr end
  if t >= e.last then e.last = t end
  dirty = true
end

local function heard(p, t)
  local la, lo = my_pos()
  have_pos = la ~= nil
  if loaded then
    record(p, t, la, lo)
  elseif #pend < MAXP then
    pend[#pend + 1] = { p, t, la, lo }
  end
end

-- ---- contacts --------------------------------------------------------------
-- One pass over the contact pages, a page per step: keeps the repeaters and
-- rooms to match hashes with, and fills in the nodes already in the list.
local function scan(off)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if type(c.pubkey) == "string" then
      local pk = c.pubkey:lower()
      local la, lo = c.lat, c.lon
      if not (la and lo) or (la == 0 and lo == 0) then la, lo = nil, nil end
      if c.type == REP or c.type == ROOM then
        local b = pk:sub(1, 2)
        local l = byfirst[b]
        if not l then l = {}; byfirst[b] = l end
        local r
        for k = 1, #l do
          if l[k].pk == pk then r = l[k]; break end
        end
        if not r and nrep < MAXR then
          nrep = nrep + 1
          r = { pk = pk }
          l[#l + 1] = r
        end
        if r then r.name, r.lat, r.lon = c.name, la, lo end
      end
      local e = tab[pk]
      if e then
        e.name = c.name or e.name
        if la then e.clat, e.clon = la, lo; measure(e) end
      end
    end
  end
  if got == PAGE then
    timer.after(150, function() scan(off + got) end)
    return
  end
  scanning, scan_end = false, sys.millis()
  if not loaded then
    loaded = true
    for i = 1, #pend do
      local q = pend[i]
      record(q[1], q[2], q[3], q[4])
    end
    pend = {}
  end
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- ---- the plot --------------------------------------------------------------
-- The round distances 1, 2, 5, 10, 20 ... in km; number 0 is 1 km.
local R125 = { 1, 2, 5 }
local function round_km(i) return R125[i % 3 + 1] * 10.0 ^ (i // 3) end

local function km_text(v)
  if v >= 1 then return string.format("%d", math.floor(v + 0.5)) end
  return (string.format("%.2f", v):gsub("0$", ""))
end

local function nearer(a, b)
  if a.km ~= b.km then return a.km < b.km end
  return a.pk < b.pk
end

-- The nodes to plot, and the trend through them.
local function work_out()
  np = 0
  for i = 1, count do
    local e = order[i]
    if e.km and e.avg then np = np + 1; pts[np] = e end
  end
  for i = #pts, np + 1, -1 do pts[i] = nil end
  table.sort(pts, nearer)
  ta, tb = nil, nil
  if np < TREND_N or pts[np].km < 2 * pts[1].km then return end
  local sx, sy = 0, 0
  for i = 1, np do
    local e = pts[i]
    e.lx = log10(e.km)
    sx = sx + e.lx; sy = sy + e.avg
  end
  local mx, my = sx / np, sy / np
  local sxx, sxy = 0, 0
  for i = 1, np do
    local dx = pts[i].lx - mx
    sxx = sxx + dx * dx
    sxy = sxy + dx * (pts[i].avg - my)
  end
  if sxx > 0 then
    tb = sxy / sxx
    ta = my - tb * mx
  end
end

local function off_trend(e) return ta and e.avg - (ta + tb * log10(e.km)) or nil end

local function dashed(y, x1, x2, c)
  local dash = math.max(2, LH12 // 2)
  local x = x1
  while x < x2 do
    cv:line(x, y, math.min(x2, x + dash), y, c)
    x = x + 2 * dash
  end
end

local function draw()
  if not cv then return end
  cv:fill(C.panel)
  if np == 0 then return end

  -- SNR axis: every node and the decode floor, on whole fives
  local lo, hi = limit or 0, 0
  for i = 1, np do
    local v = pts[i].avg
    if v < lo then lo = v end
    if v > hi then hi = v end
  end
  local y0 = math.floor((lo - 1) / 5) * 5
  local y1 = math.ceil((hi + 1) / 5) * 5
  local left = math.max(text_w(tostring(y0), 12), text_w(tostring(y1), 12)) + G
  local dot = math.max(2, LH12 // 5)
  local right = cvw - 1 - 2 * dot
  local top, bot = LH12 // 2 + 1, cvh - 1 - LH12 - G
  local function ypos(v) return bot - math.floor((v - y0) * (bot - top) / (y1 - y0) + 0.5) end
  local step = 5
  while (y1 - y0) // step > 1 and (bot - top) * step // (y1 - y0) < LH12 + G do step = step + 5 end
  for v = y0, y1, step do
    local y = ypos(v)
    cv:line(left, y, right, y, GRID)
    cv:text(0, y - LH12 // 2, tostring(v), C.sub, 12)
  end

  -- distance axis, between round distances
  local kmin, kmax = pts[1].km, pts[np].km
  local ticks = {}
  local xpos
  if log_x then
    local a = -6
    while a < 15 and round_km(a + 1) <= kmin * 1.001 do a = a + 1 end
    local b = a + 1
    while b < 18 and round_km(b) < kmax * 0.999 do b = b + 1 end
    local la = log10(round_km(a))
    local span = log10(round_km(b)) - la
    xpos = function(km) return left + math.floor((log10(km) - la) * (right - left) / span + 0.5) end
    for i = a, b do ticks[#ticks + 1] = round_km(i) end
  else
    local s = -6
    while s < 18 and round_km(s) * 5 < kmax do s = s + 1 end
    local st = round_km(s)
    local n = math.max(1, math.ceil(kmax / st - 0.001))
    xpos = function(km) return left + math.floor(km * (right - left) / (st * n) + 0.5) end
    for i = 0, n do ticks[#ticks + 1] = st * i end
  end
  -- the unit stands at the right end; a tick label that would touch it, or the
  -- label before it, is left out
  local unit_x = cvw - text_w("km", 12) - 1
  cv:text(unit_x, cvh - LH12, "km", C.sub, 12)
  local free = 0
  for i = 1, #ticks do
    local x = xpos(ticks[i])
    cv:line(x, top, x, bot, GRID)
    local s = ticks[i] == 0 and "0" or km_text(ticks[i])
    local w = text_w(s, 12)
    local tx = math.max(0, x - w // 2)
    if tx >= free and tx + w + G <= unit_x then
      cv:text(tx, cvh - LH12, s, C.sub, 12)
      free = tx + w + G
    end
  end

  if limit then dashed(ypos(limit), left, right, C.bad) end

  -- the trend: straight on a logarithmic axis, a curve on a linear one. It is
  -- drawn only between the nearest and the farthest node.
  if ta then
    local parts = log_x and 1 or 24
    local lx, ly
    for i = 0, parts do
      local km = kmin * (kmax / kmin) ^ (i / parts)
      local x = xpos(km)
      local y = math.max(top, math.min(bot, ypos(ta + tb * log10(km))))
      if lx then cv:line(lx, ly, x, y, C.accent) end
      lx, ly = x, y
    end
  end

  for i = 1, np do
    local e = pts[i]
    local x, y = xpos(e.km), ypos(e.avg)
    e.px, e.py = x, y
    local o = off_trend(e)
    local c = (o and o <= -BELOW_DB) and WARN or C.text
    cv:circle(x, y, dot, c)
    if not e.adv then cv:circle(x, y, dot - 1, C.panel) end
  end
  if sel and sel.px and sel.km then
    local x, y = sel.px, sel.py
    cv:line(x, top, x, bot, C.accent)
    cv:line(left, y, right, y, C.accent)
    cv:circle(x, y, dot + 2, C.accent)
    if not sel.adv then cv:circle(x, y, dot, C.panel) end
  end
end

-- The two lines under the plot: the node picked, or else what the plot says.
local function paint_info()
  local w = CW - 2 * PAD
  local a, b = "", ""
  local e = sel
  if e and e.km and e.avg then
    local where = fmt_km(e.km)
    if e.brg then
      local ok, c = pcall(geo.cardinal, e.brg)
      if ok and type(c) == "string" then where = where .. " " .. c end
    end
    where = where .. ", " .. string.format(tr("%s ago"), fmt_ago(sys.millis() - e.last))
    -- the figures come first: a long name gives way to them
    a = fit(e.name or e.pk, math.max(LH12, w - text_w("  " .. where, 12)), 12) .. "  " .. where
    b = string.format("%.1f dB", e.avg)
    local o = off_trend(e)
    if o then b = b .. string.format(tr(", %+.1f to trend"), o) end
    if e.n > 1 then b = b .. string.format(tr(", %.1f to %.1f in %d"), e.lo, e.hi, e.n) end
    if not e.adv then b = b .. tr(", by path hash") end
  elseif np > 0 then
    a = touch_board and tr("Tap a dot, or step with < and >") or tr("Step through the nodes with < and >")
    if ta then b = string.format(tr("Trend: %+.1f dB per 10x distance"), tb)
    else b = string.format(tr("A trend needs %d nodes at different distances"), TREND_N) end
  end
  info1:set(fit(a, w, 12))
  info2:set(fit(b, w, 12))
end

local function paint()
  if dirty then
    dirty = false
    work_out()
    draw()
    local s = string.format(tr("%d nodes"), np)
    if count > np then s = s .. string.format(tr(", %d unplaced"), count - np) end
    sum_l:set(fit(s, sum_w, 12))
  end
  paint_info()
  if np > 0 then empty_l:set("")
  elseif not have_pos then
    empty_l:set(tr("This device has no position. Set one for the node or turn GPS on, so that distances can be worked out."))
  elseif count > 0 then
    empty_l:set(tr("Listening. The nodes heard so far have no known position."))
  else
    empty_l:set(tr("Listening. Nodes appear as their packets arrive."))
  end
end

-- ---- controls --------------------------------------------------------------
-- Pick the next node by distance. From none, the first one or the last one.
local function step(d)
  if np == 0 then return end
  local at
  for i = 1, np do
    if pts[i] == sel then at = i; break end
  end
  if at then at = (at - 1 + d) % np + 1
  else at = d > 0 and 1 or np end
  sel = pts[at]
  dirty = true
  paint()
end

local function pick(x, y)
  local best, bd
  for i = 1, np do
    local e = pts[i]
    if e.px then
      local dx, dy = e.px - x, e.py - y
      local d = dx * dx + dy * dy
      if not bd or d < bd then best, bd = e, d end
    end
  end
  if best and bd > BH * BH then best = nil end   -- a tap away from every dot picks none
  sel = best
  dirty = true
  paint()
end

local function swap_scale()
  log_x = not log_x
  dirty = true
  paint()
end

local function build()
  local y = M
  -- top line: the summary, then the buttons. Where the summary would not fit
  -- beside them, it goes on a line of its own under.
  local names = { tr("Scale"), "<", ">" }
  local acts = { swap_scale, function() step(-1) end, function() step(1) end }
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  local beside = CW - total - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(names) do
    local bw = math.min(bws[i], X0 + CW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  if beside then
    sum_w = CW - total - 2 * PAD
    sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
    y = y + BH + G
  else
    y = y + BH + G
    sum_w = CW - 2 * PAD
    sum_l = ui.label("", X0 + PAD, y, 12, C.text)
    y = y + LH12 + G
  end

  local iy = H - M - 2 * LH12 - G        -- the two lines at the bottom
  cvx, cvy, cvw, cvh = X0, y, CW, iy - G - y
  if ui.canvas and cvh >= 4 * LH12 then
    cv = ui.canvas(cvw, cvh)
    cv:pos(cvx, cvy)
  end
  empty_l = ui.label("", X0 + PAD, y + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  info1 = ui.label("", X0 + PAD, iy, 12, C.text)
  info2 = ui.label("", X0 + PAD, iy + LH12 + G, 12, C.sub)
  paint()
end

-- ---- input, on touch boards only --------------------------------------------
-- A tap on the plot picks the nearest dot. A tap is told from a swipe the way the
-- SDK describes: "down" starts one, a "swipe" cancels it, and it counts if it is
-- still standing at "up". Swipes step through the nodes: the firmware reports a
-- finger's, the trackball and the arrow keys alike, but a finger drags the
-- content while the ball and the keys point at where to go.
local function on_input(ev)
  if closed or type(ev) ~= "table" then return end
  local now = sys.millis()
  local t = ev.type
  if t == "down" or t == "up" then
    local tapped = t == "up" and is_tap
    is_tap = t == "down"
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then down_x, down_y = ev.x, ev.y; return end
    if not (tapped and cv and down_x and ev.x) then return end
    if math.abs(ev.x - down_x) > BH or math.abs(ev.y - down_y) > BH then return end   -- a drag
    local x, y = ev.x - cvx, ev.y - cvy
    if x >= 0 and x < cvw and y >= 0 and y < cvh then pick(x, y) end
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    is_tap = false
    finger = touching or (touch_ms ~= nil and now - touch_ms < TOUCH_MS)
  elseif t == "key" then
    dir = ev.key
  end
  local d
  if dir == "left" or dir == "up" then d = -1
  elseif dir == "right" or dir == "down" then d = 1
  else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  step(d)
end

-- ---- callbacks -------------------------------------------------------------
local function read_limit()
  local ok, st = pcall(mesh.stats)
  local l = ok and type(st) == "table" and SF_LIMIT[st.sf] or nil
  if l ~= limit then limit = l; dirty = true end
end

function app.on_open(w, h)
  W, H = w, h
  LH12 = ui.text_h(12)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  BH = LH12 + 2 * PAD                              -- button height
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local caps = sys.caps and sys.caps() or {}
  if caps.touch then app.on_input = on_input; touch_board = true end
  read_limit()
  have_pos = my_pos() ~= nil
  local now = sys.millis()
  -- the frames from before the app opened, oldest first (the log holds 16)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do heard(log[i], now - (log[i].ago_ms or 0)) end
  end
  build()
  start_scan()
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  heard(p, sys.millis())
end

function app.on_tick(dt)
  read_limit()
  if np == 0 then have_pos = my_pos() ~= nil end
  if need_scan and not scanning and sys.millis() - scan_end >= RESCAN_MS then start_scan() end
  paint()
end

function app.on_close()
  closed = true
end

return app
