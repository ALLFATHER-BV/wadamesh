-- Mesh Depth (Lua): how many hops away each node is.
--
-- An advert carries its sender's key and arrives with the number of repeaters it
-- came through. The same node's adverts arrive by several routes, so the app
-- keeps, for each node heard advertising, the fewest and the most hops seen. The
-- list puts the nodes in order of distance; the other view counts the nodes at
-- each distance as bars, which shows how deep the mesh is from here.
--
-- The fewest hops is the node's distance. A node at 0 was heard directly.
--
-- Receive-only: it never transmits and saves nothing. Keys are only shown as the
-- 8-character prefix the firmware hands out, and are not stored or sent.
-- Counting starts when the app opens (plus the adverts in the firmware's own
-- log), so the picture fills in as adverts arrive.
--
-- Large meshes: the app holds the MAXN nodes heard most recently, bounded by
-- the app's memory. Filter keeps the rows of the list whose name or key
-- contains the text typed (any case); the bars keep counting every node held.
-- Sort steps through the orders, by name among them. There is a bar for every
-- distance from 0 to 31 hops, and one for 32 and more; the bars shown run from
-- 0 to the farthest node held (never fewer than 0 to 8), and what does not fit
-- the screen is paged with < and >.
--
-- Input: every control is a firmware button, so every board drives it the way
-- it drives the rest of the interface. On a board with a touch screen the app
-- also takes swipes: up or down turns the page, of the list or of the bars (the trackball and
-- the arrow keys do the same there). A board without touch gets no on_input,
-- because the firmware would then hand its keys to the app and they could no
-- longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

