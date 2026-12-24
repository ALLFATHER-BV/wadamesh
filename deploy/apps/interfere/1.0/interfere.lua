-- Interfere (Lua): how much of the channel is taken by something that is not
-- the mesh.
--
-- The radio reports the signal level on the mesh's channel at this moment, and
-- its estimate of the noise floor. This app reads both ten times a second. A
-- run of readings above the noise floor by the chosen margin is a burst: the
-- channel was busy. When a burst ends the app looks at the radio's counters to
-- see what the burst was:
--
--   mesh      a frame was read correctly during it;
--   failed    the radio started a reception, or read a damaged frame, and no
--             frame was read correctly: LoRa on these settings that did not
--             decode (a collision, a weak frame, another network);
--   not mesh  the radio saw nothing it could start receiving: another
--             spreading factor or bandwidth, or a noise source.
--
-- For each of the last 60 minutes it keeps how long the channel was busy with
-- each. Two plots show the share of each minute as bars: "not mesh" in red and
-- the mesh in green, each with its own scale. They sit one over the other, or
-- side by side on a wide, short screen; a screen too small for two shows the
-- "not mesh" plot alone.
--
-- What it cannot tell: a burst with a good frame in it counts as mesh even if
-- something else was on the air at the same time; energy weaker than the margin
-- is not seen; pulses shorter than the time between two readings are missed;
-- and a source that never stops raises the radio's own noise-floor estimate,
-- which hides it. This device's own transmissions are left out. The firmware
-- stops the app's clock while the screen is asleep, so nothing is measured
-- then; shares are of the time actually watched. The "Awake" button holds the
-- screen on while the app is open, so that it measures without gaps.
--
-- Receive-only: it never transmits and needs no permission. It reads the
-- radio's level and counters, not any frame. It saves two numbers, the margin
-- and the "Awake" choice, each when its button is pressed. The history starts
-- when the app opens.
--
-- Input: two firmware buttons (the margin, and keeping the screen awake). The
-- app has no on_input, so every board reaches them the same way.
local ui, sys, mesh, timer, store = wada.ui, wada.sys, wada.mesh, wada.timer, wada.store
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES   = 60                   -- buckets kept, one per minute
local SAMPLE_MS = 100                  -- time between two readings
local GAP_MAX   = 5 * SAMPLE_MS        -- a longer gap between readings is not counted in full
local HANG_MS   = 400                  -- a burst ends once the channel was quiet this long
local CHUNK_MS  = 5000                 -- a burst still going is booked in pieces this long
local MARGINS   = { 6, 10, 15, 20 }    -- dB above the noise floor that counts as busy
local FOREIGN, FAILED, MESH, OWN = 1, 2, 3, 4

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local busy_ms = { {}, {}, {} }         -- per class, per minute: time the channel was busy
local obs, f_n, f_long, f_peak = {}, {}, {}, {}   -- time watched; "not mesh" bursts, longest, strongest
local cur_min
local margin = 10
local awake = false                    -- hold the screen on while the app is open
local paint_ms, since_paint = 1000, 0
local last_ms                          -- time of the last reading
local p_ok, p_err, p_evt, p_tx         -- the counters at the last reading
local b_ok, b_err, b_evt, b_tx         -- the counters when the burst, or its current piece, began
local in_burst, pending, quiet_at = false, false, nil
local b_total, b_chunk, b_peak, b_counted = 0, 0, nil, false
local now_rssi, now_noise
local dirty = true
local line1, line2, now_l, line_w, now_w
local cv1, cv2, cvw, cvh                -- the "not mesh" plot and the mesh plot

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

local function clear_slot(s)
  busy_ms[FOREIGN][s], busy_ms[FAILED][s], busy_ms[MESH][s] = 0, 0, 0
  obs[s], f_n[s], f_long[s], f_peak[s] = 0, 0, 0, false
end

-- Move to minute m, emptying the buckets of the minutes in between.
local function advance(m)
  if not cur_min then cur_min = m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do clear_slot(slot(k)) end
  cur_min = m
  dirty = true
end

