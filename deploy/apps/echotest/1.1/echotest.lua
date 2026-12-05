-- Echo Test (Lua): which repeaters pick up what this radio sends.
--
-- Send posts one short test message to the chosen channel. For the next
-- LISTEN_MS the app lists each repeater heard repeating it: how long after the
-- send, the SNR and RSSI of that repeat here, and how many hops the copy had
-- made. It answers "who hears me, and how well do I hear them back" with one
-- press.
--
-- The firmware already counts the repeats of a sent message and names the first
-- three repeaters in the message's info card. This app adds the rest of the
-- repeaters and the signal of each repeat.
--
-- THIS APP TRANSMITS, and only when Send is pressed: one channel message per
-- press, which everyone on that channel sees. It needs the "Post to channels as me"
-- permission, which the device asks for the first time Send is pressed; after
-- allowing it, press Send again. Nothing is saved.
--
-- How a repeat is recognised: the firmware reports the number of echoes and the
-- first repeaters it matched (mesh.repeats). The app looks at the channel frames
-- received after the send; those from the repeaters the firmware named give the
-- frame's size, and every channel frame of that size heard in the window is
-- taken as a copy of the test message. Another message of exactly the same size
-- arriving in the same half minute would be counted too.
--
-- Large meshes: one window keeps up to MAXF channel frames, so the list has at
-- most that many repeaters, and names come from the first MAXR repeater and
-- room contacts (names past that are not shown); both are bounded by the app's
-- memory. Filter keeps the rows whose hash or name contains the text typed
-- (any case); Sort steps through the orders, by name among them.
--
-- Input: every control is a firmware button, so every board drives it the way
-- it drives the rest of the interface. On a board with a touch screen the app
-- also takes swipes: up or down turns the page (the trackball and the arrow
-- keys do the same there). A board without touch gets no on_input, because the
-- firmware would then hand its keys to the app and they could no longer reach
-- the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local LISTEN_MS = 30000                -- how long repeats are collected after a send
-- Channel frames kept from one window. A frame and the list row made from it
-- are about 0.17 KB each, so 150 take about 50 KB beside about 50 KB of names,
-- and 150 rows are what one sort a second fits in a callback.
local MAXF = 150
local MAXR = 500                       -- repeater and room contacts kept for naming (about 100 bytes each)
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local GRP = 5                          -- MeshCore payload type of a channel message
local REP, ROOM = mesh.NODE_REPEATER or 2, mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SORTS = { "time", "snr", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed, epaper = false, false
local can_send = true
local chans, ch_i = {}, 1
local state = "idle"                   -- idle, listen, done
local fp, sent_at, sent_chan
local frames = {}                      -- channel frames heard in the window
local base                             -- the size of the test message's frame, less its path
local echoes = 0                       -- the firmware's count of repeats heard
local list = {}                        -- one entry per repeater heard repeating
local note                             -- a line shown in place of the summary until the next action
local reps, reps_n = {}, 0             -- first key byte -> { pk, name, pk, name, ... }
local names = {}                       -- hash -> name, or false when unknown or ambiguous
local lcs = {}                         -- hash -> what its row shows, lower-cased, for the filter and the name order
local dirty = true                     -- the rows on show need working out
local sort_i = 1
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touching, touch_ms, swipe_ms = false, nil, nil
local c_off = 0
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local shown = {}                       -- label -> the text it shows, to skip needless redraws
local limit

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

local function put(l, s)
  if shown[l] ~= s then shown[l] = s; l:set(s) end
end

local function grade(m)
  if m >= 10 then return C.good end
  if m >= 5 then return WARN end
  return C.bad
end

local function awake(on)
  -- ticks stop while the screen is dark, which would cut the window short
  if sys.keep_awake then pcall(sys.keep_awake, on) end
end

-- ---- names -----------------------------------------------------------------
-- Repeater and room contacts, grouped by the first byte of their key, read a
-- page at a time. A hash is named only when exactly one of them starts with it.
local function load_step()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and (c.type == REP or c.type == ROOM) and reps_n < MAXR then
      local pk = c.pubkey:lower()
      local k = pk:sub(1, 2)
      local b = reps[k]
      if not b then b = {}; reps[k] = b end
      b[#b + 1] = pk
      b[#b + 1] = c.name or "?"
      reps_n = reps_n + 1
    end
  end
  c_off = c_off + got
  if got == PAGE and reps_n < MAXR then          -- past the cap there is nothing left to read for
    timer.after(80, load_step)
  else
    names, lcs = {}, {}                  -- hashes looked up too early get another go
    for i = 1, #list do list[i].lc = nil end
    dirty = true
  end
end

local function hop_name(h)
  local v = names[h]
  if v ~= nil then return v or h:upper() end
  local b = reps[h:sub(1, 2)]
  local found, many = nil, false
  if b then
    local n = #h
    for i = 1, #b, 2 do
      if b[i]:sub(1, n) == h then
        if found then many = true; break end
        found = b[i + 1]
      end
    end
  end
  names[h] = (found and not many) and found or false
  return names[h] or h:upper()
end

local function hop_lc(h)
  local v = lcs[h]
  if not v then v = hop_name(h):lower(); lcs[h] = v end
  return v
end

-- ---- the test --------------------------------------------------------------
-- One received frame. Only channel floods that came through a repeater while a
-- window is open are kept.
local function record(p, t)
  if state ~= "listen" or #frames >= MAXF then return end
  if p.type ~= GRP or (p.route ~= 0 and p.route ~= 1) then return end
  local hop, hops = p.last_hop, p.hops or 0
  if not hop or hops < 1 then return end
  local d = t - sent_at
  if d < 0 or d > LISTEN_MS then return end
  frames[#frames + 1] = {
    hop = hop:lower(), d = d, snr = p.snr, rssi = p.rssi, hops = hops,
    base = (p.len or 0) - hops * (#hop // 2),   -- the frame without its path
  }
end

-- Work out the list of repeaters from the frames kept and the firmware's count.
local function recount()
  local n, heard = 0, nil
  if fp and mesh.repeats then
    local ok, a, b = pcall(mesh.repeats, fp)
    if ok then n, heard = tonumber(a) or 0, b end
  end
  if n > echoes then echoes = n end
  if type(heard) ~= "table" then heard = {} end
  local known = {}
  for i = 1, #heard do known[tostring(heard[i]):lower()] = true end

  -- the frame size the named repeaters sent most often is the test message's
  local tally, best = {}, 0
  for i = 1, #frames do
    local f = frames[i]
    if known[f.hop] then
      local c = (tally[f.base] or 0) + 1
      tally[f.base] = c
      if c > best then best = c; base = f.base end
    end
  end

  local out, idx = {}, {}
  if base then
    for i = 1, #frames do
      local f = frames[i]
      if f.base == base then
        local e = idx[f.hop]
        if not e then
          e = { hop = f.hop, d = f.d, snr = f.snr, rssi = f.rssi, hops = f.hops }
          idx[f.hop] = e
          out[#out + 1] = e
        else
          if f.snr and (not e.snr or f.snr > e.snr) then e.snr, e.rssi = f.snr, f.rssi end
          if f.hops < e.hops then e.hops = f.hops end
        end
      end
    end
  end
  -- repeaters the firmware matched whose frame the app did not see itself
  for i = 1, #heard do
    local h = tostring(heard[i]):lower()
    if not idx[h] then
      idx[h] = true
      out[#out + 1] = { hop = h }
    end
  end
  list = out
  dirty = true
end

local function finish()
  recount()
  state = "done"
  awake(false)
end

local paint

-- Post the test message. This is the only place the app transmits.
local function send()
  if state == "listen" then return end
  note = nil
  local chan = chans[ch_i]
  if not can_send then note = tr("This firmware cannot send from apps"); paint(); return end
  if not chan then note = tr("No channel on this device"); paint(); return end
  -- a different text each time: the firmware refuses a repeated one for 10 minutes
  local text = string.format("Echo test %d", (sys.millis() // 1000) % 100000)
  local ok, r, wait = mesh.send(chan, text)
  if ok then
    fp, sent_at, sent_chan = r, sys.millis(), chan
    frames, list, base, echoes, page = {}, {}, nil, 0, 0
    dirty = true
    state = "listen"
    awake(true)
  elseif r == "permission requested" then
    note = tr("Allow the request, then press Send")
  elseif r == "permission denied" then
    note = tr("Denied: see Settings > App permissions")
    if sys.toast then sys.toast(tr("Turn on 'Post to channels as me' for this app in Settings > App permissions."), 4000) end
  elseif r == "rate limited" then
    note = string.format(tr("Too many sends: wait %d s"), tonumber(wait) or 60)
  elseif r == "too fast" then
    note = tr("Wait a few seconds, then press Send")
  elseif r == "no such channel" then
    note = tr("Channel not found")
  else
    note = tr("Not sent: ") .. tostring(r)
  end
  paint()
end

local function next_chan()
  if state == "listen" or #chans == 0 then return end
  ch_i = ch_i % #chans + 1
  state, note, list, page = "idle", nil, {}, 0
  dirty = true
  paint()
end

-- ---- screen ----------------------------------------------------------------
local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  row.d = ui.label("", col.x_d, ry, 12, C.text); row.d:width(col.w_d, "right")
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  row.rssi = ui.label("", col.x_rssi, ry, 12, C.sub); row.rssi:width(col.w_rssi, "right")
  if col.hops then
    row.hops = ui.label("", col.x_hops, ry, 12, C.sub); row.hops:width(col.w_hops, "right")
  end
  rows[i] = row
  return row
end

-- The order of the rows. "time" is the order the repeats arrived in, which is
-- the order of the list itself and needs no sorting.
local function before(a, b)
  if SORTS[sort_i] == "name" then
    if a.lc ~= b.lc then return a.lc < b.lc end
  else
    -- best SNR first; a repeater whose frame the app did not see has none
    local sa, sb = a.snr or -999, b.snr or -999
    if sa ~= sb then return sa > sb end
  end
  return a.hop < b.hop
end

paint = function()
  if not sum_l then return end
  local n = #list
  if dirty then
    view_n = 0
    for i = 1, n do
      local e = list[i]
      if not e.lc then e.name = hop_name(e.hop); e.lc = hop_lc(e.hop) end
      if filter == "" or e.lc:find(filter, 1, true) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    if SORTS[sort_i] ~= "time" then table.sort(view, before) end
    dirty = false
  end
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if note then
    s = note
  elseif state == "listen" then
    s = string.format(tr("%s: %d echoes, %d repeaters"), sent_chan, echoes, n)
    if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, n) end
    -- no countdown on e-paper: it would redraw the screen every second
    if not epaper then
      local left = (LISTEN_MS - (sys.millis() - sent_at) + 999) // 1000
      if left < 0 then left = 0 end
      s = s .. string.format(tr(", %d s left"), left)
    end
  elseif state == "done" then
    if n == 0 and echoes == 0 then s = string.format(tr("%s: no repeat heard"), sent_chan)
    elseif filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, n)
    else s = string.format(tr("%s: %d echoes from %d repeaters"), sent_chan, echoes, n) end
  elseif chans[ch_i] then
    s = string.format(tr("To %s: Send posts one message"), chans[ch_i])
  else
    s = tr("No channel on this device")
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  put(sum_l, fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.d:color(m == "time" and C.accent or C.sub)
  head.snr:color(m == "snr" and C.accent or C.sub)
  head.name:color(m == "name" and C.accent or C.sub)

  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    if row then
      if e then
        put(row.name, fit(e.name, col.w_name, 12))
        put(row.d, e.d and string.format("%.1f", e.d / 1000) or "")
        if e.snr then
          local v = string.format("%.1f", e.snr)
          if shown[row.snr] ~= v then
            put(row.snr, v)
            row.snr:color(limit and grade(e.snr - limit) or C.text)
          end
        else
          put(row.snr, "")
        end
        put(row.rssi, e.rssi and tostring(e.rssi) or "")
        if row.hops then put(row.hops, e.hops and tostring(e.hops) or "") end
      else
        put(row.name, ""); put(row.d, ""); put(row.snr, ""); put(row.rssi, "")
        if row.hops then put(row.hops, "") end
      end
    end
  end
  local es = ""
  if n > 0 then
    if view_n == 0 then es = tr("No repeater matches the filter.") end
  else
    if state == "listen" then es = tr("Listening for repeats...")
    elseif state == "done" then es = tr("No repeater was heard repeating the message.")
    else es = tr("Press Send to post one test message to the channel. Everyone on it sees the message.") end
  end
  put(empty_l, es)
end

local function turn(d)
  page = page + d
  paint()
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

-- The Filter button: a text prompt. An empty text shows every row again.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    filter = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    dirty, page = true, 0
    paint()
  end, FILTER_MAX)
end

local function build()
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: what is going on, then Send, Channel, Filter, Sort and the two
  -- page buttons. Where the text would not fit beside them, it goes on a line
  -- of its own under; buttons that do not fit one line go on to the next.
  local labels = { tr("Send"), tr("Channel"), tr("Sort"), "<", ">" }
  local acts = { send, next_chan, next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(labels, 3, tr("Filter"))
    table.insert(acts, 3, ask_filter)
  end
  -- when they do not fit side by side, their padding gives way first
  local pad, total = PAD, 0
  for _, t in ipairs(labels) do total = total + math.max(BH, text_w(t, 16) + 2 * PAD) + G end
  if total - G > CW then pad = G end
  local bws = {}
  total = 0
  for i, t in ipairs(labels) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * pad)     -- at least square, for a finger
    total = total + bws[i] + G
  end
  local beside = CW - total - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(labels) do
    if bx > X0 and bx + bws[i] > X0 + CW then bx = X0; y = y + BH + G end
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

  -- columns, right to left: hops (when there is room), RSSI, SNR, seconds after the send
  col = {}
  col.hops = CW >= text_w("0", 12) * 44
  col.w_hops = math.max(text_w("63", 12), text_w(tr("Hops"), 12)) + G
  col.w_rssi = math.max(text_w("-120", 12), text_w("RSSI", 12)) + (col.hops and PAD or G)
  col.w_snr = math.max(text_w("-12.5", 12), text_w("SNR", 12)) + PAD
  col.w_d = math.max(text_w("29.9", 12), text_w(tr("s"), 12)) + PAD
  local x = X0 + CW - PAD
  if col.hops then x = x - col.w_hops; col.x_hops = x end
  x = x - col.w_rssi; col.x_rssi = x
  x = x - col.w_snr; col.x_snr = x
  x = x - col.w_d; col.x_d = x
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.d = hd(tr("s"), col.x_d, col.w_d)
  head.snr = hd("SNR", col.x_snr, col.w_snr)
  hd("RSSI", col.x_rssi, col.w_rssi)
  if col.hops then hd(tr("Hops"), col.x_hops, col.w_hops) end
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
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
  turn(d)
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
  local caps = sys.caps and sys.caps() or {}
  epaper = caps.epaper and true or false
  if caps.touch then app.on_input = on_input end
  can_send = (mesh.send and mesh.repeats) and true or false
  if mesh.channels then
    local ok, cl = pcall(mesh.channels)
    if ok and type(cl) == "table" then
      for i = 1, #cl do
        if type(cl[i]) == "string" and cl[i] ~= "" then chans[#chans + 1] = cl[i] end
      end
    end
  end
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  build()
  load_step()
  -- the window is timed from this tick, so it stays at a second even on e-paper
  timer.every(1000)
end

function app.on_packet(p)
  record(p, sys.millis() - (p.ago_ms or 0))
end

function app.on_tick(dt)
  if state == "listen" then
    if sys.millis() - sent_at >= LISTEN_MS then finish() else recount() end
  end
  paint()
end

function app.on_close()
  closed = true
  if state == "listen" then awake(false) end
end

return app
