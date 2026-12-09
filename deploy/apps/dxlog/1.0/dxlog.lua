-- DX Log (Lua): the farthest nodes heard directly.
--
-- An advert that arrives with no hops was heard straight from its sender, with
-- no repeater between. It carries the sender's key, so the node can be looked up
-- among the contacts; where the contact has a position, the distance from here
-- to there is how far this radio reached. The app lists those nodes, farthest
-- first, with the signal and when each was last heard.
--
-- The distance is measured from where this device was when the advert arrived:
-- the live GPS fix when there is one, otherwise the position set for the node.
-- A node keeps the longest distance it was heard at, so the list can be carried
-- around. A node that is not a contact, or whose contact has no position, is
-- listed without a distance.
--
-- Receive-only: it never transmits and saves nothing; the list lasts until the
-- app is closed. Keys are only shown as the 8-character prefix the firmware
-- hands out, and are not stored or sent.
--
-- Large meshes: the list holds the MAXN nodes heard most recently. Contacts can
-- number 2000; the app reads their pages a step at a time and keeps only the
-- name, type and position of the nodes in its list. Filter keeps the rows whose
-- name or key contains the text typed (any case); Sort steps through the orders.
--
-- Input: everything that can be picked is one of the firmware's own cursor
-- stops (buttons, and row labels made pickable with on_press), so every board
-- drives it the way it drives the rest of the interface. On a board with a
-- touch screen the app also takes swipes: up or down turns the page (the
-- trackball and the arrow keys do the same there). A board without touch gets
-- no on_input, because the firmware would then hand its keys to the app and
-- they could no longer reach the buttons.
local ui, sys, mesh, timer, geo = wada.ui, wada.sys, wada.mesh, wada.timer, wada.geo
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

-- Nodes kept; the one heard longest ago goes first. 150 is what one sort can
-- order within a callback's budget, and about 75 KB of the app's memory.
local MAXN = 150
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 30000                -- shortest gap between two contact lookups
local ADV = 4                          -- MeshCore payload type of an advert
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SORTS = { "dist", "recent", "snr", "name" }
local TYPE_NAME = { tr("Chat"), tr("Repeater"), tr("Room"), tr("Sensor") }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local tab, order, count = {}, {}, 0
local dirty = true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}                       -- the node drawn on each row
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local limit                            -- SNR floor of the current spreading factor
local have_pos = false                 -- this device knows where it is
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local scanning, need_scan, scan_end = false, false, 0
local det, dv = nil, {}
local build_main, build_detail

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

-- A distance in metres, written in kilometres.
local function fmt_km(m)
  if not m then return "--" end
  if m < 9995 then return string.format("%.2f", m / 1000) end
  return string.format("%.1f", m / 1000)
end

local function grade(m)
  if m >= 10 then return C.good end
  if m >= 5 then return WARN end
  return C.bad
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

-- ---- positions ------------------------------------------------------------
-- Where this device is: the live fix, or else the position set for the node.
-- Nothing when neither is known (a position of 0, 0 is "not set").
local function my_pos()
  if sys.gps then
    local ok, g = pcall(sys.gps)
    if ok and type(g) == "table" and g.lat and g.lon then return g.lat, g.lon end
  end
  local ok, s = pcall(mesh.self)
  if ok and type(s) == "table" and s.lat and s.lon
      and not ((s.lat_e6 or 0) == 0 and (s.lon_e6 or 0) == 0)
      and not (s.lat == 0 and s.lon == 0) then
    return s.lat, s.lon
  end
end

-- Work out the distance of a reception still waiting for it: it needs where
-- this device was (plat, plon) and where the node is (clat, clon). The node
-- keeps the longest distance, with the signal it was heard at there.
local function measure(e)
  if not (e.plat and e.clat) or not geo then return end
  local ok, d = pcall(geo.distance, e.plat, e.plon, e.clat, e.clon)
  if ok and type(d) == "number" and (not e.dist or d > e.dist) then
    e.dist, e.dsnr, e.drssi = d, e.psnr, e.prssi
    local okb, b = pcall(geo.bearing, e.plat, e.plon, e.clat, e.clon)
    e.brg = okb and type(b) == "number" and b or nil
    dirty = true
  end
  e.plat, e.plon = nil, nil
