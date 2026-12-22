-- Net Log (Lua): the messages of every channel in one list, as they arrive.
--
-- The firmware shows one channel at a time. This shows them together, newest
-- first: how long ago, the channel, the sender and the start of the text. Chan
-- steps through the channels (all of them first), Find keeps the messages whose
-- sender, channel or text contains a text. Picking a message shows it whole,
-- with its hop count and the repeaters it came through.
--
-- A path is a list of hashes, 1 to 4 bytes of each repeater's key. The card
-- shows a repeater's name in place of its hash when exactly one repeater or
-- room among the contacts matches it, and the hash itself when none or several
-- do. The contacts are read 100 per step when the app opens; only the name and
-- key prefix of the first MAXR repeaters and rooms are kept.
--
-- Receive-only: it never transmits. Nothing is saved: the last MAXM messages
-- are held in memory while the app is open and are gone when it closes. Only
-- messages that arrive while the app is open are listed, and only those of
-- channels this device has the key for. Direct messages and room posts are
-- ignored.
--
-- The firmware passes channel messages to an app only when the user has turned
-- on "Read channel messages" for it in Settings > App permissions. The app
-- cannot ask for that or tell whether it is on, so it says where the switch is
-- until the first message arrives.
--
-- Bounds: a message is at most 180 bytes of text, so MAXM of them with their
-- tables come to well under half of the app's 256 KB. The filter goes through
-- them all in one callback; the comparing is done by string.find, in C.
--
-- Input: everything that can be picked is one of the firmware's own cursor
-- stops (buttons, and row labels made pickable with on_press), so every board
-- drives it the way it drives the rest of the interface. On a board with a
-- touch screen the app also takes swipes: up or down turns the page of the
-- list, or steps to the next message on the card (the trackball and the arrow
-- keys do the same there), and a row opens on a tap. A board without touch
-- gets no on_input, because the firmware would then hand its keys to the app
-- and they could no longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MAXM = 150                       -- messages kept; the oldest goes first
local MAXC = 24                        -- channels the Chan button steps through
local TEXT_MAX = 200                   -- bytes of a message's text kept
local FIND_MAX = 24                    -- bytes of search text
local MAXR = 400                       -- repeater and room contacts kept for names
local PAGE = 100                       -- contacts read per step
local NAME_MAX = 12                    -- bytes of a repeater name shown in a path
local ROUTE_LINES = 3                  -- lines the path may take on the card
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_x, down_y                   -- where the touch in progress began
local is_tap = false                   -- a touch is in progress and no swipe came with it
local tap_ok = false                   -- the touch that just ended was a tap
local row_press

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local has_ext = true
local msgs, nm = {}, 0                 -- the messages, oldest first
local total = 0                        -- messages received since the app opened
local chans, nch, known = {}, 0, {}    -- channel names, for the Chan button
local chan_i = 0                       -- 0: every channel
local find = ""                        -- lower-case text a message must contain; "" keeps all
local view, view_n, dirty = {}, 0, true   -- the messages that pass, newest first
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col = {}
local touching, touch_ms, swipe_ms = false, nil, nil
local sum_l, sum_w, empty_l
local det, det_ago                     -- the message on the card, and its age label
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local c_off, c_kept = 0, 0
local build_main, build_detail, paint

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

-- Shorten s to fit w pixels, cutting on a UTF-8 character boundary. A label with
-- a width wraps instead of clipping, so single lines clip their own text. The
-- length is found by halving, as a message is long and the rows are many.
local function fit(s, w, size)
  if text_w(s, size) <= w then return s end
  local lo, hi = 1, #s - 1
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if text_w(s:sub(1, mid) .. "..", size) <= w then lo = mid else hi = mid - 1 end
  end
  while lo > 1 and ((s:byte(lo + 1) or 0) & 0xC0) == 0x80 do lo = lo - 1 end
  return s:sub(1, lo) .. ".."
end

-- Shorten s so that it wraps to at most max lines of width w.
local function cut_lines(s, w, max)
  if not ui.text_lines then return s, max end
  local nl = ui.text_lines(s, w, 12)
  if nl <= max then return s, nl end
  local lo, hi = 1, #s - 1
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if ui.text_lines(s:sub(1, mid) .. "..", w, 12) <= max then lo = mid else hi = mid - 1 end
  end
  while lo > 1 and ((s:byte(lo + 1) or 0) & 0xC0) == 0x80 do lo = lo - 1 end
  return s:sub(1, lo) .. "..", max
