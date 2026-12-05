-- Route Flap (Lua): the nodes whose adverts keep arriving by a different route.
--
-- An advert carries its sender's key and arrives with the list of repeaters it
-- came through. A node whose adverts come by the same route each time has a
-- stable way to this radio; one whose route changes from advert to advert sits
-- behind links that come and go. The app counts, for each node heard
-- advertising, its adverts and how many of them came by another route than the
-- one before, and lists the nodes with the most changes first. Picking a node
-- shows its recent routes, newest first.
--
-- One advert is flooded and arrives as several copies by several routes within
-- a few seconds. The copies heard within BURST_MS count as one advert, and its
-- route is that of the first copy, the fastest way through. A change is counted
-- when that route differs from the previous advert's.
--
-- Receive-only: it never transmits and saves nothing. Keys are only shown as the
-- 8-character prefix the firmware hands out, and are not stored or sent.
-- Counting starts when the app opens (plus the adverts in the firmware's own
-- log). Nodes advertise rarely, so the app needs to stay open for hours to show
-- anything of use.
--
-- A hash is 1 to 4 bytes of the repeater's key. In a route a repeater is named
-- only when exactly one repeater or room contact matches its hash.
--
-- Large meshes: the list holds the MAXN nodes heard most recently, and the
-- hops of a route are named from the first MAXR repeater and room contacts;
-- both are bounded by the app's memory, and a repeater past MAXR shows as its
-- hash. Filter keeps the rows whose name or key contains the text typed (any
-- case); Sort steps through the orders, by name among them.
--
-- Input: everything that can be picked is one of the firmware's own cursor
-- stops (buttons, and row labels made pickable with on_press), so every board
-- drives it the way it drives the rest of the interface. On a board with a
-- touch screen the app also takes swipes: up or down turns the page (the
-- trackball and the arrow keys do the same there). A board without touch gets
-- no on_input, because the firmware would then hand its keys to the app and
-- they could no longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