end

-- ---- the list --------------------------------------------------------------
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
    if det == v then det = nil end
  end
  e = { pk = pk, n = 0, first = t, last = t }
  tab[pk] = e
  count = count + 1
  order[count] = e
  need_scan = true                     -- its name and position, if it is a contact
  dirty = true
  return e
end

-- One received frame, heard at time t. Only an advert heard with no hops counts.
local function record(p, t)
  if p.type ~= ADV or not p.pubkey or (p.hops or 0) ~= 0 then return end
  local e = entry(p.pubkey:lower(), t)
  e.n = e.n + 1
  if t < e.first then e.first = t end
  if t >= e.last or not e.rssi then
    e.last = t
    e.rssi, e.snr = p.rssi, p.snr
  end
  local la, lo = my_pos()
  have_pos = la ~= nil
  if la then
    e.plat, e.plon, e.psnr, e.prssi = la, lo, p.snr, p.rssi
    measure(e)
  end
  dirty = true
end

-- ---- contacts --------------------------------------------------------------
-- One pass over the contact pages, a page per step, filling in the name, type
-- and position of the nodes in the list.
local function scan(off)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    local pk = c.pubkey
    local e = pk and tab[pk:lower()]
    if e then
      if c.name and (e.name ~= c.name or e.ctype ~= c.type) then
        e.name, e.ctype, e.fit, e.lc = c.name, c.type, nil, nil
        dirty = true
      end
      local la, lo = c.lat, c.lon
      if la and lo and not ((c.lat_e6 or 0) == 0 and (c.lon_e6 or 0) == 0)
          and not (la == 0 and lo == 0) then
        e.clat, e.clon = la, lo
        measure(e)
      end
    end
  end
  if got == PAGE then
    timer.after(150, function() scan(off + got) end)
    return
  end
  scanning, scan_end = false, sys.millis()
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- ---- main screen -----------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  elseif m == "dist" then
    local da, db = a.dist or -1, b.dist or -1
    if da ~= db then return da > db end
  elseif m == "snr" then
    local sa, sb = a.snr or -999, b.snr or -999
    if sa ~= sb then return sa > sb end
  end
  if a.last ~= b.last then return a.last > b.last end
  return a.pk < b.pk
end

local function title(e) return e.name or e.pk end

-- The list is drawn a page at a time: as many rows as fit, with buttons to turn
-- the page. Nothing scrolls, so the layout is the same on every screen.
local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The name label spans the whole row and is the row's cursor stop and tap
  -- target; the figures are drawn over its empty right-hand part.
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function() build_detail(shown[i]) end)
    end)
  end
  row.dist = ui.label("", col.x_dist, ry, 12, C.text); row.dist:width(col.w_dist, "right")
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  if col.rssi then
    row.rssi = ui.label("", col.x_rssi, ry, 12, C.sub); row.rssi:width(col.w_rssi, "right")
  end
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" then return end
  local far
  if dirty then
    for i = 1, count do
      local e = order[i]
      if not e.lc then
        e.lc = title(e):lower()                        -- what the filter looks in
        e.sname = e.lc                                 -- what the name order goes by
      end
    end
    table.sort(order, before)
    view_n = 0
    for i = 1, count do
      local e = order[i]
      if filter == "" or e.lc:find(filter, 1, true) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    dirty = false
  end
  for i = 1, count do
    local d = order[i].dist
    if d and (not far or d > far) then far = d end
  end
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local now = sys.millis()
  local s
  if far then s = string.format(tr("%d direct, farthest %s km"), count, fmt_km(far))
  else s = string.format(tr("%d heard directly"), count) end
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.name:color(m == "name" and C.accent or C.sub)
  head.dist:color(m == "dist" and C.accent or C.sub)
  head.snr:color(m == "snr" and C.accent or C.sub)
  head.ago:color(m == "recent" and C.accent or C.sub)
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(title(e), col.w_name, 12) end
        row.name:set(e.fit)
        row.dist:set(fmt_km(e.dist))
        row.dist:color(e.dist and C.text or C.sub)
        if e.rssi then
          row.snr:set(string.format("%.1f", e.snr))
          row.snr:color(limit and grade(e.snr - limit) or C.text)
          if row.rssi then row.rssi:set(tostring(e.rssi)) end
        else
          row.snr:set("--"); row.snr:color(C.sub)
          if row.rssi then row.rssi:set("--") end
        end
        row.ago:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.dist:set(""); row.snr:set(""); row.ago:set("")
        if row.rssi then row.rssi:set("") end
      end
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif count > 0 then empty_l:set(tr("No node matches the filter."))
  elseif not have_pos then
    empty_l:set(tr("Listening. This device has no position yet, so nodes will be listed without a distance."))
  else empty_l:set(tr("Listening. Nodes appear as their adverts arrive directly.")) end
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

