-- Advert Log (Lua): the nodes heard advertising, and which of them are new.
--
-- An advert is the one frame that carries its sender's key, so it both names a
-- node and shows it was audible from here. This app lists each node whose advert
-- arrives: signal, hops and when it was last heard. A node is marked "new" when
-- its key was not among the contacts at the moment the app opened, whether or
-- not the device has since added it. Nodes that answered a discovery probe from
-- another app this session are listed too.
--
-- Distance: where a node is a contact with a position, the list and the card
-- give how far it is from here and in which direction. "Here" is the live GPS
-- fix when there is one, otherwise the position set for this node; without
-- either, or for a node with no known position, there is no distance. For a
-- node heard through repeaters this is the distance to the node itself, not
-- the length of the route.
--
-- Receive-only: it never transmits and saves nothing. Keys are only shown as the
-- 8-character prefix the firmware hands out, and are not stored or sent.
--
-- Contacts can number 2000, too many names to keep in memory. The app keeps the
-- key prefixes only, as integers, and reads the contact pages again when it
-- needs the name or the position of a node in the list.
--
-- Large meshes: the list holds the MAXN nodes heard most recently, bounded by
-- the app's memory. Filter keeps the rows whose name or key contains the text
-- typed (any case); Sort steps through the orders, by name among them.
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

-- Nodes kept; the one heard longest ago goes first. A node takes about 0.5 KB
-- (its figures, its name and the texts made from it), so 150 take 75 KB; 150 is
-- also what one sort can order within a callback's budget.
local MAXN = 150
-- Contact key prefixes kept, 16 bytes each as a table key (32 KB). The firmware
-- holds 2000 contacts at most.
local MAXB = 2048
local PROBE_NEW = 20                   -- probe answers added to a full list per reading
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 30000                -- shortest gap between two name lookups
local PROBE_MS = 10000                 -- how often the probe answers are read
local DIST_MS = 30000                  -- how often the distances are worked out again
local DIST_STEP = 10                   -- metres a distance must change by to be redrawn
local ADV = 4                          -- MeshCore payload type of an advert
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SORTS = { "recent", "new", "snr", "name", "dist" }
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
local base, base_n, base_done = {}, 0, false   -- contact key prefixes when the app opened
local nnew = 0                         -- nodes in the list marked new
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local scanning, need_scan, scan_end = false, false, 0
local probe_at = 0
local dist_at = 0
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

-- ---- distances ------------------------------------------------------------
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

-- Work out, from where this device is now, the distance and bearing of every
-- node in the list whose position is known.
local function measure_all()
  if not geo then return end
  local la, lo = my_pos()
  if not la then return end
  for i = 1, count do
    local e = order[i]
    if e.clat then
      local ok, d = pcall(geo.distance, la, lo, e.clat, e.clon)
      if ok and type(d) == "number" and (not e.dist or math.abs(d - e.dist) >= DIST_STEP) then
        e.dist = d
        local okb, b = pcall(geo.bearing, la, lo, e.clat, e.clon)
        e.brg = okb and type(b) == "number" and b or nil
        dirty = true
      end
    end
  end
end

-- ---- the list --------------------------------------------------------------
local function is_new(e) return base_done and not base[e.kn] end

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
  e = { pk = pk, kn = tonumber(pk, 16) or 0, n = 0, first = t, last = t }
  tab[pk] = e
  count = count + 1
  order[count] = e
  need_scan = true                     -- its name, if it is or becomes a contact
  dirty = true
  return e
end

-- One received frame, heard at time t.
local function record(p, t)
  if p.type ~= ADV or not p.pubkey then return end
  local e = entry(p.pubkey:lower(), t)
  e.n = e.n + 1
  if t < e.first then e.first = t end
  if t >= e.last or not e.rssi then
    e.last = t
    e.rssi, e.snr, e.hops, e.via = p.rssi, p.snr, p.hops or 0, p.last_hop
  end
  dirty = true
end

