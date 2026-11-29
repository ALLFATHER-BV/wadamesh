-- TrafficMix (Lua): what the channel is being used for.
--
-- Every received frame is counted by kind (text, channel, advert, ack, path,
-- request, other) in one-minute buckets covering the last hour. The screen shows
-- each kind's count and share as a bar over the last 5, 15 or 60 minutes, and
-- below that how the frames travelled: flooded or routed directly, and how many
-- of the floods were heard with no repeater in between.
--
-- "0 hops" counts floods only: on a directly routed frame the hop field means
-- something else (hops still to go), so those are left out of it.
--
-- Receive-only: it never transmits and saves nothing. It counts radio metadata
-- only, never message content. Counting starts when the app opens (plus the few
-- frames in the firmware's own log), so the window fills up over time.
--
-- Input: the app has no on_input. The one control is a firmware button, so
-- every board reaches it the way it reaches any other button.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
-- rows 1..7 are the kinds of frame, 8..10 how frames arrived
local LABELS = { "TXT", "GRP", "ADV", "ACK", "PTH", "REQ", tr("Other"),
                 tr("Flood"), tr("Direct"), tr("0 hops") }
local NKIND, NROW = 7, 10
local FLOOD, DIRECT, ZERO = 8, 9, 10
-- MeshCore payload type -> row (5 and 6 are channel text and data; 0, 1 and 7
-- are requests and their responses)
local CLASS = { [2]=1, [5]=2, [6]=2, [4]=3, [3]=4, [8]=5, [0]=6, [1]=6, [7]=6 }
local OTHER = 7

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local bucket = {}                      -- minute slot -> { count per row }
local cur_min, first_min
local win_i = 1
local sum_l, sum_w, sum_s
local val, fill, bar_w = {}, {}, {}    -- per row: value label, bar, the bar's full width
local last_s, last_w = {}, {}          -- what each row shows now, to skip needless redraws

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
    for i = 1, NROW do b[i] = 0 end
  end
  cur_min = m
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  advance(t // 60000)
  local b = bucket[slot(cur_min)]
  local k = CLASS[p.type] or OTHER
  b[k] = b[k] + 1
  local r = p.route
  if r == 0 or r == 1 then
    b[FLOOD] = b[FLOOD] + 1
    -- Only a flood's hop count says how far the frame came. On a frame routed
    -- directly the field holds the hops still to go.
    if p.hops == 0 then b[ZERO] = b[ZERO] + 1 end
  elseif r == 2 or r == 3 then
    b[DIRECT] = b[DIRECT] + 1
  end
end

-- ---- screen ----------------------------------------------------------------
local function paint()
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local sum = {}
  for i = 1, NROW do sum[i] = 0 end
  for k = cur_min - span + 1, cur_min do
    local b = bucket[slot(k)]
    for i = 1, NROW do sum[i] = sum[i] + b[i] end
  end
  local total = 0
  for i = 1, NKIND do total = total + sum[i] end

  local s
  if span < n then s = string.format(tr("%d frames, %d of %d min"), total, span, n)
  else s = string.format(tr("%d frames, last %d min"), total, n) end
  if s ~= sum_s then sum_s = s; sum_l:set(fit(s, sum_w, 12)) end

  for i = 1, NROW do
    local c = sum[i]
    local pct = total > 0 and (c * 100 + total // 2) // total or 0
    local v = string.format("%d  %d%%", c, pct)
    if v ~= last_s[i] then last_s[i] = v; val[i]:set(v) end
    local f = fill[i]
    if f then
      local w = total > 0 and (bar_w[i] * c) // total or 0
      if c > 0 and w < 1 then w = 1 end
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

  -- top line: the summary and the Window button
  local wt = tr("Window")
  local bw = math.min(text_w(wt, 16) + 2 * PAD, CW // 2)
  sum_w = CW - bw - 3 * PAD
  sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
  ui.button(wt, X0 + CW - bw, y, bw, BH, next_window)
  y = y + BH + G

  -- One column of ten rows with a gap between the two groups. On a short, wide
  -- screen the groups sit side by side; on a short, narrow one the rows close up.
  local room = H - M - y
  local step = LH12 + G
  local cols, gap = 1, G
  if NROW * step + gap > room then
    if CW >= text_w("0", 12) * 48 then
      cols = 2
    else
      step, gap = LH12 + 1, 0
    end
  end
  local cw = (CW - 2 * PAD - (cols - 1) * PAD) // cols

  local lw = 0
  for i = 1, NROW do
    local w = text_w(LABELS[i], 12)
    if w > lw then lw = w end
  end
  lw = math.min(lw, cw // 3) + G
  local vw = math.min(text_w("9999  100%", 12), cw // 2)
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
    for k = 1, NROW do b[k] = 0 end
    bucket[i] = b
  end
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
  advance(sys.millis() // 60000)
  paint()
end

return app