-- Nodes kept; the one heard longest ago goes first. A node takes about 0.4 KB
-- (its figures, its name and the texts made from it), so 150 take 60 KB; 150 is
-- also what one sort can order within a callback's budget.
local MAXN = 150
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 60000                -- shortest gap between two name lookups
local ADV = 4                          -- MeshCore payload type of an advert
local MAXB = 33                        -- bars at most: 0 to 31 hops, then "32+"
local MINB = 9                         -- bars shown at least: 0 to 8 hops
local SORTS = { "near", "far", "recent", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local screen = "list"                  -- list, bars
local tab, order, count = {}, {}, 0
local dirty = true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local shown = {}                       -- label -> the text it shows, to skip needless redraws
local scanning, need_scan, scan_end = false, false, 0
local nb, bval, bfill, bar_w, bar_h, last_w = 0, {}, {}, 0, 0, {}   -- nb: bar rows on a page
local bname, btrack, bname_w = {}, {}, 0
local bpage, bpages = 0, 1
local BORDER = C.border or C.sub
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local build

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
  end
  e = { pk = pk, n = 0, last = t, lc = pk }   -- lc: what the filter and the name order go by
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
  -- Only a flood's hop count says how far the frame came. On a frame routed
  -- directly the field holds the hops still to go, so of those only a 0 is
  -- used: an advert sent to direct neighbours only.
  if r ~= 0 and r ~= 1 and hops ~= 0 then return end
  local e = entry(p.pubkey:lower(), t)
  e.n = e.n + 1
  if t > e.last then e.last = t end
  if not e.min or hops < e.min then e.min = hops end
  if not e.max or hops > e.max then e.max = hops end
  dirty = true
end

-- ---- names -----------------------------------------------------------------
-- One pass over the contact pages, a page per step, fills in the names of the
-- nodes in the list. Contacts can number 2000, too many names to keep, so the
-- pages are read again when a new node needs its name.
local function scan(off)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    local pk = c.pubkey
    if pk and c.name then
      local e = tab[pk:lower()]
      if e and e.name ~= c.name then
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
  scanning, scan_end = false, sys.millis()
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- ---- the screen ------------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.lc ~= b.lc then return a.lc < b.lc end
  elseif m ~= "recent" and a.min ~= b.min then
    if m == "near" then return a.min < b.min end
    return a.min > b.min
  end
  if a.last ~= b.last then return a.last > b.last end
  return a.pk < b.pk
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  row.min = ui.label("", col.x_min, ry, 12, C.text); row.min:width(col.w_min, "right")
  row.max = ui.label("", col.x_max, ry, 12, C.sub); row.max:width(col.w_max, "right")
  if col.adv then
    row.adv = ui.label("", col.x_adv, ry, 12, C.sub); row.adv:width(col.w_adv, "right")
  end
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function summary()
  local far = 0
  for i = 1, count do
    if order[i].min > far then far = order[i].min end
  end
  if count == 0 then return tr("No advert heard yet") end
  return string.format(tr("%d nodes, up to %d hops"), count, far)
end

local function paint_list()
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
  local s = summary()
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  put(sum_l, fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  if head.m ~= m then
    head.m = m
    head.name:color(m == "name" and C.accent or C.sub)
    head.min:color((m == "near" or m == "far") and C.accent or C.sub)
    head.ago:color(m == "recent" and C.accent or C.sub)
  end
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    if row then
      if e then
        if not e.fit then e.fit = fit(e.name or e.pk, col.w_name, 12) end
        put(row.name, e.fit)
        put(row.min, tostring(e.min))
        put(row.max, tostring(e.max))
        if row.adv then put(row.adv, tostring(e.n)) end
        put(row.ago, fmt_ago(now - e.last))
      else
        put(row.name, ""); put(row.min, ""); put(row.max, ""); put(row.ago, "")
        if row.adv then put(row.adv, "") end
      end
    end
  end
  if view_n > 0 then put(empty_l, "")
  elseif count > 0 then put(empty_l, tr("No node matches the filter."))
  else put(empty_l, tr("Listening. Nodes appear as their adverts arrive.")) end
end

-- What a bar stands for: bar k counts the nodes k - 1 hops away, the last one
-- those at MAXB - 1 hops and more.
local function bar_name(k)
  if k == 1 then return tr("direct") end
  if k == MAXB then return string.format(tr("%d+ hops"), MAXB - 1) end
  if k == 2 then return tr("1 hop") end
  return string.format(tr("%d hops"), k - 1)
end

local function paint_bars()
  local sum = {}
  for i = 1, MAXB do sum[i] = 0 end
  local far = 0
  for i = 1, count do
    local m = order[i].min
    if m > far then far = m end
    local k = m + 1
    if k > MAXB then k = MAXB end
    sum[k] = sum[k] + 1
  end
  -- the bars on show: 0 up to the farthest node held
  local bars_n = math.max(MINB, math.min(MAXB, far + 1))
  bpages = math.max(1, (bars_n + nb - 1) // nb)
  if bpage > bpages - 1 then bpage = bpages - 1 end
  if bpage < 0 then bpage = 0 end
  local s = summary()
  if bpages > 1 then s = string.format("%d/%d  %s", bpage + 1, bpages, s) end
  put(sum_l, fit(s, sum_w, 12))
  for i = 1, nb do
    local k = bpage * nb + i
    local on = k <= bars_n
    local c = on and sum[k] or 0
    put(bname[i], on and fit(bar_name(k), bname_w, 12) or "")
    if on then
      local pct = count > 0 and (c * 100 + count // 2) // count or 0
      put(bval[i], string.format("%d  %d%%", c, pct))
    else
      put(bval[i], "")
    end
    local f = bfill[i]
    if f then
      -- -1: a row with no bar, whose track goes the colour of the page
      local w = -1
      if on then
        w = count > 0 and (bar_w * c) // count or 0
        if c > 0 and w < 1 then w = 1 end
      end
      if w ~= last_w[i] then
        if last_w[i] == nil or (w < 0) ~= (last_w[i] < 0) then
          if w < 0 then btrack[i]:color(C.bg, C.bg) else btrack[i]:color(C.panel, BORDER) end
        end
        last_w[i] = w
        if w > 0 then
          f:size(w, bar_h)
          f:color(C.accent, C.accent)
        elseif w == 0 then
          f:size(1, bar_h)                 -- an empty bar blends into its track
          f:color(C.panel, C.panel)
        else
          f:size(1, bar_h)
          f:color(C.bg, C.bg)
        end
      end
    end
  end
end

local function paint()
  if not sum_l then return end
  if screen == "bars" then paint_bars() else paint_list() end
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

-- < and >: on the list the next or the previous page; on the bars the same,
-- going round at either end.
local function turn(d)
  if screen == "bars" then
    bpage = bpage + d
    if bpage < 0 then bpage = bpages - 1 end
    if bpage >= bpages then bpage = 0 end
  else
    page = page + d
  end
  paint()
end

local function swap_view()
  if not ui.clear then return end        -- older firmware cannot swap screens
  screen = screen == "list" and "bars" or "list"
  build()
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

local function build_list(y)
  -- columns, right to left: ago, adverts (when there is room), most hops, fewest hops
  col = {}
  col.adv = CW >= text_w("0", 12) * 44
  col.w_ago = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_adv = math.max(text_w("999", 12), text_w(tr("Adv"), 12)) + PAD
  col.w_max = math.max(text_w("63", 12), text_w(tr("Max"), 12)) + PAD
  col.w_min = math.max(text_w("63", 12), text_w(tr("Min"), 12)) + PAD
  local x = X0 + CW - PAD
  x = x - col.w_ago; col.x_ago = x
  if col.adv then x = x - col.w_adv; col.x_adv = x end
  x = x - col.w_max; col.x_max = x
  x = x - col.w_min; col.x_min = x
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
  head.min = hd(tr("Min"), col.x_min, col.w_min)
  hd(tr("Max"), col.x_max, col.w_max)
  if col.adv then hd(tr("Adv"), col.x_adv, col.w_adv) end
  head.ago = hd(tr("Ago"), col.x_ago, col.w_ago)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
end

local function build_bars(y)
  bval, bfill, bname, btrack, last_w = {}, {}, {}, {}, {}
  -- a page of distances: as many rows as fit, closer together on a short screen
  local step = LH12 + G
  nb = (H - M - y) // step
  if nb < MINB then
    step = LH12 + 1
    nb = (H - M - y) // step
  end
  nb = math.max(1, math.min(MAXB, nb))
  local lw = math.max(text_w(bar_name(MAXB), 12), text_w(tr("direct"), 12))
  local cw = CW - 2 * PAD
  lw = math.min(lw, cw // 3) + G
  bname_w = lw - G
  local vw = math.min(text_w("999  100%", 12), cw // 2)
  bar_w = cw - lw - vw - G
  bar_h = math.max(2, LH12 * 2 // 3)
  local bars = ui.panel and bar_w >= bar_h         -- no bars on firmware without panels
  local cx = X0 + PAD
  for i = 1, nb do
    local cy = y + (i - 1) * step
    bname[i] = ui.label("", cx, cy, 12, C.sub)
    if bars then
      local by = cy + (LH12 - bar_h) // 2
      btrack[i] = ui.panel(cx + lw, by, bar_w, bar_h, C.panel, 0)
      bfill[i] = ui.panel(cx + lw, by, 1, bar_h, C.panel, 0)
    end
    local vx = bars and (cx + lw + bar_w + G) or (cx + lw)
    bval[i] = ui.label("", vx, cy, 12, C.text)
    if bars then bval[i]:width(vw, "right") end
  end
end

build = function()
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then the buttons: the other view and, on the list,
  -- Filter, Sort and the two page buttons. Where the summary would not fit
  -- beside them, it goes on a line of its own under.
  local names, acts
  if screen == "bars" then
    names = { tr("List"), "<", ">" }
    acts = { swap_view, function() turn(-1) end, function() turn(1) end }
  else
    names = { tr("Bars"), tr("Sort"), "<", ">" }
    acts = { swap_view, next_sort, function() turn(-1) end, function() turn(1) end }
    if ui.input then
      table.insert(names, 2, tr("Filter"))
      table.insert(acts, 2, ask_filter)
    end
  end
  -- when the buttons do not fit side by side, their padding gives way first
  local pad = PAD
  local bws, total
  for _ = 1, 2 do
    bws, total = {}, 0
    for i, t in ipairs(names) do
      bws[i] = math.max(BH, text_w(t, 16) + 2 * pad)   -- at least square, for a finger
      total = total + bws[i] + G
    end
    if total - G <= CW then break end
    pad = G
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
  if screen == "bars" then build_bars(y) else build_list(y) end
  paint()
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
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    finger = touching or (touch_ms ~= nil and now - touch_ms < TOUCH_MS)
  elseif t == "key" then
    dir = ev.key
  end
  local d
  if dir == "up" then d = -1 elseif dir == "down" then d = 1 else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  if screen == "list" or bpages > 1 then turn(d) end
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
  if caps.touch then app.on_input = on_input end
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
  paint()
end

function app.on_close()
  closed = true
end

return app
