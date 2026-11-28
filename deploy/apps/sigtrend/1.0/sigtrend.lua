-- Signal Trend (Lua): one repeater's SNR over the last hour, as a chart.
--
-- A flooded packet that came through a repeater was heard from its last hop, so
-- the packet's SNR describes this radio's link to that repeater. This app keeps
-- those readings per repeater in one-minute buckets covering the last hour. The
-- first screen lists the repeaters heard; picking one draws its chart: for each
-- minute the range of SNR heard (a thin bar) and the average (a dot, joined to
-- its neighbours), against the lowest SNR the current spreading factor can
-- still decode. It shows whether a link is steady, fading or cutting in and out,
-- which a single last or average figure does not.
--
-- Receive-only: it never transmits and saves nothing. The history starts when
-- the app opens (plus the few frames in the firmware's own log).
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
local WARN = C.warn or 0xE8A33D
local app = {}

local MINUTES = 60                     -- buckets kept per repeater, one per minute
local MAXN = 20                        -- repeaters kept; the one heard longest ago goes first
local MAXQ = 200                       -- packets held while the contacts are read
local PAGE = 100                       -- contacts read per step
local STEP = 40                        -- held packets handled per step
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local can_paths = true
local tab, order, count = {}, {}, 0
local cur_min
local dirty, cdirty = true, true       -- the list needs sorting; the chart needs drawing
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col = {}
local sum_l, sum_w, empty_l
local limit, sf                        -- SNR floor of the current spreading factor
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the key it is filed under
local c_off = 0
local ready, busy = false, true        -- contacts read; still catching up on held packets
local queue, qi = {}, 1
local det, cv, cvw, cvh, stat_l, stat_w, note_l, note_w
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

-- ---- the history -----------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying every repeater's buckets for the minutes in between.
local function advance(m)
  if not cur_min then cur_min = m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    for i = 1, count do order[i].cnt[s] = 0 end
  end
  cur_min = m
  cdirty = true
end

-- The entry for a last-hop hash, made if needed. A hash that matches exactly
-- one contact is filed under that contact, so "4f", "4f5d" and "4f5d82" of one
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
    local vi = 1
    for i = 2, count do
      if order[i].last < order[vi].last then vi = i end
    end
    local v = table.remove(order, vi)
    tab[v.key] = nil
    count = count - 1
  end
  if not n then n, name, pk = match(h) end
  -- per minute: how many packets, the sum of their SNR, the lowest and the highest
  local cnt, sum, mn, mx = {}, {}, {}, {}
  for i = 1, MINUTES do cnt[i], sum[i], mn[i], mx[i] = 0, 0, 0, 0 end
  e = { key = key, hash = h, cn = n, name = name, n = 0, last = t, snr = 0, rssi = 0,
        cnt = cnt, sum = sum, mn = mn, mx = mx }
  set_title(e)
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  local lh = p.last_hop
  if not lh then return end            -- not relayed: the signal is not a repeater's
  local m = t // 60000
  advance(m)
  local e = entry(lh, t)
  local snr = p.snr or 0
  e.n = e.n + 1
  if t >= e.last then e.last, e.snr, e.rssi = t, snr, p.rssi or 0 end
  if cur_min - m < MINUTES then        -- a held packet can be older than the buckets reach
    local s = slot(m)
    if e.cnt[s] == 0 then
      e.cnt[s], e.sum[s], e.mn[s], e.mx[s] = 1, snr, snr, snr
    else
      e.cnt[s] = e.cnt[s] + 1
      e.sum[s] = e.sum[s] + snr
      if snr < e.mn[s] then e.mn[s] = snr end
      if snr > e.mx[s] then e.mx[s] = snr end
    end
  end
  dirty = true
  if e == det then cdirty = true end
end

-- The packets held back while the contacts were read, a few per step.
local function pump()
  if closed then return end
  local used = 0
  while qi <= #queue and used < STEP do
    local it = queue[qi]
    queue[qi] = false
    qi = qi + 1
    used = used + 1
    record(it[1], it[2])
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

-- ---- main screen: the repeaters heard --------------------------------------
local function before(a, b)
  if a.n ~= b.n then return a.n > b.n end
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
      if kind ~= "long" then build_detail(shown[i]) end
    end)
  end
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.text); row.cnt:width(col.w_cnt, "right")
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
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
  else s = string.format(tr("%d repeaters heard"), count) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  for i = 1, rows_n do
    local e = order[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        row.name:set(e.fit)
        row.snr:set(string.format("%.1f", e.snr))
        row.snr:color(limit and grade(e.snr - limit) or C.text)
        row.cnt:set(fmt_n(e.n))
        row.ago:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.snr:set(""); row.cnt:set(""); row.ago:set("")
      end
    end
  end
  if count > 0 then empty_l:set("")
  elseif not can_paths then empty_l:set(tr("This firmware does not report repeater paths. Update it to use this app."))
  elseif not ready then empty_l:set("")
  else empty_l:set(tr("Listening. Repeaters appear as relayed packets arrive. Pick one for its chart.")) end
end

local function turn(d)
  page = page + d
  paint()
end

build_main = function()
  mode, det, cv = "main", nil, nil
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y
  sum_l, sum_w, y = top_line(M, { "<", ">" }, { function() turn(-1) end, function() turn(1) end }, 12)

  -- columns, right to left: ago, packets, SNR; the name takes the rest
  col = {}
  col.w_ago = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_cnt = math.max(text_w("9999", 12), text_w(tr("Pkts"), 12)) + PAD
  col.w_snr = math.max(text_w("-12.5", 12), text_w(tr("SNR"), 12)) + PAD
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_cnt = col.x_ago - col.w_cnt
  col.x_snr = col.x_cnt - col.w_snr
  col.x_name = X0 + PAD
  col.w_name = col.x_snr - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("SNR"), col.x_snr, col.w_snr)
  hd(tr("Pkts"), col.x_cnt, col.w_cnt)
  hd(tr("Ago"), col.x_ago, col.w_ago)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
  paint()
