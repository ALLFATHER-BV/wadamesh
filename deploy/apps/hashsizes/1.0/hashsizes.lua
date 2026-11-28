-- Hash Sizes (Lua): how long the repeater hashes in packet paths are.
--
-- A flooded packet names each repeater it came through by the first 1, 2, 3 or
-- 4 bytes of that repeater's key; the size is chosen by the sender and is the
-- same for the whole path. With one byte there are only 256 values, so
-- repeaters whose keys start alike cannot be told apart; longer hashes avoid
-- that. This app counts the relayed floods received by hash size, in one-minute
-- buckets covering the last hour, and shows the spread as four bars over the
-- last 5, 15 or 60 minutes.
--
-- It goes with Hash Clashes: that app finds the repeaters that share a first
-- byte, this one shows how much of the traffic is exposed to it.
--
-- Only floods that came through at least one repeater have a hash to measure.
-- Floods heard straight from their sender and directly routed frames are
-- tallied apart.
--
-- Receive-only: it never transmits, saves nothing and needs no permission.
-- Counting starts when the app opens (plus the few frames in the firmware's own
-- log), so the window fills up over time.
--
-- Input: the app has no on_input. The one control is a firmware button, so
-- every board reaches it the way it reaches any other button.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local NROW = 4                         -- bars: hashes of 1, 2, 3 and 4 bytes
local LABELS = { tr("1 byte"), tr("2 bytes"), tr("3 bytes"), tr("4 bytes") }
-- a bucket holds the four bar counts, then these
local NOPATH, ROUTED = 5, 6
local NB = 6

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local bucket = {}                      -- minute slot -> counts
local cur_min, first_min
local win_i = 1
local sum_l, sum_w, sum_s
local val, fill, bar_w = {}, {}, {}    -- per row: value label, bar, the bar's full width
local last_s, last_w = {}, {}          -- what each row shows now, to skip needless redraws
local ex_l, ex_s = {}, {}              -- the two figures under the bars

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
    for i = 1, NB do b[i] = 0 end
  end
  cur_min = m
end

-- One received frame, heard at time t (ms).
local function record(p, t)
  advance(t // 60000)
  local b = bucket[slot(cur_min)]
  local r = p.route
  if r ~= 0 and r ~= 1 then            -- not a flood
    b[ROUTED] = b[ROUTED] + 1
    return
  end
  local path = p.path
  local h = path and path[1] or p.last_hop
  if not h then                        -- no repeater in between: no hash to measure
    b[NOPATH] = b[NOPATH] + 1
    return
  end
  local size = #h // 2                 -- a hash is written as two hex characters per byte
  if size < 1 then size = 1 elseif size > NROW then size = NROW end
  b[size] = b[size] + 1
end

-- ---- screen ----------------------------------------------------------------
local function paint()
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local sum = {}
  for i = 1, NB do sum[i] = 0 end
  for k = cur_min - span + 1, cur_min do
    local b = bucket[slot(k)]
    for i = 1, NB do sum[i] = sum[i] + b[i] end
  end
  local total = 0
  for i = 1, NROW do total = total + sum[i] end

  local s
  if span < n then s = string.format(tr("%d relayed floods, %d of %d min"), total, span, n)
  else s = string.format(tr("%d relayed floods, last %d min"), total, n) end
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

  for i = 1, 2 do
    local l = ex_l[i]
    if l then
      local v = string.format(tr("%d frames"), sum[NROW + i])
      if v ~= ex_s[i] then ex_s[i] = v; l:set(v) end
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
  ex_l, ex_s = {}, {}
  local y = M

  -- top line: the summary and the Window button
  local wt = tr("Window")
  local bw = math.min(text_w(wt, 16) + 2 * PAD, CW // 2)
  sum_w = CW - bw - 3 * PAD
  sum_l = ui.label("", X0 + PAD, y + (BH - LH12) // 2, 12, C.text)
  ui.button(wt, X0 + CW - bw, y, bw, BH, next_window)
  y = y + BH + G

  -- Four bars, then two lines of figures. On a short screen the rows close up
  -- and the figures are left out if there is still no room for them.
  local room = H - M - y
  local step = LH12 + G
  local gap, extra = G, 2
  if (NROW + extra) * step + gap > room then
    step, gap = LH12 + 1, 0
    while extra > 0 and (NROW + extra) * step > room do extra = extra - 1 end
  end
  local cw = CW - 2 * PAD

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

  local cx = X0 + PAD
  for i = 1, NROW do
    local cy = y + (i - 1) * step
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

  -- the frames left out of the bars
  local keys = { tr("No repeater"), tr("Routed direct") }
  local ky = y + NROW * step + gap
  local kw = math.max(text_w(keys[1], 12), text_w(keys[2], 12))
  kw = math.min(kw, cw * 3 // 5) + PAD
  for i = 1, extra do
    local cy = ky + (i - 1) * step
    ui.label(fit(keys[i], kw - PAD, 12), cx, cy, 12, C.sub)
    ex_l[i] = ui.label("", cx + kw, cy, 12, C.text)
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
    for k = 1, NB do b[k] = 0 end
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
