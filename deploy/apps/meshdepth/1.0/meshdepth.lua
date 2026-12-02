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
-- Input: the app has no on_input. Every control is a firmware button, so every
-- board drives it the way it drives the rest of the interface.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MAXN = 120                       -- nodes kept; the one heard longest ago goes first
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 60000                -- shortest gap between two name lookups
local ADV = 4                          -- MeshCore payload type of an advert
local MAXB = 9                         -- bars at most: 0 to 7 hops, then "8+"
local SORTS = { "near", "far", "recent" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local view = "list"                    -- list, bars
local tab, order, count = {}, {}, 0
local dirty = true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local shown = {}                       -- label -> the text it shows, to skip needless redraws
local scanning, need_scan, scan_end = false, false, 0
local nb, bval, bfill, bar_w, bar_h, last_w = 0, {}, {}, 0, 0, {}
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
  e = { pk = pk, n = 0, last = t }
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
  if m ~= "recent" and a.min ~= b.min then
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
  if dirty then table.sort(order, before); dirty = false end
  local pages = math.max(1, (count + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local now = sys.millis()
  local s = summary()
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  put(sum_l, fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  if head.m ~= m then
    head.m = m
    head.min:color(m ~= "recent" and C.accent or C.sub)
    head.ago:color(m == "recent" and C.accent or C.sub)
  end
  for i = 1, rows_n do
    local e = order[page * rows_n + i]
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
  put(empty_l, count > 0 and "" or tr("Listening. Nodes appear as their adverts arrive."))
end

local function paint_bars()
  put(sum_l, fit(summary(), sum_w, 12))
  local sum = {}
  for i = 1, nb do sum[i] = 0 end
  for i = 1, count do
    local k = order[i].min + 1
    if k > nb then k = nb end
    sum[k] = sum[k] + 1
  end
  for i = 1, nb do
    local c = sum[i]
    local pct = count > 0 and (c * 100 + count // 2) // count or 0
    put(bval[i], string.format("%d  %d%%", c, pct))
    local f = bfill[i]
    if f then
      local w = count > 0 and (bar_w * c) // count or 0
      if c > 0 and w < 1 then w = 1 end
      if w ~= last_w[i] then
        last_w[i] = w
        if w > 0 then
          f:size(w, bar_h)
          f:color(C.accent, C.accent)
        else
          f:size(1, bar_h)                 -- an empty bar blends into its track
          f:color(C.panel, C.panel)
        end
      end
    end
  end
end

local function paint()
  if not sum_l then return end
  if view == "bars" then paint_bars() else paint_list() end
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

local function swap_view()
  if not ui.clear then return end        -- older firmware cannot swap screens
  view = view == "list" and "bars" or "list"
  build()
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
  ui.label(fit(tr("Node"), col.w_name, 12), col.x_name, y, 12, C.sub)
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
  bval, bfill, last_w = {}, {}, {}
  -- as many distances as fit, the last one taking everything further out
  local step = LH12 + G
  nb = (H - M - y) // step
  if nb < MAXB then
    step = LH12 + 1
    nb = (H - M - y) // step
  end
  nb = math.max(2, math.min(MAXB, nb))
  local last = string.format(tr("%d+ hops"), nb - 1)
  local lw = math.max(text_w(last, 12), text_w(tr("direct"), 12))
  local cw = CW - 2 * PAD
  lw = math.min(lw, cw // 3) + G
  local vw = math.min(text_w("999  100%", 12), cw // 2)
  bar_w = cw - lw - vw - G
  bar_h = math.max(2, LH12 * 2 // 3)
  local bars = ui.panel and bar_w >= bar_h         -- no bars on firmware without panels
  local cx = X0 + PAD
  for i = 1, nb do
    local cy = y + (i - 1) * step
    local name
    if i == 1 then name = tr("direct")
    elseif i == nb then name = last
    elseif i == 2 then name = tr("1 hop")
    else name = string.format(tr("%d hops"), i - 1) end
    ui.label(fit(name, lw - G, 12), cx, cy, 12, C.sub)
    if bars then
      local by = cy + (LH12 - bar_h) // 2
      ui.panel(cx + lw, by, bar_w, bar_h, C.panel, 0)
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

  -- first line: the summary; second line: the buttons
  sum_w = CW - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G
  local labels, acts
  if view == "bars" then
    labels, acts = { tr("List") }, { swap_view }
  else
    labels = { tr("Bars"), tr("Sort"), "<", ">" }
    acts = { swap_view, next_sort, function() turn(-1) end, function() turn(1) end }
  end
  -- when they do not fit side by side, their padding gives way first
  local pad, total = PAD, 0
  for _, t in ipairs(labels) do total = total + math.max(BH, text_w(t, 16) + 2 * PAD) end
  if total + (#labels - 1) * G > CW then pad = G end
  local bx = X0
  for i, t in ipairs(labels) do
    local bw = math.max(BH, text_w(t, 16) + 2 * pad)   -- at least square, for a finger
    if bx + bw > X0 + CW then bw = X0 + CW - bx end
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bw + G
  end
  y = y + BH + G
  if view == "bars" then build_bars(y) else build_list(y) end
  paint()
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
