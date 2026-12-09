-- Link Meter (Lua) — live signal to ONE contact, for aiming an antenna or
-- fox-hunting. Pick a contact; the meter shows the RSSI of the packets your
-- own radio hears FROM that node: a big number, a glanceable bar with a
-- peak-hold marker, and a short history trace so you can see the signal rise
-- and fall as you turn the antenna.
--
-- This is the opposite of RF Monitor: Monitor shows the whole channel, this
-- shows one link. For direction finding the reading that matters is a DIRECT
-- one (0 hops) — a relayed packet carries the repeater's link, not the fox's —
-- so direct and relayed readings are labelled, and a "direct only" filter
-- drops the relayed ones when you are hunting.
--
-- Sound: aiming is done looking at the antenna, not the screen, so the meter
-- can chime. "new peak" chimes when a reading beats the best one since the
-- last reset, which is the cue that the last move was the right one; "each
-- packet" chimes on every reading taken. The sound is the firmware's own
-- chime (wada.sys.beep): its pitch and length cannot be set, it follows the
-- device's sound setting, and boards without a sounder stay silent. The
-- choice is left out on firmware without wada.sys.beep.
--
-- Feed: packets are read from wada.mesh.rx_log(), de-duplicated by arrival time
-- (millis() - ago_ms), so the same packet is never counted twice whether it
-- arrives via the on_packet callback or the timer poll. rx_log rows always
-- carry rssi/snr/hops; the on_packet callback is used only to poll sooner.
--
-- Large meshes: the picker keeps the first MAXK contacts, plus up to MAXTOP
-- heard directly; both are bounded by the app's memory, and contacts past
-- them are not shown. Filter reads all the contacts again and keeps those
-- whose name contains the text typed (any case), so any contact can be
-- reached; Sort steps through the orders, by name among them. The list shows
-- one screenful at a time.
--
-- Input: on the picker, everything that can be picked is one of the
-- firmware's own cursor stops (buttons and list rows), so every board drives
-- it the way it drives the rest of the interface. On a board with a touch
-- screen the picker also takes swipes: up or down turns the page (the
-- trackball and the arrow keys do the same there). A board without touch gets
-- no on_input on the picker, because the firmware would then hand its keys to
-- the app and they could no longer reach the buttons. The meter screen has no
-- buttons and takes its keys and taps itself on every board.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local store = wada.store
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN  = C.warn or 0xE8A33D
local PANEL = C.panel or 0x15181B
local app = {}

local RSSI_MIN, RSSI_MAX = -130, -30     -- bar/trace range, dBm
local STALE_MS = 30000                   -- no packet for this long -> grey out
local HIST_MAX = 120                     -- trace points kept
local CHIME_GAP_MS = 400                 -- shortest time between two chimes
local SND_NAME = { [0] = "off", [1] = "new peak", [2] = "each packet" }

local CANVAS_MAX = 480                   -- largest canvas side the host allows (a limit, not a coordinate)

-- Layout: nothing is placed at a fixed pixel. Everything derives from the screen
-- size handed to on_open and from the font metrics the host reports:
--   M  margin   = a fiftieth of the shorter screen side
--   G  gap      = a quarter of a 12-px line
--   R  radius   = panel corner, twice the gap
local W, H, LH12, LH14, LH16
local M, G, R
local STROKE = 1                         -- line width on the canvases, set with the layout
local has_clear, has_panel
local mode = "pick"

