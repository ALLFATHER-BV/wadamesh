-- Pkt Sizes (Lua): how long the frames on the channel are, and what that costs.
--
-- Every received frame is counted by kind (text, channel, advert, ack, path,
-- request, other) and by size, in one-minute buckets covering the last hour.
-- The first group of rows shows, for each kind, its average length in bytes and
-- its share of the airtime heard, as a bar. The second group shows how many
-- frames fall in each size range. The Window button steps through the last 5,
-- 15 and 60 minutes.
--
-- TrafficMix counts frames by kind; this weighs them. A kind with few but long
-- frames can hold more of the channel than one with many short ones.
--
-- The airtime is an estimate: Semtech's time-on-air formula, the same one the
-- firmware uses in its radio settings, with coding rate 4/5 and an 8-symbol
-- preamble, which apps are not told and MeshCore uses by default. The shares
-- between kinds do not depend on those two values. The length is the whole
-- frame as received, with its header and path.
--
-- Receive-only: it never transmits and saves nothing. It counts radio metadata
-- only, never message content. Counting starts when the app opens (plus the few
-- frames in the firmware's own log), so the window fills up over time.
--
-- Input: the app has no on_input. The one control is a firmware button, so
-- every board reaches it the way it reaches any other button. On a screen too
-- short for all the rows the page scrolls, which the firmware drives itself.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local CR, PREAMBLE = 5, 8              -- coding rate 4/5 and preamble symbols, assumed
-- rows 1..7 are the kinds of frame, 8..12 the size ranges
local NKIND, NROW = 7, 12
local EDGES = { 32, 64, 128, 192 }     -- upper bounds of the size ranges, in bytes
local LABELS = { "TXT", "GRP", "ADV", "ACK", "PTH", "REQ", tr("Other"),
                 "<=32B", "<=64B", "<=128B", "<=192B", ">192B" }
-- MeshCore payload type -> row (5 and 6 are channel text and data; 0, 1 and 7
-- are requests and their responses)
local CLASS = { [2]=1, [5]=2, [6]=2, [4]=3, [3]=4, [8]=5, [0]=6, [1]=6, [7]=6 }
local OTHER = 7
-- a bucket is one flat list: the count per row, then per kind its bytes and
-- its airtime in ms
local BYT, AIR = NROW, NROW + NKIND
local NF = NROW + 2 * NKIND

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local bucket = {}                      -- minute slot -> the flat list
local cur_min, first_min
local win_i = 1
local sum_l, sum_w, sum_s
local val, fill, bar_w = {}, {}, {}    -- per row: value label, bar, the bar's full width
local last_s, last_w = {}, {}          -- what each row shows now, to skip needless redraws
local tsym, sf_now, lowrate            -- symbol time (ms), spreading factor, low-data-rate flag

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

-- ---- counting --------------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying the buckets of the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local b = bucket[slot(k)]
    for i = 1, NF do b[i] = 0 end
  end
  cur_min = m
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  local len = p.len or 0
  if len <= 0 then return end
  advance(t // 60000)
  local b = bucket[slot(cur_min)]
  local k = CLASS[p.type] or OTHER
  b[k] = b[k] + 1
  b[BYT + k] = b[BYT + k] + len
  b[AIR + k] = b[AIR + k] + airtime(len)
  local r = NROW                           -- the size range: the last one unless a bound holds it
  for i = 1, #EDGES do
    if len <= EDGES[i] then r = NKIND + i; break end
  end
  b[r] = b[r] + 1
end

-- ---- screen ----------------------------------------------------------------
local function paint()
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local sum = {}
  for i = 1, NF do sum[i] = 0 end
  for k = cur_min - span + 1, cur_min do
    local b = bucket[slot(k)]
    for i = 1, NF do sum[i] = sum[i] + b[i] end
  end
  local total, bytes, air = 0, 0, 0
  for i = 1, NKIND do
    total = total + sum[i]
    bytes = bytes + sum[BYT + i]
    air = air + sum[AIR + i]
  end

  local s
  if total == 0 then
    s = string.format(tr("No frame, last %d min"), n)
  else
    s = string.format(tr("%d frames, avg %dB, %s air"), total, (bytes + total // 2) // total, fmt_air(air))
    if span < n then s = s .. string.format(tr(", %d of %d min"), span, n)
    else s = s .. string.format(tr(", %d min"), n) end
  end
  if s ~= sum_s then sum_s = s; sum_l:set(fit(s, sum_w, 12)) end

  for i = 1, NROW do
    local c = sum[i]
    local part, whole, v
    if i <= NKIND then
      -- a kind: its average length, and its share of the airtime
      part, whole = sum[AIR + i], air
      if whole == 0 then part, whole = c, total end   -- radio settings not known: by count
      local pct = whole > 0 and (part * 100 + whole // 2) // whole or 0
      if c > 0 then v = string.format("%dB  %d%%", (sum[BYT + i] + c // 2) // c, pct)
      else v = "--" end
    else
      -- a size range: its frames, and their share of all frames
      part, whole = c, total
      local pct = whole > 0 and (part * 100 + whole // 2) // whole or 0
      v = string.format("%d  %d%%", c, pct)
    end
    if v ~= last_s[i] then last_s[i] = v; val[i]:set(v) end
    local f = fill[i]
    if f then
      local w = whole > 0 and math.floor(bar_w[i] * (part / whole)) or 0
      if part > 0 and w < 1 then w = 1 end
      if w ~= last_w[i] then
        last_w[i] = w
        if w > 0 then
          f:size(w, bar_w.h)
          f:color(C.accent, C.accent)
        else
          f:size(1, bar_w.h)               -- an empty bar blends into its track
          f:color(C.panel, C.panel)
        end
      end
    end
  end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  paint()
end

local function build()
  if ui.clear then ui.clear() end
  val, fill, last_s, last_w, sum_s = {}, {}, {}, {}, nil
  local y = M

  -- first line: the summary; second line: the Window button
  sum_w = CW - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G
  local wt = tr("Window")
  local bw = math.min(text_w(wt, 16) + 2 * PAD, CW)
  ui.button(wt, X0, y, bw, BH, next_window)
  y = y + BH + G

  -- One column of twelve rows with a gap between the two groups. On a short,
  -- wide screen the groups sit side by side. Where neither fits, the rows stay
  -- in one column at their normal spacing and the page scrolls: by dragging on
  -- a touch screen, with the up and down keys elsewhere.
  local room = H - M - y
  local step = LH12 + G
  local cols, gap = 1, G
  if NROW * step + gap > room then
    if CW >= text_w("0", 12) * 48 and NKIND * step <= room then
      cols = 2
    elseif ui.scroll then
      ui.scroll(true)
    else
      step, gap = LH12 + 1, 0              -- firmware without scrolling: close the rows up
    end
  end
  local cw = (CW - 2 * PAD - (cols - 1) * PAD) // cols

  local lw = 0
  for i = 1, NROW do
    local w = text_w(LABELS[i], 12)
    if w > lw then lw = w end
  end
  lw = math.min(lw, cw // 3) + G
  local vw = math.min(text_w("255B  100%", 12), cw // 2)
  local bwid = cw - lw - vw - G
  local bh = math.max(2, LH12 * 2 // 3)
  bar_w = { h = bh }
  local bars = ui.panel and bwid >= bh             -- no bars on firmware without panels

  for i = 1, NROW do
    local second = i > NKIND
    local cx, cy
    if cols == 2 then
      cx = X0 + PAD + (second and (cw + PAD) or 0)
      cy = y + ((second and (i - NKIND) or i) - 1) * step
    else
      cx = X0 + PAD
      cy = y + (i - 1) * step + (second and gap or 0)
    end
    ui.label(fit(LABELS[i], lw - G, 12), cx, cy, 12, C.sub)
    if bars then
      local by = cy + (LH12 - bh) // 2
      ui.panel(cx + lw, by, bwid, bh, C.panel, 0)
      fill[i] = ui.panel(cx + lw, by, 1, bh, C.panel, 0)
      bar_w[i] = bwid
    end
    local vx = bars and (cx + lw + bwid + G) or (cx + lw)
    val[i] = ui.label("", vx, cy, 12, C.text)
    if bars then val[i]:width(vw, "right") end
  end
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
  for i = 1, MINUTES do
    local b = {}
    for k = 1, NF do b[k] = 0 end
    bucket[i] = b
  end
  read_radio()
  -- the frames from before the app opened, oldest first; older than the hour
  -- the buckets cover are left out
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      local ago = p.ago_ms or 0
      if ago < (MINUTES - 1) * 60000 then record(p, now - ago) end
    end
  end
  advance(now // 60000)
  build()
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  read_radio()
  advance(sys.millis() // 60000)
  paint()
end

return app