local function turn(d)
  page = page + d
  paint()
end

-- The Filter button: a text prompt. An empty text shows every row again.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    filter = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    dirty, page = true, 0
    paint()
  end, FILTER_MAX)
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Filter, Sort and the two page buttons. Where
  -- the summary would not fit beside them, it goes on a line of its own under.
  local names = { tr("Sort"), "<", ">" }
  local acts = { next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
  end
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

  -- columns, right to left: ago, RSSI (when there is room), SNR, distance; the
  -- name takes the rest
  col = {}
  col.w_ago  = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_rssi = math.max(text_w("-120", 12), text_w(tr("RSSI"), 12)) + PAD
  col.w_snr  = math.max(text_w("-12.5", 12), text_w(tr("SNR"), 12)) + PAD
  col.w_dist = math.max(text_w("999.9", 12), text_w("km", 12)) + PAD
  col.rssi = CW >= text_w("0", 12) * 44
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_rssi = col.rssi and (col.x_ago - col.w_rssi) or col.x_ago
  col.x_snr = col.x_rssi - col.w_snr
  col.x_dist = col.x_snr - col.w_dist
  col.x_name = X0 + PAD
  col.w_name = col.x_dist - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Node"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.dist = hd("km", col.x_dist, col.w_dist)
  head.snr = hd(tr("SNR"), col.x_snr, col.w_snr)
  if col.rssi then hd(tr("RSSI"), col.x_rssi, col.w_rssi) end
  head.ago = hd(tr("Ago"), col.x_ago, col.w_ago)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
  paint()
end

-- ---- detail card -----------------------------------------------------------
local function paint_detail()
  local e = det
  if mode ~= "detail" then return end
  if not e then build_main(); return end   -- the node was dropped from the list
  local now = sys.millis()
  dv[1]:set(e.pk)
  dv[2]:set(e.ctype and (TYPE_NAME[e.ctype] or tostring(e.ctype)) or "--")
  if e.dist then
    dv[3]:set(fmt_km(e.dist) .. " km"); dv[3]:color(C.accent)
    local at = e.dsnr and string.format("%.1f dB", e.dsnr) or "--"
    if e.drssi then at = at .. ", " .. e.drssi .. " dBm" end
    dv[4]:set(at)
  else
    dv[3]:set("--"); dv[3]:color(C.sub)
    dv[4]:set("--")
  end
  if e.brg then
    local s = string.format("%d", math.floor(e.brg + 0.5) % 360)
    local ok, c = pcall(geo.cardinal, e.brg)
    if ok and type(c) == "string" then s = s .. " " .. c end
    dv[5]:set(s)
  else
    dv[5]:set("--")
  end
  if e.rssi then
    dv[6]:set(string.format("%.1f dB", e.snr))
    dv[6]:color(limit and grade(e.snr - limit) or C.text)
    dv[7]:set(e.rssi .. " dBm")
  else
    dv[6]:set("--"); dv[7]:set("--")
  end
  dv[8]:set(tostring(e.n))
  dv[9]:set(string.format(tr("%s ago"), fmt_ago(now - e.first)))
  dv[10]:set(string.format(tr("%s ago"), fmt_ago(now - e.last)))
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", e, {}
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 16) + 2 * PAD, CW // 2)
  ui.label(fit(title(e), CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16, C.text, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { tr("Key"), tr("Type"), tr("Farthest"), tr("Signal there"), tr("Bearing"),
                 tr("SNR"), tr("RSSI"), tr("Adverts"), tr("First heard"), tr("Last heard") }
  local step = LH12 + G
  -- one column of readings, or two when they would not fit a short, wide screen
  local cols = 1
  if y + #keys * step > H - M and CW >= text_w("0", 12) * 40 then cols = 2 end
  local per = (#keys + cols - 1) // cols
  local cw = (CW - 2 * PAD) // cols
  local kw = 0
  for _, k in ipairs(keys) do
    local w = text_w(k, 12)
    if w > kw then kw = w end
  end
  kw = math.min(kw, cw * 3 // 5) + PAD
  for i, k in ipairs(keys) do
    local cx = X0 + PAD + ((i - 1) // per) * cw
    local cy = y + ((i - 1) % per) * step
    ui.label(fit(k, kw - PAD, 12), cx, cy, 12, C.sub)
    dv[i] = ui.label("", cx + kw, cy, 12, C.text)
  end
  y = y + per * step + G

  local note
  if not e.name then
    note = tr("Not a contact, so its position is not known. It gets a distance once it is a contact with a position.")
  elseif not e.clat then
    note = tr("This contact has no position, so there is no distance.")
  elseif not e.dist then
    note = tr("This device had no position when the node was heard, so there is no distance.")
  end
  if note then
    local nw = CW - 2 * PAD
    local nl = ui.text_lines and ui.text_lines(note, nw, 12) or 2
    if y + nl * LH12 <= H - M then
      local l = ui.label(note, X0 + PAD, y, 12, C.sub); l:width(nw)
    end
  end
  paint_detail()
end

-- A row was pressed. From keys (a board without touch) it opens at once. From
-- a finger it opens on a double tap: two taps at about the same place within
-- DOUBLE_MS. One tap does nothing, and a touch that came with a swipe is not a
-- tap: without that, every swipe that starts on a row would open it.
row_press = function(kind, open)
  if kind == "long" then return end
  if not touch_board then open(); return end
  local now = sys.millis()
  if swiped_ms and down_ms and swiped_ms >= down_ms then tap_ms = nil; return end
  local x, y = down_x, down_y
  local known = type(x) == "number" and type(y) == "number"
      and type(tap_x) == "number" and type(tap_y) == "number"
  if tap_ms and now - tap_ms <= DOUBLE_MS and not (swiped_ms and swiped_ms >= tap_ms)
      and (not known or (math.abs(x - tap_x) <= 2 * LH12 and math.abs(y - tap_y) <= LH12)) then
    tap_ms = nil
    open()
  else
    tap_ms, tap_x, tap_y = now, x, y
  end
end

-- ---- input, on touch boards only --------------------------------------------
-- Up and down turn the page. The firmware reports a finger's swipe, the
-- trackball and the arrow keys alike, but they mean opposite things: a finger
-- drags the content (swipe up for what is below), the ball and the keys point
-- at where to go (down for what is below). A swipe during or just after a
-- touch on the page is taken to be the finger's.
local function on_input(ev)
  if closed or type(ev) ~= "table" then return end
  local now = sys.millis()
  local t = ev.type
  if t == "down" or t == "up" then
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then
      down_ms, down_x, down_y, moved = now, ev.x, ev.y, false
    elseif type(down_x) == "number" and type(ev.x) == "number"
        and (math.abs(ev.x - down_x) > BH or math.abs(ev.y - down_y) > BH) then
      moved = true
    end
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    swiped_ms = now
    finger = touching or (touch_ms ~= nil and now - touch_ms < TOUCH_MS)
  elseif t == "key" then
    dir = ev.key
  end
  local d
  if dir == "up" then d = -1 elseif dir == "down" then d = 1 else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  if mode == "main" then turn(d) end
end

-- ---- callbacks -------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  LH12, LH16 = ui.text_h(12), ui.text_h(16)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  BH = LH12 + 2 * PAD                              -- button height
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local caps = sys.caps and sys.caps() or {}
  if caps.touch then app.on_input = on_input; touch_board = true end
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  have_pos = my_pos() ~= nil
  local now = sys.millis()
  -- the adverts from before the app opened, oldest first (the log holds 16 frames)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      record(p, now - (p.ago_ms or 0))
    end
  end
  build_main()
  start_scan()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  local now = sys.millis()
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  if count == 0 then have_pos = my_pos() ~= nil end
  if need_scan and not scanning and now - scan_end >= RESCAN_MS then start_scan() end
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
