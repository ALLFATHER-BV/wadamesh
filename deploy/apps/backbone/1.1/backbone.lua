-- Backbone (Lua): which repeaters carry the traffic that reaches this radio.
--
-- A flooded frame arrives with the list of repeaters it came through. This app
-- counts, for each repeater, the relayed floods whose path it is on, at any
-- position, over the last 5, 15 or 60 minutes, and ranks the repeaters by that
-- count. The share is the part of all relayed floods heard that passed through
-- the repeater; the shares add up to more than 100% because a path has several
-- repeaters. "Last" counts the floods where the repeater was the last hop, the
-- one this radio heard.
--
-- Talkers ranks the transmitters heard directly. This ranks every repeater on
-- the paths, heard or not, so it shows the ones the mesh depends on from here.
--
-- Picking a repeater lists the paths it was seen on since the app opened, the
-- most used first, with the repeaters named where they can be.
--
-- Receive-only: it never transmits and saves nothing. Counting starts when the
-- app opens (plus the few frames in the firmware's own log).
--
-- A hash is 1 to 4 bytes of the repeater's key, so one hash can match several
-- contacts. A name is shown only when exactly one repeater or room matches, and
-- the different hash sizes of that one contact count as one repeater. The
-- contacts are read before any packet is counted, so that holds from the start.
--
-- Large meshes: the table holds the MAXN repeaters seen most recently, names
-- come from the first MAXR repeater and room contacts (names past that are not
-- shown), and the MAXP paths seen most recently are kept; all three are bounded
-- by the app's memory. Filter keeps the rows whose hash or name contains the
-- text typed (any case); Sort steps through the orders, by name among them.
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

local MINUTES = 60                     -- buckets kept per repeater, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
-- Repeaters kept; the one seen longest ago goes first. An entry is about 1 KB
-- (60 minute buckets of 8 bytes, the texts, the fields), so 64 take about
-- 64 KB beside about 50 KB of names and 45 KB of paths. Each paint also adds
-- up every entry's buckets: 64 x 60 steps stays well inside a callback.
local MAXN = 64
local MAXQ = 200                       -- packets held while the contacts are read
local MAXR = 500                       -- repeater and room contacts kept for naming (about 100 bytes each)
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local MAXA = 300                       -- path hashes remembered
local MAXP = 150                       -- distinct paths kept; the one seen longest ago goes first
local NAME_MAX = 10                    -- bytes of a repeater's name shown in a path
local PAGE = 100                       -- contacts read per step
local STEP = 20                        -- held packets handled per step
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local SORTS = { "paths", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local tab, order, count = {}, {}, 0
local total = {}                       -- relayed floods per minute slot
local cur_min, first_min
local win_i = 1
local sort_i = 1
local dirty = true                     -- the window's figures and the order need working out
local w_tot, w_span, live = 0, 0, 0    -- floods and minutes in the window, repeaters with a count in it
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local shown = {}                       -- label -> the text it shows, to skip needless redraws
local byfirst, reps_n = {}, 0          -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the key it is filed under
local c_off = 0
local ready = false                    -- contacts read and held packets counted
local queue, qi = {}, 1
local paths, plist = {}, {}            -- path as text -> its record; the records
local mode = "main"                    -- main, detail
local picked = {}                      -- the repeater drawn on each row
local det, dlist, dpage = nil, {}, 0
local drows, drows_n, drow_y0 = {}, 1, 0
local dcol = {}
local d_title, d_title_w, d_empty
local build, build_detail, paint_detail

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

local function fmt_n(n)
  if n < 10000 then return tostring(n) end
  return (n // 1000) .. "k"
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

-- ---- the tallies -----------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying the buckets of the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    total[s] = 0
    for i = 1, count do order[i].b[s] = 0 end
  end
  cur_min = m
  dirty = true
end

-- The entry a path hash is filed under, made if needed. A hash that matches
-- exactly one contact is filed under that contact's key, so its 1, 2, 3 and
-- 4-byte hashes share an entry. A full list drops the repeater seen longest ago.
local function entry(h, t)
  local key = alias[h]
  local n, name, pk
  if not key then
    n, name, pk = match(h)
    key = (n == 1) and pk or h
    if alias_n < MAXA then alias[h] = key; alias_n = alias_n + 1 end
  end
  local e = tab[key]
  if e then return e end
  if count >= MAXN then
    local vi = 1
    for i = 2, count do
      if order[i].last < order[vi].last then vi = i end
    end
    local v = table.remove(order, vi)
    tab[v.key] = nil
    count = count - 1
  end
  if not n then n, name = match(h) end
  -- per minute, one integer: the paths it was on in the high 16 bits, those
  -- where it was the last hop in the low 16
  local b = {}
  for i = 1, MINUTES do b[i] = 0 end
  e = { key = key, last = t, b = b, wc = 0, wl = 0 }
  if n == 1 then e.title = name
  elseif n > 1 then e.title = string.format(tr("%s  (%d known)"), h:upper(), n)
  else e.title = h:upper() end
  e.lc = e.title:lower()                             -- what the filter looks in
  e.sname = (n == 1 and name or h):lower()           -- what the name order goes by
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- One received frame, heard at time t (ms). Only floods that came through at
-- least one repeater are counted.
local function record(p, t)
  local r = p.route
  if r ~= 0 and r ~= 1 then return end
  local path = p.path
  if type(path) ~= "table" or #path == 0 then return end
  advance(t // 60000)
  dirty = true
  local s = slot(cur_min)
  total[s] = total[s] + 1
  local seen, ks, hs = {}, {}, {}
  local np = #path
  for i = 1, np do
    local h = path[i]
    if type(h) == "string" and #h >= 2 then
      h = h:lower()
      local e = entry(h, t)
      if not seen[e] then                -- a repeater counts once per path
        seen[e] = true
        e.b[s] = e.b[s] + 0x10000
        if t > e.last then e.last = t end
        ks[#ks + 1] = e.key
      end
      if i == np then e.b[s] = e.b[s] + 1 end
      hs[#hs + 1] = h
    end
  end
  if #hs == 0 then return end

  -- the path itself, for the screen that lists a repeater's paths
  local pk = table.concat(hs, ">")
  local pr = paths[pk]
  if not pr then
    if #plist >= MAXP then
      local vi = 1
      for i = 2, #plist do
        if plist[i].last < plist[vi].last then vi = i end
      end
      local v = table.remove(plist, vi)
      paths[v.k] = nil
    end
    -- keys: the repeaters on it, each between two separators, to be searched
    pr = { k = pk, n = 0, last = t, keys = "\1" .. table.concat(ks, "\1") .. "\1" }
    paths[pk] = pr
    plist[#plist + 1] = pr
  end
  pr.n = pr.n + 1
  pr.last = t
end

-- ---- screen ----------------------------------------------------------------
local function before(a, b)
  if SORTS[sort_i] == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  else
    if a.wc ~= b.wc then return a.wc > b.wc end
    if a.wl ~= b.wl then return a.wl > b.wl end
  end
  return a.key < b.key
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
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.text); row.cnt:width(col.w_cnt, "right")
  row.pct = ui.label("", col.x_pct, ry, 12, C.text); row.pct:width(col.w_pct, "right")
  if col.lst then
    row.lst = ui.label("", col.x_lst, ry, 12, C.sub); row.lst:width(col.w_lst, "right")
  end
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" or not sum_l then return end
  if not ready then
    put(sum_l, fit(tr("Reading contacts..."), sum_w, 12))
    return
  end
  local n = WINDOWS[win_i]
  if dirty then
    local span = cur_min - first_min + 1           -- minutes counted so far
    if span > n then span = n end
    local tot = 0
    for k = cur_min - span + 1, cur_min do tot = tot + total[slot(k)] end
    live = 0
    for i = 1, count do
      local e = order[i]
      local b, v = e.b, 0
      for k = cur_min - span + 1, cur_min do v = v + b[k % MINUTES + 1] end
      e.wc, e.wl = v >> 16, v & 0xFFFF
      if e.wc > 0 then live = live + 1 end
    end
    table.sort(order, before)
    -- the rows on show: a count in this window, and the filter's text
    view_n = 0
    for i = 1, count do
      local e = order[i]
      if e.wc > 0 and (filter == "" or e.lc:find(filter, 1, true)) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    w_tot, w_span = tot, span
    dirty = false
  end
  local tot, span = w_tot, w_span

  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if span < n then s = string.format(tr("%d floods, %d of %d min"), tot, span, n)
  else s = string.format(tr("%d floods, last %d min"), tot, n) end
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, live) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  put(sum_l, fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.cnt:color(m == "paths" and C.accent or C.sub)
  head.name:color(m == "name" and C.accent or C.sub)

  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    picked[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        put(row.name, e.fit)
        put(row.cnt, fmt_n(e.wc))
        put(row.pct, tot > 0 and string.format("%d%%", (e.wc * 100 + tot // 2) // tot) or "")
        if row.lst then put(row.lst, fmt_n(e.wl)) end
      else
        put(row.name, ""); put(row.cnt, ""); put(row.pct, "")
        if row.lst then put(row.lst, "") end
      end
    end
  end
  if view_n > 0 then put(empty_l, "")
  elseif live > 0 then put(empty_l, tr("No repeater matches the filter."))
  else put(empty_l, tr("Listening. Repeaters appear as relayed floods arrive.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  dirty, page = true, 0
  paint()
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

-- The top of a screen: a line of text and the buttons. The text goes beside
-- the buttons where it fits, and on a line of its own under them where it does
-- not; buttons that do not fit one line go on to the next. Returns the label,
-- the width its text has, and the y below.
local function top_line(names, acts, y, color)
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  local beside = CW - total - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(names) do
    if bx > X0 and bx + bws[i] > X0 + CW then bx = X0; y = y + BH + G end
    local bw = math.min(bws[i], X0 + CW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  local l, lw
  if beside then
    lw = CW - total - 2 * PAD
    l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, color)
    y = y + BH + G
  else
    y = y + BH + G
    lw = CW - 2 * PAD
    l = ui.label("", X0 + PAD, y, 12, color)
    y = y + LH12 + G
  end
  return l, lw, y
end

build = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown, picked = {}, {}, {}
  local y = M

  -- top line: the summary, then Filter, Sort, Window and the two page buttons
  local labels = { tr("Sort"), tr("Window"), "<", ">" }
  local acts = { next_sort, next_window, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(labels, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
  end
  sum_l, sum_w, y = top_line(labels, acts, y, C.text)

  -- columns, right to left: as last hop (when there is room), share, paths
  col = {}
  col.lst = CW >= text_w("0", 12) * 40
  col.w_lst = math.max(text_w("9999", 12), text_w(tr("Last"), 12)) + G
  col.w_pct = math.max(text_w("100%", 12), text_w(tr("Share"), 12)) + (col.lst and PAD or G)
  col.w_cnt = math.max(text_w("9999", 12), text_w(tr("Paths"), 12)) + PAD
  local x = X0 + CW - PAD
  if col.lst then x = x - col.w_lst; col.x_lst = x end
  x = x - col.w_pct; col.x_pct = x
  x = x - col.w_cnt; col.x_cnt = x
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.cnt = hd(tr("Paths"), col.x_cnt, col.w_cnt)
  hd(tr("Share"), col.x_pct, col.w_pct)
  if col.lst then hd(tr("Last"), col.x_lst, col.w_lst) end
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
  paint()
end

-- ---- a repeater's paths ----------------------------------------------------
local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  return (s // 3600) .. "h"
end

-- A hop as it is written in a path: the start of the repeater's name when
-- exactly one contact matches the hash, the hash otherwise.
-- A hop by name, cut to NAME_MAX bytes for a row; whole when full is set.
local function hop_short(h, full)
  local n, name = match(h)
  if n ~= 1 or not name or name == "" then return h:upper() end
  if full or #name <= NAME_MAX then return name end
  local k = NAME_MAX
  while k > 1 and ((name:byte(k + 1) or 0) & 0xC0) == 0x80 do k = k - 1 end
  return name:sub(1, k)
end

local function route_text(pr)
  if pr.text then return pr.text end
  local parts = {}
  for h in pr.k:gmatch("[^>]+") do parts[#parts + 1] = hop_short(h) end
  pr.text = table.concat(parts, ">")
  return pr.text
end

local function path_before(a, b)
  if a.n ~= b.n then return a.n > b.n end
  if a.last ~= b.last then return a.last > b.last end
  return a.k < b.k
end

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
        local x = drows[i] and drows[i].pr
        if x then build_path(x.k) end
      end)
    end)
  end
  row.n = ui.label("", dcol.x_n, ry, 12, C.text); row.n:width(dcol.w_n, "right")
  row.ago = ui.label("", dcol.x_ago, ry, 12, C.sub); row.ago:width(dcol.w_ago, "right")
  drows[i] = row
  return row
end

paint_detail = function()
  local e = det
  if mode ~= "detail" or not e then return end
  -- the paths this repeater is on; the search runs in the firmware
  local needle = "\1" .. e.key .. "\1"
  dlist = {}
  for i = 1, #plist do
    local pr = plist[i]
    if pr.keys:find(needle, 1, true) then dlist[#dlist + 1] = pr end
  end
  table.sort(dlist, path_before)
  local n = #dlist
  local pages = math.max(1, (n + drows_n - 1) // drows_n)
  if dpage > pages - 1 then dpage = pages - 1 end
  if dpage < 0 then dpage = 0 end
  local s = string.format(tr("%s: %d paths"), e.title, n)
  if pages > 1 then s = string.format("%d/%d  %s", dpage + 1, pages, s) end
  put(d_title, fit(s, d_title_w, 12))
  local now = sys.millis()
  for i = 1, drows_n do
    local pr = dlist[dpage * drows_n + i]
    local row = drows[i]
    if pr and not row then row = make_drow(i) end
    if row then
      if pr then
        if row.pr ~= pr then
          row.pr = pr
          put(row.route, fit(route_text(pr), dcol.w_route, 12))
        end
        put(row.n, fmt_n(pr.n))
        put(row.ago, fmt_ago(now - pr.last))
      else
        row.pr = nil
        put(row.route, ""); put(row.n, ""); put(row.ago, "")
      end
    end
  end
  put(d_empty, n > 0 and "" or tr("No path with this repeater is kept any more."))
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

  -- top line: the repeater and how many paths, then the buttons
  d_title, d_title_w, y = top_line({ tr("Back"), "<", ">" },
                                   { build, function() dturn(-1) end, function() dturn(1) end }, y, C.accent)

  -- columns, right to left: when last seen, how many times; the path takes the rest
  dcol = {}
  dcol.w_ago = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  dcol.w_n = math.max(text_w("9999", 12), text_w(tr("Seen"), 12)) + PAD
  local x = X0 + CW - PAD
  x = x - dcol.w_ago; dcol.x_ago = x
  x = x - dcol.w_n; dcol.x_n = x
  dcol.x_route = X0 + PAD
  dcol.w_route = x - dcol.x_route - G
  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(fit(tr("Path, sender's side first"), dcol.w_route, 12), dcol.x_route, y, 12, C.sub)
  hd(tr("Seen"), dcol.x_n, dcol.w_n)
  hd(tr("Ago"), dcol.x_ago, dcol.w_ago)
  y = y + LH12 + G

  drows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, drows_n * row_h + 2 * G, C.panel, G) end
  drow_y0 = y + G
  d_empty = ui.label("", X0 + PAD, drow_y0 + G, 12, C.sub); d_empty:width(CW - 2 * PAD, "center")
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
  local s = tr("No hops")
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

-- ---- start-up --------------------------------------------------------------
-- The packets held while the contacts were read, a few per step.
local function drain()
  if closed then return end
  local stop = math.min(#queue, qi + STEP - 1)
  for i = qi, stop do
    local q = queue[i]
    record(q.p, q.t)
  end
  qi = stop + 1
  if qi <= #queue then
    timer.after(60, drain)
    return
  end
  queue = {}
  ready = true
  advance(sys.millis() // 60000)
  paint()
end

-- Repeater and room contacts, grouped by the first byte of their key, read a
-- page at a time.
local function load_step()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and (c.type == REP or c.type == ROOM) and reps_n < MAXR then
      local pk = c.pubkey:lower()
      local k = pk:sub(1, 2)
      local b = byfirst[k]
      if not b then b = {}; byfirst[k] = b end
      b[#b + 1] = pk
      b[#b + 1] = c.name or "?"
      reps_n = reps_n + 1
    end
  end
  c_off = c_off + got
  if got == PAGE and reps_n < MAXR then          -- past the cap there is nothing left to read for
    timer.after(80, load_step)
  else
    drain()
  end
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
  for i = 1, MINUTES do total[i] = 0 end
  -- the frames from before the app opened, oldest first; they are counted with
  -- the rest once the contacts are read
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      local ago = p.ago_ms or 0
      if ago < (MINUTES - 1) * 60000 then queue[#queue + 1] = { p = p, t = now - ago } end
    end
  end
  build()
  load_step()
  local caps = sys.caps and sys.caps() or {}
  if caps.touch then app.on_input = on_input; touch_board = true end
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  local t = sys.millis()
  if ready then
    record(p, t)
  elseif #queue < MAXQ then
    queue[#queue + 1] = { p = p, t = t }
  end
end

function app.on_tick(dt)
  if not ready then return end
  advance(sys.millis() // 60000)
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
