-- Receive Errors (Lua): how many receptions fail, minute by minute.
--
-- The radio counts three things: receptions it started ("heard"), frames it
-- read correctly, and frames that arrived damaged. A reception that was started
-- but ended up neither read nor damaged was lost. This app samples those
-- counters and keeps, for each of the last 60 minutes, how many frames were
-- good, damaged and lost, and the average noise floor. The chart shows the
-- failed share per minute as bars, with the noise floor as a line over them.
--
-- A total hides the pattern: failures that rise while the noise floor stays
-- flat point to collisions (too much traffic at once); failures that rise with
-- the noise floor point to interference.
--
-- Receive-only: it never transmits, saves nothing and needs no permission. It
-- reads the radio's counters, not any frame. The history starts when the app
-- opens.
--
-- Input: there is nothing to pick. The app has no on_input and no controls, so
-- every board shows it the same way.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local MINUTES = 60                     -- buckets kept, one per minute

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, LH12
local X0, CW                           -- the content column, capped on wide screens
local good, bad, lost, nsum, ncnt = {}, {}, {}, {}, {}
local cur_min, first_min
local p_ok, p_err, p_evt              -- the counters at the last sample
local b_ok, b_err, b_evt              -- the counters when counting (re)started
local raw_lost, seen_lost = 0, 0       -- lost by the last reading; lost already counted
local dirty = true
local line1, line2, line_w
local cv, cvw, cvh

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

-- ---- sampling --------------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying the buckets of the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    good[s], bad[s], lost[s], nsum[s], ncnt[s] = 0, 0, 0, 0, 0
  end
  cur_min = m
  dirty = true
end

-- Read the counters and add what changed since the last reading to the current
-- minute.
--
-- "Lost" is heard minus good minus damaged. A frame still being received is
-- heard but not yet read, so that difference is one too high for a moment. To
-- keep such a frame from being counted as lost, a loss is only counted once it
-- has shown in two readings in a row.
local function sample()
  local st = mesh.stats()
  if not st then return end
  local ok, err, evt = st.rx_pkts or 0, st.rx_err or 0, st.rx_events or 0
  local s = slot(cur_min)
  if not p_ok or ok < p_ok or err < p_err or evt < p_evt then
    -- the first reading, or the radio restarted: start again from these values
    b_ok, b_err, b_evt = ok, err, evt
    raw_lost, seen_lost = 0, 0
  else
    local d_ok, d_err = ok - p_ok, err - p_err
    local raw = (evt - b_evt) - (ok - b_ok) - (err - b_err)
    if raw < 0 then raw = 0 end
    local settled = raw < raw_lost and raw or raw_lost   -- the lower of the last two readings
    local d_lost = settled - seen_lost
    if d_lost < 0 then d_lost = 0 end
    raw_lost = raw
    if settled > seen_lost then seen_lost = settled end
    if d_ok > 0 or d_err > 0 or d_lost > 0 then
      good[s], bad[s], lost[s] = good[s] + d_ok, bad[s] + d_err, lost[s] + d_lost
      dirty = true
    end
  end
  p_ok, p_err, p_evt = ok, err, evt
  -- the noise floor changes the chart only slowly; the minute turning redraws it
  if st.noise then nsum[s], ncnt[s] = nsum[s] + st.noise, ncnt[s] + 1 end
end

-- Failed share of the receptions in the last n minutes, as a percentage, or nil
-- when there were none.
local function rate(n)
  local g, f = 0, 0
  for a = 0, n - 1 do
    local s = slot(cur_min - a)
    g = g + good[s]
    f = f + bad[s] + lost[s]
  end
  if g + f == 0 then return nil end
  return f * 100 / (g + f)
end

-- ---- screen ----------------------------------------------------------------
local function pct(v) return v and string.format("%.0f%%", v) or "--" end

