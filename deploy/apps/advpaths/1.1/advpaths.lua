-- Advert Paths (Lua): the routes each node's adverts take to reach this radio.
--
-- A flooded advert arrives with the sender's key and the list of repeaters it
-- came through. This app keeps, for each node, every distinct route seen, with
-- how many adverts used it and when it was last used. The first screen lists
-- the nodes; picking one lists its routes, most used first; picking a route
-- lists its repeaters in order, from the node's side to the one this radio
-- heard, with names where a contact matches.
--
-- It shows whether a node arrives by one steady route or several, and when
-- that changes.
--
-- Receive-only: it never transmits, saves nothing and needs no permission. It
-- uses the 8-character key prefix, the hop count and the path of each advert,
-- kept in memory while it is open.
--
-- A node is shown by its contact name when it is a contact, by its key prefix
-- otherwise. A hash is 1 to 4 bytes of a repeater's key; a name is shown only
-- when exactly one repeater or room contact matches it. An advert that was not
-- flooded carries no route: it is counted as heard directly when it has no
-- hops left, and ignored otherwise.
--
-- Large meshes: the list holds the MAXS nodes heard most recently, with MAXPT
-- routes among them, and hop names come from the first MAXR repeater and room
-- contacts (a repeater past those is shown by its hash); all are bounded by
-- the app's memory. Filter keeps the nodes whose name, or key prefix when
-- that is what the row shows, contains the text typed (any case); Sort steps
-- through the orders: adverts, name, last heard.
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
local app = {}

-- A node costs about 0.35 KB, a route 0.17 KB and a kept contact 0.11 KB, so
-- 150 nodes (52 KB), 240 routes (41 KB) and 500 contacts (55 KB) come to about
-- 150 KB of the app's 256 KB. 150 is also what one sort per paint can take.
local MAXS = 150                       -- nodes kept; the one heard longest ago goes first
local MAXP = 8                         -- routes kept per sender; the one used longest ago goes first
local MAXPT = 240                      -- routes kept in all
local MAXR = 500                       -- repeater and room contacts kept for naming
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local NAME_MAX = 10                    -- bytes of a repeater name shown in a route row
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local ADV  = 4                         -- MeshCore payload type: advert
local RESCAN_MS = 60000                -- shortest gap between two passes over the contacts
local DIRECT = tr("(heard directly)")
local SORTS = { "count", "name", "recent" }
local HEAD = { count = 2, name = 0, recent = 1 }   -- the heading each order goes by; 0 is the name

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local senders, by_name, ns = {}, {}, 0   -- the nodes; by_name is keyed by key prefix
local sdirty = true
local sort_i = 1
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local np_all = 0                       -- routes kept, over every node
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}             -- column positions, column heading labels
local sum_l, sum_w, empty_l
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local c_off, first_pass = 0, true      -- the contacts pass under way
local c_kept = 0
local scanning, unnamed, scan_end = false, false, 0
local cur_s, plist                     -- the sender on screen, their routes in order
local cur_p, hops                      -- the route on screen, its hop hashes
local build_main, build_sender, build_route, paint

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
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

-- ---- names -----------------------------------------------------------------
-- The name for a hop hash: the contact's when exactly one repeater or room
-- matches, a count when several do, nothing when none does.
local function hop_name(h)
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
  if n == 1 then return name end
  if n > 1 then return string.format(tr("(%d known)"), n) end
  return tr("(not a contact)")
end

