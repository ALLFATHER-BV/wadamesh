-- Site check (Lua): is this a good place for the radio, and what is in the way?
--
-- Scan sweeps 2 MHz around the mesh channel with the radio itself
-- (wada.radio.scan: the Spectrum page's measurement, 64 points) and draws the
-- level at each point: grey bars, the mesh channel's own band in the accent
-- colour, and a line for the strongest level seen since the app opened. Under
-- it: the noise floor the radio reports, the strongest signal and where it is,
-- and plain advice on what the numbers mean.
--
-- Watch repeats the scan every 30 seconds while the app is open, so a
-- transmitter that comes and goes still shows in the line.
--
-- The node is off the mesh for the third of a second a scan takes, and a scan
-- is refused while a packet is on air ("busy": the next one runs). Needs the
-- hardware permission (Settings > App permissions); it asks on the first scan.
-- Receive-only: it never transmits and keeps nothing.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local SPAN, WATCH_MS = 2.0, 30000
local LO, HI = -135, -60                 -- the plot's dBm scale
local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, X0, CW
local cv, cvw, cvh
local st_l, peak_l, adv_l, msg_l
local last, hold, from, step
local watch, since = false, 0
local supported = true

local function fit(s, w, size)
  if text_w(s, size) <= w then return s end
  local n = #s
  while n > 1 do
    n = n - 1
    while n > 1 and ((s:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
    local t = s:sub(1, n) .. ".."
    if text_w(t, size) <= w then return t end
  end
  return s
end

local function chan()
  local s = mesh.stats()
  local noise = s.noise
  if noise == 0 then noise = nil end     -- no estimate yet
  return s.freq or 869.5, (s.bw or 62.5) / 1000, noise
end

local function advice(noise, peak, peak_f, f0, bw)
  if not noise then return tr("No noise floor yet: the radio reports one after a few receptions.") end
  local near = peak and math.abs(peak_f - f0) <= 1.0
  if peak and near and peak > noise + 30 and math.abs(peak_f - f0) > bw then
    return tr("A strong transmitter close to your channel. It can deafen the receiver: more distance from it, or a band-pass filter, helps.")
  end
  if noise > -100 then
    return tr("High noise floor. Move the antenna away from computers, chargers, LED lights and solar inverters, or higher up.")
  end
  if noise > -110 then
    return tr("Some noise. Weak nodes far away will be harder to hear here.")
  end
  return tr("Quiet site: the receiver can hear weak signals here.")
end

local function paint()
  local f0, bw, noise = chan()
  if st_l then
    st_l:set(fit(noise and string.format(tr("Noise floor %.0f dBm on %.3f MHz"), noise, f0)
                 or string.format(tr("Mesh channel %.3f MHz"), f0), CW - 2 * PAD, 12))
  end
  local peak, peak_f
  if last then
    for i = 1, #last do
      if not peak or last[i] > peak then peak, peak_f = last[i], from + (i - 1) * step end
    end
  end
  if peak_l then
    peak_l:set(fit(peak and string.format(tr("Strongest %.0f dBm at %.3f MHz"), peak, peak_f)
                   or tr("Press Scan to measure the band."), CW - 2 * PAD, 12))
  end
  if adv_l then adv_l:set(advice(noise, peak, peak_f, f0, bw)) end
  if not cv then return end
  cv:fill(C.panel)
  if not last then return end
  local n = #last
  local bwid = math.max(1, cvw // n)
  local function y_of(v)
    if v < LO then v = LO elseif v > HI then v = HI end
    return cvh - 1 - math.floor((v - LO) * (cvh - 1) / (HI - LO))
  end
  for i = 1, n do
    local f = from + (i - 1) * step
    local x = (i - 1) * cvw // n
    local y = y_of(last[i])
    local col = (math.abs(f - f0) <= bw / 2) and C.accent or C.sub
    cv:rect(x, y, bwid, cvh - y, col)
  end
  if hold then
    for i = 2, n do
      cv:line((i - 2) * cvw // n + bwid // 2, y_of(hold[i - 1]), (i - 1) * cvw // n + bwid // 2, y_of(hold[i]), C.warn)
    end
  end
  if noise then
    local y = y_of(noise)
    cv:line(0, y, cvw - 1, y, C.good)
  end
end

local function scan()
  if not supported then return end
  local f0 = chan()
  local r, err = wada.radio.scan{ from = f0 - SPAN / 2, to = f0 + SPAN / 2, step = SPAN / 63 }
  if not r then
    if msg_l then
      msg_l:set(err == "busy" and tr("Radio busy, the next scan runs shortly.")
                or err == "permission requested" and tr("Allow hardware access for Site check, then scan again.")
                or err == "permission denied" and tr("Hardware access is off for Site check: turn it on in Settings > App permissions.")
                or (tr("Scan failed: ") .. tostring(err)))
    end
    return
  end
  if msg_l then msg_l:set("") end
  from, step, last = r.from, r.step, r.dbm
  if not hold or #hold ~= #last then hold = {} end
  for i = 1, #last do if not hold[i] or last[i] > hold[i] then hold[i] = last[i] end end
  paint()
end

local function toggle_watch(b)
  watch = not watch
  since = 0
  if b and b.set then b:set(watch and tr("Watching") or tr("Watch")) end
  if watch then scan() end
end

local function build()
  ui.clear()
  local y = M
  local caps = sys.caps and sys.caps() or {}
  supported = caps.radio_scan and wada.radio and wada.radio.scan and true or false
  if not supported then
    local l = ui.label(tr("This board cannot scan the band from an app."), X0 + PAD, y, 12, C.text)
    if l.width then l:width(CW - 2 * PAD, "left") end
    return
  end
  local bw1 = text_w(tr("Scan"), 16) + 4 * PAD
  local bw2 = math.max(text_w(tr("Watch"), 16), text_w(tr("Watching"), 16)) + 4 * PAD
  ui.button(tr("Scan"), X0, y, bw1, BH, scan)
  local wb
  wb = ui.button(watch and tr("Watching") or tr("Watch"), X0 + bw1 + G, y, bw2, BH, function() toggle_watch(wb) end)
  y = y + BH + G
  st_l = ui.label("", X0 + PAD, y, 12, C.text); y = y + LH12 + G
  peak_l = ui.label("", X0 + PAD, y, 12, C.sub); y = y + LH12 + G
  local left = H - M - y - 4 * LH12 - 3 * G
  cvw = CW - 2 * PAD
  cvh = math.max(LH12 * 2, math.min(left, cvw // 2))
  if ui.canvas then
    if ui.panel then ui.panel(X0, y, CW, cvh + 2 * G, C.panel, G) end
    cv = ui.canvas(cvw, cvh)
    cv:pos(X0 + PAD, y + G)
    y = y + cvh + 3 * G
  end
  adv_l = ui.label("", X0 + PAD, y, 12, C.text)
  if adv_l.width then adv_l:width(CW - 2 * PAD, "left") end
  y = y + 3 * LH12 + G
  msg_l = ui.label("", X0 + PAD, y, 12, C.warn)
  paint()
end

function app.on_open(w, h)
  W, H = w, h
  LH12 = ui.text_h(12)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  BH = LH12 + 2 * PAD
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)
  X0 = (W - CW) // 2
  build()
  timer.every(1000)
end

function app.on_tick(dt)
  since = since + (dt or 1000)
  if watch and since >= WATCH_MS then since = 0; scan() end
  if since % 5000 < (dt or 1000) then paint() end
end

return app
