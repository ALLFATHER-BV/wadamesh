-- RF Scatter (Lua): SNR against RSSI, one dot per received frame.
--
-- RSSI is the power that arrived, SNR how far the signal stood above the noise.
-- With only the radio's usual noise the two go together: the noise floor gives
-- the SNR to expect for an RSSI. The plot draws that as a curve. A weak signal
-- lies on it, low and to the left. A dot well to the right of it had power but a
-- poor SNR: something else was on the channel during the frame.
--
-- The curve: the radio reports the power of signal and noise together, so for a
-- noise floor N (dBm) and an SNR of S (dB) it is N + 10 log10(1 + 10^(S/10)).
-- It is drawn for the noise floor of the moment and each frame is judged by the
-- one at its reception. Near +10 dB the reported SNR levels off however strong
-- the signal, so a frame is marked only when its SNR is under SNR_MAX and its
-- RSSI is OVER_DB or more above the curve. The noise floor is the firmware's own
-- estimate: interference that never stops raises it, and then shows as a curve
-- further to the right, not as marked dots.
--
-- Whose signal: an advert with no hops names its sender; a relayed flood was
-- heard from the last repeater on its path, known by a hash of its key (1 to 4
-- bytes). The name is shown when exactly one repeater or room contact matches,
-- the hash otherwise. Other frames do not say who sent them. Two repeaters with
-- the same hash cannot be told apart.
--
-- Receive-only: it never transmits and saves nothing. Keys are used to match
-- frames while the app is open and are not stored or sent.
--
-- Bounds: the last MAXF frames, and the key prefix and name of the first MAXR
-- repeater and room contacts, read PAGE per step.
--
-- Input: the controls are firmware buttons, so every board reaches them. On a
-- board with a touch screen a tap picks the nearest dot, and a swipe (or the
-- trackball or arrow keys) steps through the frames. A board without touch gets
-- no on_input, because the firmware would then hand its keys to the app and they
-- could no longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local GRID = C.border or C.sub
local app = {}

local MAXF = 300                       -- frames kept; the oldest goes first
local MAXR = 800                       -- repeater and room contacts kept to match hashes
local MAXA = 100                       -- advert senders whose names are looked up
local PAGE = 100                       -- contacts read per step
local RESCAN_MS = 30000                -- shortest gap between two contact passes
local OVER_DB = 6                      -- RSSI this far over the curve is marked
local SNR_MAX = 5                      -- but only under this SNR
local CURVE_TOP = 10                   -- the curve is drawn up to this SNR
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local ADV = 4                          -- MeshCore payload type of an advert
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local TYPE = { [0]="REQ", "RSP", "TXT", "ACK", "ADV", "GRP", "DAT", "ANO", "PTH", "TRC", "MPT", "CTL", [15]="RAW" }
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local frames, nf = {}, 0               -- the frames, oldest first
local view, nv = {}, 0                 -- those on the plot: all, or one transmitter's
local dirty = true
local sel                              -- the frame picked
local only                             -- the transmitter shown alone (its key), or nil
local limit, noise                     -- decode floor of the spreading factor, noise floor
local byfirst, nrep = {}, 0            -- first key byte (2 hex) -> { {pk, name}, ... }
local want, nwant = {}, 0              -- advert senders: key prefix -> name, or false
local scanning, need_scan, scan_end = false, false, 0
local cv, cvx, cvy, cvw, cvh           -- the plot and its place on the page
local sum_l, sum_w, empty_l, info1, info2
local down_x, down_y
local is_tap = false                   -- a touch is in progress and no swipe came with it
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

-- ---- the frames ------------------------------------------------------------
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

-- The key a frame's transmitter goes by: the key prefix of an advert's sender or
-- of the one repeater its hash matches, else the hash. Nil when not known.
local function who(f)
  if f.adv or not f.h then return f.h end
  local r = by_hash(f.h)
  return r and r.pk or f.h
end

local function who_name(f)
  if not f.h then return tr("Sender not known") end
  local r = by_hash(f.h)
  return r and r.name or f.adv and want[f.h] or f.h
end

-- The RSSI to expect at an SNR over noise floor n.
local function curve(n, snr) return n + 10 * math.log(1 + 10.0 ^ (snr / 10), 10) end