-- Book the burst, or the piece of it since the last booking, in the current
-- minute, under what the counters say happened while it lasted.
local function commit(ok, err, evt, tx)
  local cls
  if tx ~= b_tx then cls = OWN
  elseif ok > b_ok then cls = MESH
  elseif err > b_err or evt > b_evt then cls = FAILED
  else cls = FOREIGN end
  local s = slot(cur_min)
  if cls ~= OWN then
    busy_ms[cls][s] = busy_ms[cls][s] + b_chunk
    if cls == FOREIGN then
      if not b_counted then f_n[s] = f_n[s] + 1 end
      if b_total > f_long[s] then f_long[s] = b_total end
      if b_peak and (not f_peak[s] or b_peak > f_peak[s]) then f_peak[s] = b_peak end
    end
    dirty = true
  end
  b_counted = true
  b_chunk = 0
  b_ok, b_err, b_evt, b_tx = ok, err, evt, tx
end

local function sample()
  local st = mesh.stats()
  if not st then return end
  local now = sys.millis()
  local dt = last_ms and (now - last_ms) or 0
  if dt < 0 then dt = 0 elseif dt > GAP_MAX then dt = GAP_MAX end
  last_ms = now
  local ok, err, evt, tx = st.rx_pkts or 0, st.rx_err or 0, st.rx_events or 0, st.tx_pkts or 0
  if p_ok and (ok < p_ok or err < p_err or evt < p_evt or tx < p_tx) then
    in_burst, pending = false, false               -- the radio restarted: drop the open burst
  end
  p_ok, p_err, p_evt, p_tx = ok, err, evt, tx

  local rssi, noise = st.rssi, st.noise
  if type(rssi) ~= "number" or type(noise) ~= "number" or rssi >= 0 or noise >= 0 then
    return                                         -- no usable reading
  end
  now_rssi, now_noise = rssi, noise
  local s = slot(cur_min)
  obs[s] = obs[s] + dt

  if rssi >= noise + margin then
    if pending then
      in_burst, pending = true, false              -- busy again within the hang time: the same burst
    elseif not in_burst then
      in_burst = true
      b_total, b_chunk, b_peak, b_counted = 0, 0, rssi, false
      b_ok, b_err, b_evt, b_tx = ok, err, evt, tx
    end
    b_total, b_chunk = b_total + dt, b_chunk + dt
    if rssi > b_peak then b_peak = rssi end
    if b_chunk >= CHUNK_MS then commit(ok, err, evt, tx) end
  elseif in_burst then
    in_burst, pending, quiet_at = false, true, now
  elseif pending and now - quiet_at >= HANG_MS then
    -- the counters have had time to show the frame, if there was one
    pending = false
    commit(ok, err, evt, tx)
  end
end

-- Share of the watched time in the last n minutes that the channel was busy
-- with class cls, as a percentage, or nil when nothing was watched.
local function share(cls, n)
  local b, o = 0, 0
  local arr = busy_ms[cls]
  for a = 0, n - 1 do
    local s = slot(cur_min - a)
    b, o = b + arr[s], o + obs[s]
  end
  if o == 0 then return nil end
  return b * 100 / o
end

-- ---- screen ----------------------------------------------------------------
local function pct(v)
  if not v then return "--" end
  if v > 0 and v < 10 then return string.format("%.1f%%", v) end
  return string.format("%.0f%%", v)
end

local function margin_text(m) return string.format(tr("Over noise: %d dB"), m) end
local function awake_text(on) return on and tr("Awake: on") or tr("Awake: off") end

