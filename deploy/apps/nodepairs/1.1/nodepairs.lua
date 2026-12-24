-- Node Pairs (Lua): which pairs of nodes exchange addressed traffic.
--
-- An addressed frame (a request, a response, a direct text, a returned path)
-- carries one byte of its sender's key and one byte of its recipient's. This
-- app tallies the frames heard per pair of bytes, both directions together, in
-- one-minute buckets covering the last hour. The list shows each pair's packets
-- and share over the last 5, 15 or 60 minutes, busiest first. Picking a pair
-- shows the count each way, the kinds of frame, the last signal, and which
-- contacts each byte could be.
--
-- One byte is a hint, not an identity: with many contacts several share a byte.
-- A name is shown only when exactly one contact (or this radio) has that byte.
--
-- Receive-only: it never transmits and saves nothing. It needs no permission:
-- it uses the radio metadata of received frames, never their content, which is
-- encrypted and not available to it.
--
-- Large meshes: the table holds the MAXN pairs heard most recently, bounded by
-- the app's memory. Every contact is read, but only a count and NAMES names
-- are kept per key byte, so 2000 contacts cost no more than 800. Filter keeps
-- the pairs where either side's byte or name, as shown, contains the text
-- typed (any case); Sort steps through the orders: packets, name, last heard.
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

local MINUTES = 60                     -- buckets kept per pair, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
-- A pair costs about 1 KB, half of it the 60 buckets, and the names of all 256
-- key bytes up to 50 KB, so 100 pairs come to about 150 KB of the app's 256 KB.
-- 100 is also what the window sums and one sort per paint can take.
local MAXN = 100                       -- pairs kept; the one heard longest ago goes first
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local NAMES = 3                        -- contact names kept per key byte
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
-- MeshCore payload types
local TN = { [0]="REQ", [1]="RSP", [2]="TXT", [3]="ACK", [4]="ADV", [5]="GRP", [6]="DAT", [7]="ANO",
             [8]="PTH", [9]="TRC", [10]="MPT", [11]="CTL", [15]="RAW" }
local SORTS = { "pkts", "name", "recent" }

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
local cur_min, first_min
local wdirty = true                    -- the window sums and the order need working out
local win_i = 1
local sort_i = 1
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local total, heard = 0, 0              -- frames and pairs in the window
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local limit
local who = {}                         -- key byte (2 hex) -> { n = contacts with it, name, name, ... }
local c_off, loading = 0, true
local det, dv = nil, {}
local DET_MAX = 40                     -- contacts listed per byte on the detail card
local det_gen = 0                      -- which reading of the contacts is the current one
local det_names                        -- byte -> the names of its contacts, for the pair on the card; nil while they are read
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

-- ---- names -----------------------------------------------------------------
-- Only a count and a few names are kept per key byte, so any number of
-- contacts fits.
local function add_name(pk, name)
  local b = pk:sub(1, 2):lower()
  local l = who[b]
  if not l then l = { n = 0 }; who[b] = l end
  l.n = l.n + 1
  if l.n <= NAMES then l[l.n] = name end
end

-- A byte as it is shown in a row: by the name alone when only one node has it.
local function side(b)
  local l = who[b]
  -- not while the contacts are still being read: a byte that looks like one
  -- node's so far may turn out to be shared
  if not loading and l and l.n == 1 then return l[1] end
  return b
end

-- The row's text, and its lower-case copy: what the filter looks in and what
-- the name order goes by.
local function set_title(e)
  e.title = side(e.a) .. " <> " .. side(e.b)
  e.lc = (e.title .. " " .. e.a .. " " .. e.b):lower()   -- the bytes too, though a named side does not show its own
  e.fit = nil
end

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.name then add_name(c.pubkey, c.name) end
  end
  c_off = c_off + got
  if got == PAGE then
    timer.after(100, load_contacts)
  else
    loading = false
    for i = 1, count do set_title(order[i]) end   -- the rows can be named now
    wdirty = true
  end
end

-- ---- counting --------------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying every pair's buckets for the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    for i = 1, count do order[i].cnt[s] = 0 end
  end
  cur_min = m
  wdirty = true
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  local src, dst = p.src, p.dst
  if not src or not dst then return end        -- not an addressed frame
  src, dst = src:lower(), dst:lower()
  local m = t // 60000
  advance(m)
  local a, b = src, dst
  if b < a then a, b = b, a end
  local key = a .. b
  local e = tab[key]
  if not e then
    if count >= MAXN then
      local vi = 1
      for i = 2, count do
        if order[i].last < order[vi].last then vi = i end
      end
      local v = table.remove(order, vi)
      tab[v.key] = nil
      count = count - 1
      if v == det then det = nil end
    end
    local cnt = {}
    for i = 1, MINUTES do cnt[i] = 0 end
    e = { key = key, a = a, b = b, ab = 0, ba = 0, types = {}, last = t, cnt = cnt, wc = 0 }
    set_title(e)
    tab[key] = e
    count = count + 1
    order[count] = e
  end
  if src == a then e.ab = e.ab + 1 else e.ba = e.ba + 1 end
  local ty = p.type or -1
  e.types[ty] = (e.types[ty] or 0) + 1
  if t >= e.last then
    e.last = t
    e.snr, e.rssi, e.hops, e.route = p.snr, p.rssi, p.hops, p.route
  end
  if cur_min - m < MINUTES then
    local s = slot(m)
    e.cnt[s] = e.cnt[s] + 1
  end
  wdirty = true
