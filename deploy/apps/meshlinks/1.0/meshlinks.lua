-- Mesh Links (Lua): which repeaters relay for which.
--
-- A flooded packet lists the repeaters it came through, in order. Two repeaters
-- next to each other in that list are a link that worked: the second one heard
-- the first and passed the packet on. This app tallies those pairs. The main
-- screen lists the repeaters seen in paths with how many others each is linked
-- to; picking one shows its neighbours, with the number of packets that went
-- from the neighbour to it and from it to the neighbour. Picking a neighbour
-- moves to that repeater.
--
-- It shows the links that traffic used while the app was open, not every link
-- that exists, and it includes repeaters this radio never hears itself.
--
-- Receive-only: it never transmits and saves nothing.
--
-- A hash is 1 to 4 bytes of the repeater's key, so one hash can match several
-- contacts. A name is shown only when exactly one repeater or room matches, and
-- the different hash sizes of that one contact count as one repeater. The
-- contacts are read before any packet is counted, so that holds from the start.
--
-- Input: the app has no on_input. Everything that can be picked is one of the
-- firmware's own cursor stops (buttons, and row labels made pickable with
-- on_press), so every board drives it the way it drives the rest of the
-- interface, with nothing here that depends on which board it is.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MAXN = 96                        -- repeaters kept; the one seen longest ago goes first
local MAXL = 500                       -- links kept (each direction counts as one)
local MAXQ = 200                       -- packets held while the contacts are read
local PAGE = 100                       -- contacts read per step
local STEP_HOPS = 300                  -- path hops handled per step when catching up
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local SORTS = { "links", "paths", "recent" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local can_paths = true
local tab, order, count, nlinks = {}, {}, 0, 0
local full = false                     -- the link table filled up; new links are not added
local dirty, ddirty = true, true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}                       -- the repeater drawn on each row
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the key it is filed under
local c_off = 0
local ready, busy = false, true        -- contacts read; still catching up on held packets
local queue, qi = {}, 1
local det, nb = nil, {}                -- the repeater on the detail screen, its neighbours
local build_main, build_detail

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