-- One pass over the contacts, 100 per step. The first pass also files the
-- repeaters and rooms for hop names. Every pass names the nodes on the list
-- that are contacts; a node first heard after a pass is named by the next one.
local function scan()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.name then
      local pk = c.pubkey:lower()
      local s = by_name[pk]
      if s and not s.name then
        s.name = c.name
        s.lc = c.name:lower()
        sdirty = true
      end
      if first_pass and c_kept < MAXR and (c.type == REP or c.type == ROOM) then
        c_kept = c_kept + 1
        local b = pk:sub(1, 2)
        local l = byfirst[b]
        if not l then l = {}; byfirst[b] = l end
        l[#l + 1] = pk; l[#l + 1] = c.name
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then timer.after(150, scan); return end
  scanning, first_pass, c_off = false, false, 0
  scan_end = sys.millis()
end

local function start_scan()
  if scanning or closed then return end
  scanning, unnamed, c_off = true, false, 0
  scan()
end

-- ---- counting --------------------------------------------------------------
-- One advert, received at time t (ms). Only the key prefix, the hop count and
-- the path are used.
local function record(p, t)
  if p.type ~= ADV or not p.pubkey then return end
  local path = p.path
  local nh = p.hops or 0
  if not path and nh ~= 0 then return end   -- routed directly, still on its way: no route to report
  local who = p.pubkey:lower()
  local s = by_name[who]
  if not s then
    -- a full list, or every route place taken: the node heard longest ago goes
    if ns >= MAXS or np_all >= MAXPT then
      local vi = 1
      for i = 2, ns do
        if senders[i].last < senders[vi].last then vi = i end
      end
      local v = table.remove(senders, vi)
      by_name[v.pk] = nil
      ns = ns - 1
      np_all = np_all - v.np
      if v == cur_s then cur_s = nil end
    end
    -- lc is the lower-case copy of what the row shows: what the filter looks in
    -- and what the name order goes by
    s = { pk = who, lc = who, n = 0, last = t, paths = {}, np = 0, dirty = true }
    ns = ns + 1
    senders[ns] = s
    by_name[who] = s
    unnamed = true
  end
  s.n = s.n + 1
  s.last = t
  s.dirty, sdirty = true, true

  local key = ""
  if path and nh > 0 and #path > 0 then key = table.concat(path, ">") end
  local p = s.paths[key]
  if not p then
    -- with every route place taken, this node gives up its oldest for the new one
    if s.np >= MAXP or (np_all >= MAXPT and s.np > 0) then
      local vk, vt
      for k, v in pairs(s.paths) do
        if not vt or v.last < vt then vk, vt = k, v.last end
      end
      if s.paths[vk] == cur_p then cur_p = nil end
      s.paths[vk] = nil
      s.np = s.np - 1
      np_all = np_all - 1
    end
    p = { key = key, hops = key == "" and 0 or nh, n = 0, last = t }
    s.paths[key] = p
    s.np = s.np + 1
    np_all = np_all + 1
  end
  p.n = p.n + 1
  p.last = t
end

-- ---- shared screen parts ---------------------------------------------------
-- The top line of a screen: a text on the left, buttons on the right. Returns
-- the label, the width left for its text, and the y below the line.
local function top_line(y, names, acts, size)
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  local lh = ui.text_h(size)
  local l = ui.label("", X0 + PAD, y + (BH - lh) // 2, size, C.text, size > 12)
  local bx = X0 + CW - total + G
  for i, t in ipairs(names) do
    ui.button(t, bx, y, bws[i], BH, acts[i])
    bx = bx + bws[i] + G
  end
  return l, CW - total - 2 * PAD, y + math.max(BH, lh) + G
end

local function turn(d)
  page = page + d
  paint()
end

-- The Sort button, on the first screen.
local function next_sort()
  sort_i = sort_i % #SORTS + 1
  sdirty, page = true, 0
  paint()
end

-- The Filter button: a text prompt. An empty text shows every row again.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    filter = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    sdirty, page = true, 0
    paint()
  end, FILTER_MAX)
end

-- The line of a list's buttons (Filter and Sort where the list has them, then
-- the two page buttons) and its summary. Where the summary would not fit
-- beside the buttons, it goes on a line of its own under them. Sets sum_l and
-- sum_w; returns the y below.
local function tools_line(y, names, acts)
  names[#names + 1] = "<"; acts[#acts + 1] = function() turn(-1) end
  names[#names + 1] = ">"; acts[#acts + 1] = function() turn(1) end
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
    return y + BH + G
  end
  y = y + BH + G
  sum_w = CW - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y, 12, C.text)
  return y + LH12 + G
end

-- Start a screen: the title line with a Back button (or none), then the line of
-- the list's buttons and summary; tools adds Filter and Sort to the page
-- buttons. Returns the y below them.
local function screen(title, back, tools)
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y = M
  if title then
    local tl, tw
    tl, tw, y = top_line(y, { tr("Back") }, { back }, 16)
    tl:color(C.accent)
    tl:set(fit(title, tw, 16))
  end
  local names, acts = {}, {}
  if tools then
    if ui.input then names[1], acts[1] = tr("Filter"), ask_filter end
    names[#names + 1] = tr("Sort"); acts[#acts + 1] = next_sort
  end
  return tools_line(y, names, acts)
end

-- Lay out up to three right-aligned figure columns (given right to left as
-- heading and widest text) and the name column, then the rows' panel.
local function columns(y, name_head, figs)
  col = { x = {}, w = {} }
  head = {}
  local x = X0 + CW - PAD
  for i, f in ipairs(figs) do
    local w = math.max(text_w(f[2], 12), text_w(f[1], 12)) + (i == 1 and G or PAD)
    x = x - w
    col.x[i], col.w[i] = x, w
    local l = ui.label(f[1], x, y, 12, C.sub)
    l:width(w, "right")
    head[i] = l
  end
  col.n = #figs
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G
  head.name = ui.label(fit(name_head, col.w_name, 12), col.x_name, y, 12, C.sub)
  y = y + LH12 + G
  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
end

-- Show which column the list is sorted by: heading k of columns(), 0 for the
-- name, in the accent colour.
local function accent(k)
  head.name:color(k == 0 and C.accent or C.sub)
  for i = 1, col.n do head[i]:color(k == i and C.accent or C.sub) end
end

-- A row: a name label, pickable when pick is given (it then spans the row and is
-- its cursor stop and tap target), and the figure labels drawn over it.
local function make_row(i, pick)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = { f = {} }
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  if pick then
    row.name:width(CW - 2 * PAD)
    if row.name.on_press then
      row.name:on_press(function(kind)
        row_press(kind, function() pick(shown[i]) end)
      end)
    end
  end
  for k = 1, col.n do
    row.f[k] = ui.label("", col.x[k], ry, 12, k == 1 and C.sub or C.text)
    row.f[k]:width(col.w[k], "right")
  end
  rows[i] = row
  return row
end

-- Draw one page of a list. text(item) returns the name and the figures, right
-- to left as in columns().
local function draw(list, n, pick, text)
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  for i = 1, rows_n do
    local it = list[page * rows_n + i]
    local row = rows[i]
    if it and not row then row = make_row(i, pick) end
    shown[i] = it
    if row then
      if it then
        local name, a, b, c = text(it, page * rows_n + i)
        row.name:set(fit(name, col.w_name, 12))
        if row.f[1] then row.f[1]:set(a or "") end
        if row.f[2] then row.f[2]:set(b or "") end
        if row.f[3] then row.f[3]:set(c or "") end
      else
        row.name:set("")
        for k = 1, col.n do row.f[k]:set("") end
      end
    end
  end
  return pages
end

local function summary(s, pages)
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
end

-- ---- the three screens -----------------------------------------------------
local function s_before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.lc ~= b.lc then return a.lc < b.lc end
  elseif m == "recent" then
    if a.last ~= b.last then return a.last > b.last end
  elseif a.n ~= b.n then
    return a.n > b.n
  end
  return a.pk < b.pk
end

local function p_before(a, b)
  if a.n ~= b.n then return a.n > b.n end
  return a.key < b.key
end

-- A hop as the routes list shows it: the repeater's name, cut short so that
-- several fit on a row, when exactly one repeater or room matches; the hash
-- otherwise. The route's own screen gives the full names.
local function hop_short(h)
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
  if n ~= 1 then return h end
  if #name > NAME_MAX then
    local k = NAME_MAX
    while k > 1 and ((name:byte(k + 1) or 0) & 0xC0) == 0x80 do k = k - 1 end
    name = name:sub(1, k)
  end
  return name
end

local function route_text(p)
  if p.key == "" then return DIRECT end
  local t, n = {}, 0
  for h in p.key:gmatch("[^>]+") do n = n + 1; t[n] = hop_short(h) end
  return table.concat(t, ">")
end

local function paint_main()
  if sdirty then
    table.sort(senders, s_before)
    view_n = 0
    for i = 1, ns do
      local s = senders[i]
      if filter == "" or s.lc:find(filter, 1, true) then
        view_n = view_n + 1
        view[view_n] = s
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    sdirty = false
  end
  accent(HEAD[SORTS[sort_i]])
  local now = sys.millis()
  local pages = draw(view, view_n, build_sender, function(s)
    return s.name or s.pk, fmt_ago(now - s.last), tostring(s.n), tostring(s.np)
  end)
  local t = string.format(tr("%d nodes"), ns)
  if filter ~= "" then t = string.format(tr("\"%s\": %d of %d"), filter, view_n, ns) end
  summary(t, pages)
  if view_n > 0 then empty_l:set("")
  elseif ns > 0 then empty_l:set(tr("No node matches the filter."))
  else empty_l:set(tr("No advert heard yet.")) end
end

local function paint_sender()
  local s = cur_s
  if not s then build_main(); return end           -- the node was dropped from the list
  if s.dirty or not plist then
    s.dirty = false
    plist = {}
    local n = 0
    for _, p in pairs(s.paths) do n = n + 1; plist[n] = p end
    table.sort(plist, p_before)
  end
  local now = sys.millis()
  local pages = draw(plist, #plist, build_route, function(p)
    return route_text(p), fmt_ago(now - p.last), tostring(p.n), tostring(p.hops)
  end)
  summary(string.format(tr("%d adverts, %d routes"), s.n, #plist), pages)
  empty_l:set("")
end

local function paint_route()
  local p = cur_p
  if not p or not cur_s then build_main(); return end   -- the route was dropped
  local pages = draw(hops, #hops, nil, function(h, k)
    return string.format("%d  %s  %s", k, h, hop_name(h))
  end)
  local s = string.format(tr("%d adverts, %s ago"), p.n, fmt_ago(sys.millis() - p.last))
  summary(s, pages)
  if #hops > 0 then empty_l:set("")
  else empty_l:set(tr("No repeater in between: these adverts were heard straight from the node.")) end
end

paint = function()
  if mode == "sender" then paint_sender()
  elseif mode == "route" then paint_route()
  else paint_main() end
end

build_main = function()
  mode, cur_s, cur_p, plist = "main", nil, nil, nil
  local y = screen(nil, nil, true)
  columns(y, tr("Node"), { { tr("Ago"), "59m" }, { tr("Adv"), "9999" }, { tr("Routes"), "99" } })
  sdirty = true
  paint()
end

build_sender = function(s)
  if not s or not ui.clear then return end   -- older firmware cannot swap screens
  mode, cur_s, cur_p, plist = "sender", s, nil, nil
  local y = screen(s.name or s.pk, build_main)
  columns(y, tr("Route"), { { tr("Ago"), "59m" }, { tr("Adv"), "9999" }, { tr("Hops"), "63" } })
  paint()
end

build_route = function(p)
  if not p or not cur_s then return end
  mode, cur_p = "route", p
  hops = {}
  for h in p.key:gmatch("[^>]+") do hops[#hops + 1] = h end
  local who = cur_s
  local title = string.format(tr("%s, %d hops"), who.name or who.pk, p.hops)
  local y = screen(title, function() build_sender(who) end)
  columns(y, tr("Repeaters, node's side first"), {})
  paint()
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
  turn(d)                              -- every screen is a paged list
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
  -- adverts heard before the app opened, oldest first
  local now = sys.millis()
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
  if unnamed and not scanning and sys.millis() - scan_end >= RESCAN_MS then start_scan() end
  paint()
end

function app.on_close()
  closed = true
end

return app
