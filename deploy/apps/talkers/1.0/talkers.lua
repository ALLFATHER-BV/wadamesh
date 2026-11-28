-- Top Talkers (Lua): which transmitters take up the channel, as heard from here.
--
-- The Airtime app shows how busy the channel is; this shows who makes it busy.
-- For every received frame the time it spent on the air is worked out from its
-- length and the radio's spreading factor and bandwidth, and credited to the
-- transmitter this radio heard: the last-hop repeater of a relayed flood. Frames
-- with no repeater to name go to one of two shared rows: floods heard straight
-- from their sender, and directly routed frames, whose transmitter is not known.
-- The list shows packets, airtime and share per transmitter over the last 5, 15
-- or 60 minutes, busiest first.
--
-- The airtime is an estimate: Semtech's time-on-air formula, the same one the
-- firmware uses in its radio settings, with coding rate 4/5 and an 8-symbol
-- preamble, which apps are not told and MeshCore uses by default. The shares
-- between transmitters do not depend on those two values.
--
-- Receive-only: it never transmits and saves nothing. Counting starts when the
-- app opens (plus the few frames in the firmware's own log).
--
-- A hash is 1 to 4 bytes of the repeater's key, so one hash can match several
-- contacts. A name is shown only when exactly one repeater or room matches, and
-- the different hash sizes of that one contact count as one transmitter. The
-- contacts are read before any packet is counted, so that holds from the start.
--
-- Input: the app has no on_input. The controls are firmware buttons, so every
-- board reaches them the way it reaches any other button.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept per transmitter, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local MAXN = 24                        -- repeaters kept; the one heard longest ago goes first
local MAXQ = 200                       -- packets held while the contacts are read
local PAGE = 100                       -- contacts read per step
local STEP = 40                        -- held packets handled per step
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local CR, PREAMBLE = 5, 8              -- coding rate 4/5 and preamble symbols, assumed
local K_DIRECT, K_ROUTED = "\1d", "\1r"

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local tab, order, count = {}, {}, 0
local cur_min, first_min
local win_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col = {}
local sum_l, sum_w, empty_l
local tsym, sf_now, lowrate            -- symbol time (ms), spreading factor, low-data-rate flag
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the key it is filed under
local c_off = 0
local ready, busy = false, true        -- contacts read; still catching up on held packets
local queue, qi = {}, 1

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

local function fmt_n(n)
  if n < 10000 then return tostring(n) end
  return (n // 1000) .. "k"
end

-- Airtime in ms as seconds: "0.4s", "12s", then minutes.
local function fmt_air(ms)
  if ms < 10000 then return string.format("%.1fs", ms / 1000) end
  if ms < 600000 then return (ms // 1000) .. "s" end
  return (ms // 60000) .. "m"
end

-- ---- airtime ---------------------------------------------------------------
-- Read the radio settings the estimate depends on.
local function read_radio()
  local st = mesh.stats()
  local sf, bw = st and st.sf, st and st.bw
  if not sf or not bw or bw <= 0 then tsym = nil; return end
  if bw > 2000 then bw = bw / 1000 end     -- given in Hz rather than kHz
  if sf < 5 then sf = 5 end
  sf_now = sf
  tsym = (1 << sf) / bw                    -- ms per symbol
  lowrate = tsym > 16 and 1 or 0           -- low-data-rate optimisation, as the radio applies it
end

-- Semtech's LoRa time on air for a frame of len bytes, in ms (explicit header,
-- CRC on).
local function airtime(len)
  if not tsym then return 0 end
  local num = 8 * len - 4 * sf_now + 28 + 16
  local den = 4 * (sf_now - 2 * lowrate)
  local pe = 0
  if num > 0 and den > 0 then pe = ((num + den - 1) // den) * CR end
  return math.floor((PREAMBLE + 4.25 + 8 + pe) * tsym + 0.5)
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

-- ---- the tallies -----------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying every transmitter's buckets for the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    for i = 1, count do
      local e = order[i]
      e.cnt[s], e.air[s] = 0, 0
    end
  end
  cur_min = m
end

local function new_entry(key, t)
  local cnt, air = {}, {}
  for i = 1, MINUTES do cnt[i], air[i] = 0, 0 end
  local e = { key = key, last = t, cnt = cnt, air = air, wc = 0, wa = 0 }
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- One of the two shared rows, for frames with no repeater to name.
local function shared(key, title, t)
  local e = tab[key]
  if not e then
    e = new_entry(key, t)
    e.title, e.keep = title, true
  end
  return e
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
    local vi
    for i = 1, count do
      local v = order[i]
      if not v.keep and (not vi or v.last < order[vi].last) then vi = i end
    end
    if vi then
      local v = table.remove(order, vi)
      tab[v.key] = nil
      count = count - 1
    end
  end
  if not n then n, name, pk = match(h) end
  e = new_entry(key, t)
  e.hash, e.cn, e.name = h, n, name
  set_title(e)
  return e
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  local m = t // 60000
  advance(m)
  local e
  local r = p.route
  if r == 0 or r == 1 then
    if p.last_hop then e = entry(p.last_hop, t)
    else e = shared(K_DIRECT, tr("(heard directly)"), t) end
  else
    e = shared(K_ROUTED, tr("(routed, sender unknown)"), t)
  end
  if t > e.last then e.last = t end
  if cur_min - m < MINUTES then        -- a held packet can be older than the buckets reach
    local s = slot(m)
    e.cnt[s] = e.cnt[s] + 1
    e.air[s] = e.air[s] + airtime(p.len or 0)
  end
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

-- ---- screen ----------------------------------------------------------------
local function before(a, b)
  if a.wa ~= b.wa then return a.wa > b.wa end
  if a.wc ~= b.wc then return a.wc > b.wc end
  return a.key < b.key
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.sub); row.cnt:width(col.w_cnt, "right")
  row.air = ui.label("", col.x_air, ry, 12, C.text); row.air:width(col.w_air, "right")
  row.pct = ui.label("", col.x_pct, ry, 12, C.accent); row.pct:width(col.w_pct, "right")
  rows[i] = row
  return row
end

local function paint()
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local total, heard = 0, 0
  for i = 1, count do
    local e = order[i]
    local c, a = 0, 0
    for k = cur_min - span + 1, cur_min do
      local s = slot(k)
      c = c + e.cnt[s]
      a = a + e.air[s]
    end
    e.wc, e.wa = c, a
    total = total + a
    if c > 0 then heard = heard + 1 end
  end
  table.sort(order, before)

  local pages = math.max(1, (heard + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if not ready then
    s = tr("Reading contacts...")
  else
    -- the share of the window this radio spent receiving frames
    local busy_pct = total / (span * 600)       -- ms over minutes, as a percentage
    if span < n then s = string.format(tr("Busy %.1f%%, %d of %d min"), busy_pct, span, n)
    else s = string.format(tr("Busy %.1f%%, last %d min"), busy_pct, n) end
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))

  for i = 1, rows_n do
    local e = order[page * rows_n + i]
    if e and e.wc == 0 then e = nil end         -- silent in this window: sorted to the end
    local row = rows[i]
    if e and not row then row = make_row(i) end
    if row then
      if e then
        if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
        row.name:set(e.fit)
        row.name:color(e.keep and C.sub or C.text)
        row.cnt:set(fmt_n(e.wc))
        row.air:set(fmt_air(e.wa))
        row.pct:set(total > 0 and string.format("%d%%", (e.wa * 100 + total // 2) // total) or "--")
      else
        row.name:set(""); row.cnt:set(""); row.air:set(""); row.pct:set("")
      end
    end
  end
  if heard > 0 or not ready then empty_l:set("")
  elseif not tsym then empty_l:set(tr("The radio settings are not available, so airtime cannot be worked out."))
  else empty_l:set(tr("Listening. Transmitters appear as packets arrive.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  page = 0
  paint()
end

local function turn(d)
  page = page + d
  paint()
end

local function build()
  if ui.clear then ui.clear() end
  rows = {}
  local y = M

  -- top line: the summary, then Window and the two page buttons
  local names = { tr("Window"), "<", ">" }
  local acts = { next_window, function() turn(-1) end, function() turn(1) end }
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  sum_w = CW - total - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
  local bx = X0 + CW - total + G
  for i, t in ipairs(names) do
    ui.button(t, bx, y, bws[i], BH, acts[i])
    bx = bx + bws[i] + G
  end
  y = y + BH + G

  -- columns, right to left: share, airtime, packets; the transmitter takes the rest
  col = {}
  col.w_pct = math.max(text_w("100%", 12), text_w(tr("Share"), 12)) + G
  col.w_air = math.max(text_w("99.9s", 12), text_w(tr("Air"), 12)) + PAD
  col.w_cnt = math.max(text_w("9999", 12), text_w(tr("Pkts"), 12)) + PAD
  col.x_pct = X0 + CW - PAD - col.w_pct
  col.x_air = col.x_pct - col.w_air
  col.x_cnt = col.x_air - col.w_cnt
  col.x_name = X0 + PAD
  col.w_name = col.x_cnt - col.x_name - G
  for i = 1, count do order[i].fit = nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(fit(tr("Transmitter"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("Pkts"), col.x_cnt, col.w_cnt)
  hd(tr("Air"), col.x_air, col.w_air)
  hd(tr("Share"), col.x_pct, col.w_pct)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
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
  read_radio()
  -- the packets from before the app opened, oldest first; they wait with any
  -- that arrive until the contacts are read
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      local ago = p.ago_ms or 0
      if ago < (MINUTES - 1) * 60000 then queue[#queue + 1] = { p, now - ago } end
    end
  end
  -- the first minute counted is that of the oldest held packet
  advance((queue[1] and queue[1][2] or now) // 60000)
  advance(now // 60000)
  build()
  load_contacts()
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  local t = sys.millis()
  if busy then
    if #queue < MAXQ then queue[#queue + 1] = { p, t } end
  else
    record(p, t)
  end
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  read_radio()
  paint()
end

function app.on_close()
  closed = true
end

return app