local function heard(p, t)
  if type(p.snr) ~= "number" or type(p.rssi) ~= "number" or p.rssi >= 0 then return end
  local f = { t = t, rssi = p.rssi, snr = p.snr, type = p.type }
  if noise then
    f.over = p.rssi - curve(noise, p.snr)
    f.bad = p.snr < SNR_MAX and f.over >= OVER_DB
  end
  local hops = p.hops or 0
  if hops == 0 then
    if p.type == ADV and type(p.pubkey) == "string" then
      f.h, f.adv = p.pubkey:lower(), true
      if want[f.h] == nil and nwant < MAXA then
        want[f.h] = false
        nwant = nwant + 1
        need_scan = true
      end
    end
  elseif p.route == 0 or p.route == 1 then
    local h = p.last_hop
    -- firmware without last_hop: the end of the path, when the path is whole
    if not h and type(p.path) == "table" and #p.path == hops then h = p.path[hops] end
    if type(h) == "string" and #h >= 2 then f.h = h:lower() end
  end
  if nf >= MAXF then
    if table.remove(frames, 1) == sel then sel = nil end
    nf = nf - 1
  end
  nf = nf + 1
  frames[nf] = f
  dirty = true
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
  -- a transmitter shown alone by its hash may have a key now
  if only and sel then only = who(sel) end
  scanning, scan_end = false, sys.millis()
  dirty = true
end

local function start_scan()
  scanning, need_scan = true, false
  scan(0)
end