end

-- ---- chart screen ----------------------------------------------------------
local function paint_detail()
  if mode ~= "detail" then return end
  local e = det
  if not e or tab[e.key] ~= e then build_main(); return end   -- it was dropped from the table
  if not cdirty then return end
  cdirty = false

  -- the hour's figures
  local n, sum, lo, hi, mins = 0, 0, nil, nil, 0
  for a = 0, MINUTES - 1 do
    local s = slot(cur_min - a)
    local c = e.cnt[s]
    if c > 0 then
      n = n + c
      sum = sum + e.sum[s]
      mins = mins + 1
      if not lo or e.mn[s] < lo then lo = e.mn[s] end
      if not hi or e.mx[s] > hi then hi = e.mx[s] end
    end
  end
  local s
  if n > 0 then
    s = string.format(tr("Last %.1f  avg %.1f  min %.1f  max %.1f dB"), e.snr, sum / n, lo, hi)
  else
    s = string.format(tr("Last %.1f dB, none in the last hour"), e.snr)
  end
  stat_l:set(fit(s, stat_w, 12))
  if note_l then
    if limit then
      s = string.format(tr("%d packets in %d of 60 min. Line: SF%d floor, %.1f dB"), n, mins, sf, limit)
    else
      s = string.format(tr("%d packets in %d of 60 min"), n, mins)
    end
    note_l:set(fit(s, note_w, 12))
  end
  if not cv then return end

  -- the scale: whole dB, wide enough for the readings and the decode floor
  local ymin, ymax = lo or -10, hi or 5
  if limit then
    if limit < ymin then ymin = limit end
    if limit > ymax then ymax = limit end
  end
  ymin, ymax = math.floor(ymin) - 1, math.ceil(ymax) + 1
  if ymax - ymin < 6 then ymax = ymin + 6 end

  local gut = text_w("-20", 12) + G                -- room for the dB labels on the left
  local top, bot = LH12 // 2, cvh - LH12 // 2 - 1
  local px0, pw, ph = gut, cvw - gut - G, bot - top
  local function ypos(v) return bot - math.floor((v - ymin) * ph / (ymax - ymin) + 0.5) end
  local function xpos(a) return px0 + (MINUTES - 1 - a) * (pw - 1) // (MINUTES - 1) end

  cv:fill(C.panel)
  cv:line(px0, top, px0 + pw - 1, top, C.border or C.sub)
  cv:line(px0, bot, px0 + pw - 1, bot, C.border or C.sub)
  cv:text(0, top - LH12 // 2, tostring(ymax), C.sub, 12)
  cv:text(0, bot - LH12 // 2, tostring(ymin), C.sub, 12)
  if limit then                                    -- the decode floor, dashed
    local ly = ypos(limit)
    local dash = math.max(2, pw // 60)
    for x = px0, px0 + pw - 1 - dash, 2 * dash do
      cv:line(x, ly, x + dash, ly, C.bad)
    end
  end
  local lx, ly
  local dot = math.max(1, LH12 // 8)
  for a = MINUTES - 1, 0, -1 do                    -- oldest minute first, left to right
    local sl = slot(cur_min - a)
    local c = e.cnt[sl]
    if c > 0 then
      local x = xpos(a)
      local y = ypos(e.sum[sl] / c)
      if e.mx[sl] > e.mn[sl] then cv:line(x, ypos(e.mx[sl]), x, ypos(e.mn[sl]), C.sub) end
      if lx then cv:line(lx, ly, x, y, C.accent, 2) end   -- joined only to the minute before
      cv:circle(x, y, dot, C.accent)
      lx, ly = x, y
    else
      lx, ly = nil, nil                            -- a silent minute breaks the line
    end
  end
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, cv, note_l = "detail", e, nil, nil
  ui.clear()
  local title_l, title_w, y = top_line(M, { tr("Back") }, { build_main }, 16)
  title_l:color(C.accent)
  title_l:set(fit(e.title, title_w, 16))
  stat_w = CW - 2 * PAD
  stat_l = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G

  -- Below the figures: a second line of text when there is room for it, the
  -- chart in a panel, and the time axis under it. The chart keeps a moderate
  -- shape on tall screens and gives up the extras first on short ones.
  local axis = LH12 + G
  local room = H - M - y
  local min_h = 5 * LH12
  if room - axis - (LH12 + G) >= min_h then
    note_w = CW - 2 * PAD
    note_l = ui.label("", X0 + PAD, y, 12, C.sub)
    y = y + LH12 + G
    room = room - (LH12 + G)
  end
  local with_axis = room - axis >= min_h
  if with_axis then room = room - axis end
  cvw = CW - 2 * PAD
  cvh = math.min(room - 2 * G, cvw * 3 // 5)
  if ui.canvas and cvh >= 3 * LH12 then
    if ui.panel then ui.panel(X0, y, CW, cvh + 2 * G, C.panel, G) end
    cv = ui.canvas(cvw, cvh)
    cv:pos(X0 + PAD, y + G)
    y = y + cvh + 2 * G + G
    if with_axis then
      ui.label(tr("60 min ago"), X0 + PAD, y, 12, C.sub)
      local nl = ui.label(tr("now"), X0 + PAD, y, 12, C.sub)
      nl:width(CW - 2 * PAD, "right")
    end
  end
  cdirty = true
  paint_detail()
end

-- ---- callbacks -------------------------------------------------------------
local function read_limit()
  local st = mesh.stats()
  local l = st and SF_LIMIT[st.sf]
  if l ~= limit then cdirty = true end
  limit, sf = l, st and st.sf
end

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
  can_paths = caps.last_hop and true or false
  read_limit()
  -- the packets from before the app opened, oldest first; they wait with any
  -- that arrive until the contacts are read
  local now = sys.millis()
  advance(now // 60000)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      if p.last_hop then queue[#queue + 1] = { p, now - (p.ago_ms or 0) } end
    end
  end
  build_main()
  load_contacts()
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  if not p.last_hop then return end
  local t = sys.millis()
  if busy then
    if #queue < MAXQ then queue[#queue + 1] = { p, t } end
  else
    record(p, t)
  end
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  read_limit()
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