-- Nodes kept; the one heard longest ago goes first. A node with two or three
-- routes takes about 0.9 KB, one with all HIST and MAXD routes of long paths
-- about 2 KB, so 100 nodes take 90 KB as a rule. Nodes advertise rarely, so few
-- of them fill their route history.
local MAXN = 100
local MAXR = 500                       -- repeater contacts kept for naming, about 110 bytes each
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local HIST = 8                         -- routes remembered per node
local MAXD = 12                        -- distinct routes counted per node
local BURST_MS = 30000                 -- copies this close together are one advert
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 60000                -- shortest gap between two name lookups
local NAME_MAX = 10                    -- bytes of a repeater's name shown in a route
local ADV = 4                          -- MeshCore payload type of an advert
local REP, ROOM = mesh.NODE_REPEATER or 2, mesh.NODE_ROOM or 3
local SORTS = { "changes", "recent", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local mode = "main"                    -- main, detail
local tab, order, count = {}, {}, 0
local dirty = true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local picked = {}                      -- the node drawn on each row
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local shown = {}                       -- label -> the text it shows, to skip needless redraws
local byfirst, reps_n = {}, 0          -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local reps_done = false
local scanning, need_scan, scan_end = false, false, 0
local det, dpage = nil, 0
local drows, drows_n, drow_y0 = {}, 1, 0
local dcol = {}
local d_title, d_title_w
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local build, build_detail, paint_detail

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

-- Shorten s to fit w pixels, cutting on a UTF-8 character boundary.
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

local function put(l, s)
  if shown[l] ~= s then shown[l] = s; l:set(s) end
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
    if det == v then det = nil end
  end
  -- lc: the name (the key until it is known) in lower case, for the filter
  -- and the name order
  e = { pk = pk, lc = pk, n = 0, chg = 0, nd = 0, last = t, seen = {}, hist = {} }
  dirty = true
  tab[pk] = e
  count = count + 1
  order[count] = e
  need_scan = true                     -- its name, if it is a contact
  return e
end

-- One received frame, heard at time t.
local function record(p, t)
  if p.type ~= ADV or not p.pubkey then return end
  local hops = p.hops or 0
  local r = p.route
  local flood = (r == 0 or r == 1)
  -- Only a flood carries the route it came by. Of the adverts routed directly
  -- only those with no hop left are used: sent to direct neighbours only.
  if not flood and hops ~= 0 then return end
  local e = entry(p.pubkey:lower(), t)
  local first = e.n == 0
  if not first and t - e.last < BURST_MS then
    e.last = t                           -- another copy of the same advert
    return
  end
  e.last = t
  e.n = e.n + 1
  local k = ""                           -- the empty route: heard directly
  local path = p.path
  if flood and type(path) == "table" and #path > 0 then
    k = table.concat(path, ">"):lower()
  end
  if not e.seen[k] and e.nd < MAXD then e.seen[k] = true; e.nd = e.nd + 1 end
  if k ~= e.cur then
    if not first then e.chg = e.chg + 1 end
    e.cur = k
    table.insert(e.hist, 1, { k = k, t = t })
    if #e.hist > HIST then e.hist[HIST + 1] = nil end
  end
  dirty = true
end

-- ---- names -----------------------------------------------------------------
-- One pass over the contact pages, a page per step, fills in the names of the
-- nodes in the list. The first pass also keeps the repeater and room contacts,
-- grouped by the first byte of their key, to name the hops of a route.
local function scan(off)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    local pk = c.pubkey
    if pk then
      pk = pk:lower()
      if not reps_done and (c.type == REP or c.type == ROOM) and reps_n < MAXR then
        local k = pk:sub(1, 2)
        local b = byfirst[k]
        if not b then b = {}; byfirst[k] = b end
        b[#b + 1] = pk
        b[#b + 1] = c.name or "?"
        reps_n = reps_n + 1
      end
      local e = tab[pk]
      if e and c.name and e.name ~= c.name then
        e.name, e.fit = c.name, nil
        e.lc = c.name:lower()
        dirty = true
      end
    end
  end
  if got == PAGE then
    timer.after(150, function() scan(off + got) end)
    return
  end
  scanning, scan_end, reps_done = false, sys.millis(), true
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- A hop as it is written in a route: the start of the repeater's name when
-- exactly one contact matches the hash, the hash otherwise.
-- A hop by name, cut to NAME_MAX bytes for a row; whole when full is set.
local function hop_short(h, full)
  local l = byfirst[h:sub(1, 2)]
  local n, name = 0, nil
  if l then
    for i = 1, #l, 2 do
      if l[i]:sub(1, #h) == h then
        n = n + 1
        if n == 1 then name = l[i + 1] end
      end
    end
  end
  if n ~= 1 or not name or name == "" then return h:upper() end
  if full or #name <= NAME_MAX then return name end
  local k = NAME_MAX
  while k > 1 and ((name:byte(k + 1) or 0) & 0xC0) == 0x80 do k = k - 1 end
  return name:sub(1, k)
end

local function route_text(k)
  if k == "" then return tr("direct") end
  local parts = {}
  for h in k:gmatch("[^>]+") do parts[#parts + 1] = hop_short(h) end
  return table.concat(parts, ">")
end

-- ---- main screen -----------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.lc ~= b.lc then return a.lc < b.lc end
  elseif m == "changes" then
    if a.chg ~= b.chg then return a.chg > b.chg end
    if a.n ~= b.n then return a.n > b.n end
  end
  if a.last ~= b.last then return a.last > b.last end
  return a.pk < b.pk
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The name label spans the whole row and is the row's cursor stop and tap
  -- target; the figures are drawn over its empty right-hand part.
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function() build_detail(picked[i]) end)
    end)
  end
  row.adv = ui.label("", col.x_adv, ry, 12, C.sub); row.adv:width(col.w_adv, "right")
  row.chg = ui.label("", col.x_chg, ry, 12, C.text); row.chg:width(col.w_chg, "right")
  if col.nd then
    row.nd = ui.label("", col.x_nd, ry, 12, C.sub); row.nd:width(col.w_nd, "right")
  end
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" or not sum_l then return end
  if dirty then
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
  local moving = 0
  for i = 1, count do
    if order[i].chg > 0 then moving = moving + 1 end
  end
  local s
  if count == 0 then s = tr("No advert heard yet")
  else s = string.format(tr("%d nodes, %d changed route"), count, moving) end
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  put(sum_l, fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  if head.m ~= m then
    head.m = m
    head.name:color(m == "name" and C.accent or C.sub)
    head.chg:color(m == "changes" and C.accent or C.sub)
    head.ago:color(m == "recent" and C.accent or C.sub)
  end
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    picked[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.name or e.pk, col.w_name, 12) end
        put(row.name, e.fit)
        put(row.adv, tostring(e.n))
        local cs = tostring(e.chg)
        if shown[row.chg] ~= cs then
          put(row.chg, cs)
          row.chg:color(e.chg == 0 and C.sub or (e.chg >= 3 and WARN or C.text))
        end
        if row.nd then put(row.nd, e.nd >= MAXD and (MAXD .. "+") or tostring(e.nd)) end
        put(row.ago, fmt_ago(now - e.last))
      else
        put(row.name, ""); put(row.adv, ""); put(row.chg, ""); put(row.ago, "")
        if row.nd then put(row.nd, "") end
      end
    end
  end
  if view_n > 0 then put(empty_l, "")
  elseif count > 0 then put(empty_l, tr("No node matches the filter."))
  else put(empty_l, tr("Listening. Nodes appear as their adverts arrive.")) end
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

-- A row of buttons from the left edge; returns the y below it.
local function button_row(y, labels, acts)
  local bx = X0
  for i, t in ipairs(labels) do
    local bw = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    if bx + bw > X0 + CW then bw = X0 + CW - bx end
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bw + G
  end
  return y + BH + G
end

build = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown, picked = {}, {}, {}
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

  -- columns, right to left: ago, distinct routes (when there is room), changes, adverts
  col = {}
  col.nd = CW >= text_w("0", 12) * 44
  col.w_ago = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_nd = math.max(text_w("12+", 12), text_w(tr("Routes"), 12)) + PAD
  col.w_chg = math.max(text_w("999", 12), text_w(tr("Chg"), 12)) + PAD
  col.w_adv = math.max(text_w("999", 12), text_w(tr("Adv"), 12)) + PAD
  local x = X0 + CW - PAD
  x = x - col.w_ago; col.x_ago = x
  if col.nd then x = x - col.w_nd; col.x_nd = x end
  x = x - col.w_chg; col.x_chg = x
  x = x - col.w_adv; col.x_adv = x
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Node"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("Adv"), col.x_adv, col.w_adv)
  head.chg = hd(tr("Chg"), col.x_chg, col.w_chg)
  if col.nd then hd(tr("Routes"), col.x_nd, col.w_nd) end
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

-- ---- a node's routes -------------------------------------------------------
local build_path

local function make_drow(i)
  local ry = drow_y0 + (i - 1) * row_h + G
  local row = {}
  row.route = ui.label("", dcol.x_route, ry, 12, C.text)
  -- a row shows only as much of a route as fits: picking it (a double tap on a
  -- touch screen) shows the route whole
  if row.route.on_press then
    row.route:width(dcol.w_route)
    row.route:on_press(function(kind)
      row_press(kind, function()
        local x = drows[i] and drows[i].h
        if x then build_path(x.k) end
      end)
    end)
  end
  row.ago = ui.label("", dcol.x_ago, ry, 12, C.sub); row.ago:width(dcol.w_ago, "right")
  drows[i] = row
  return row
end

paint_detail = function()
  if mode ~= "detail" then return end
  local e = det
  if not e then build(); return end      -- the node was dropped from the list
  local hist = e.hist
  local n = #hist
  local pages = math.max(1, (n + drows_n - 1) // drows_n)
  if dpage > pages - 1 then dpage = pages - 1 end
  if dpage < 0 then dpage = 0 end
  local s = string.format(tr("%s: %d adverts, %d changes"), e.name or e.pk, e.n, e.chg)
  if pages > 1 then s = string.format("%d/%d  %s", dpage + 1, pages, s) end
  put(d_title, fit(s, d_title_w, 12))
  local now = sys.millis()
  for i = 1, drows_n do
    local hrec = hist[dpage * drows_n + i]
    local row = drows[i]
    if hrec and not row then row = make_drow(i) end
    if row then
      if hrec then
        if row.h ~= hrec then
          row.h = hrec
          put(row.route, fit(route_text(hrec.k), dcol.w_route, 12))
        end
        put(row.ago, fmt_ago(now - hrec.t))
      else
        row.h = nil
        put(row.route, ""); put(row.ago, "")
      end
    end
  end
end

local function dturn(d)
  dpage = dpage + d
  paint_detail()
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dpage = "detail", e, 0
  ui.clear()
  sum_l = nil
  rows, drows, shown = {}, {}, {}
  local y = M

  -- first line: the node and its counts; second line: the buttons
  d_title_w = CW - 2 * PAD
  d_title = ui.label("", X0 + PAD, y, 12, C.accent)
  y = y + LH12 + G
  y = button_row(y, { tr("Back"), "<", ">" },
                 { build, function() dturn(-1) end, function() dturn(1) end })

  -- columns: the route, and when the node's adverts began to arrive by it
  dcol = {}
  dcol.w_ago = math.max(text_w("59m", 12), text_w(tr("Since"), 12)) + G
  dcol.x_ago = X0 + CW - PAD - dcol.w_ago
  dcol.x_route = X0 + PAD
  dcol.w_route = dcol.x_ago - dcol.x_route - G
  ui.label(fit(tr("Route, newest first"), dcol.w_route, 12), dcol.x_route, y, 12, C.sub)
  local l = ui.label(tr("Since"), dcol.x_ago, y, 12, C.sub); l:width(dcol.w_ago, "right")
  y = y + LH12 + G

  drows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, drows_n * row_h + 2 * G, C.panel, G) end
  drow_y0 = y + G
  paint_detail()
end

-- One route whole, on a screen of its own: every hop by its full name, wrapped
-- over as many lines as it takes. The page scrolls when that is more than fits.
build_path = function(k)
  if not ui.clear then return end              -- older firmware cannot swap screens
  local back_page = dpage
  mode = "path"
  ui.clear()
  sum_l = nil
  rows, drows, shown = {}, {}, {}
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 16) + 2 * PAD, CW)
  ui.button(back, X0, y, bw, BH, function()
    if ui.scroll then ui.scroll(false) end
    if det then
      build_detail(det)
      dpage = back_page
      paint_detail()
    else
      build()
    end
  end)
  y = y + BH + G
  local parts = {}
  for h in k:gmatch("[^>]+") do parts[#parts + 1] = hop_short(h, true) end
  local s = tr("direct")
  if #parts > 0 then s = string.format(tr("%d hops: %s"), #parts, table.concat(parts, " > ")) end
  local w = CW - 2 * PAD
  local l = ui.label(s, X0 + PAD, y, 12, C.text); l:width(w)
  if ui.scroll and ui.text_lines and y + ui.text_lines(s, w, 12) * LH12 > H - M then ui.scroll(true) end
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
  if mode == "main" then turn(d) elseif mode == "detail" then dturn(d) end
end

-- ---- callbacks -------------------------------------------------------------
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
  local now = sys.millis()
  -- the adverts from before the app opened, oldest first (the log holds 16 frames)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      record(p, now - (p.ago_ms or 0))
    end
  end
  build()
  start_scan()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  local now = sys.millis()
  if need_scan and not scanning and now - scan_end >= RESCAN_MS then start_scan() end
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
