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
-- Feed: packets are read from wada.mesh.rx_log(), de-duplicated by arrival time
-- (millis() - ago_ms), so the same packet is never counted twice whether it
-- arrives via the on_packet callback or the timer poll. rx_log rows always
-- carry rssi/snr/hops; the on_packet callback is used only to poll sooner.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local store = wada.store
local C = ui.colors
local WARN  = C.warn or 0xE8A33D
local PANEL = C.panel or 0x15181B
local app = {}

local RSSI_MIN, RSSI_MAX = -130, -30     -- bar/trace range, dBm
local STALE_MS = 30000                   -- no packet for this long -> grey out
local HIST_MAX = 120                     -- trace points kept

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
local PER = 40                           -- rows shown per list page
local KEEP_BYTES = 150000                -- cap on the names kept, well inside the app's memory
local list, pick_hdr, pick_sub
local top, recs = {}, {}                 -- heard directly (tables); the rest ("lower\1key\1name" strings)
local by_key, by_src = {}, {}            -- newest rx_log row per sender key / per first key byte
local kept_bytes, c_off, truncated, loading = 0, 0, false, false
local load_gen = 0                       -- a newer load makes an older one's pending step stop
local page = 1
local closed = false
local build_meter

-- target + feed
local target                             -- { name, pubkey }
local direct_only = false
local hist = {}                          -- recent rssi readings
local peak                               -- best (highest) rssi seen
local cur, cur_snr, cur_hops, cur_exact  -- newest accepted reading
local npkt = 0
local last_heard                         -- millis() of newest accepted reading
local last_arrival = -1                  -- millis()-ago_ms of last ingested packet

-- meter widgets
local m_name, m_rssi, m_unit, m_snr, m_status, m_hint
local bar_cv, spark_cv, BAR_W, BAR_H, SPK_W, SPK_H
local back_hit, reset_hit, dir_hit       -- tap rectangles { x, y, w, h }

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

local function ingest(r, exact)
  cur, cur_snr, cur_hops, cur_exact = r.rssi, r.snr, r.hops or 0, exact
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
  m_hint:set(string.format("%s   [R] reset   [D] direct: %s", pk, direct_only and "on" or "off"))
  draw_bar()
  draw_spark()
end

-- ---- screens ---------------------------------------------------------------