local function fmt_n(n)
  if n < 10000 then return tostring(n) end
  return (n // 1000) .. "k"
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
-- The repeater and room contacts whose key starts with hash h: how many, the
-- name of the first, and its key prefix.
local function match(h)
  local l = byfirst[h:sub(1, 2)]
  local n, name, pk = 0, nil, nil
  if l then
    for i = 1, #l, 2 do
      if l[i]:sub(1, #h) == h then
        n = n + 1
        if n == 1 then pk, name = l[i], l[i + 1] end
      end
    end
  end
  return n, name, pk
end

local function set_title(e)
  if e.cn == 1 then e.title = e.hash .. "  " .. e.name
  elseif e.cn > 1 then e.title = string.format(tr("%s  (%d known)"), e.hash, e.cn)
  else e.title = e.hash end
  e.fit = nil
end

-- ---- the tables ------------------------------------------------------------
-- Forget a repeater and every link to or from it.
local function drop(v)
  local key = v.key
  for k in pairs(v.out) do
    local t = tab[k]
    if t then
      t.inn[key] = nil
      if not t.out[key] then t.deg = t.deg - 1 end
    end
    nlinks = nlinks - 1
  end
  for k in pairs(v.inn) do
    local t = tab[k]
    if t then
      t.out[key] = nil
      if not t.inn[key] then t.deg = t.deg - 1 end
    end
    nlinks = nlinks - 1
  end
  tab[key] = nil
  for i = 1, count do
    if order[i] == v then table.remove(order, i); break end
  end
  count = count - 1
  if nlinks < MAXL then full = false end
end

-- The entry for a path hash, made if needed. A hash that matches exactly one
-- contact is filed under that contact, so "4f", "4f5d" and "4f5d82" of one
-- repeater are one entry; the longest hash seen is the one shown.
local function entry(h, t)
  local key = alias[h]
  local n, name, pk
  if not key then
    n, name, pk = match(h)
    key = n == 1 and ("=" .. pk) or h
    if alias_n >= 256 then alias, alias_n = {}, 0 end
    alias[h] = key
    alias_n = alias_n + 1
  end
  local e = tab[key]
  if e then
    if #h > #e.hash and e.cn == 1 then e.hash = h; set_title(e) end
    return e
  end
  if count >= MAXN then
    local victim = order[1]
    for i = 2, count do
      if order[i].last < victim.last then victim = order[i] end
    end
    drop(victim)
  end
  if not n then n, name, pk = match(h) end
  e = { key = key, hash = h, cn = n, name = name, n = 0, here = 0, last = t,
        out = {}, inn = {}, deg = 0 }
  set_title(e)
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- One packet went from repeater a to repeater b.
local function link(a, b)
  local c = a.out[b.key]
  if c then
    a.out[b.key] = c + 1
    b.inn[a.key] = (b.inn[a.key] or 0) + 1
    return
  end
  if nlinks >= MAXL then full = true; return end
  a.out[b.key] = 1
  b.inn[a.key] = 1
  nlinks = nlinks + 1
  if not a.inn[b.key] then a.deg = a.deg + 1 end
  if not b.out[a.key] then b.deg = b.deg + 1 end
end

-- One received frame, heard at time t. Returns the hops it walked.
local function record(p, t)
  local path = p.path
  if not path then return 0 end        -- not a flood: no repeater information
  local np = #path
  local prev
  for i = 1, np do
    local e = entry(path[i], t)
    e.n = e.n + 1
    e.last = t
    -- making room for e may have dropped the previous repeater
    if prev and prev ~= e and tab[prev.key] == prev then link(prev, e) end
    prev = e
  end
  local lh = p.last_hop
  if lh then
    local e = prev
    -- a very long path is cut short by the firmware: the last hop is then not
    -- the last one listed, and what came just before it is unknown
    if np == 0 or path[np] ~= lh then
      e = entry(lh, t)
      e.n = e.n + 1
      e.last = t
    end
    e.here = e.here + 1
  end
  dirty, ddirty = true, true
  return np + 1
end

-- The packets held back while the contacts were read, a bounded number of path
-- hops per step so a backlog of long paths cannot use up a callback's budget.
local function pump()
  if closed then return end
  local used = 0
  while qi <= #queue and used < STEP_HOPS do
    local it = queue[qi]
    queue[qi] = false
    qi = qi + 1
    used = used + record(it[1], it[2]) + 1
  end
  if qi <= #queue then
    timer.after(60, pump)
  else
    queue, qi, busy = {}, 1, false
  end
end

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.name and (c.type == REP or c.type == ROOM) then
      local pk = c.pubkey:lower()
      local b = pk:sub(1, 2)
      local l = byfirst[b]
      if not l then l = {}; byfirst[b] = l end
      l[#l + 1] = pk; l[#l + 1] = c.name
    end
  end
  c_off = c_off + got
  if got == PAGE then
    timer.after(150, load_contacts)
  else
    ready = true
    pump()
  end
end

-- ---- rows, shared by both screens ------------------------------------------
-- A row is a name label that spans the row and is its cursor stop and tap
-- target, with two or three figures drawn over its empty right-hand part.
local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      if kind ~= "long" then build_detail(shown[i]) end
    end)
  end
  row.a = ui.label("", col.x_a, ry, 12, C.text); row.a:width(col.w_a, "right")
  row.b = ui.label("", col.x_b, ry, 12, C.text); row.b:width(col.w_b, "right")
  if col.x_c then
    row.c = ui.label("", col.x_c, ry, 12, C.sub); row.c:width(col.w_c, "right")
  end
  rows[i] = row
  return row
end

local function blank(row)
  row.name:set(""); row.a:set(""); row.b:set("")
  if row.c then row.c:set("") end
end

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

local function rows_area(y)
  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
end

local function heading(s, x, w, y)
  local l = ui.label(s, x, y, 12, C.sub)
  l:width(w, "right")
  return l
end

-- ---- main screen -----------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "links" then
    if a.deg ~= b.deg then return a.deg > b.deg end
    if a.n ~= b.n then return a.n > b.n end
  elseif m == "paths" then
    if a.n ~= b.n then return a.n > b.n end
  elseif a.last ~= b.last then
    return a.last > b.last
  end
  return a.key < b.key
end

local function paint()
  if mode ~= "main" then return end
  if dirty then table.sort(order, before); dirty = false end
  local pages = math.max(1, (count + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local now = sys.millis()
  local s
  if not ready then s = tr("Reading contacts...")
  else
    s = string.format(tr("%d repeaters, %d links"), count, nlinks)
    if full then s = s .. "+" end
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.a:color(m == "links" and C.accent or C.sub)
  head.b:color(m == "paths" and C.accent or C.sub)
  head.c:color(m == "recent" and C.accent or C.sub)
  for i = 1, rows_n do
    local e = order[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        row.name:set(e.fit)
        row.a:set(tostring(e.deg))
        row.b:set(fmt_n(e.n))
        row.c:set(fmt_ago(now - e.last))
      else
        blank(row)
      end
    end
  end
  if count > 0 then empty_l:set("")
  elseif not can_paths then empty_l:set(tr("This firmware does not report repeater paths. Update it to use this app."))
  elseif not ready then empty_l:set("")
  else empty_l:set(tr("Listening. Repeaters and links appear as flooded packets arrive.")) end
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

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y
  sum_l, sum_w, y = top_line(M, { tr("Sort"), "<", ">" },
                             { next_sort, function() turn(-1) end, function() turn(1) end }, 12)

  -- columns, right to left: ago, paths, links; the name takes the rest
  col = {}
  col.w_c = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_b = math.max(text_w("9999", 12), text_w(tr("Paths"), 12)) + PAD
  col.w_a = math.max(text_w("99", 12), text_w(tr("Links"), 12)) + PAD
  col.x_c = X0 + CW - PAD - col.w_c
  col.x_b = col.x_c - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  head = {}
  ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.a = heading(tr("Links"), col.x_a, col.w_a, y)
  head.b = heading(tr("Paths"), col.x_b, col.w_b, y)
  head.c = heading(tr("Ago"), col.x_c, col.w_c, y)
  y = y + LH12 + G
  rows_area(y)
  dirty = true
  paint()
end

-- ---- detail screen: one repeater's neighbours ------------------------------
local function nb_before(a, b)
  local ta, tb = a.i + a.o, b.i + b.o
  if ta ~= tb then return ta > tb end
  return a.e.key < b.e.key
end

local function paint_detail()
  if mode ~= "detail" then return end
  local e = det
  if not e or tab[e.key] ~= e then build_main(); return end   -- it was dropped from the table
  if ddirty then
    ddirty = false
    nb = {}
    local n = 0
    for k, c in pairs(e.inn) do
      local t = tab[k]
      if t then n = n + 1; nb[n] = { e = t, i = c, o = e.out[k] or 0 } end
    end
    for k, c in pairs(e.out) do
      local t = tab[k]
      if t and not e.inn[k] then n = n + 1; nb[n] = { e = t, i = 0, o = c } end
    end
    table.sort(nb, nb_before)
  end
  local pages = math.max(1, (#nb + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s = string.format(tr("%d paths, heard here %d"), e.n, e.here)
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  for i = 1, rows_n do
    local x = nb[page * rows_n + i]
    local row = rows[i]
    if x and not row then row = make_row(i) end
    shown[i] = x and x.e or nil
    if row then
      if x then
        row.name:set(fit(x.e.title, col.w_name, 12))
        row.a:set(x.i > 0 and fmt_n(x.i) or "-")
        row.b:set(x.o > 0 and fmt_n(x.o) or "-")
      else
        blank(row)
      end
    end
  end
  if #nb > 0 then empty_l:set("")
  else empty_l:set(tr("No neighbour yet: it was only seen alone in a path.")) end
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det = "detail", e
  ui.clear()
  rows, shown, page = {}, {}, 0
  local title_l, title_w, y = top_line(M, { tr("Back") }, { build_main }, 16)
  title_l:color(C.accent)
  title_l:set(fit(e.title, title_w, 16))
  sum_l, sum_w, y = top_line(y, { "<", ">" }, { function() turn(-1) end, function() turn(1) end }, 12)

  -- columns: packets that came from the neighbour, packets that went to it
  col = {}
  col.w_b = math.max(text_w("9999", 12), text_w(tr("To"), 12)) + PAD
  col.w_a = math.max(text_w("9999", 12), text_w(tr("From"), 12)) + PAD
  col.x_b = X0 + CW - PAD - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  ui.label(fit(tr("Neighbour"), col.w_name, 12), col.x_name, y, 12, C.sub)
  heading(tr("From"), col.x_a, col.w_a, y)
  heading(tr("To"), col.x_b, col.w_b, y)
  y = y + LH12 + G
  rows_area(y)
  ddirty = true
  paint_detail()
end

-- On the detail screen the page buttons turn the neighbour list.
turn = function(d)
  page = page + d
  if mode == "detail" then paint_detail() else paint() end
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
  can_paths = caps.last_hop and true or false
  -- the packets from before the app opened, oldest first; they wait with any
  -- that arrive until the contacts are read
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      if p.path then queue[#queue + 1] = { p, now - (p.ago_ms or 0) } end
    end
  end
  build_main()
  load_contacts()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  if not p.path then return end
  local t = sys.millis()
  if busy then
    if #queue < MAXQ then queue[#queue + 1] = { p, t } end
  else
    record(p, t)
  end
end

function app.on_tick(dt)
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