-- Nodes that answered a discovery probe this session. This app sends none; the
-- answers are there when another app (Wardrive, for one) has probed.
local function read_probes(now)
  if not mesh.discovered then return end
  local ok, hits = pcall(mesh.discovered)
  if not ok or type(hits) ~= "table" then return end
  -- Making room in a full list is a search of the whole list, so only so many
  -- answers are added per reading; the rest follow at the next ones.
  local made = 0
  for i = 1, math.min(#hits, MAXN) do
    local h = hits[i]
    local pk = h.pubkey and h.pubkey:lower()
    if pk and not tab[pk] then
      if made < PROBE_NEW then made = made + 1 else pk = nil end
    end
    if pk then
      local t = now - (h.last_ms_ago or 0)
      local e = entry(pk, t)
      if not e.probed then e.probed = true; dirty = true end
      e.their = h.their_snr
      local f = now - (h.first_ms_ago or h.last_ms_ago or 0)
      if f < e.first then e.first = f end
      if t > e.last or not e.rssi then
        if t > e.last then e.last = t end
        e.rssi, e.snr, e.hops, e.via = h.rssi, h.snr, h.hops or 0, nil
        dirty = true
      end
    end
  end
end

-- ---- contacts --------------------------------------------------------------
-- One pass over the contact pages, a page per step. Every pass fills in the name,
-- type and position of the nodes in the list; the first pass also records which keys were
-- contacts when the app opened.
local function scan(off, first)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    local pk = c.pubkey
    if pk then
      pk = pk:lower()
      if first then
        local kn = tonumber(pk, 16)
        if kn and not base[kn] and base_n < MAXB then
          base[kn] = true
          base_n = base_n + 1
        end
      end
      local e = tab[pk]
      if e and c.name and (e.name ~= c.name or e.ctype ~= c.type) then
        e.name, e.ctype, e.fit, e.lc = c.name, c.type, nil, nil
        dirty = true
      end
      if e then
        local la, lo = c.lat, c.lon
        if la and lo and not ((c.lat_e6 or 0) == 0 and (c.lon_e6 or 0) == 0)
            and not (la == 0 and lo == 0) then
          if e.clat ~= la or e.clon ~= lo then
            e.clat, e.clon, e.dist, e.brg = la, lo, nil, nil
          end
        end
      end
    end
  end
  if got == PAGE then
    timer.after(first and 80 or 150, function() scan(off + got, first) end)
    return
  end
  scanning, scan_end = false, sys.millis()
  measure_all()
  dist_at = scan_end
  if first then
    base_done = true
    for i = 1, count do order[i].fit, order[i].lc = nil, nil end
    dirty = true
  end
end

local function start_scan(first)
  scanning, need_scan = true, false
  scan(0, first)
end

-- ---- main screen -----------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  elseif m == "new" then
    if a.nw ~= b.nw then return a.nw end
  elseif m == "snr" then
    local sa, sb = a.snr or -999, b.snr or -999
    if sa ~= sb then return sa > sb end
  elseif m == "dist" then
    local da, db = a.dist or -1, b.dist or -1
    if da ~= db then return da > db end
  end
  if a.last ~= b.last then return a.last > b.last end
  return a.pk < b.pk
end

local function title(e)
  local s = e.name or e.pk
  if is_new(e) then s = tr("new") .. " " .. s end
  return s
end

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
  if col.dist then
    row.dist = ui.label("", col.x_dist, ry, 12, C.text); row.dist:width(col.w_dist, "right")
  end
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  if col.rssi then
    row.rssi = ui.label("", col.x_rssi, ry, 12, C.sub); row.rssi:width(col.w_rssi, "right")
  end
  row.hops = ui.label("", col.x_hops, ry, 12, C.text); row.hops:width(col.w_hops, "right")
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" then return end
  if dirty then
    nnew = 0
    for i = 1, count do
      local e = order[i]
      e.nw = base_done and not base[e.kn]              -- as is_new, kept for the sort
      if e.nw then nnew = nnew + 1 end
      if not e.lc then
        e.lc = title(e):lower()                        -- what the filter looks in
        e.sname = (e.name or e.pk):lower()             -- what the name order goes by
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
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local now = sys.millis()
  local s
  if base_done then s = string.format(tr("%d nodes, %d new"), count, nnew)
  else s = string.format(tr("%d nodes, reading contacts"), count) end
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.name:color((m == "new" or m == "name" or (m == "dist" and not head.dist)) and C.accent or C.sub)
  head.snr:color(m == "snr" and C.accent or C.sub)
  if head.dist then head.dist:color(m == "dist" and C.accent or C.sub) end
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
        row.name:color(is_new(e) and C.accent or C.text)
        if row.dist then
          row.dist:set(fmt_km(e.dist))
          row.dist:color(e.dist and C.text or C.sub)
        end
        if e.rssi then
          row.snr:set(string.format("%.1f", e.snr))
          row.snr:color(limit and grade(e.snr - limit) or C.text)
          if row.rssi then row.rssi:set(tostring(e.rssi)) end
          row.hops:set(tostring(e.hops))
        else
          row.snr:set("--"); row.snr:color(C.sub)
          if row.rssi then row.rssi:set("--") end
          row.hops:set("--")
        end
        row.ago:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.snr:set(""); row.hops:set(""); row.ago:set("")
        if row.rssi then row.rssi:set("") end
        if row.dist then row.dist:set("") end
      end
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif count > 0 then empty_l:set(tr("No node matches the filter."))
  else empty_l:set(tr("Listening. Nodes appear as their adverts arrive.")) end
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

  -- columns, right to left: ago, hops, RSSI (on a wide page), SNR, distance
  -- (on all but a narrow page); the name takes the rest
  col = {}
  col.w_ago  = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_hops = math.max(text_w("63", 12), text_w(tr("Hops"), 12)) + PAD
  col.w_rssi = math.max(text_w("-120", 12), text_w(tr("RSSI"), 12)) + PAD
  col.w_snr  = math.max(text_w("-12.5", 12), text_w(tr("SNR"), 12)) + PAD
  col.w_dist = math.max(text_w("999.9", 12), text_w("km", 12)) + PAD
  -- An optional column is shown where the name keeps enough room beside it,
  -- measured from the widths themselves: the distance first, then the RSSI.
  local room = CW - 2 * PAD - G - col.w_ago - col.w_hops - col.w_snr
  local cw0 = text_w("0", 12)
  col.dist = geo ~= nil and room - col.w_dist >= cw0 * 12
  if col.dist then room = room - col.w_dist end
  col.rssi = room - col.w_rssi >= cw0 * 18
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_hops = col.x_ago - col.w_hops
  col.x_rssi = col.rssi and (col.x_hops - col.w_rssi) or col.x_hops
  col.x_snr = col.x_rssi - col.w_snr
  col.x_dist = col.dist and (col.x_snr - col.w_dist) or col.x_snr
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
  if col.dist then head.dist = hd("km", col.x_dist, col.w_dist) end
  head.snr = hd(tr("SNR"), col.x_snr, col.w_snr)
  if col.rssi then hd(tr("RSSI"), col.x_rssi, col.w_rssi) end
  hd(tr("Hops"), col.x_hops, col.w_hops)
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
  if not base_done then dv[3]:set(tr("checking")); dv[3]:color(C.sub)
  elseif base[e.kn] then dv[3]:set(tr("yes")); dv[3]:color(C.text)
  elseif e.name then dv[3]:set(tr("added since")); dv[3]:color(C.accent)
  else dv[3]:set(tr("no")); dv[3]:color(C.accent) end
  dv[4]:set(tostring(e.n))
  if e.rssi then
    dv[5]:set(string.format("%.1f dB", e.snr))
    dv[5]:color(limit and grade(e.snr - limit) or C.text)
    dv[6]:set(e.rssi .. " dBm")
    if e.hops == 0 then dv[7]:set(tr("direct"))
    elseif e.via then dv[7]:set(string.format(tr("%d, via %s"), e.hops, e.via))
    else dv[7]:set(tostring(e.hops)) end
  else
    dv[5]:set("--"); dv[6]:set("--"); dv[7]:set("--")
  end
  dv[8]:set(string.format(tr("%s ago"), fmt_ago(now - e.first)))
  dv[9]:set(string.format(tr("%s ago"), fmt_ago(now - e.last)))
  if dv[10] then
    if e.dist then
      local s = fmt_km(e.dist) .. " km"
      if e.brg then
        s = s .. string.format(", %d", math.floor(e.brg + 0.5) % 360)
        local ok, c = pcall(geo.cardinal, e.brg)
        if ok and type(c) == "string" then s = s .. " " .. c end
      end
      dv[10]:set(s)
    elseif e.clat then
      dv[10]:set(tr("no position here"))
    else
      dv[10]:set("--")
    end
  end
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", e, {}
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(title(e), CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16,
           is_new(e) and C.accent or C.text, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { tr("Key"), tr("Type"), tr("In contacts"), tr("Adverts"), tr("SNR"), tr("RSSI"),
                 tr("Hops"), tr("First heard"), tr("Last heard") }
  if geo then keys[#keys + 1] = tr("Distance") end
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
  if e.probed and e.their then
    note = string.format(tr("Answered a discovery probe; it heard this radio at %.1f dB."), e.their)
  elseif e.probed then
    note = tr("Answered a discovery probe.")
  elseif not e.name then
    note = tr("An advert's name is not available to apps; a node shows its name once it is a contact.")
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
  local now = sys.millis()
  -- the adverts from before the app opened, oldest first (the log holds 16 frames)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      record(p, now - (p.ago_ms or 0))
    end
  end
  read_probes(now)
  probe_at = now
  build_main()
  start_scan(true)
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
  if now - probe_at >= PROBE_MS then
    probe_at = now
    read_probes(now)
  end
  if need_scan and not scanning and now - scan_end >= RESCAN_MS then start_scan(false) end
  if now - dist_at >= DIST_MS then
    dist_at = now
    measure_all()                        -- this device may have moved
  end
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
