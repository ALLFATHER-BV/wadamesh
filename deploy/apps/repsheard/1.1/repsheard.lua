-- Reps Heard (Lua): which repeaters this radio actually hears.
--
-- Every flooded packet carries the hashes of the repeaters it came through. The
-- last one is the repeater our radio heard, so the packet's RSSI and SNR describe
-- our link to it. This app tallies those per repeater: packets heard, the last,
-- average and best SNR, the last RSSI and when it was last heard. Repeaters that
-- only show up earlier in a path (part of the mesh, but not heard from here) are
-- listed dimmed, with the number of paths they appeared in.
--
-- Receive-only: it never transmits and saves nothing.
--
-- A hash is 1 to 4 bytes of the repeater's key, so one hash can match several
-- contacts. A name is shown only when exactly one repeater or room matches, and
-- the different hash sizes of that one contact share a row.
--
-- Large meshes: the table holds the MAXN repeaters seen most recently, and
-- names come from the first MAXR repeater and room contacts; both are bounded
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
local WARN = C.warn or 0xE8A33D
local app = {}

local MAXN = 120                       -- repeaters kept; the oldest unheard goes first
local MAXR = 500                       -- repeater and room contacts kept for naming
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local SEED_HOPS = 300                  -- path hops handled per step when reading the log
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SORTS = { "pkts", "snr", "recent", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local can_paths = true
local tab, order, count, nheard = {}, {}, 0, 0
local dirty = true
local sort_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}                       -- the repeater drawn on each row
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local limit                            -- SNR floor of the current spreading factor
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the table key it is filed under
local c_off, c_kept = 0, 0
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local det, dv = nil, {}                -- the repeater on the detail card, its value labels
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
-- The repeater and room contacts whose key starts with hash h: how many, up to
-- four of their names, and the key prefix of the first.
local function match(h)
  local l = byfirst[h:sub(1, 2)]
  local n, cand, pk = 0, {}, nil
  if l then
    for i = 1, #l, 2 do
      if l[i]:sub(1, #h) == h then
        n = n + 1
        if n == 1 then pk = l[i] end
        if n <= 4 then cand[n] = l[i + 1] end
      end
    end
  end
  return n, cand, pk
end

local function set_title(e)
  if e.cn == 1 then e.title = e.cand[1]               -- a known repeater by its name alone
  elseif e.cn > 1 then e.title = string.format(tr("%s  (%d known)"), e.hash, e.cn)
  else e.title = e.hash end
  -- what the filter looks in: the row's text and, though a named row does not
  -- show it, the hash
  e.lc = (e.title .. " " .. e.hash):lower()
  e.sname = (e.cn == 1 and e.cand[1] or e.hash):lower()   -- what the name order goes by
  e.fit = nil
end

-- Senders choose the hash size (1 to 4 bytes) per packet, so one repeater turns
-- up as "4f", "4f5d" and "4f5d82". A hash that matches exactly one contact is
-- filed under that contact, which puts all its sizes in one row; the longest
-- hash seen is the one shown.
local function add_hash(e, h)
  if e.hs[h] then return end
  e.hs[h] = true
  e.hl[#e.hl + 1] = h
  if #h > #e.hash then e.hash = h; set_title(e) end
end

local reindex

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c_kept < MAXR and c.pubkey and c.name and (c.type == REP or c.type == ROOM) then
      c_kept = c_kept + 1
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
    reindex()
  end
end

-- ---- the table -------------------------------------------------------------
local function seen_at(e) return e.n > 0 and e.heard_at or e.last end

local function drop(v)
  tab[v.key] = nil
  for i = 1, count do
    if order[i] == v then table.remove(order, i); break end
  end
  count = count - 1
  if v.n > 0 then nheard = nheard - 1 end
end

-- The entry for a hash, made if needed. When the table is full the oldest
-- repeater that was never heard directly makes room; a heard one only makes room
-- for another heard one.
local function entry(h, heard, t)
  local key = alias[h]
  local n, cand, pk
  if not key then
    n, cand, pk = match(h)
    key = n == 1 and ("=" .. pk) or h
    if alias_n >= 256 then alias, alias_n = {}, 0 end
    alias[h] = key
    alias_n = alias_n + 1
  end
  local e = tab[key]
  if e then add_hash(e, h); return e end
  if count >= MAXN then
    local victim
    for _, v in pairs(tab) do
      if v.n == 0 and (not victim or v.last < victim.last) then victim = v end
    end
    if not victim then
      if not heard then return nil end
      for _, v in pairs(tab) do
        if not victim or v.last < victim.last then victim = v end
      end
    end
    drop(victim)
  end
  if not n then n, cand, pk = match(h) end
  e = { key = key, hash = h, hs = { [h] = true }, hl = { h }, cn = n, cand = cand,
        n = 0, via = 0, last = t, heard_at = t, rssi = 0, snr = 0, sum = 0, best = -999 }
  set_title(e)
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- The contacts finished loading: file every repeater again, now that all the
-- names are known, and fold together the rows that turn out to be one contact.
reindex = function()
  local old = order
  tab, order, count, nheard = {}, {}, 0, 0
  alias, alias_n = {}, 0
  for i = 1, #old do
    local e = old[i]
    local n, cand, pk = match(e.hash)
    local key = n == 1 and ("=" .. pk) or e.hash
    local t = tab[key]
    if t then
      if e.n > 0 and (t.n == 0 or e.heard_at > t.heard_at) then
        t.rssi, t.snr, t.heard_at = e.rssi, e.snr, e.heard_at
      end
      t.n, t.via, t.sum = t.n + e.n, t.via + e.via, t.sum + e.sum
      if e.best > t.best then t.best = e.best end
      if e.last > t.last then t.last = e.last end
      for _, h in ipairs(e.hl) do add_hash(t, h) end
    else
      e.key, e.cn, e.cand = key, n, cand
      set_title(e)
      tab[key] = e
      count = count + 1
      order[count] = e
    end
  end
  for i = 1, count do
    if order[i].n > 0 then nheard = nheard + 1 end
  end
  dirty = true
end

-- One received frame, heard at time t. Returns the hops it walked.
local function record(p, t)
  local path = p.path
  if not path then return 0 end        -- not a flood: no repeater information
  local lh = p.last_hop
  local np = #path
  for i = 1, np do
    local k = path[i]
    if k ~= lh then
      local e = entry(k, false, t)
      if e then
        e.via = e.via + 1
        if t > e.last then e.last = t end
      end
    end
  end
  if lh then
    local e = entry(lh, true, t)
    if e.n == 0 then nheard = nheard + 1 end
    e.n = e.n + 1
    e.via = e.via + 1
    e.rssi, e.snr = p.rssi, p.snr
    e.sum = e.sum + p.snr
    if p.snr > e.best then e.best = p.snr end
    e.last, e.heard_at = t, t
  end
  dirty = true
  return np + 1
end

local function before(a, b)
  local ha, hb = a.n > 0, b.n > 0
  local m = SORTS[sort_i]
  if m == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  elseif m == "recent" then
    local ta, tb = seen_at(a), seen_at(b)
    if ta ~= tb then return ta > tb end
  else
    if ha ~= hb then return ha end     -- heard repeaters above the path-only ones
    if ha and m == "snr" then
      local sa, sb = a.sum / a.n, b.sum / b.n
      if sa ~= sb then return sa > sb end
    elseif ha then
      if a.n ~= b.n then return a.n > b.n end
    elseif a.via ~= b.via then
      return a.via > b.via
    end
  end
  return a.key < b.key
end

-- ---- main screen -----------------------------------------------------------
-- The table is drawn a page at a time: as many rows as fit, with buttons to
-- turn the page. Nothing scrolls, so the layout is the same on every screen.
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
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  if col.rssi then
    row.rssi = ui.label("", col.x_rssi, ry, 12, C.sub); row.rssi:width(col.w_rssi, "right")
  end
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.text); row.cnt:width(col.w_cnt, "right")
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

local function paint()
  if mode ~= "main" then return end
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
  local s = string.format(tr("%d heard, %d in paths"), nheard, count - nheard)
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.snr:color(m == "snr" and C.accent or C.sub)
  head.cnt:color(m == "pkts" and C.accent or C.sub)
  head.ago:color(m == "recent" and C.accent or C.sub)
  head.name:color(m == "name" and C.accent or C.sub)
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        row.name:set(e.fit)
        row.name:color(e.n > 0 and C.text or C.sub)
        if e.n > 0 then
          row.snr:set(string.format("%.1f", e.snr))
          row.snr:color(limit and grade(e.snr - limit) or C.text)
          if row.rssi then row.rssi:set(tostring(e.rssi)) end
          row.cnt:set(fmt_n(e.n)); row.cnt:color(C.text)
        else
          row.snr:set("--"); row.snr:color(C.sub)
          if row.rssi then row.rssi:set("--") end
          row.cnt:set(fmt_n(e.via)); row.cnt:color(C.sub)
        end
        row.ago:set(fmt_ago(now - seen_at(e)))
      else
        row.name:set(""); row.snr:set(""); row.cnt:set(""); row.ago:set("")
        if row.rssi then row.rssi:set("") end
      end
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif count > 0 then empty_l:set(tr("No repeater matches the filter."))
  elseif not can_paths then empty_l:set(tr("This firmware does not report repeater paths. Update it to use this app."))
  else empty_l:set(tr("Listening. Repeaters appear as flooded packets arrive.")) end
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

  -- columns, right to left: ago, packets, RSSI (when there is room), SNR; the name takes the rest
  col = {}
  col.w_ago  = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_cnt  = math.max(text_w("9999", 12), text_w(tr("Pkts"), 12)) + PAD
  col.w_rssi = math.max(text_w("-120", 12), text_w(tr("RSSI"), 12)) + PAD
  col.w_snr  = math.max(text_w("-12.5", 12), text_w(tr("SNR"), 12)) + PAD
  col.rssi = CW >= text_w("0", 12) * 44
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_cnt = col.x_ago - col.w_cnt
  col.x_rssi = col.rssi and (col.x_cnt - col.w_rssi) or col.x_cnt
  col.x_snr = col.x_rssi - col.w_snr
  col.x_name = X0 + PAD
  col.w_name = col.x_snr - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.snr = hd(tr("SNR"), col.x_snr, col.w_snr)
  if col.rssi then hd(tr("RSSI"), col.x_rssi, col.w_rssi) end
  head.cnt = hd(tr("Pkts"), col.x_cnt, col.w_cnt)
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
  if mode ~= "detail" or not e then return end
  local now = sys.millis()
  local heard = e.n > 0
  dv[1]:set(heard and string.format(tr("%d packets"), e.n) or tr("never"))
  dv[2]:set(string.format(tr("%d paths"), e.via))
  dv[3]:set(heard and string.format("%.1f dB", e.snr) or "--")
  dv[4]:set(heard and string.format("%.1f dB", e.sum / e.n) or "--")
  dv[5]:set(heard and string.format("%.1f dB", e.best) or "--")
  dv[6]:set(heard and (e.rssi .. " dBm") or "--")
  if heard and limit then
    local m = e.snr - limit
    dv[7]:set(string.format("%.1f dB", m)); dv[7]:color(grade(m))
  else
    dv[7]:set("--"); dv[7]:color(C.sub)
  end
  dv[8]:set(string.format(tr("%s ago"), fmt_ago(now - seen_at(e))))
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", e, {}
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(e.title, CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16,
           e.n > 0 and C.accent or C.sub, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { tr("Heard directly"), tr("Seen in"), tr("SNR"), tr("SNR average"), tr("SNR best"),
                 tr("RSSI"), tr("Margin"), e.n > 0 and tr("Last heard") or tr("Last seen") }
  local step = LH12 + G
  -- one column of readings, or two when they would not fit a short, wide screen
  local cols = 1
  if y + #keys * step > H - M and CW >= text_w("0", 12) * 48 then cols = 2 end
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
  if e.cn > 1 then
    note = string.format(tr("Hash %s matches %d contacts: %s"), e.hash, e.cn, table.concat(e.cand, ", "))
    if e.cn > #e.cand then note = note .. ", ..." end
  elseif e.cn == 0 then
    note = string.format(tr("No repeater in your contacts starts with %s."), e.hash)
  elseif #e.hl > 1 then
    note = string.format(tr("Seen in paths as %s."), table.concat(e.hl, ", "))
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
-- The log from before the app opened, oldest first, a bounded number of path
-- hops per step so a log full of long paths cannot use up a callback's budget.
local function seed(log, i, t_read)
  if closed then return end
  local used = 0
  while i >= 1 and used < SEED_HOPS do
    local p = log[i]
    used = used + record(p, t_read - (p.ago_ms or 0)) + 1
    i = i - 1
  end
  if i >= 1 then timer.after(60, function() seed(log, i, t_read) end) end
end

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
  if caps.touch then app.on_input = on_input; touch_board = true end
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  build_main()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" and #log > 0 then seed(log, #log, sys.millis()) end
  load_contacts()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