-- picker
local PAGE = 100                         -- contacts read per step
-- Contacts kept for the list: one string of about 110 bytes each (the name
-- twice, the key, the age), so some 55 KB; with the ones heard directly, the
-- list in the order on show and the keys of a sort, about 110 KB at most.
local MAXK = 500
local MAXTOP = 150                       -- contacts heard directly, kept besides those
local FILTER_MAX = 24                    -- bytes of filter text
local TOUCH_MS = 600                     -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250                 -- one swipe can be reported twice: act on it once
local SORTS = { "signal", "name", "recent" }
local SORT_NAME = { tr("by signal"), tr("by name"), tr("by age") }
local list, sum_l, sum_w
local PX0, PCW                           -- the picker's content column, capped on wide screens
local rows_n = 1                         -- list rows shown per page
-- A contact is kept as one string, "lower\1key\1name\1age": top holds the
-- ones heard directly, recs the rest.
local top, recs = {}, {}
local by_key, by_src = {}, {}            -- newest rx_log row per sender key / per first key byte
local c_off, loading = 0, false
local total = 0                          -- contacts with a key and a name among those read
local load_gen = 0                       -- a newer load makes an older one's pending step stop
local filter = ""                        -- lower-case text a name must contain; "" shows every contact
local view, view_n = {}, 0               -- the contacts kept, in the order on show
local sort_i = 1
local page = 0
local touch = true                       -- the board has a touch screen
local touching, touch_ms, swipe_ms = false, nil, nil
local armed = false                      -- a touch began on the meter screen
local closed = false
local build_meter, on_input
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local PBH = 0                            -- the picker's button height: how far a touch may drift
local rowl, shown = nil, {}              -- the picker's row labels, and the contact on each

-- A row was pressed. From keys (a board without touch) it opens at once. From
-- a finger it opens on a double tap: two taps at about the same place within
-- DOUBLE_MS. One tap does nothing, and a touch that came with a swipe is not a
-- tap: without that, every swipe that starts on a row would open it.
local function row_press(kind, open)
  if kind == "long" then return end
  if not touch then open(); return end
  local now = sys.millis()
  if swiped_ms and down_ms and swiped_ms >= down_ms then tap_ms = nil; return end
  local x, y = down_x, down_y
  local known = type(x) == "number" and type(y) == "number"
      and type(tap_x) == "number" and type(tap_y) == "number"
  if tap_ms and now - tap_ms <= DOUBLE_MS and not (swiped_ms and swiped_ms >= tap_ms)
      and (not known or (math.abs(x - tap_x) <= 2 * LH12 and math.abs(y - tap_y) <= LH12)) then
    tap_ms = nil
    open()
  else
    tap_ms, tap_x, tap_y = now, x, y
  end
end

-- on_input is always set on the meter screen, and on the picker only where
-- there is a touch screen (see the top of the file).
local function set_input()
  app.on_input = (mode == "meter" or touch) and on_input or nil
end

-- target + feed
local target                             -- { name, pubkey }
local direct_only = false
local hist = {}                          -- recent rssi readings
local peak                               -- best (highest) rssi seen
local cur, cur_snr, cur_hops, cur_exact  -- newest accepted reading
local npkt = 0
local snd = 0                            -- 0 no sound, 1 on a new peak, 2 on each packet
local chime_ms                           -- millis() of the last chime
local seeding = false                    -- taking a packet from before the meter opened
local last_heard                         -- millis() of newest accepted reading
local last_arrival = -1                  -- millis()-ago_ms of last ingested packet

-- meter widgets
local m_name, m_rssi, m_unit, m_snr, m_status, m_hint
local bar_cv, spark_cv, BAR_W, BAR_H, SPK_W, SPK_H
local m_hint2                            -- second hint line, when there is a sound choice
local back_hit, reset_hit, dir_hit, snd_hit   -- tap rectangles { x, y, w, h }

