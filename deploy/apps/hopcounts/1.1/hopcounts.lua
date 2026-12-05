-- Hop Counts (Lua): how deep into the mesh this radio sits.
--
-- A flooded frame records the repeaters it came through, so its hop count says
-- how far away its sender is in repeater steps: 0 is heard straight from the
-- sender, 1 came through one repeater, and so on. This app counts the flooded
-- frames received by hop count, in one-minute buckets covering the last hour,
-- and shows the spread as bars over the last 5, 15 or 60 minutes, with the
-- average and the farthest.
--
-- Large meshes: there is a bar for every hop count from 0 to 31, and one for 32
-- and more. The bars shown run from 0 to the farthest hop count of the last
-- hour (never fewer than 0 to 8); what does not fit the screen is paged with
-- < and >.
--
-- Only floods are counted. On a frame routed directly the same field holds the
-- hops still to go, not the hops travelled, so those frames are tallied apart.
--
-- Receive-only: it never transmits and saves nothing. Counting starts when the
-- app opens (plus the few frames in the firmware's own log), so the window fills
-- up over time.
--
-- Input: every control is a firmware button, so every board reaches it the
-- way it reaches any other button. On a board with a touch screen the app also
-- takes swipes: up or down turns the page (the trackball and the arrow keys do
-- the same there). A board without touch gets no on_input, because the
-- firmware would then hand its keys to the app and they could no longer reach
-- the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local NROW = 33                        -- bars: 0 to 31 hops, then 32 and more
local MINROW = 9                       -- bars shown at least: 0 to 8 hops
-- a bucket holds the bar counts, then these
local SUM, MAX, ROUTED = NROW + 1, NROW + 2, NROW + 3
local NB = NROW + 3
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local bucket = {}                      -- minute slot -> counts
local cur_min, first_min
local win_i = 1
local sum_l, sum_w, sum_s
local name, val, track, fill = {}, {}, {}, {}   -- per row: hop label, value label, bar track, bar
local bar_w, bar_h = 0, 0              -- a bar's full width, and its height
local last_n, last_s, last_w = {}, {}, {}   -- what each row shows now, to skip needless redraws
local rows_n, page, pages_now = 1, 0, 1
local closed = false
local touching, touch_ms, swipe_ms = false, nil, nil
local BORDER = C.border or C.sub
local far_l, far_s, routed_l, routed_s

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
  local h = p.hops or 0
  local i = (h >= NROW - 1 and NROW - 1 or h) + 1
  b[i] = b[i] + 1
  b[SUM] = b[SUM] + h
  if h > b[MAX] then b[MAX] = h end
end

-- ---- screen ----------------------------------------------------------------
local function paint()
  if closed or not sum_l then return end
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local sum = {}
  for i = 1, NB do sum[i] = 0 end
  for k = cur_min - span + 1, cur_min do
    local b = bucket[slot(k)]
    for i = 1, NROW do sum[i] = sum[i] + b[i] end
    sum[SUM] = sum[SUM] + b[SUM]
    sum[ROUTED] = sum[ROUTED] + b[ROUTED]
    if b[MAX] > sum[MAX] then sum[MAX] = b[MAX] end
  end
  local total = 0
  for i = 1, NROW do total = total + sum[i] end

  -- the bars on show: 0 up to the farthest of the whole hour, so that the
  -- pages do not come and go with the window
  local far = 0
  for k = 1, MINUTES do
    local m = bucket[k][MAX]
    if m > far then far = m end
  end
  local count = math.max(MINROW, math.min(NROW, far + 1))
  local pages = math.max(1, (count + rows_n - 1) // rows_n)
  pages_now = pages
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end

  local s
  if total > 0 then
    s = string.format(tr("%d floods, avg %.1f hops, %d min"), total, sum[SUM] / total, span < n and span or n)
  else
    s = string.format(tr("No floods yet, %d min"), span < n and span or n)
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  if s ~= sum_s then sum_s = s; sum_l:set(fit(s, sum_w, 12)) end

  for i = 1, rows_n do
    local k = page * rows_n + i                 -- the bar on this row: k - 1 hops
    local on = k <= count
    local nm = on and (k == NROW and ((NROW - 1) .. "+") or tostring(k - 1)) or ""
    if nm ~= last_n[i] then last_n[i] = nm; name[i]:set(nm) end
    local c = on and sum[k] or 0
    local v = ""
    if on then
      local pct = total > 0 and (c * 100 + total // 2) // total or 0
      v = string.format("%d  %d%%", c, pct)
    end
    if v ~= last_s[i] then last_s[i] = v; val[i]:set(v) end
    local f = fill[i]
    if f then
      -- -1: a row with no bar, whose track goes the colour of the page
      local w = -1
      if on then
        w = total > 0 and (bar_w * c) // total or 0
        if c > 0 and w < 1 then w = 1 end
      end
      if w ~= last_w[i] then
        if (w < 0) ~= ((last_w[i] or -1) < 0) or last_w[i] == nil then
          if w < 0 then track[i]:color(C.bg, C.bg) else track[i]:color(C.panel, BORDER) end
        end
        last_w[i] = w
        if w > 0 then
          f:size(w, bar_h)
          f:color(C.accent, C.accent)
        elseif w == 0 then
          f:size(1, bar_h)                 -- an empty bar blends into its track
          f:color(C.panel, C.panel)
        else
          f:size(1, bar_h)
          f:color(C.bg, C.bg)
        end
      end
    end
  end

  if far_l then
    local v = total > 0 and string.format(tr("%d hops"), sum[MAX]) or "--"
    if v ~= far_s then far_s = v; far_l:set(v) end
  end
  if routed_l then
    local v = string.format(tr("%d frames"), sum[ROUTED])
    if v ~= routed_s then routed_s = v; routed_l:set(v) end
  end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  paint()
end

-- < and >: the next or the previous page of bars, going round at either end.
local function turn(d)
  page = page + d
  if page < 0 then page = pages_now - 1 end
  if page >= pages_now then page = 0 end
  paint()
end

local function build()
  if ui.clear then ui.clear() end
  name, val, track, fill = {}, {}, {}, {}
  last_n, last_s, last_w, sum_s = {}, {}, {}, nil
  far_l, far_s, routed_l, routed_s = nil, nil, nil, nil
  local y = M

  -- top line: the summary, then Window and the two page buttons. Where the
  -- summary would not fit beside them, it goes on a line of its own under.
  local names = { tr("Window"), "<", ">" }
  local acts = { next_window, function() turn(-1) end, function() turn(1) end }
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

  -- A page of bars, then two lines of figures. On a short, wide screen the
  -- figures sit beside the bars; on a short, narrow one they are left out when
  -- they would leave too few bars to a page.
  local room = H - M - y
  local step = LH12 + G
  local cols, gap = 1, G
  local extra = 2
  if (MINROW + extra) * step + gap > room then
    if CW >= text_w("0", 12) * 48 then
      cols = 2
    elseif (room - gap - extra * step) // step < 4 then
      extra, gap = 0, 0
    end
  end
  local under = cols == 1 and (extra * step + gap) or 0
  rows_n = math.max(1, math.min(NROW, (room - under) // step))
  local cw = (CW - 2 * PAD - (cols - 1) * PAD) // cols

  local lw = math.max(text_w((NROW - 1) .. "+", 12), text_w(tr("Hops"), 12))
  lw = math.min(lw, cw // 3) + G
  local vw = math.min(text_w("9999  100%", 12), cw // 2)
  bar_w = cw - lw - vw - G
  bar_h = math.max(2, LH12 * 2 // 3)
  local bars = ui.panel and bar_w >= bar_h         -- no bars on firmware without panels

  local cx = X0 + PAD
  for i = 1, rows_n do
    local cy = y + (i - 1) * step
    name[i] = ui.label("", cx, cy, 12, C.sub)
    if bars then
      local by = cy + (LH12 - bar_h) // 2
      track[i] = ui.panel(cx + lw, by, bar_w, bar_h, C.panel, 0)
      fill[i] = ui.panel(cx + lw, by, 1, bar_h, C.panel, 0)
    end
    local vx = bars and (cx + lw + bar_w + G) or (cx + lw)
    val[i] = ui.label("", vx, cy, 12, C.text)
    if bars then val[i]:width(vw, "right") end
  end

  -- the figures: the farthest sender, and the frames left out of the bars
  local keys = { tr("Farthest"), tr("Routed direct") }
  local kx, ky = cx, y + rows_n * step + gap
  if cols == 2 then kx, ky = cx + cw + PAD, y end
  local kw = math.max(text_w(keys[1], 12), text_w(keys[2], 12))
  kw = math.min(kw, cw * 3 // 5) + PAD
  for i = 1, extra do
    local cy = ky + (i - 1) * step
    ui.label(fit(keys[i], kw - PAD, 12), kx, cy, 12, C.sub)
    local l = ui.label("", kx + kw, cy, 12, C.text)
    if i == 1 then far_l = l else routed_l = l end
  end
  paint()
end

-- ---- input, on touch boards only --------------------------------------------
-- Up and down turn the page. The firmware reports a finger's swipe, the
-- trackball and the arrow keys alike, but they mean opposite things: a finger
-- drags the content (swipe up for what is below), the ball and the keys point
-- at where to go (down for what is below). A swipe during or just after a
-- touch on the page is taken to be the finger's.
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
  if dir == "up" then d = -1 elseif dir == "down" then d = 1 else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  if pages_now > 1 then turn(d) end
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
  local caps = sys.caps and sys.caps() or {}
  if caps.touch then app.on_input = on_input end
  build()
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

function app.on_close()
  closed = true
end

return app