-- One plot: the share of each minute the channel was busy with class cls, as
-- bars, oldest minute on the left. top is the highest share to show.
local function draw(c, cls, color, top)
  -- scale: from 0 to a round figure above the busiest minute
  local top_pct = 5
  while top_pct < top and top_pct < 100 do top_pct = top_pct * 2 end
  if top_pct > 100 then top_pct = 100 end

  local gl = text_w("100%", 12) + G                -- room for the scale on the left
  local y0, y1 = LH12 // 2, cvh - LH12 // 2 - 1
  local px0, pw, ph = gl, cvw - gl - G, y1 - y0
  local bwid = math.max(1, pw // MINUTES - 1)
  local arr = busy_ms[cls]

  c:fill(C.panel)
  c:line(px0, y0, px0 + pw - 1, y0, C.border or C.sub)
  c:line(px0, y1, px0 + pw - 1, y1, C.border or C.sub)
  c:text(0, y0 - LH12 // 2, top_pct .. "%", C.sub, 12)
  c:text(0, y1 - LH12 // 2, "0%", C.sub, 12)

  for a = MINUTES - 1, 0, -1 do
    local sl = slot(cur_min - a)
    if obs[sl] > 0 and arr[sl] > 0 then
      local v = arr[sl] * 100 / obs[sl]
      if v > top_pct then v = top_pct end
      local hgt = math.floor(v * ph / top_pct + 0.5)
      if hgt < 1 then hgt = 1 end
      local x = px0 + (MINUTES - 1 - a) * (pw - bwid) // (MINUTES - 1)
      c:rect(x, y1 - hgt, bwid, hgt, color)
    end
  end
end

local function paint()
  if now_l and now_rssi then
    now_l:set(fit(string.format(tr("now %.0f, noise %.0f dBm"), now_rssi, now_noise), now_w, 12))
  end
  if not dirty then return end
  dirty = false

  local n, longest, peak = 0, 0, nil
  local top_f, top_m = 0, 0                        -- the highest share of any minute, for the scales
  for a = 0, MINUTES - 1 do
    local s = slot(cur_min - a)
    n = n + f_n[s]
    if f_long[s] > longest then longest = f_long[s] end
    if f_peak[s] and (not peak or f_peak[s] > peak) then peak = f_peak[s] end
    if obs[s] > 0 then
      local f, m = busy_ms[FOREIGN][s] * 100 / obs[s], busy_ms[MESH][s] * 100 / obs[s]
      if f > top_f then top_f = f end
      if m > top_m then top_m = m end
    end
  end
  local s = string.format(tr("Not mesh: 5 min %s, hour %s, %d bursts"),
                          pct(share(FOREIGN, 5)), pct(share(FOREIGN, MINUTES)), n)
  line1:set(fit(s, line_w, 12))
  if line2 then
    s = string.format(tr("mesh %s, failed %s"), pct(share(MESH, MINUTES)), pct(share(FAILED, MINUTES)))
    if peak then
      s = s .. string.format(tr(", longest %.1f s, peak %.0f dBm"), longest / 1000, peak)
    end
    line2:set(fit(s, line_w, 12))
  end
  if cv1 then draw(cv1, FOREIGN, C.bad, top_f) end
  if cv2 then draw(cv2, MESH, C.good, top_m) end
end

local build

local function next_margin()
  local i = 1
  for k = 1, #MARGINS do if MARGINS[k] == margin then i = k end end
  margin = MARGINS[i % #MARGINS + 1]
  store.set("margin", margin)
  -- what was measured with the other margin does not compare: start again
  for k = 1, MINUTES do clear_slot(k) end
  in_burst, pending = false, false
  build()
end

local function toggle_awake()
  awake = not awake
  sys.keep_awake(awake)
  store.set("awake", awake and 1 or 0)
  build()
end

build = function()
  if ui.clear then ui.clear() end
  cv1, cv2, line2, now_l = nil, nil, nil, nil
  local y = M
  line_w = CW - 2 * PAD

  -- the margin button, with the live reading beside it where it fits
  local bw = 0
  for k = 1, #MARGINS do bw = math.max(bw, text_w(margin_text(MARGINS[k]), 16) + 2 * PAD) end
  if bw > CW then bw = CW end
  ui.button(margin_text(margin), X0, y, bw, BH, next_margin)
  local x = X0 + bw + G
  -- the "Awake" button: beside the margin button, or under it on a narrow screen
  if sys.keep_awake then
    local aw = math.max(text_w(awake_text(true), 16), text_w(awake_text(false), 16)) + 2 * PAD
    if aw > CW then aw = CW end
    if x + aw > X0 + CW then
      y = y + BH + G
      x = X0
    end
    ui.button(awake_text(awake), x, y, aw, BH, toggle_awake)
    x = x + aw + G
  end
  now_w = X0 + CW - x - PAD
  if now_w >= text_w(tr("now -120, noise -120 dBm"), 12) then
    now_l = ui.label("", x, y + (BH - LH12) // 2, 12, C.sub)
  end
  y = y + BH + G

  line1 = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G

  -- Below: the plots, with a second line of figures over them and a legend row
  -- under them when there is room. Two plots come first: a short screen gives
  -- up the legend row, then the second line, before it gives up a plot. They
  -- sit one over the other, or side by side where the screen is short and wide.
  local row = LH12 + G
  local left = H - M - y                           -- height left under the first line
  local full_w = CW - 2 * PAD
  local half_w = (CW - G) // 2 - 2 * PAD           -- a plot's width side by side
  local scale_w = text_w("100%", 12) + 2 * G
  local layout, room, with_line2, with_axis
  -- Try the extras from most to fewest; fair sizes first, then the least that
  -- still reads (two scale figures in the height, one pixel a minute across).
  for pass = 1, 2 do
    local min_stack = pass == 1 and 3 * LH12 or 2 * LH12 + G
    local min_side_w = scale_w + (pass == 1 and 2 or 1) * MINUTES
    for try = 1, 4 do
      local l2, ax = try <= 2, try == 1 or try == 3
      local r = left - (l2 and row or 0) - (ax and row or 0)
      local lay
      if (r - G) // 2 - 2 * G >= min_stack then lay = "stack"
      elseif half_w >= min_side_w and r - 2 * G >= 3 * LH12 then lay = "side" end
      if lay then layout, room, with_line2, with_axis = lay, r, l2, ax; break end
    end
    if layout then break end
  end
  if not layout then                               -- no room for two: one plot, as many extras as fit
    with_line2 = left - 2 * row - 2 * G >= 3 * LH12
    with_axis = with_line2
    room = left - (with_line2 and 2 * row or 0)
    if room - 2 * G >= 2 * LH12 + G then layout = "one" end
  end
  if not ui.canvas then layout = nil end
  if with_line2 then
    line2 = ui.label("", X0 + PAD, y, 12, C.sub)
    y = y + row
  end
  local each_h = (room - G) // 2 - 2 * G           -- a plot's height when stacked
  local one_h = room - 2 * G
  local function plot(px, py, pw)
    if ui.panel then ui.panel(px, py, pw, cvh + 2 * G, C.panel, G) end
    local c = ui.canvas(cvw, cvh)
    c:pos(px + PAD, py + G)
    return c
  end
  local legend
  if layout == "stack" then
    cvw = full_w
    cvh = math.min(each_h, cvw * 2 // 5)
    cv1 = plot(X0, y, CW)
    y = y + cvh + 2 * G + G
    cv2 = plot(X0, y, CW)
    legend = tr("top: not mesh, bottom: mesh")
  elseif layout == "side" then
    local pw = (CW - G) // 2
    cvw = half_w
    cvh = math.min(one_h, cvw * 3 // 5)
    cv1 = plot(X0, y, pw)
    cv2 = plot(X0 + CW - pw, y, pw)
    legend = tr("left: not mesh, right: mesh")
  elseif layout == "one" then
    cvw = full_w
    cvh = math.min(one_h, cvw * 3 // 5)
    cv1 = plot(X0, y, CW)
    legend = tr("bars: not mesh")
  end
  if layout then
    y = y + cvh + 2 * G + G
    if with_axis then
      -- the time axis goes with the words that fit beside the legend
      local lw = text_w(legend, 12)
      local side_w = math.max(text_w(tr("60 min ago"), 12), text_w(tr("now"), 12))
      if lw + 2 * (side_w + G) <= CW - 2 * PAD then
        ui.label(tr("60 min ago"), X0 + PAD, y, 12, C.sub)
        local nl = ui.label(tr("now"), X0 + PAD, y, 12, C.sub)
        nl:width(CW - 2 * PAD, "right")
      end
      local ml = ui.label(fit(legend, CW - 2 * PAD, 12), X0 + PAD, y, 12, C.sub)
      ml:width(CW - 2 * PAD, "center")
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
  BH = LH12 + 2 * PAD                              -- button height
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local saved = store.get("margin", 10)
  for k = 1, #MARGINS do if MARGINS[k] == saved then margin = saved end end
  awake = sys.keep_awake and store.get("awake", 0) == 1 or false
  if awake then sys.keep_awake(true) end
  for i = 1, MINUTES do clear_slot(i) end
  advance(sys.millis() // 60000)
  sample()
  build()
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: refresh less often there
  paint_ms = caps.epaper and 5000 or 1000
  timer.every(SAMPLE_MS)
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  sample()
  since_paint = since_paint + (dt or SAMPLE_MS)
  if since_paint >= paint_ms then
    since_paint = 0
    paint()
  end
end

return app