build_meter = function()
  mode = "meter"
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

  -- two text lines pinned to the bottom margin
  local hint_y   = H - M - LH12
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
  -- tap zones for the no-keyboard boards, from the hint line to the bottom
  -- edge: the left half resets the peak, the right half toggles direct-only
  local zy = status_y + LH12
  reset_hit = { x = 0,      y = zy, w = W // 2,     h = H - zy }
  dir_hit   = { x = W // 2, y = zy, w = W - W // 2, h = H - zy }

  poll()                                 -- seed from whatever is already in the ring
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
-- Every contact is read, a page of PAGE at a time on a short timer so no single
-- callback does much work. A contact carries no signal reading of its own
-- (mesh.contacts() has no rssi), so the figures come from the packets still in
-- mesh.rx_log(): an advert names its sender by key (exact), any other frame
-- only by the first key byte (likely).
--
-- Order: contacts heard directly, strongest first; then all the others by name,
-- A to Z. The names are kept as plain strings and sorted by table.sort with no
-- comparison function, which compares in C: a Lua comparison over a couple of
-- thousand contacts would not fit a callback's instruction budget. The list
-- widget shows PER rows at a time, with rows to turn the page, because one
-- widget row per contact would not fit a small board's memory.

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

-- The i-th contact in list order: name, key, newest packet (or nil), exact match.
local function item(i)
  if i <= #top then
    local t = top[i]
    return t.name, t.pubkey, t.sig, t.exact
  end
  local rec = recs[i - #top]
  local a = rec:find("\1", 1, true)
  local b = rec:find("\1", a + 1, true)
  local pk = rec:sub(a + 1, b - 1)
  local r, exact = sig_for(pk)
  return rec:sub(b + 1), pk, r, exact
end

local function row_label(name, r, exact)
  if not r then return name end
  -- RSSI and SNR of the newest packet from this contact; the name gives way so
  -- the figures are never the part the list cuts off
  local fig = string.format("%d dBm  %.1f dB", r.rssi, r.snr)
  if (r.hops or 0) > 0 then fig = fig .. "  relayed" end
  if not exact then fig = fig .. "  ?" end
  local room = W - 2 * M - tw(fig, 12) - 2 * LH12 - 2 * G
  return fit(name, math.max(room, LH12), 12) .. "   " .. fig
end

local show_page
local function turn(d)
  page = page + d
  timer.after(40, show_page)             -- after the tapped row's own event is over
end

show_page = function()
  if closed or mode ~= "pick" or loading or not list then return end
  list:clear()
  local total = #top + #recs
  local pages = math.max(1, (total + PER - 1) // PER)
  if page > pages then page = pages end
  if page < 1 then page = 1 end
  local note = string.format("%d contacts%s, heard directly first, then A to Z", total, truncated and "+" or "")
  if pages > 1 then note = string.format("page %d/%d, %s", page, pages, note) end
  pick_sub:set(fit(note, W - 2 * M, 12))
  if page > 1 then list:add("< previous page", function() turn(-1) end) end
  for i = (page - 1) * PER + 1, math.min(total, page * PER) do
    local name, pk, r, exact = item(i)
    list:add(row_label(name, r, exact), function() choose(name, pk) end)
  end
  if page < pages then list:add("next page >", function() turn(1) end) end
  if total == 0 then list:add("no contacts with a key yet - wait for an advert") end
end

local function load_done()
  table.sort(recs)                       -- plain string order, compared in C
  table.sort(top, function(a, b)
    if a.sig.rssi ~= b.sig.rssi then return a.sig.rssi > b.sig.rssi end
    return a.name < b.name
  end)
  loading = false
  if not has_clear then
    -- Old firmware cannot swap screens: meter the first contact outright.
    if #top + #recs > 0 then
      local name, pk = item(1)
      choose(name, pk)
    else
      sys.toast("no contacts to meter yet")
    end
    return
  end
  if pick_hdr then pick_hdr:set("Pick a contact to meter") end
  page = 1
  show_page()
end

local function load_step(gen)
  if closed or gen ~= load_gen or mode ~= "pick" then return end
  local ok, raw = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(raw) == "table") and #raw or 0
  for i = 1, got do
    local c = raw[i]
    local pk, name = c.pubkey, c.name
    if pk and pk ~= "" and name then
      local r, exact = sig_for(pk)
      if r and (r.hops or 0) == 0 then
        top[#top + 1] = { name = name, pubkey = pk, sig = r, exact = exact }
      elseif kept_bytes < KEEP_BYTES then
        local rec = name:lower() .. "\1" .. pk .. "\1" .. name
        recs[#recs + 1] = rec
        kept_bytes = kept_bytes + #rec + 40
      else
        truncated = true                 -- out of room: the rest are left out
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then
    if pick_hdr then pick_hdr:set(string.format("Reading contacts... %d", c_off)) end
    timer.after(80, function() load_step(gen) end)
  else
    load_done()
  end
end

local function load_contacts()
  top, recs, by_key, by_src = {}, {}, {}, {}
  kept_bytes, c_off, truncated, loading = 0, 0, false, true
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

local function build_picker()
  mode = "pick"
  if has_clear then ui.clear() end
  local y = M
  pick_hdr = ui.label("Reading contacts...", M, y, 14, C.accent, true); pick_hdr:width(W - 2 * M)
  y = y + LH14 + G
  pick_sub = ui.label("", M, y, 12, C.sub)
  y = y + LH12 + G
  list = ui.list(M, y, W - 2 * M, H - y - M)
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

  -- Resume the last target. Its name and key were saved when it was picked, so
  -- there is no need to look it up among the contacts first.
  local saved = store.get("target", "")
  if saved ~= "" then
    target = { name = store.get("tname", "?"), pubkey = saved }
    build_meter()
  elseif has_clear then
    build_picker()
  else
    pick_hdr, pick_sub, list = nil, nil, nil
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

local function hit(rect, ev)
  return rect and ev.x >= rect.x and ev.x < rect.x + rect.w
     and ev.y >= rect.y and ev.y < rect.y + rect.h
end

local swiped = false
function app.on_input(ev)
  if ev.type == "down" then swiped = false; return end
  if ev.type == "swipe" then swiped = true; return end

  if mode == "meter" then
    if ev.type == "key" then
      if ev.key == "backspace" or ev.key == "left" then
        if has_clear then build_picker() end
      elseif ev.key == "r" then
        peak = cur; redraw()
      elseif ev.key == "d" then
        direct_only = not direct_only; store.set("direct", direct_only and "1" or "0"); redraw()
      end
    elseif ev.type == "up" and not swiped then
      if hit(back_hit, ev) then
        if has_clear then build_picker() end
      elseif hit(reset_hit, ev) then
        peak = cur; redraw()
      elseif hit(dir_hit, ev) then
        direct_only = not direct_only; store.set("direct", direct_only and "1" or "0"); redraw()
      end
    end
    return
  end

  -- picker: the list handles its own row taps/selection; nothing else to do.
end

function app.on_close() closed = true end

return app