local function tw(s, sz) return (ui.text_w and ui.text_w(s, sz)) or (#s * sz // 2) end

local function grade(rssi)
  if rssi >= -85 then return C.good end
  if rssi >= -105 then return WARN end
  return C.bad
end

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  return (s // 3600) .. "h"
end

local function panel(x, y, w, h, col)
  if has_panel then return ui.panel(x, y, w, h, col or PANEL, R) end
end

-- ---- feed ------------------------------------------------------------------

-- Is this rx_log row from the target? Adverts carry the full pubkey (exact);
-- other frames carry only the first byte as `src` (likely — two contacts can
-- share a byte, which is why the reading is labelled rather than trusted).
local function match(r)
  if not target then return false end
  if r.pubkey and r.pubkey == target.pubkey then return true, true end
  if r.src and target.pubkey:sub(1, 2) == r.src then return true, false end
  return false
end

-- The firmware's chime. False when nothing sounded: no sounder, or sound off.
local function chime()
  if not sys.beep then return false end
  local now = sys.millis()
  if chime_ms and now - chime_ms < CHIME_GAP_MS then return true end
  chime_ms = now
  local ok, made = pcall(sys.beep)
  return ok and made and true or false
end

local function ingest(r, exact)
  cur, cur_snr, cur_hops, cur_exact = r.rssi, r.snr, r.hops or 0, exact
  -- a packet from before the meter opened is a reading, but not a cue
  if not seeding and (snd == 2 or (snd == 1 and peak and r.rssi > peak)) then chime() end
  if not peak or r.rssi > peak then peak = r.rssi end
  hist[#hist + 1] = r.rssi
  if #hist > HIST_MAX then table.remove(hist, 1) end
  npkt = npkt + 1
  last_heard = sys.millis()
end

-- Only the newest matching row can be new; anything older was already counted.
-- A packet is new when its arrival time is later than the last one we took.
local function poll()
  if mode ~= "meter" then return end
  local log = mesh.rx_log()
  if type(log) ~= "table" then return end
  for i = 1, #log do
    local r = log[i]
    local ok, exact = match(r)
    if ok then
      local arr = sys.millis() - (r.ago_ms or 0)
      if arr > last_arrival then
        last_arrival = arr
        if not (direct_only and (r.hops or 0) > 0) then ingest(r, exact) end
      end
      return
    end
  end
end

-- ---- drawing ---------------------------------------------------------------

local function xfor(rssi)
  if rssi < RSSI_MIN then rssi = RSSI_MIN elseif rssi > RSSI_MAX then rssi = RSSI_MAX end
  return (rssi - RSSI_MIN) * (BAR_W - 1) // (RSSI_MAX - RSSI_MIN)
end

local function draw_bar()
  if not bar_cv then return end
  bar_cv:fill(PANEL)
  local stale = last_heard and (sys.millis() - last_heard > STALE_MS)
  if cur then
    local fillx = xfor(cur)
    local col = stale and C.sub or grade(cur)
    bar_cv:rect(0, 0, fillx + 1, BAR_H, col)
  end
  if peak then                           -- peak-hold marker
    local px = xfor(peak)
    bar_cv:line(px, 0, px, BAR_H - 1, C.text, 2 * STROKE)
  end
end

local function draw_spark()
  if not spark_cv then return end
  spark_cv:fill(PANEL)
  local mid = SPK_H // 2
  spark_cv:line(0, mid, SPK_W - 1, mid, C.sub)   -- baseline
  local n = #hist
  if n < 2 then return end
  local function yfor(v)
    if v < RSSI_MIN then v = RSSI_MIN elseif v > RSSI_MAX then v = RSSI_MAX end
    return (SPK_H - 1) - (v - RSSI_MIN) * (SPK_H - 1) // (RSSI_MAX - RSSI_MIN)
  end
  local px, py
  local first = math.max(1, n - SPK_W + 1)       -- at most one point per column
  for i = first, n do
    local x = (i - first) * (SPK_W - 1) // math.max(1, (n - first))
    local y = yfor(hist[i])
    if px then spark_cv:line(px, py, x, y, C.accent, STROKE) end
    px, py = x, y
  end
end

local function redraw()
  if mode ~= "meter" then return end
  local stale = last_heard and (sys.millis() - last_heard > STALE_MS)
  if cur then
    m_rssi:set(tostring(cur)); m_rssi:color(stale and C.sub or grade(cur))
    m_unit:set("dBm")
    m_snr:set(string.format("SNR %.1f dB", cur_snr or 0))
    local hop = (cur_hops or 0) == 0 and "direct" or ((cur_hops) .. (cur_hops == 1 and " hop" or " hops"))
    local kind = cur_exact and "exact" or "likely"
    local ago = last_heard and fmt_ago(sys.millis() - last_heard) or "--"
    m_status:set(string.format("%s | %s | %d pkt | %s ago%s",
      hop, kind, npkt, ago, stale and "  (stale)" or ""))
    m_status:color(stale and WARN or C.sub)
  else
    m_rssi:set("--"); m_rssi:color(C.sub); m_unit:set("")
    m_snr:set("")
    m_status:set(string.format("listening for %s ...", target.name))
    m_status:color(C.sub)
  end
  local pk = peak and ("peak " .. peak .. " dBm") or "peak --"
  if m_hint2 then
    m_hint:set(string.format("%s   [R] reset", pk))
    m_hint2:set(string.format("[D] direct: %s   [S] sound: %s", direct_only and "on" or "off", SND_NAME[snd]))
  else
    m_hint:set(string.format("%s   [R] reset   [D] direct: %s", pk, direct_only and "on" or "off"))
  end
  draw_bar()
  draw_spark()
end

-- ---- screens ---------------------------------------------------------------

build_meter = function()
  mode = "meter"
  armed = false
  set_input()
  if has_clear then ui.clear() end
  hist, peak, cur, cur_snr, cur_hops, cur_exact = {}, nil, nil, nil, nil, nil
  npkt, last_heard, last_arrival = 0, nil, -1

  -- One content column inside the margins, never wider than the host's largest
  -- canvas, centred when the screen is wider than that (Tanmatsu).
  local CW = math.min(W - 2 * M, CANVAS_MAX)
  local X0 = (W - CW) // 2
  local I = math.max(1, G // 2)          -- panel edge to the canvas inside it
  local P = 2 * G                        -- panel edge to the text inside it
  STROKE = I

  -- header: back on the left, the target's name on the right
  local y = M
  ui.label("< back", X0, y, 12, C.accent)
  back_hit = { x = 0, y = 0, w = X0 + tw("< back", 12) + 2 * P, h = y + LH14 + G }
  m_name = ui.label(target.name, X0, y, 14, C.text, true)
  m_name:width(CW, "right")
  y = y + LH14 + G

  -- the big reading
  local big_h = P + LH16 + LH12 + P
  panel(X0, y, CW, big_h)
  m_rssi = ui.label("--", X0 + P, y + P, 16, C.sub, true)
  m_unit = ui.label("", X0 + P + tw("-120", 16) + G, y + P + (LH16 - LH12), 12, C.sub)
  m_snr = ui.label("", X0 + P, y + P + LH16, 12, C.sub); m_snr:width(CW - 2 * P)
  y = y + big_h + G

  -- the bar, one 16-px line tall, with its scale under it
  BAR_W, BAR_H = CW - 2 * I, LH16
  panel(X0, y, CW, BAR_H + 2 * I)
  bar_cv = ui.canvas(BAR_W, BAR_H); bar_cv:pos(X0 + I, y + I)
  y = y + BAR_H + 2 * I
  ui.label(tostring(RSSI_MIN), X0, y, 12, C.sub)
  local hi = ui.label(tostring(RSSI_MAX), X0, y, 12, C.sub)
  hi:width(CW, "right")
  y = y + LH12 + G

  -- the text lines pinned to the bottom margin: the status, then one line of
  -- hints, or two where there is a sound choice to show
  local has_snd = sys.beep ~= nil
  local hint2_y  = H - M - LH12
  local hint_y   = has_snd and (hint2_y - G - LH12) or hint2_y
  local status_y = hint_y - G - LH12

  -- the trace takes whatever is left between; on a screen too short for at
  -- least a line's height of it, it is left out rather than drawn over text
  SPK_W, SPK_H = CW - 2 * I, math.min(CANVAS_MAX, status_y - G - y - 2 * I)
  if SPK_H >= LH12 then
    panel(X0, y, CW, SPK_H + 2 * I)
    spark_cv = ui.canvas(SPK_W, SPK_H); spark_cv:pos(X0 + I, y + I)
  else
    spark_cv = nil
  end

  m_status = ui.label("", X0, status_y, 12, C.sub); m_status:width(CW)
  m_hint = ui.label("", X0, hint_y, 12, C.sub); m_hint:width(CW)
  m_hint2 = nil
  -- tap zones for the no-keyboard boards, from the hint lines to the bottom
  -- edge: the left half resets the peak, the right half toggles direct-only.
  -- With a sound choice they are thirds: reset, direct-only, sound.
  local zy = status_y + LH12
  if has_snd then
    m_hint2 = ui.label("", X0, hint2_y, 12, C.sub); m_hint2:width(CW)
    local third = W // 3
    reset_hit = { x = 0,         y = zy, w = third,         h = H - zy }
    dir_hit   = { x = third,     y = zy, w = third,         h = H - zy }
    snd_hit   = { x = 2 * third, y = zy, w = W - 2 * third, h = H - zy }
  else
    reset_hit = { x = 0,      y = zy, w = W // 2,     h = H - zy }
    dir_hit   = { x = W // 2, y = zy, w = W - W // 2, h = H - zy }
    snd_hit   = nil
  end

  seeding = true
  poll()                                 -- seed from whatever is already in the ring
  seeding = false
  redraw()
end

-- Shorten s to fit w pixels, cutting on a UTF-8 character boundary.
local function fit(s, w, size)
  if tw(s, size) <= w then return s end
  local n = #s
  while n > 1 do
    n = n - 1
    while n > 1 and ((s:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
    local t = s:sub(1, n) .. ".."
    if tw(t, size) <= w then return t end
  end
  return s:sub(1, 1)
end

-- ---- picker ----------------------------------------------------------------
--
-- The contacts are read a page of PAGE at a time on a short timer so no single
-- callback does much work. A contact carries no signal reading of its own
-- (mesh.contacts() has no rssi), so the figures come from the packets still in
-- mesh.rx_log(): an advert names its sender by key (exact), any other frame
-- only by the first key byte (likely).
--
-- Orders: "signal" puts the contacts heard directly first, strongest first,
-- then the others by name, A to Z; "name" is all of them A to Z; "recent" the
-- most recently heard first. Every sort is of plain strings by table.sort with
-- no comparison function, which compares in C: a Lua comparison over hundreds
-- of contacts would not fit a callback's instruction budget. The list widget
-- holds one page of rows, because one widget row per contact would not fit a
-- small board's memory.

local function sig_for(pk)
  local ek, es = by_key[pk], by_src[pk:sub(1, 2)]
  if es and (not ek or (es.ago_ms or 0) < (ek.ago_ms or 0)) then return es, false end
  return ek, true
end

local function choose(name, pk)
  target = { name = name, pubkey = pk }
  direct_only = store.get("direct", "0") == "1"
  store.set("target", pk)
  store.set("tname", name)
  build_meter()
end

-- The i-th contact in the order on show: name, key, newest packet (or nil),
-- exact match.
local function item(i)
  local rec = view[i]
  local a = rec:find("\1", 1, true)
  local b = rec:find("\1", a + 1, true)
  local pk = rec:sub(a + 1, b - 1)
  local r, exact = sig_for(pk)
  return rec:sub(b + 1, -12), pk, r, exact
end

local function row_label(name, r, exact)
  if not r then return name end
  -- RSSI and SNR of the newest packet from this contact; the name gives way so
  -- the figures are never the part the list cuts off
  local fig = string.format("%d dBm  %.1f dB", r.rssi, r.snr)
  if (r.hops or 0) > 0 then fig = fig .. "  " .. tr("relayed") end
  if not exact then fig = fig .. "  ?" end
  local room = PCW - tw(fig, 12) - 2 * LH12 - 2 * G
  return fit(name, math.max(room, LH12), 12) .. "   " .. fig
end

-- Put the contacts kept in the order of the current sort. top and recs are
-- each sorted already (strongest first; A to Z).
local function make_view()
  local m = SORTS[sort_i]
  local n = 0
  view = {}
  for i = 1, #top do n = n + 1; view[n] = top[i] end
  for i = 1, #recs do n = n + 1; view[n] = recs[i] end
  view_n = n
  if m == "name" then
    table.sort(view)                     -- the string starts with the lower-case name
  elseif m == "recent" then
    local keys = {}                      -- the age, then the place in view
    for i = 1, n do keys[i] = view[i]:sub(-10) .. string.format("%05d", i) end
    table.sort(keys)
    local out = {}
    for i = 1, n do out[i] = view[tonumber(keys[i]:sub(-5))] end
    view = out
  end
end

local function show_page()
  if closed or mode ~= "pick" or loading or not (list or rowl) then return end
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, total)
  elseif view_n < total then s = string.format(tr("%d of %d contacts"), view_n, total)
  else s = string.format(tr("%d contacts"), total) end
  s = s .. ", " .. SORT_NAME[sort_i]
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local none
  if view_n == 0 then
    if filter ~= "" and total > 0 then none = tr("No contact matches the filter.")
    else none = tr("No contacts with a key yet. Wait for an advert.") end
  end
  if rowl then
    -- rows of labels: a touch on one is timed, so a swipe does not open it
    for i = 1, rows_n do
      local k = page * rows_n + i
      if k <= view_n then
        local name, pk, r, exact = item(k)
        shown[i] = { name, pk }
        rowl[i]:set(fit(row_label(name, r, exact), PCW - 4 * G, 12))
      else
        shown[i] = nil
        rowl[i]:set(i == 1 and none and fit(none, PCW - 4 * G, 12) or "")
      end
    end
    return
  end
  if not list then return end
  list:clear()
  for i = page * rows_n + 1, math.min(view_n, (page + 1) * rows_n) do
    local name, pk, r, exact = item(i)
    list:add(row_label(name, r, exact), function() choose(name, pk) end)
  end
  if none then list:add(none) end
end

local function turn(d)
  if loading then return end
  page = page + d
  show_page()
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  page = 0
  if loading then return end
  make_view()
  show_page()
end

local function load_done()
  table.sort(recs)                       -- plain string order, compared in C
  table.sort(top)
  for i = 1, #top do top[i] = top[i]:sub(6) end   -- without the signal it was sorted by
  loading = false
  make_view()
  if not has_clear then
    -- Old firmware cannot swap screens: meter the first contact outright.
    if view_n > 0 then
      local name, pk = item(1)
      choose(name, pk)
    else
      sys.toast(tr("no contacts to meter yet"))
    end
    return
  end
  page = 0
  show_page()
end

-- With a filter set, only the contacts whose name contains its text are kept,
-- out of all the contacts, so the filter reaches every one of them.
local function load_step(gen)
  if closed or gen ~= load_gen or mode ~= "pick" then return end
  local ok, raw = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(raw) == "table") and #raw or 0
  for i = 1, got do
    local c = raw[i]
    local pk, name = c.pubkey, c.name
    if pk and pk ~= "" and name then
      total = total + 1
      local lower = name:lower()
      if filter == "" or lower:find(filter, 1, true) then
        local r = sig_for(pk)
        local direct = r and (r.hops or 0) == 0 and #top < MAXTOP
        if direct or #recs < MAXK then
          local ago = c.ago_s or 2147483647
          if ago < 0 then ago = 0 end
          local rec = string.format("%s\1%s\1%s\1%010d", lower, pk, name, ago)
          if direct then
            -- a stronger signal gives a smaller number, so it sorts first
            local v = 1000 - (r.rssi or -999)
            if v < 0 then v = 0 elseif v > 9999 then v = 9999 end
            top[#top + 1] = string.format("%04d\1", v) .. rec
          else
            recs[#recs + 1] = rec
          end
        end                              -- else out of room: the rest are left out
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then
    if sum_l then sum_l:set(fit(string.format(tr("Reading contacts... %d"), c_off), sum_w, 12)) end
    timer.after(80, function() load_step(gen) end)
  else
    load_done()
  end
end

local function load_contacts()
  top, recs, by_key, by_src = {}, {}, {}, {}
  c_off, loading, total = 0, true, 0
  view, view_n, page = {}, 0, 0
  if list then list:clear() end
  if sum_l then sum_l:set(fit(tr("Reading contacts..."), sum_w, 12)) end
  local log = mesh.rx_log()
  if type(log) == "table" then
    for i = 1, #log do                   -- newest first: the first match is the latest
      local r = log[i]
      if r.pubkey and not by_key[r.pubkey] then by_key[r.pubkey] = r end
      if r.src and not by_src[r.src] then by_src[r.src] = r end
    end
  end
  load_gen = load_gen + 1
  load_step(load_gen)
end

-- The Filter button: a text prompt. An empty text shows every contact again.
-- The contacts are read again, so the filter finds a contact anywhere among
-- them.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    s = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    if s == filter then return end
    filter = s
    if mode == "pick" then load_contacts() end
  end, FILTER_MAX)
end

local function build_picker()
  mode = "pick"
  set_input()
  if has_clear then ui.clear() end
  local PAD = 2 * G
  local BH = LH12 + 2 * PAD                        -- button height
  PCW = math.min(W - 2 * M, tw("0", 12) * 60)      -- cap the column on wide screens
  PX0 = (W - PCW) // 2
  local y = M

  -- top line: the summary, then Filter, Sort and the two page buttons. Where
  -- the summary would not fit beside them, it goes on a line of its own under.
  local names = { tr("Sort"), "<", ">" }
  local acts = { next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
  end
  local bws, btotal = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, tw(t, 16) + 2 * PAD)     -- at least square, for a finger
    btotal = btotal + bws[i] + G
  end
  local beside = PCW - btotal - 2 * PAD >= tw("0", 12) * 14
  local bx = beside and (PX0 + PCW - btotal + G) or PX0
  for i, t in ipairs(names) do
    local bw = math.min(bws[i], PX0 + PCW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  if beside then
    sum_w = PCW - btotal - 2 * PAD
    sum_l = ui.label("", PX0 + PAD, y + (BH - LH12) // 2, 12, C.text)
    y = y + BH + G
  else
    y = y + BH + G
    sum_w = PCW - 2 * PAD
    sum_l = ui.label("", PX0 + PAD, y, 12, C.text)
    y = y + LH12 + G
  end

  -- The rows take the rest of the page: one label each, pickable, on a panel.
  -- A label reports when a touch on it began, which the firmware's list does
  -- not, so a touch can be timed (see row_press).
  PBH = BH
  list, rowl, shown = nil, nil, {}
  local row_h = LH12 + 2 * G
  local n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  local first = ui.label("", PX0 + PAD, y + 2 * G, 12, C.text)
  if first.on_press then
    if has_panel then ui.panel(PX0, y, PCW, n * row_h + 2 * G, C.panel, G) end
    rowl = {}
    for i = 1, n do
      -- the first label was made before the panel and would lie under it
      local l = ui.label("", PX0 + PAD, y + G + (i - 1) * row_h + G, 12, C.text)
      l:width(PCW - 2 * PAD)
      l:on_press(function(kind)
        row_press(kind, function()
          local e = shown[i]
          if e then choose(e[1], e[2]) end
        end)
      end)
      rowl[i] = l
    end
    rows_n = n
  else
    -- older firmware has no pickable labels: its list, where a tap picks. It
    -- shows as many rows as fit, so that it does not scroll under a swipe that
    -- also turns the page (the firmware draws a row about two text lines tall).
    local lh = math.max(H - y - M, 2 * LH12)
    rows_n = math.max(1, math.min(16, lh // (2 * LH12 + G)))
    list = ui.list(PX0, y, PCW, lh)
  end
  load_contacts()
end

-- ---- lifecycle -------------------------------------------------------------

function app.on_open(w, h)
  W, H = w, h
  LH12, LH14, LH16 = ui.text_h(12), ui.text_h(14), ui.text_h(16)
  M = math.max(1, math.min(W, H) // 50)
  G = math.max(1, LH12 // 4)
  R = 2 * G
  has_clear = ui.clear ~= nil
  has_panel = ui.panel ~= nil
  direct_only = store.get("direct", "0") == "1"
  snd = sys.beep and tonumber(store.get("sound", "0")) or 0
  if snd ~= 1 and snd ~= 2 then snd = 0 end
  -- firmware too old to say what the board has gets on_input throughout, as before
  local caps = sys.caps and sys.caps()
  touch = (not caps) or (caps.touch and true or false)

  -- Resume the last target. Its name and key were saved when it was picked, so
  -- there is no need to look it up among the contacts first.
  local saved = store.get("target", "")
  if saved ~= "" then
    target = { name = store.get("tname", "?"), pubkey = saved }
    build_meter()
  elseif has_clear then
    build_picker()
  else
    sum_l, list = nil, nil
    load_contacts()                      -- old firmware: meters the first contact when read
  end
  timer.every(500)
end

function app.on_tick(dt)
  poll()
  redraw()
end

-- The callback fires per frame; use it only to poll sooner than the timer.
function app.on_packet(p)
  poll()
end

-- Step the sound choice: off, new peak, each packet. Turning it on chimes
-- once, so the choice is heard; where nothing sounds, it says why and stays off.
local function next_sound()
  if not sys.beep then return end
  snd = (snd + 1) % 3
  if snd == 1 then
    chime_ms = nil
    if not chime() then
      snd = 0
      sys.toast("No sound: this device is muted or has no sounder")
    end
  end
  store.set("sound", tostring(snd))
  redraw()
end

local function hit(rect, ev)
  return rect and ev.x >= rect.x and ev.x < rect.x + rect.w
     and ev.y >= rect.y and ev.y < rect.y + rect.h
end

-- ---- input -------------------------------------------------------------------
-- On the meter screen: keys and taps, on every board. On the picker, on touch
-- boards only: up and down turn the page. The firmware reports a finger's
-- swipe, the trackball and the arrow keys alike, but they mean opposite
-- things: a finger drags the content (swipe up for what is below), the ball
-- and the keys point at where to go (down for what is below). A swipe during
-- or just after a touch on the page is taken to be the finger's.
local swiped = false
on_input = function(ev)
  if closed or type(ev) ~= "table" then return end
  local t = ev.type

  if mode == "meter" then
    -- a tap counts only if it began on this screen: the release of the tap
    -- that picked the contact must not land on a tap zone here
    if t == "down" then swiped, armed = false, true; return end
    if t == "swipe" then swiped = true; return end
    if t == "key" then
      if ev.key == "backspace" or ev.key == "left" then
        if has_clear then build_picker() end
      elseif ev.key == "r" then
        peak = cur; redraw()
      elseif ev.key == "d" then
        direct_only = not direct_only; store.set("direct", direct_only and "1" or "0"); redraw()
      elseif ev.key == "s" then
        next_sound()
      end
    elseif t == "up" and armed and not swiped then
      if hit(back_hit, ev) then
        if has_clear then build_picker() end
      elseif hit(reset_hit, ev) then
        peak = cur; redraw()
      elseif hit(dir_hit, ev) then
        direct_only = not direct_only; store.set("direct", direct_only and "1" or "0"); redraw()
      elseif hit(snd_hit, ev) then
        next_sound()
      end
    end
    return
  end

  -- picker: the list and the buttons handle their own taps; swipes turn the page
  local now = sys.millis()
  if t == "down" or t == "up" then
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then
      down_ms, down_x, down_y, moved = now, ev.x, ev.y, false
    elseif type(down_x) == "number" and type(ev.x) == "number"
        and (math.abs(ev.x - down_x) > PBH or math.abs(ev.y - down_y) > PBH) then
      moved = true
    end
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    swiped_ms = now
    finger = touching or (touch_ms ~= nil and now - touch_ms < TOUCH_MS)
  elseif t == "key" then
    dir = ev.key
  end
  local d
  if dir == "up" then d = -1 elseif dir == "down" then d = 1 else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  if mode == "pick" then turn(d) end
end

function app.on_close() closed = true end

return app
