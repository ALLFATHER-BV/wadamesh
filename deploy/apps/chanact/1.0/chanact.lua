-- Channel Activity (Lua): how busy each channel is, and who is talking.
--
-- Every channel message the device receives is counted, per channel, in
-- one-minute buckets covering the last hour. The main screen shows each
-- channel's count and share as a bar over the last 5, 15 or 60 minutes. Picking
-- a channel lists the senders heard on it since the app opened, with their
-- message count, average hop count and when each last spoke.
--
-- Receive-only: it never transmits and saves nothing. It counts messages and
-- keeps channel and sender names in memory while it is open. It never looks at,
-- shows or keeps the text of a message, and it ignores direct messages.
--
-- The firmware passes channel messages to an app only when the user has turned
-- on "Read channel messages" for it in Settings > App permissions. The app
-- cannot ask for that or tell whether it is on, so it says where the switch is
-- until the first message arrives. Only channels this device has the key for
-- can be counted.
--
-- Input: the app has no on_input. Everything that can be picked is one of the
-- firmware's own cursor stops (buttons, and row labels made pickable with
-- on_press), so every board drives it the way it drives the rest of the
-- interface, with nothing here that depends on which board it is.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept per channel, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local MAXC = 24                        -- channels kept; any beyond share one row
local MAXS = 40                        -- senders kept per channel; the quietest longest goes first
local OTHERS = tr("(others)")

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode = "main"
local has_ext = true
local chans, by_name, nch = {}, {}, 0
local cur_min, first_min
local got_any = false                  -- a channel message has arrived
local win_i = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col = {}
local sum_l, sum_w, empty_l
local det, slist
local build_main, build_detail, paint, paint_detail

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
local function slot(m) return m % MINUTES + 1 end

local function channel(name)
  local ch = by_name[name]
  if ch then return ch end
  -- the last place is kept for the row that takes every channel beyond the limit
  if nch >= MAXC - 1 and name ~= OTHERS then return channel(OTHERS) end
  local b = {}
  for i = 1, MINUTES do b[i] = 0 end
  ch = { name = name, b = b, win = 0, total = 0, senders = {}, ns = 0, dirty = true }
  nch = nch + 1
  chans[nch] = ch
  by_name[name] = ch
  return ch
end

-- Move to minute m, emptying the buckets of the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    for i = 1, nch do chans[i].b[s] = 0 end
  end
  cur_min = m
end

