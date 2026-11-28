-- Conversations (Lua): which pairs of nodes exchange addressed traffic.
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
-- Input: the app has no on_input. Everything that can be picked is one of the
-- firmware's own cursor stops (buttons, and row labels made pickable with
-- on_press), so every board drives it the way it drives the rest of the
-- interface, with nothing here that depends on which board it is.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local MINUTES = 60                     -- buckets kept per pair, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local MAXN = 40                        -- pairs kept; the one heard longest ago goes first
local PAGE = 100                       -- contacts read per step
local NAMES = 3                        -- contact names kept per key byte
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
-- MeshCore payload types
local TN = { [0]="REQ", [1]="RSP", [2]="TXT", [3]="ACK", [4]="ADV", [5]="GRP", [6]="DAT", [7]="ANO",
             [8]="PTH", [9]="TRC", [10]="MPT", [11]="CTL", [15]="RAW" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local tab, order, count = {}, {}, 0
local cur_min, first_min
local wdirty = true                    -- the window sums and the order need working out
local win_i = 1
local total, heard = 0, 0              -- frames and pairs in the window
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col = {}
local sum_l, sum_w, empty_l
local limit
local who = {}                         -- key byte (2 hex) -> { n = contacts with it, name, name, ... }
local c_off, loading = 0, true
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
    for i = 1, count do order[i].fit = nil end   -- the rows can be named now
  end
end

-- A byte as it is shown in a row: with the name when only one node has it.
local function side(b)
  local l = who[b]
  -- not while the contacts are still being read: a byte that looks like one
  -- node's so far may turn out to be shared
  if not loading and l and l.n == 1 then return b .. " " .. l[1] end
  return b
end

-- A byte's candidates, spelled out for the detail card.
local function candidates(b)
  local l = who[b]
  if loading then return tr("reading contacts") end
  if not l then return tr("not a contact") end
  if l.n == 1 then return l[1] end
  local s = string.format(tr("%d contacts: %s"), l.n, table.concat(l, ", "))
  if l.n > #l then s = s .. ", ..." end
  return s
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
  if x.wc ~= y.wc then return x.wc > y.wc end
  if x.last ~= y.last then return x.last > y.last end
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
      if kind ~= "long" then build_detail(shown[i]) end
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
    for i = 1, count do
      local e = order[i]
      local c, cnt = 0, e.cnt
      for k = cur_min - span + 1, cur_min do c = c + cnt[slot(k)] end
      e.wc = c
      total = total + c
      if c > 0 then heard = heard + 1 end
    end
    table.sort(order, before)
  end

  local pages = math.max(1, (heard + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if span < n then s = string.format(tr("%d pairs, %d frames, %d of %d min"), heard, total, span, n)
  else s = string.format(tr("%d pairs, %d frames, %d min"), heard, total, n) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))

  local now = sys.millis()
  for i = 1, rows_n do
    local e = order[page * rows_n + i]
    if e and e.wc == 0 then e = nil end         -- silent in this window: sorted to the end
    local row = rows[i]
    if e and not row then row = make_row(i) end
    shown[i] = e
    if row then
      if e then
        if not e.fit then e.fit = fit(side(e.a) .. " <> " .. side(e.b), col.w_name, 12) end
        row.name:set(e.fit)
        row.cnt:set(fmt_n(e.wc))
        row.pct:set(string.format("%d%%", (e.wc * 100 + total // 2) // total))
        row.ago:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.cnt:set(""); row.pct:set(""); row.ago:set("")
      end
    end
  end
  if heard > 0 then empty_l:set("")
  elseif count > 0 then empty_l:set(tr("No addressed frame in this window."))
  else empty_l:set(tr("Listening. Pairs appear as addressed frames arrive.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  page, wdirty = 0, true
  paint()
end

local function turn(d)
  page = page + d
  paint()
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Window and the two page buttons
  local names = { tr("Window"), "<", ">" }
  local acts = { next_window, function() turn(-1) end, function() turn(1) end }
  local bws, tot = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    tot = tot + bws[i] + G
  end
  sum_w = CW - tot - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
  local bx = X0 + CW - tot + G
  for i, t in ipairs(names) do
    ui.button(t, bx, y, bws[i], BH, acts[i])
    bx = bx + bws[i] + G
  end
  y = y + BH + G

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
  end
  ui.label(fit(tr("Pair"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("Pkts"), col.x_cnt, col.w_cnt)
  hd(tr("Share"), col.x_pct, col.w_pct)
  hd(tr("Ago"), col.x_ago, col.w_ago)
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
  dv[1]:set(fit(candidates(e.a), w, 12))
  dv[2]:set(fit(candidates(e.b), w, 12))
  dv[3]:set(string.format(tr("%d frames"), e.ab))
  dv[4]:set(string.format(tr("%d frames"), e.ba))
  dv[5]:set(fit(types_text(e), w, 12))
  if e.snr then
    dv[6]:set(string.format("%.1f dB, %d dBm", e.snr, e.rssi or 0))
    dv[6]:color(limit and grade(e.snr - limit) or C.text)
  else
    dv[6]:set("--")
  end
  dv[7]:set(string.format(tr("%s ago"), fmt_ago(sys.millis() - e.last)))
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", e, {}
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(e.a .. " <> " .. e.b, CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16, C.accent, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { e.a, e.b, e.a .. " > " .. e.b, e.b .. " > " .. e.a, tr("Kinds"), tr("Last signal"),
                 tr("Last heard") }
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
    if cy + LH12 <= H - M then
      ui.label(fit(k, kw - PAD, 12), X0 + PAD, cy, 12, C.sub)
      dv[i] = ui.label("", X0 + PAD + kw, cy, 12, C.text)
    else
      dv[i] = { set = function() end, color = function() end }   -- no room on this screen
    end
  end
  y = y + #keys * step + G

  local note = tr("Counts are since the app opened. A byte is shared by every node whose key starts with it.")
  local nw = CW - 2 * PAD
  local nl = ui.text_lines and ui.text_lines(note, nw, 12) or 3
  if y + nl * LH12 <= H - M then
    local l = ui.label(note, X0 + PAD, y, 12, C.sub); l:width(nw)
  end
  paint_detail()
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
  local caps = sys.caps and sys.caps() or {}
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
