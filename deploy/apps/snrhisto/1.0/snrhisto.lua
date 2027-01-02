-- SNR Histo (Lua): how often each SNR occurs.
--
-- Every received frame is counted by its SNR, in steps of 1 dB, for all frames
-- together and for each transmitter by itself. A narrow hump is a steady link, a
-- wide one a link that swings; a dashed line marks the SNR the current spreading
-- factor can still decode, and the bars within NEAR_DB of it are drawn in the
-- warning colour. A frame below that limit is lost and cannot be counted, so a
-- histogram cut off sharply at the line belongs to a link that loses frames.
--
-- Whose signal: an advert with no hops names its sender; a relayed flood was
-- heard from the last repeater on its path, known by a hash of its key (1 to 4
-- bytes). It is counted under the contact when exactly one repeater or room
-- matches, under the hash otherwise. Two repeaters with the same hash cannot be
-- told apart. Other frames do not say who sent them, and count for all frames
-- only.
--
-- Receive-only: it never transmits and saves nothing. Keys are used to match
-- frames while the app is open and are not stored or sent.
--
-- Bounds: only counts are kept, one per step of SNR, for the MAXT transmitters
-- heard most recently; and the key prefix and name of the first MAXR repeater
-- and room contacts, read PAGE per step. Frames that arrive before the first
-- pass over the contacts is done wait for it.
--
-- Input: the controls are firmware buttons, so every board reaches them. On a
-- board with a touch screen a swipe (or the trackball or arrow keys) also steps
-- through the transmitters. A board without touch gets no on_input, because the
-- firmware would then hand its keys to the app and they could no longer reach
-- the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local GRID = C.border or C.sub
local app = {}

local MAXT = 60                        -- transmitters kept; the one heard longest ago goes first
local MAXR = 800                       -- repeater and room contacts kept to match hashes
local MAXA = 100                       -- advert senders whose names are looked up
local MAXP = 60                        -- frames that can wait for the first contact pass
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 30000                -- shortest gap between two contact passes
local LOW, HIGH = -30, 30              -- dB; anything outside is counted at the edge
local NEAR_DB = 3                      -- this close to the decode limit is marked
local MANY = 10                        -- frames needed to leave out the extremes
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local ADV = 4                          -- MeshCore payload type of an advert
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
-- A count: n frames, b[v] of them with an SNR from v up to v + 1, lo and hi the
-- lowest and highest v.
local function new_count(k) return { k = k, n = 0, b = {} } end
local all = new_count()
local tab, list, nt = {}, {}, 0        -- the transmitters: by key or hash, and as a list
local cur = all                        -- the one on show
local dirty = true
local limit                            -- decode limit of the current spreading factor
local byfirst, nrep = {}, 0            -- first key byte (2 hex) -> { {pk, name}, ... }
local want, nwant = {}, 0              -- advert senders: key prefix -> name, or false
local loaded, scanning, need_scan, scan_end = false, false, false, 0
local pend = {}                        -- frames waiting for the first contact pass
local cv, cvx, cvy, cvw, cvh           -- the plot and its place on the page
local sum_l, sum_w, empty_l, info1, info2
local touching, touch_ms, swipe_ms = false, nil, nil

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