end

-- ---- names -----------------------------------------------------------------
-- What to show for a hop hash: the contact's name when exactly one repeater or
-- room matches, the hash itself otherwise.
local function hop_name(h)
  local l = byfirst[h:sub(1, 2)]
  local n, name = 0, nil
  if l then
    for i = 1, #l, 2 do
      if l[i]:sub(1, #h) == h then
        n = n + 1
        if n == 1 then name = l[i + 1] end
      end
    end
  end
  if n ~= 1 then return h end
  if #name > NAME_MAX then
    local k = NAME_MAX
    while k > 1 and ((name:byte(k + 1) or 0) & 0xC0) == 0x80 do k = k - 1 end
    name = name:sub(1, k)
  end
  return name
end

-- A stored path ("a1 > c5") with names in place of the hashes that have one.
local function named_path(path)
  local out, n = {}, 0
  for h in path:gmatch("%x+") do
    n = n + 1
    out[n] = hop_name(h:lower())
  end
  return table.concat(out, " > ")
end

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c_kept < MAXR and type(c.pubkey) == "string" and type(c.name) == "string"
        and (c.type == REP or c.type == ROOM) then
      c_kept = c_kept + 1
      local pk = c.pubkey:lower()
      local b = pk:sub(1, 2)
      local l = byfirst[b]
      if not l then l = {}; byfirst[b] = l end
      l[#l + 1] = pk; l[#l + 1] = c.name
    end
  end
  c_off = c_off + got
  if got == PAGE and c_kept < MAXR then timer.after(150, load_contacts) end
end

-- ---- the log ---------------------------------------------------------------
local function add_channel(name)
  if known[name] or nch >= MAXC then return end
  known[name] = true
  nch = nch + 1
  chans[nch] = name
end

-- One channel message. What is kept: when it came, the channel, the sender, the
-- text, the hop count and the path.
local function record(m)
  local ch = m.channel
  if type(ch) ~= "string" or ch == "" then ch = "?" end
  local who = m.sender
  if type(who) ~= "string" or who == "" then who = "?" end
  local text = m.text
  if type(text) ~= "string" then text = "" end
  if #text > TEXT_MAX then
    local n = TEXT_MAX
    while n > 1 and ((text:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
    text = text:sub(1, n)
  end
  local e = { t = sys.millis(), ch = ch, who = who, text = text }
  if type(m.hops) == "number" then e.hops = m.hops end
  if type(m.path) == "table" and #m.path > 0 then
    local ok, s = pcall(table.concat, m.path, " > ")
    if ok then e.path = s end
  end
  if sys.datetime then
    local ok, d = pcall(sys.datetime)
    if ok and type(d) == "table" and (d.year or 0) >= 2024 then
      e.clock = string.format("%02d:%02d", d.hour or 0, d.min or 0)
    end
  end
  if nm >= MAXM then table.remove(msgs, 1); nm = nm - 1 end
  nm = nm + 1
  msgs[nm] = e
  total = total + 1
  add_channel(ch)
  dirty = true
end

local function passes(e)
  if chan_i > 0 and e.ch ~= chans[chan_i] then return false end
  if find == "" then return true end
  return e.who:lower():find(find, 1, true) ~= nil
      or e.text:lower():find(find, 1, true) ~= nil
      or e.ch:lower():find(find, 1, true) ~= nil
end

local function refresh_view()
  if not dirty then return end
  dirty = false
  view_n = 0
  for i = nm, 1, -1 do
    local e = msgs[i]
    if passes(e) then
      view_n = view_n + 1
      view[view_n] = e
    end
  end
  for i = #view, view_n + 1, -1 do view[i] = nil end
end

-- ---- shared screen parts ---------------------------------------------------
-- A line of buttons at the right of the content column, with a text beside
-- them, or under them where it would not fit. Returns the label, the width for
-- its text, and the y below.
local function tools_line(y, names, acts, size, need)
  local bws, sum = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    sum = sum + bws[i] + G
  end
  local lh = ui.text_h(size)
  local beside = CW - sum - 2 * PAD >= need
  local bx = beside and (X0 + CW - sum + G) or X0
  for i, t in ipairs(names) do
    local bw = math.min(bws[i], X0 + CW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  if beside then
    local l = ui.label("", X0 + PAD, y + (BH - lh) // 2, size, C.text, size > 12)
    return l, CW - sum - 2 * PAD, y + math.max(BH, lh) + G
  end
  y = y + BH + G
  local l = ui.label("", X0 + PAD, y, size, C.text, size > 12)
  return l, CW - 2 * PAD, y + lh + G
end

local function turn(d)
  if mode == "detail" then
    -- the card steps through the messages on show: down is the older one
    refresh_view()
    for i = 1, view_n do
      if view[i] == det then
        local e = view[i + d]
        if e then build_detail(e) end
        return
      end
    end
    return
  end
  page = page + d
  paint()
end

-- ---- main screen: the list -------------------------------------------------
local function next_chan()
  chan_i = chan_i + 1
  if chan_i > nch then chan_i = 0 end
  dirty, page = true, 0
  build_main()                          -- the channel column comes and goes
end

local function ask_find()
  pcall(ui.input, tr("Find (empty: all)"), find, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    find = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    dirty, page = true, 0
    if mode == "main" then paint() end
  end, FIND_MAX)
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The text label spans the row's free width and is the row's cursor stop and
  -- tap target.
  row.text = ui.label("", col.x_text, ry, 12, C.text); row.text:width(col.w_text)
  if row.text.on_press then
    row.text:on_press(function(kind)
      row_press(kind, function() build_detail(shown[i]) end)
    end)
  end
  if col.chan then row.ch = ui.label("", col.x_ch, ry, 12, C.accent) end
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

paint = function()
  if mode ~= "main" then return end
  refresh_view()
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if chan_i > 0 or find ~= "" then
    local what = chan_i > 0 and chans[chan_i] or ""
    if find ~= "" then what = (what ~= "" and what .. " " or "") .. "\"" .. find .. "\"" end
    s = string.format(tr("%s: %d of %d"), what, view_n, nm)
  else
    s = string.format(tr("%d messages"), nm)
    if total > nm then s = string.format(tr("last %d of %d"), nm, total) end
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))

  local now = sys.millis()
  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    if row then
      if e ~= shown[i] then
        shown[i] = e
        if e then
          -- the fitted line is kept with the message: it is long to work out
          if e.lw ~= col.w_text then
            e.line = fit(e.who .. ": " .. e.text:gsub("%c", " "), col.w_text, 12)
            e.lw = col.w_text
          end
          row.text:set(e.line)
          if row.ch then
            if e.cw ~= col.w_ch then e.cl = fit(e.ch, col.w_ch, 12); e.cw = col.w_ch end
            row.ch:set(e.cl)
          end
        else
          row.text:set("")
          if row.ch then row.ch:set("") end
        end
      end
      row.ago:set(e and fmt_ago(now - e.t) or "")
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif nm > 0 then empty_l:set(tr("No message matches."))
  elseif not has_ext then empty_l:set(tr("The firmware on this board does not pass messages to apps."))
  else empty_l:set(tr("No channel message yet. If none appear, turn on Read channel messages for this app in Settings > App permissions.")) end
end

build_main = function()
  mode, det, det_ago = "main", nil, nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local names, acts = { tr("Chan") }, { next_chan }
  if ui.input then names[2] = tr("Find"); acts[2] = ask_find end
  names[#names + 1] = "<"; acts[#acts + 1] = function() turn(-1) end
  names[#names + 1] = ">"; acts[#acts + 1] = function() turn(1) end
  local y
  sum_l, sum_w, y = tools_line(M, names, acts, 12, text_w("0", 12) * 14)

  -- a row: the channel (when every channel is on show), the sender and text, the age
  col = {}
  local inner = CW - 2 * PAD
  col.w_ago = text_w("59m", 12) + G
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.w_ch = math.min(text_w("0", 12) * 9, inner // 4)
  col.chan = chan_i == 0
  col.x_ch = X0 + PAD
  col.x_text = col.x_ch + (col.chan and col.w_ch + PAD or 0)
  col.w_text = col.x_ago - col.x_text - G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  paint()
end

-- ---- detail screen: one message --------------------------------------------
local function age_text(e)
  local s = string.format(tr("%s ago"), fmt_ago(sys.millis() - e.t))
  if e.clock then s = e.clock .. "  (" .. s .. ")" end
  return s
end

build_detail = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det = "detail", e
  ui.clear()
  rows, shown = {}, {}
  local title_l, title_w, y = tools_line(M,
      { "<", ">", tr("Back") },
      { function() turn(-1) end, function() turn(1) end, build_main },
      16, text_w("0", 16) * 6)
  title_l:color(C.accent)
  title_l:set(fit(e.ch, title_w, 16))

  local w = CW - 2 * PAD
  ui.label(fit(e.who, w, 12), X0 + PAD, y, 12, C.text)
  y = y + LH12 + G
  det_ago = ui.label(fit(age_text(e), w, 12), X0 + PAD, y, 12, C.sub)
  y = y + LH12 + G
  local route
  if e.hops == 0 then route = tr("Heard directly")
  elseif e.hops then
    route = string.format(tr("%d hops"), e.hops)
    if e.path then route = route .. ": " .. named_path(e.path) end
  end
  if route then
    -- names make a path long: it may wrap, up to ROUTE_LINES lines
    local nl
    route, nl = cut_lines(route, w, ROUTE_LINES)
    if not ui.text_lines then route, nl = fit(route, w, 12), 1 end
    local rl = ui.label(route, X0 + PAD, y, 12, C.sub); rl:width(w)
    y = y + nl * LH12 + G
  end

  -- the text, wrapped; cut where it is longer than the room left
  local room = (H - M - y - 2 * G) // LH12
  if room < 1 then room = 1 end
  local text = e.text
  if text == "" then text = tr("(no text)") end
  if ui.text_lines then
    local nl
    text, nl = cut_lines(text, w, room)
    if ui.panel then ui.panel(X0, y, CW, nl * LH12 + 2 * G, C.panel, G) end
  end
  local l = ui.label(text, X0 + PAD, y + G, 12, C.text); l:width(w)
end

-- A row was pressed. From keys (a board without touch) it opens at once. From
-- a finger it opens on one tap. The firmware reports a press on a row after a
-- swipe that started on it too, so on_input tells the two apart the way the
-- SDK describes: "down" starts a tap, a "swipe" cancels it, and "up" ends it.
-- The press on the row arrives right after that "up".
row_press = function(kind, open)
  if kind == "long" then return end
  if not touch_board then open(); return end
  if not tap_ok then return end
  tap_ok = false
  open()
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
    -- a tap, as the SDK describes it: "down" starts one, a "swipe" cancels it,
    -- and it counts if it is still standing at "up"
    if t == "down" then is_tap, tap_ok = true, false
    else tap_ok, is_tap = is_tap, false end
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then
      down_x, down_y = ev.x, ev.y
    elseif type(down_x) == "number" and type(ev.x) == "number"
        and (math.abs(ev.x - down_x) > BH or math.abs(ev.y - down_y) > BH) then
      tap_ok = false                     -- the finger travelled: a drag, not a tap
    end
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
  if dir == "up" then d = -1 elseif dir == "down" then d = 1 else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  turn(d)
end

-- ---- callbacks -------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  LH12, LH16 = ui.text_h(12), ui.text_h(16)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  BH = LH12 + 2 * PAD                              -- button height
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local caps = sys.caps and sys.caps() or {}
  has_ext = caps.sdk_ext and true or false
  if caps.touch then app.on_input = on_input; touch_board = true end
  -- the channels this device is in, for the Chan button (names only)
  if mesh.channels then
    local ok, names = pcall(mesh.channels)
    if ok and type(names) == "table" then
      for i = 1, #names do
        if type(names[i]) == "string" and names[i] ~= "" then add_channel(names[i]) end
      end
    end
  end
  build_main()
  timer.after(150, load_contacts)
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_message(m)
  if closed or type(m) ~= "table" or m.kind ~= "channel" then return end
  record(m)
end

function app.on_tick(dt)
  if mode == "detail" then
    if det and det_ago then det_ago:set(fit(age_text(det), CW - 2 * PAD, 12)) end
  else
    paint()
  end
end

function app.on_close()
  closed = true
end

return app