local function paint()
  if not dirty then return end
  dirty = false

  -- the hour's totals, the worst minute, the range of the noise floor
  local g, b, l, worst = 0, 0, 0, nil
  local nlo, nhi, nlast
  for a = MINUTES - 1, 0, -1 do
    local s = slot(cur_min - a)
    g, b, l = g + good[s], b + bad[s], l + lost[s]
    local all = good[s] + bad[s] + lost[s]
    if all > 0 then
      local r = (bad[s] + lost[s]) * 100 / all
      if not worst or r > worst then worst = r end
    end
    if ncnt[s] > 0 then
      local n = nsum[s] / ncnt[s]
      if not nlo or n < nlo then nlo = n end
      if not nhi or n > nhi then nhi = n end
      nlast = n
    end
  end
  local s = string.format(tr("Failed: 5 min %s, hour %s, worst %s"), pct(rate(5)), pct(rate(MINUTES)), pct(worst))
  line1:set(fit(s, line_w, 12))
  if line2 then
    s = string.format(tr("good %d, damaged %d, lost %d"), g, b, l)
    if nlast then s = s .. string.format(tr(", noise %.0f dBm"), nlast) end
    line2:set(fit(s, line_w, 12))
  end
  if not cv then return end

  -- left scale: failed share, from 0 to a round figure above the worst minute
  local top_pct = 10
  if worst then
    while top_pct < worst and top_pct < 100 do top_pct = top_pct * 2 end
    if top_pct > 100 then top_pct = 100 end
  end
  -- right scale: the noise floor, a few dB around what was measured
  local n0, n1 = math.floor(nlo or -120) - 1, math.ceil(nhi or -110) + 1
  if n1 - n0 < 4 then n1 = n0 + 4 end

  local gl = text_w("100%", 12) + G                -- room for the labels on each side
  local gr = text_w("-120", 12) + G
  local top, bot = LH12 // 2, cvh - LH12 // 2 - 1
  local px0, pw, ph = gl, cvw - gl - gr, bot - top
  local bwid = math.max(1, pw // MINUTES - 1)
  local function xpos(a) return px0 + (MINUTES - 1 - a) * (pw - bwid) // (MINUTES - 1) end

  cv:fill(C.panel)
  cv:line(px0, top, px0 + pw - 1, top, C.border or C.sub)
  cv:line(px0, bot, px0 + pw - 1, bot, C.border or C.sub)
  cv:text(0, top - LH12 // 2, top_pct .. "%", C.sub, 12)
  cv:text(0, bot - LH12 // 2, "0%", C.sub, 12)
  cv:text(px0 + pw + G, top - LH12 // 2, tostring(n1), C.accent, 12)
  cv:text(px0 + pw + G, bot - LH12 // 2, tostring(n0), C.accent, 12)

  local lx, ly
  for a = MINUTES - 1, 0, -1 do                    -- oldest minute first, left to right
    local sl = slot(cur_min - a)
    local x = xpos(a)
    local all = good[sl] + bad[sl] + lost[sl]
    if all > 0 then
      local r = (bad[sl] + lost[sl]) * 100 / all
      if r > top_pct then r = top_pct end
      local hgt = math.floor(r * ph / top_pct + 0.5)
      if hgt > 0 then
        cv:rect(x, bot - hgt, bwid, hgt, r >= 20 and C.bad or WARN)
      else
        cv:rect(x, bot - 1, bwid, 1, C.good)       -- traffic, and none of it failed
      end
    end
    if ncnt[sl] > 0 then
      local n = nsum[sl] / ncnt[sl]
      local y = bot - math.floor((n - n0) * ph / (n1 - n0) + 0.5)
      local cx = x + bwid // 2
      if lx then cv:line(lx, ly, cx, y, C.accent, 2) end
      lx, ly = cx, y
    else
      lx, ly = nil, nil
    end
  end
end

local function build()
  if ui.clear then ui.clear() end
  cv, line2 = nil, nil
  local y = M
  line_w = CW - 2 * PAD
  line1 = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G

  -- Below the first line: a second line of figures when there is room, the
  -- chart in a panel, and the legend and time axis under it. The chart keeps a
  -- moderate shape on tall screens and gives up the extras first on short ones.
  local axis = LH12 + G
  local room = H - M - y
  local min_h = 5 * LH12
  if room - axis - (LH12 + G) >= min_h then
    line2 = ui.label("", X0 + PAD, y, 12, C.sub)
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
      local ml = ui.label(tr("bars: failed, line: noise"), X0 + PAD, y, 12, C.sub)
      ml:width(CW - 2 * PAD, "center")
      local nl = ui.label(tr("now"), X0 + PAD, y, 12, C.sub)
      nl:width(CW - 2 * PAD, "right")
    end
  end
  dirty = true
  paint()
end

-- ---- callbacks -------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  LH12 = ui.text_h(12)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  for i = 1, MINUTES do good[i], bad[i], lost[i], nsum[i], ncnt[i] = 0, 0, 0, 0, 0 end
  advance(sys.millis() // 60000)
  sample()
  build()
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: sample and refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  sample()
  paint()
end

return app