-- ---- counting --------------------------------------------------------------
-- The one repeater or room contact a path hash can stand for, if it is only one.
local function by_hash(h)
  local l = byfirst[h:sub(1, 2)]
  local found
  if l then
    for i = 1, #l do
      if l[i].pk:sub(1, #h) == h then
        if found then return nil end
        found = l[i]
      end
    end
  end
  return found
end

local function name_of(e)
  local r = by_hash(e.k)
  return r and r.name or want[e.k] or e.k
end

local function add(e, v, t)
  e.n = e.n + 1
  e.b[v] = (e.b[v] or 0) + 1
  if not e.lo or v < e.lo then e.lo = v end
  if not e.hi or v > e.hi then e.hi = v end
  if not e.last or t > e.last then e.last = t end
end

-- The count for a transmitter, made if needed. A full list drops the one heard
-- longest ago, but not the one on show.
local function transmitter(k)
  local e = tab[k]
  if e then return e end
  if nt >= MAXT then
    local vi
    for i = 1, nt do
      if list[i] ~= cur and (not vi or list[i].last < list[vi].last) then vi = i end
    end
    tab[table.remove(list, vi).k] = nil
    nt = nt - 1
  end
  e = new_count(k)
  tab[k] = e
  nt = nt + 1
  list[nt] = e
  return e
end

-- One received frame, heard at time t.
local function record(p, t)
  local v = math.max(LOW, math.min(HIGH, math.floor(p.snr)))
  add(all, v, t)
  dirty = true
  local k
  local hops = p.hops or 0
  if hops == 0 then
    if p.type == ADV and type(p.pubkey) == "string" then
      k = p.pubkey:lower()
      if want[k] == nil and nwant < MAXA then
        want[k] = false
        nwant = nwant + 1
        need_scan = true
      end
    end
  elseif p.route == 0 or p.route == 1 then
    local h = p.last_hop
    -- firmware without last_hop: the end of the path, when the path is whole
    if not h and type(p.path) == "table" and #p.path == hops then h = p.path[hops] end
    if type(h) == "string" and #h >= 2 then
      k = h:lower()
      local r = by_hash(k)
      if r then k = r.pk end
    end
  end
  if k then add(transmitter(k), v, t) end
end

local function heard(p, t)
  if type(p.snr) ~= "number" then return end
  if loaded then record(p, t)
  elseif #pend < MAXP then pend[#pend + 1] = { p, t } end
end

-- ---- contacts --------------------------------------------------------------
-- One pass over the contact pages, a page per step: the repeaters and rooms to
-- match hashes with, and the names of the advert senders heard.
local function scan(off)
  if closed then return end
  local ok, cl = pcall(mesh.contacts, off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if type(c.pubkey) == "string" then
      local pk = c.pubkey:lower()
      if want[pk] ~= nil then want[pk] = c.name or false end
      if c.type == REP or c.type == ROOM then
        local b = pk:sub(1, 2)
        local l = byfirst[b]
        if not l then l = {}; byfirst[b] = l end
        local r
        for k = 1, #l do
          if l[k].pk == pk then r = l[k]; break end
        end
        if not r and nrep < MAXR then
          nrep = nrep + 1
          r = { pk = pk }
          l[#l + 1] = r
        end
        if r then r.name = c.name end
      end
    end
  end
  if got == PAGE then
    timer.after(150, function() scan(off + got) end)
    return
  end
  scanning, scan_end = false, sys.millis()
  dirty = true
  if not loaded then
    loaded = true
    for i = 1, #pend do record(pend[i][1], pend[i][2]) end
    pend = {}
  end
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- ---- the plot --------------------------------------------------------------
-- The SNR that a share q of the frames is below, taken as spread evenly over
-- each step of 1 dB.
local function quantile(e, q)
  local goal, c = e.n * q, 0
  for v = e.lo, e.hi do
    local n = e.b[v] or 0
    if n > 0 and c + n >= goal then return v + (goal - c) / n end
    c = c + n
  end
  return e.hi + 1
end

-- The round number 1, 2, 5, 10, 20 ... that splits max into at most parts.
local function round_step(max, parts)
  local s = 1
  while true do
    if s * parts >= max then return s end
    if s * 2 * parts >= max then return s * 2 end
    if s * 5 * parts >= max then return s * 5 end
    s = s * 10
  end
end

local function draw()
  if not cv then return end
  cv:fill(C.panel)
  if all.n == 0 then return end

  -- the SNR axis takes in every frame, whoever is on show, so that stepping
  -- through the transmitters compares them on the same scale
  local lo = math.min(all.lo, limit and math.floor(limit) or all.lo)
  local x0, x1 = (lo - 1) // 5 * 5, -(-(all.hi + 2) // 5) * 5
  local top, bot = LH12 // 2 + 1, cvh - 1 - LH12 - G
  local most = 1
  for v = LOW, HIGH do
    local n = cur.b[v] or 0
    if n > most then most = n end
  end
  local by = round_step(most, math.max(1, math.min(5, (bot - top) // (LH12 + G))))
  local ymax = -(-most // by) * by
  local left = text_w(tostring(ymax), 12) + G
  local right = cvw - 1 - G
  local function xpos(v) return left + math.floor((v - x0) * (right - left) / (x1 - x0) + 0.5) end
  local function ypos(n) return bot - n * (bot - top) // ymax end

  for n = 0, ymax, by do
    local y = ypos(n)
    cv:line(left, y, right, y, GRID)
    cv:text(0, y - LH12 // 2, tostring(n), C.sub, 12)
  end
  local unit_x = cvw - text_w("dB", 12) - 1
  cv:text(unit_x, cvh - LH12, "dB", C.sub, 12)
  local s = 5
  while s < x1 - x0 and (right - left) * s // (x1 - x0) < text_w("-20", 12) + PAD do s = s + 5 end
  for v = x0, x1, s do
    local x = xpos(v)
    cv:line(x, bot, x, bot + G, C.sub)
    local t = tostring(v)
    local w = text_w(t, 12)
    local tx = math.max(0, x - w // 2)
    if tx + w + G <= unit_x then cv:text(tx, cvh - LH12, t, C.sub, 12) end
  end

  for v = LOW, HIGH do
    local n = cur.b[v] or 0
    if n > 0 then
      local x = xpos(v)
      local w = math.max(1, xpos(v + 1) - x - 1)          -- a gap between the bars
      local h = math.max(1, bot - ypos(n))
      cv:rect(x, bot - h, w, h, (limit and v < limit + NEAR_DB) and WARN or C.accent)
    end
  end
  if limit then
    local x = xpos(limit)
    local dash = math.max(2, LH12 // 4)
    for y = top, bot, 2 * dash do cv:line(x, y, x, math.min(bot, y + dash), C.bad, 2) end
  end
  if cur.n > 0 then
    local x = xpos(quantile(cur, 0.5))
    cv:line(x, top, x, bot, C.text)
  end
end

-- The two lines under the plot: whose frames these are, and how they spread.
local function paint_info()
  local w = CW - 2 * PAD
  local a, b = "", ""
  local e = cur
  if e.n > 0 then
    local tail = string.format(tr("%d frames, %s ago"), e.n, fmt_ago(sys.millis() - e.last))
    -- a long name gives way to the rest
    a = fit(e == all and tr("All frames") or name_of(e),
            math.max(LH12, w - text_w("  " .. tail, 12)), 12) .. "  " .. tail
    b = string.format(tr("Median %.1f dB"), quantile(e, 0.5))
    if e.n >= MANY then
      b = b .. string.format(tr(", 80%% in %.0f to %.0f"), quantile(e, 0.1), quantile(e, 0.9))
    end
    if limit then
      local near = 0
      for v = e.lo, e.hi do
        if v < limit + NEAR_DB then near = near + (e.b[v] or 0) end
      end
      b = b .. string.format(tr(", %d%% near limit"), (near * 100 + e.n // 2) // e.n)
    end
  elseif all.n > 0 then
    a = tr("No frame yet")
  end
  info1:set(fit(a, w, 12))
  info2:set(fit(b, w, 12))
end

local function paint()
  if dirty then
    dirty = false
    draw()
    local s
    if cur == all then s = string.format(tr("%d transmitters"), nt)
    else
      local at = 0
      for i = 1, nt do
        if list[i] == cur then at = i; break end
      end
      s = string.format(tr("%d of %d"), at, nt)
    end
    sum_l:set(fit(s, sum_w, 12))
  end
  paint_info()
  empty_l:set(all.n == 0 and tr("Listening. Each frame received is counted by its SNR.") or "")
end

-- ---- controls --------------------------------------------------------------
local function busier(a, b)
  if a.n ~= b.n then return a.n > b.n end
  return a.k < b.k
end

-- Step through all frames together, then each transmitter. The list is put in
-- order, most frames first, only when a round starts, so that no transmitter is
-- skipped or shown twice on the way.
local function step(d)
  local at = 0                                     -- 0: all frames
  if cur == all then
    table.sort(list, busier)
  else
    for i = 1, nt do
      if list[i] == cur then at = i; break end
    end
  end
  at = (at + d) % (nt + 1)
  cur = at == 0 and all or list[at]
  dirty = true
  paint()
end

local function show_all()
  cur = all
  dirty = true
  paint()
end

local function clear()
  all = new_count()
  tab, list, nt, cur = {}, {}, 0, all
  dirty = true
  paint()
end

local function build()
  local y = M
  -- top line: the summary, then the buttons. Where the summary would not fit
  -- beside them, it goes on a line of its own under.
  local names = { tr("All"), tr("Clear"), "<", ">" }
  local acts = { show_all, clear, function() step(-1) end, function() step(1) end }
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

  local iy = H - M - 2 * LH12 - G        -- the two lines at the bottom
  cvx, cvy, cvw, cvh = X0, y, CW, iy - G - y
  if ui.canvas and cvh >= 4 * LH12 then
    cv = ui.canvas(cvw, cvh)
    cv:pos(cvx, cvy)
  end
  empty_l = ui.label("", X0 + PAD, y + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  info1 = ui.label("", X0 + PAD, iy, 12, C.text)
  info2 = ui.label("", X0 + PAD, iy + LH12 + G, 12, C.sub)
  paint()
end

-- ---- input, on touch boards only --------------------------------------------
-- A swipe steps through the transmitters. The firmware reports a finger's, the
-- trackball and the arrow keys alike, but a finger drags the content while the
-- ball and the keys point at where to go.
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
  if dir == "left" or dir == "up" then d = -1
  elseif dir == "right" or dir == "down" then d = 1
  else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  step(d)
end

-- ---- callbacks -------------------------------------------------------------
local function read_limit()
  local ok, st = pcall(mesh.stats)
  local l = ok and type(st) == "table" and SF_LIMIT[st.sf] or nil
  if l ~= limit then limit = l; dirty = true end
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
  if caps.touch then app.on_input = on_input end
  read_limit()
  local now = sys.millis()
  -- the frames from before the app opened, oldest first (the log holds 16)
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do heard(log[i], now - (log[i].ago_ms or 0)) end
  end
  build()
  start_scan()
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  heard(p, sys.millis())
end

function app.on_tick(dt)
  read_limit()
  if need_scan and not scanning and sys.millis() - scan_end >= RESCAN_MS then start_scan() end
  paint()
end

function app.on_close()
  closed = true
end

return app