-- One channel message, received at time t (ms). Only the channel name, the
-- sender's name and the hop count are used.
local function record(m, t)
  advance(t // 60000)
  local name = m.channel
  if not name or name == "" then name = "?" end
  local ch = channel(name)
  local s = slot(cur_min)
  ch.b[s] = ch.b[s] + 1
  ch.total = ch.total + 1
  ch.dirty = true
  got_any = true

  local who = m.sender
  if not who or who == "" then who = "?" end
  local e = ch.senders[who]
  if not e then
    if ch.ns >= MAXS then
      local vk, vt
      for k, v in pairs(ch.senders) do
        if not vt or v.last < vt then vk, vt = k, v.last end
      end
      ch.senders[vk] = nil
      ch.ns = ch.ns - 1
    end
    e = { name = who, n = 0, hs = 0, hn = 0, last = t }
    ch.senders[who] = e
    ch.ns = ch.ns + 1
  end
  e.n = e.n + 1
  e.last = t
  if m.hops then e.hs = e.hs + m.hops; e.hn = e.hn + 1 end
end

-- ---- shared screen parts ---------------------------------------------------
-- The top line of a screen: a text on the left, buttons on the right. Returns
-- the label, the width left for its text, and the y below the line.
local function top_line(y, names, acts, size)
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  local lh = ui.text_h(size)
  local l = ui.label("", X0 + PAD, y + (BH - lh) // 2, size, C.text, size > 12)
  local bx = X0 + CW - total + G
  for i, t in ipairs(names) do
    ui.button(t, bx, y, bws[i], BH, acts[i])
    bx = bx + bws[i] + G
  end
  return l, CW - total - 2 * PAD, y + math.max(BH, lh) + G
end

local function rows_area(y)
  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
end

local function heading(s, x, w, y)
  local l = ui.label(s, x, y, 12, C.sub)
  l:width(w, "right")
  return l
end

local function turn(d)
  page = page + d
  if mode == "detail" then paint_detail() else paint() end
end

-- ---- main screen: the channels ---------------------------------------------
local function ch_before(a, b)
  if a.win ~= b.win then return a.win > b.win end
  if a.total ~= b.total then return a.total > b.total end
  return a.name < b.name
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The name label spans the whole row and is the row's cursor stop and tap
  -- target; the bar and the figures are drawn over its empty right-hand part.
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      if kind ~= "long" then build_detail(shown[i]) end
    end)
  end
  if col.bar then
    local by = ry + (LH12 - col.bh) // 2
    row.track = ui.panel(col.x_bar, by, col.w_bar, col.bh, C.bg, 0)
    row.fill = ui.panel(col.x_bar, by, 1, col.bh, C.bg, 0)
    row.w = -1
  end
  row.val = ui.label("", col.x_val, ry, 12, C.text); row.val:width(col.w_val, "right")
  rows[i] = row
  return row
end

paint = function()
  if mode ~= "main" then return end
  local n = WINDOWS[win_i]
  local span = cur_min - first_min + 1          -- minutes counted so far
  if span > n then span = n end
  local total = 0
  for i = 1, nch do
    local ch = chans[i]
    local b, c = ch.b, 0
    for k = cur_min - span + 1, cur_min do c = c + b[slot(k)] end
    ch.win = c
    total = total + c
  end
  table.sort(chans, ch_before)

  local pages = math.max(1, (nch + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if span < n then s = string.format(tr("%d messages, %d of %d min"), total, span, n)
  else s = string.format(tr("%d messages, last %d min"), total, n) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))

  for i = 1, rows_n do
    local ch = got_any and chans[page * rows_n + i] or nil
    local row = rows[i]
    if ch and not row then row = make_row(i) end
    shown[i] = ch
    if row then
      if ch then
        row.name:set(fit(ch.name, col.w_name, 12))
        local pct = total > 0 and (ch.win * 100 + total // 2) // total or 0
        row.val:set(string.format("%d  %d%%", ch.win, pct))
        if row.fill then
          local w = total > 0 and (col.w_bar * ch.win) // total or 0
          if ch.win > 0 and w < 1 then w = 1 end
          if w ~= row.w then
            row.w = w
            row.track:color(C.bg, C.bg)
            if w > 0 then
              row.fill:size(w, col.bh); row.fill:color(C.accent, C.accent)
            else
              row.fill:size(1, col.bh); row.fill:color(C.bg, C.bg)
            end
          end
        end
      else
        row.name:set(""); row.val:set("")
        if row.fill then
          row.w = -1
          row.fill:size(1, col.bh)
          row.fill:color(C.panel, C.panel); row.track:color(C.panel, C.panel)
        end
      end
    end
  end
  if got_any then empty_l:set("")
  elseif not has_ext then empty_l:set(tr("The firmware on this board does not pass messages to apps."))
  else empty_l:set(tr("No channel message yet. If none appear, turn on Read channel messages for this app in Settings > App permissions.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  page = 0
  paint()
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y
  sum_l, sum_w, y = top_line(M, { tr("Window"), "<", ">" },
                             { next_window, function() turn(-1) end, function() turn(1) end }, 12)

  -- a row: the channel name, a bar, then the count and share
  col = {}
  local inner = CW - 2 * PAD
  col.w_val = math.min(text_w("9999  100%", 12), inner // 3)
  col.x_val = X0 + CW - PAD - col.w_val
  col.x_name = X0 + PAD
  col.bh = math.max(2, LH12 * 2 // 3)
  local rest = inner - col.w_val - 2 * G
  col.w_name = rest * 3 // 5
  col.w_bar = rest - col.w_name
  col.x_bar = col.x_name + col.w_name + G
  col.bar = ui.panel and col.w_bar >= col.bh       -- no bars on firmware without panels
  if not col.bar then col.w_name = rest end

  ui.label(fit(tr("Channel"), col.w_name, 12), col.x_name, y, 12, C.sub)
  heading(tr("Messages"), col.x_val, col.w_val, y)
  y = y + LH12 + G
  rows_area(y)
  paint()
end

-- ---- detail screen: the senders on one channel -----------------------------
local function s_before(a, b)
  if a.n ~= b.n then return a.n > b.n end
  return a.name < b.name
end

local function make_srow(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  row.a = ui.label("", col.x_a, ry, 12, C.text); row.a:width(col.w_a, "right")
  row.b = ui.label("", col.x_b, ry, 12, C.text); row.b:width(col.w_b, "right")
  row.c = ui.label("", col.x_c, ry, 12, C.sub); row.c:width(col.w_c, "right")
  rows[i] = row
  return row
end

paint_detail = function()
  local ch = det
  if mode ~= "detail" or not ch then return end
  if ch.dirty or not slist then
    ch.dirty = false
    slist = {}
    local n = 0
    for _, e in pairs(ch.senders) do n = n + 1; slist[n] = e end
    table.sort(slist, s_before)
  end
  local pages = math.max(1, (#slist + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s = string.format(tr("%d messages, %d senders"), ch.total, #slist)
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local now = sys.millis()
  for i = 1, rows_n do
    local e = slist[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_srow(i) end
    if row then
      if e then
        row.name:set(fit(e.name, col.w_name, 12))
        row.a:set(tostring(e.n))
        row.b:set(e.hn > 0 and string.format("%.1f", e.hs / e.hn) or "--")
        row.c:set(fmt_ago(now - e.last))
      else
        row.name:set(""); row.a:set(""); row.b:set(""); row.c:set("")
      end
    end
  end
  if #slist > 0 then empty_l:set("")
  else empty_l:set(tr("No message on this channel since the app opened.")) end
end

build_detail = function(ch)
  if not ch or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, slist = "detail", ch, nil
  ui.clear()
  rows, shown, page = {}, {}, 0
  local title_l, title_w, y = top_line(M, { tr("Back") }, { build_main }, 16)
  title_l:color(C.accent)
  title_l:set(fit(ch.name, title_w, 16))
  sum_l, sum_w, y = top_line(y, { "<", ">" }, { function() turn(-1) end, function() turn(1) end }, 12)

  -- columns, right to left: last heard, average hops, messages; the sender takes the rest
  col = {}
  col.w_c = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_b = math.max(text_w("12.5", 12), text_w(tr("Hops"), 12)) + PAD
  col.w_a = math.max(text_w("9999", 12), text_w(tr("Msgs"), 12)) + PAD
  col.x_c = X0 + CW - PAD - col.w_c
  col.x_b = col.x_c - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  ui.label(fit(tr("Sender"), col.w_name, 12), col.x_name, y, 12, C.sub)
  heading(tr("Msgs"), col.x_a, col.w_a, y)
  heading(tr("Hops"), col.x_b, col.w_b, y)
  heading(tr("Ago"), col.x_c, col.w_c, y)
  y = y + LH12 + G
  rows_area(y)
  paint_detail()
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
  has_ext = caps.sdk_ext and true or false
  advance(sys.millis() // 60000)
  -- the channels this device is in, so the quiet ones are listed too (names only)
  if mesh.channels then
    local ok, names = pcall(mesh.channels)
    if ok and type(names) == "table" then
      for i = 1, math.min(#names, MAXC - 1) do
        if type(names[i]) == "string" and names[i] ~= "" then channel(names[i]) end
      end
    end
  end
  build_main()
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_message(m)
  if m.kind ~= "channel" then return end
  record(m, sys.millis())
end

function app.on_tick(dt)
  advance(sys.millis() // 60000)
  if mode == "detail" then paint_detail() else paint() end
end

return app