-- ---- the plot --------------------------------------------------------------
local function dashed(y, x1, x2, c)
  local dash = math.max(2, LH12 // 2)
  local x = x1
  while x < x2 do
    cv:line(x, y, math.min(x2, x + dash), y, c)
    x = x + 2 * dash
  end
end

-- The first multiple of 'by' that leaves at least 'need' pixels between labels.
local function spread(by, px, range, need)
  local s = by
  while s < range and px * s // range < need do s = s + by end
  return s
end

local function draw()
  if not cv then return end
  cv:fill(C.panel)
  if nv == 0 then return end

  -- the axes take in every frame, the decode floor and the noise floor
  local ylo, yhi = limit or 0, 0
  local xlo, xhi = noise or 0, noise or -200
  for i = 1, nv do
    local f = view[i]
    local s, r = f.snr, f.rssi
    if s < ylo then ylo = s end
    if s > yhi then yhi = s end
    if r < xlo then xlo = r end
    if r > xhi then xhi = r end
  end
  local y0, y1 = math.floor((ylo - 1) / 5) * 5, math.ceil((yhi + 1) / 5) * 5
  local x0, x1 = math.floor((xlo - 2) / 10) * 10, math.ceil((xhi + 2) / 10) * 10
  local dot = math.max(2, LH12 // 6)
  local left = math.max(text_w(tostring(y0), 12), text_w(tostring(y1), 12)) + G
  local right = cvw - 1 - 2 * dot
  local top, bot = LH12 // 2 + 1, cvh - 1 - LH12 - G
  local function ypos(v) return bot - math.floor((v - y0) * (bot - top) / (y1 - y0) + 0.5) end
  local function xpos(v) return left + math.floor((v - x0) * (right - left) / (x1 - x0) + 0.5) end

  for v = y0, y1, spread(5, bot - top, y1 - y0, LH12 + G) do
    local y = ypos(v)
    cv:line(left, y, right, y, GRID)
    cv:text(0, y - LH12 // 2, tostring(v), C.sub, 12)
  end
  -- the unit stands at the right end; a label that would touch it is left out
  local unit_x = cvw - text_w("dBm", 12) - 1
  cv:text(unit_x, cvh - LH12, "dBm", C.sub, 12)
  for v = x0, x1, spread(10, right - left, x1 - x0, text_w("-120", 12) + PAD) do
    local x = xpos(v)
    cv:line(x, top, x, bot, GRID)
    local s = tostring(v)
    local w = text_w(s, 12)
    local tx = math.max(0, x - w // 2)
    if tx + w + G <= unit_x then cv:text(tx, cvh - LH12, s, C.sub, 12) end
  end

  if limit then dashed(ypos(limit), left, right, C.bad) end
  if noise then
    local lx, ly
    for s = y0, math.min(y1, CURVE_TOP) do
      local r = curve(noise, s)
      if r > x1 then break end
      local x, y = xpos(r), ypos(s)
      if lx then cv:line(lx, ly, x, y, C.accent) end
      lx, ly = x, y
    end
  end

  for i = 1, nv do
    local f = view[i]
    local x, y = xpos(f.rssi), ypos(f.snr)
    f.px, f.py = x, y
    if not f.bad then cv:circle(x, y, dot, C.text) end
  end
  -- the marked ones on top, and larger, so they show without colour too
  for i = 1, nv do
    local f = view[i]
    if f.bad then cv:circle(f.px, f.py, dot + 1, WARN) end
  end
  if sel and sel.px then
    local x, y = sel.px, sel.py
    cv:line(x, top, x, bot, C.accent)
    cv:line(left, y, right, y, C.accent)
    cv:circle(x, y, dot + 2, C.accent)
  end
end

-- The two lines under the plot: the frame picked, or else how to read the plot.
local function paint_info()
  local w = CW - 2 * PAD
  local a, b = "", ""
  local f = sel
  if f then
    local tail = string.format(tr("%s, %s ago"), TYPE[f.type] or "?", fmt_ago(sys.millis() - f.t))
    -- a long name gives way to the rest
    a = fit(who_name(f), math.max(LH12, w - text_w("  " .. tail, 12)), 12) .. "  " .. tail
    b = string.format("%d dBm, %.1f dB", f.rssi, f.snr)
    if f.bad then b = b .. string.format(tr(", %.0f dB over the curve"), f.over)
    elseif f.over and f.snr < SNR_MAX then b = b .. tr(", as the noise floor gives") end
  elseif nv > 0 then
    if noise then
      a = string.format(tr("Curve: expected at a noise floor of %.0f dBm"), noise)
      b = tr("Far right of it: likely interference")
    else
      a = tr("No noise floor yet, so no curve")
    end
  end
  info1:set(fit(a, w, 12))
  info2:set(fit(b, w, 12))
end

local function paint()
  if dirty then
    dirty = false
    nv = 0
    local nbad = 0
    for i = 1, nf do
      local f = frames[i]
      if not only or who(f) == only then
        nv = nv + 1
        view[nv] = f
        if f.bad then nbad = nbad + 1 end
      end
    end
    for i = #view, nv + 1, -1 do view[i] = nil end
    draw()
    local s = string.format(tr("%d frames, %d marked"), nv, nbad)
    if only then s = string.format(tr("%d of %d, %d marked"), nv, nf, nbad) end
    sum_l:set(fit(s, sum_w, 12))
  end
  paint_info()
  if nv > 0 then empty_l:set("")
  elseif only then empty_l:set(tr("No frame from this transmitter is left. Press Only to show every frame."))
  else empty_l:set(tr("Listening. Each frame received adds a dot.")) end
end

-- ---- controls --------------------------------------------------------------
-- Step to a newer (1) or older (-1) frame. From none, the newest.
local function step(d)
  if nv == 0 then return end
  local at
  for i = 1, nv do
    if view[i] == sel then at = i; break end
  end
  at = at and (at - 1 + d) % nv + 1 or nv
  sel = view[at]
  dirty = true
  paint()
end

local function pick(x, y)
  local best, bd
  for i = 1, nv do
    local f = view[i]
    if f.px then
      local dx, dy = f.px - x, f.py - y
      local d = dx * dx + dy * dy
      if not bd or d <= bd then best, bd = f, d end   -- of dots on one spot, the newest
    end
  end
  if best and bd > BH * BH then best = nil end   -- a tap away from every dot picks none
  sel = best
  dirty = true
  paint()
end

-- Show only the frames of the picked one's transmitter, or every frame again.
local function swap_only()
  if only then
    only = nil
  else
    local k = sel and who(sel)
    if not k then
      sys.toast(sel and tr("This frame does not say who sent it") or tr("Pick a dot first"))
      return
    end
    only = k
  end
  dirty = true
  paint()
end

local function clear()
  frames, nf, sel, only = {}, 0, nil, nil
  dirty = true
  paint()
end

local function build()
  local y = M
  -- top line: the summary, then the buttons. Where the summary would not fit
  -- beside them, it goes on a line of its own under.
  local names = { tr("Only"), tr("Clear"), "<", ">" }
  local acts = { swap_only, clear, function() step(-1) end, function() step(1) end }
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
-- A tap on the plot picks the nearest dot. A tap is told from a swipe the way the
-- SDK describes: "down" starts one, a "swipe" cancels it, and it counts if it is
-- still standing at "up". Swipes step through the frames: the firmware reports a
-- finger's, the trackball and the arrow keys alike, but a finger drags the
-- content while the ball and the keys point at where to go.
local function on_input(ev)
  if closed or type(ev) ~= "table" then return end
  local now = sys.millis()
  local t = ev.type
  if t == "down" or t == "up" then
    local tapped = t == "up" and is_tap
    is_tap = t == "down"
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then down_x, down_y = ev.x, ev.y; return end
    if not (tapped and cv and down_x and ev.x) then return end
    if math.abs(ev.x - down_x) > BH or math.abs(ev.y - down_y) > BH then return end   -- a drag
    local x, y = ev.x - cvx, ev.y - cvy
    if x >= 0 and x < cvw and y >= 0 and y < cvh then pick(x, y) end
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    is_tap = false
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
local function read_radio()
  local ok, st = pcall(mesh.stats)
  if not ok or type(st) ~= "table" then return end
  local l = SF_LIMIT[st.sf]
  if l ~= limit then limit = l; dirty = true end
  local n = st.noise
  -- the estimate moves a little all the time: only a whole dB redraws the plot
  if type(n) == "number" and n < 0 and (not noise or math.abs(n - noise) >= 1) then
    noise = n
    dirty = true
  end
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
  read_radio()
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
  read_radio()
  if need_scan and not scanning and sys.millis() - scan_end >= RESCAN_MS then start_scan() end
  paint()
end

function app.on_close()
  closed = true
end

return app