end

-- ---- main screen -----------------------------------------------------------
local function before(x, y)
  local m = SORTS[sort_i]
  if m == "name" then
    if x.lc ~= y.lc then return x.lc < y.lc end
  elseif m == "recent" then
    if x.last ~= y.last then return x.last > y.last end
  else
    if x.wc ~= y.wc then return x.wc > y.wc end
    if x.last ~= y.last then return x.last > y.last end
  end
  return x.key < y.key
end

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
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.text); row.cnt:width(col.w_cnt, "right")
  row.pct = ui.label("", col.x_pct, ry, 12, C.accent); row.pct:width(col.w_pct, "right")
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" then return end
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  if wdirty then
    wdirty = false
    total, heard = 0, 0
    local from = cur_min - span + 1
    local from_ms = from * 60000
    for i = 1, count do
      local e = order[i]
      local c = 0
      if e.last >= from_ms then                 -- last heard before the window: nothing to add up
        local cnt = e.cnt
        for k = from, cur_min do c = c + cnt[k % MINUTES + 1] end
      end
      e.wc = c
      total = total + c
      if c > 0 then heard = heard + 1 end
    end
    table.sort(order, before)
    -- the rows on show: the pairs heard in the window that pass the filter
    view_n = 0
    for i = 1, count do
      local e = order[i]
      if e.wc > 0 and (filter == "" or e.lc:find(filter, 1, true)) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
  end

  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if span < n then s = string.format(tr("%d pairs, %d frames, %d of %d min"), heard, total, span, n)
  else s = string.format(tr("%d pairs, %d frames, %d min"), heard, total, n) end
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, heard) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.cnt:color(m == "pkts" and C.accent or C.sub)
  head.ago:color(m == "recent" and C.accent or C.sub)
  head.name:color(m == "name" and C.accent or C.sub)

  local now = sys.millis()
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        row.name:set(e.fit)
        row.cnt:set(fmt_n(e.wc))
        row.pct:set(string.format("%d%%", (e.wc * 100 + total // 2) // total))
        row.ago:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.cnt:set(""); row.pct:set(""); row.ago:set("")
      end
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif heard > 0 then empty_l:set(tr("No pair matches the filter."))
  elseif count > 0 then empty_l:set(tr("No addressed frame in this window."))
  else empty_l:set(tr("Listening. Pairs appear as addressed frames arrive.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  page, wdirty = 0, true
  paint()
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  page, wdirty = 0, true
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
    wdirty, page = true, 0
    paint()
  end, FILTER_MAX)
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  if ui.scroll then ui.scroll(false) end           -- the detail card scrolls; this page does not
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Filter, Window, Sort and the two page buttons.
  -- Where the summary would not fit beside them, it goes on a line of its own
  -- under; where the buttons are wider than the screen, they take two lines.
  local names = { tr("Window"), tr("Sort"), "<", ">" }
  local acts = { next_window, next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
  end
  local bws, tot = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    tot = tot + bws[i] + G
  end
  local beside = CW - tot - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - tot + G) or X0
  for i, t in ipairs(names) do
    if bx > X0 and bx + bws[i] > X0 + CW then        -- no room left on this line
      bx = X0
      y = y + BH + G
    end
    local bw = math.min(bws[i], X0 + CW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  if beside then
    sum_w = CW - tot - 2 * PAD
    sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
    y = y + BH + G
  else
    y = y + BH + G
    sum_w = CW - 2 * PAD
    sum_l = ui.label("", X0 + PAD, y, 12, C.text)
    y = y + LH12 + G
  end

  -- columns, right to left: ago, share, packets; the pair takes the rest
  col = {}
  col.w_ago = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_pct = math.max(text_w("100%", 12), text_w(tr("Share"), 12)) + PAD
  col.w_cnt = math.max(text_w("9999", 12), text_w(tr("Pkts"), 12)) + PAD
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_pct = col.x_ago - col.w_pct
  col.x_cnt = col.x_pct - col.w_cnt
  col.x_name = X0 + PAD
  col.w_name = col.x_cnt - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Pair"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.cnt = hd(tr("Pkts"), col.x_cnt, col.w_cnt)
  hd(tr("Share"), col.x_pct, col.w_pct)
  head.ago = hd(tr("Ago"), col.x_ago, col.w_ago)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  wdirty = true
  paint()
end

-- ---- detail card -----------------------------------------------------------
local function types_text(e)
  local parts, keys = {}, {}
  for ty in pairs(e.types) do keys[#keys + 1] = ty end
  table.sort(keys)
  for i, ty in ipairs(keys) do
    parts[i] = (TN[ty] or ("T" .. ty)) .. " " .. e.types[ty]
  end
  return table.concat(parts, ", ")
end

local function paint_detail()
  if mode ~= "detail" then return end
  local e = det
  if not e then build_main(); return end       -- the pair was dropped from the list
  local w = dv.w
  dv[1]:set(string.format(tr("%d frames"), e.ab))
  dv[2]:set(string.format(tr("%d frames"), e.ba))
  dv[3]:set(fit(types_text(e), w, 12))
  if e.snr then
    dv[4]:set(string.format("%.1f dB, %d dBm", e.snr, e.rssi or 0))
    dv[4]:color(limit and grade(e.snr - limit) or C.text)
  else
    dv[4]:set("--")
  end
  dv[5]:set(string.format(tr("%s ago"), fmt_ago(sys.millis() - e.last)))
end

-- The contacts whose key starts with either byte of the pair on the card. Only
-- NAMES names per byte are kept for the rows, so the card reads the contacts
-- again, a page per step, and is drawn again when they are all read.
local function det_scan(gen, off, acc)
  if closed or gen ~= det_gen or mode ~= "detail" or not det then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.name then
      local l = acc[c.pubkey:sub(1, 2):lower()]
      if l then
        l.n = l.n + 1
        if #l < DET_MAX then l[#l + 1] = c.name end
      end
    end
  end
  if got == PAGE then
    timer.after(100, function() det_scan(gen, off + got, acc) end)
  else
    det_names = acc
    build_detail(det, true)
  end
end

-- The card of one pair: the figures, then for each of its two bytes every
-- contact whose key starts with it, one to a row. The page scrolls, because
-- on a large mesh a byte is shared by many contacts.
build_detail = function(e, again)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", e, {}
  if not again then
    det_gen = det_gen + 1
    det_names = nil
    local acc = { [e.a] = { n = 0 } }
    if not acc[e.b] then acc[e.b] = { n = 0 } end
    det_scan(det_gen, 0, acc)
    if det_names then return end               -- read in one step: the card is drawn already
  end
  ui.clear()
  if ui.scroll then ui.scroll(true) end
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(e.a .. " <> " .. e.b, CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16, C.accent, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { e.a .. " > " .. e.b, e.b .. " > " .. e.a, tr("Kinds"), tr("Last signal"), tr("Last heard") }
  local step = LH12 + G
  local kw = 0
  for _, k in ipairs(keys) do
    local w = text_w(k, 12)
    if w > kw then kw = w end
  end
  kw = math.min(kw, (CW - 2 * PAD) // 2) + PAD
  dv.w = CW - 2 * PAD - kw
  for i, k in ipairs(keys) do
    local cy = y + (i - 1) * step
    ui.label(fit(k, kw - PAD, 12), X0 + PAD, cy, 12, C.sub)
    dv[i] = ui.label("", X0 + PAD + kw, cy, 12, C.text)
  end
  y = y + #keys * step + G

  -- each byte, then its contacts, one to a row
  local nw = CW - 2 * PAD
  local sides = { e.a }
  if e.b ~= e.a then sides[2] = e.b end
  for _, b in ipairs(sides) do
    local l = det_names and det_names[b]
    local head
    if not l then head = string.format(tr("%s: reading contacts"), b)
    elseif l.n == 0 then head = string.format(tr("%s: not a contact"), b)
    elseif l.n == 1 then head = string.format(tr("%s: 1 contact"), b)
    else head = string.format(tr("%s: %d contacts"), b, l.n) end
    ui.label(fit(head, nw, 12), X0 + PAD, y, 12, C.accent)
    y = y + step
    if l then
      table.sort(l)
      for i = 1, #l do
        ui.label(fit(l[i], nw - PAD, 12), X0 + 2 * PAD, y, 12, C.text)
        y = y + step
      end
      if l.n > #l then
        ui.label(fit(string.format(tr("and %d more"), l.n - #l), nw - PAD, 12), X0 + 2 * PAD, y, 12, C.sub)
        y = y + step
      end
    end
    y = y + G
  end

  local note = tr("Counts are since the app opened. A byte is shared by every node whose key starts with it.")
  local l = ui.label(note, X0 + PAD, y, 12, C.sub); l:width(nw)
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
  -- this radio's own byte, so traffic to and from it can be named
  local ok, me = pcall(mesh.self)
  if ok and type(me) == "table" and me.pubkey then add_name(me.pubkey, tr("this radio")) end
  -- the frames from before the app opened, oldest first; older than the hour
  -- the buckets cover are left out
  local now = sys.millis()
  local ok2, log = pcall(mesh.rx_log)
  if ok2 and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      local ago = p.ago_ms or 0
      if ago < (MINUTES - 1) * 60000 then record(p, now - ago) end
    end
  end
  advance(now // 60000)
  build_main()
  load_contacts()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
