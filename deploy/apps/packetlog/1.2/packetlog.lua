-- Packet Log (Lua): the frames this radio receives, one row each.
--
-- RF Monitor shows totals and a chart; this is the per-frame view. Every frame
-- that arrives while the app is open becomes a row: its type, who it names (if
-- the frame carries that), SNR, RSSI, hops and age, newest first. A frame can be
-- picked for a card with its route, size, margin and the repeaters it came
-- through. The Filter button narrows the list to one kind of frame, and the
-- Find button to the frames whose row or path contains a text.
--
-- Receive-only: it never transmits and saves nothing. It shows radio metadata
-- only, never message content.
--
-- The firmware keeps a short log of its own, which fills the list at opening;
-- after that the app keeps the last MAXF frames itself.
--
-- Names come from the contacts, read 100 at a time after opening. An advert
-- carries its sender's key, so it shows that contact's name. An addressed frame
-- carries one byte of each key: a name is shown only when exactly one contact
-- (or this radio) has that byte, the byte itself otherwise. On the card, a
-- repeater in the path is named when exactly one repeater or room matches its
-- hash. Frames of other kinds carry nothing that says who sent them.
--
-- Find looks in what a row shows (the type and the names or key bytes), in the
-- hashes of the frame's path, and in the names of the repeaters those hashes
-- can stand for: typing part of a repeater's name keeps the frames that came
-- through it, or through another repeater with the same hash. The log is gone
-- through a few frames at a time, so a search never holds up the radio.
--
-- The card gives a frame's airtime. It is an estimate: Semtech's time-on-air
-- formula, the same one the firmware uses in its radio settings, with coding
-- rate 4/5 and an 8-symbol preamble, which apps are not told and MeshCore uses
-- by default.
--
-- Large meshes: hop names come from the first MAXR repeater and room contacts,
-- bounded by the app's memory; a hop past that shows as its hash. The card
-- lists a frame's path one repeater to a row and scrolls, since a path can be
-- dozens of hops long.
--
-- Input: everything that can be picked is one of the firmware's own cursor
-- stops (buttons, and row labels made pickable with on_press), so every board
-- drives it the way it drives the rest of the interface. On a board with a
-- touch screen the app also takes swipes: up or down turns the page of the log
-- (the trackball and the arrow keys do the same there), and a row opens on a
-- tap; a swipe which starts on a row does not
-- open it. A board without touch gets no on_input, because the firmware would
-- then hand its keys to the app and they could no longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local MAXF = 250                       -- frames kept
local PAGE = 100                       -- contacts read per step
local MAXK = 500                       -- advert keys remembered for naming
local MAXR = 500                       -- repeater and room contacts kept for hop names (about 55 KB)
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local RESCAN_MS = 60000                -- shortest gap between two passes over the contacts
local FIND_MAX = 24                    -- bytes of search text
local CHUNK = 40                       -- frames a search goes through per step
local CR, PREAMBLE = 5, 8              -- coding rate 4/5 and preamble symbols, assumed
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
-- MeshCore payload types
local TN = { [0]="REQ", [1]="RSP", [2]="TXT", [3]="ACK", [4]="ADV", [5]="GRP", [6]="DAT", [7]="ANO",
             [8]="PTH", [9]="TRC", [10]="MPT", [11]="CTL", [15]="RAW" }
local TLONG = { [0]=tr("Request"), [1]=tr("Response"), [2]=tr("Text message"), [3]=tr("Ack"),
                [4]=tr("Advert"), [5]=tr("Channel text"), [6]=tr("Channel data"),
                [7]=tr("Anonymous request"), [8]=tr("Path"), [9]=tr("Trace"), [10]=tr("Multipart"),
                [11]=tr("Control"), [15]=tr("Raw") }
local ROUTE = { [0]=tr("Flood, region code"), [1]=tr("Flood"), [2]=tr("Direct"), [3]=tr("Direct, region code") }
-- The Filter button steps through these; a type not named here is "Other".
local FILTERS = { tr("All"), "TXT", "GRP", "ADV", "ACK", "PTH", tr("Other") }
local CLASS = { [2]=2, [5]=3, [6]=3, [4]=4, [3]=5, [8]=6 }
local OTHER = 7

-- A frame is kept as a short array, which costs about half the memory of a
-- table with named fields.
local T, TY, RS, SN, HO, RL, WHO, PA = 1, 2, 3, 4, 5, 6, 7, 8
local HIT = 9                          -- the search (its number) this frame matched, or false

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode = "main"
local buf, top = {}, 0                 -- ring of frames; top counts every frame recorded
local hold                             -- the newest frame shown while a later page is open
local filter = 1
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}                       -- the frame drawn on each row
local page = 0
local col = {}
local sum_l, sum_w, empty_l
local limit                            -- SNR floor of the current spreading factor
local det, d_age
local build_main, build_detail
local closed = false
local who = {}                         -- key byte (2 hex) -> { n = contacts with it, first name }
local byfirst = {}                     -- first hash byte -> { pubkey, name, ... } of repeaters and rooms
local seen, advname, nseen = {}, {}, 0 -- advert keys heard; the names found for them
local c_off, first_pass = 0, true      -- the contacts pass under way
local scanning, unnamed, scan_end = false, false, 0
local r_kept = 0                       -- repeaters and rooms filed in byfirst
local touch_board = false              -- the app takes touches (on_input is set)
local touching, touch_ms, swipe_ms = false, nil, nil
local down_x, down_y                   -- where the touch in progress began
local is_tap = false                   -- a touch is in progress and no swipe came with it
local tap_ok = false                   -- the touch that just ended was a tap
local row_press
local find = ""                        -- lower-case text a frame must contain; "" keeps every frame
local find_gen, finding = 0, false     -- the number of the search, and whether it is still going
local near = {}                        -- first hash byte -> keys of the repeaters whose name has the text
local refind                           -- starts the search over; defined with the search
local tsym, sf_now, lowrate            -- symbol time (ms), spreading factor, low-data-rate flag

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  if s < 86400 then return (s // 3600) .. "h" end
  return (s // 86400) .. "d"
end

local function grade(m)
  if m >= 10 then return C.good end
  if m >= 5 then return WARN end
  return C.bad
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

local function type_name(ty) return TN[ty] or ("T" .. tostring(ty)) end

-- ---- airtime ---------------------------------------------------------------
-- Read the radio settings: the SNR floor, and what the airtime depends on.
local function read_radio()
  local st = mesh.stats()
  local sf, bw = st and st.sf, st and st.bw
  limit = sf and SF_LIMIT[sf]
  if not sf or not bw or bw <= 0 then tsym = nil; return end
  if bw > 2000 then bw = bw / 1000 end     -- given in Hz rather than kHz
  if sf < 5 then sf = 5 end
  sf_now = sf
  tsym = (1 << sf) / bw                    -- ms per symbol
  lowrate = tsym > 16 and 1 or 0           -- low-data-rate optimisation, as the radio applies it
end

-- Semtech's LoRa time on air for a frame of len bytes, in ms (explicit header,
-- CRC on). Nothing when the radio settings are not available.
local function airtime(len)
  if not tsym then return nil end
  local num = 8 * len - 4 * sf_now + 28 + 16
  local den = 4 * (sf_now - 2 * lowrate)
  local pe = 0
  if num > 0 and den > 0 then pe = ((num + den - 1) // den) * CR end
  return math.floor((PREAMBLE + 4.25 + 8 + pe) * tsym + 0.5)
end

-- ---- names -----------------------------------------------------------------
local function add_byte(pk, name)
  local b = pk:sub(1, 2)
  local l = who[b]
  if not l then l = { n = 0 }; who[b] = l end
  l.n = l.n + 1
  if l.n == 1 then l[1] = name end
end

-- One pass over the contacts, 100 per step. The first pass files every contact
-- by its first key byte, and the repeaters and rooms for hop names. Every pass
-- names the advert keys heard so far; a key first heard after a pass is named
-- by the next one.
local function scan()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.name then
      local pk = c.pubkey:lower()
      if seen[pk] then advname[pk] = c.name end
      if first_pass then
        add_byte(pk, c.name)
        if r_kept < MAXR and (c.type == REP or c.type == ROOM) then
          r_kept = r_kept + 1
          local b = pk:sub(1, 2)
          local l = byfirst[b]
          if not l then l = {}; byfirst[b] = l end
          l[#l + 1] = pk; l[#l + 1] = c.name
        end
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then timer.after(150, scan); return end
  scanning, first_pass, c_off = false, false, 0
  scan_end = sys.millis()
  if find ~= "" then refind() end   -- names were learned: search again
end

local function start_scan()
  if scanning or closed then return end
  scanning, unnamed, c_off = true, false, 0
  scan()
end

-- A key byte as a row shows it: the name when only one node has it. Not while
-- the contacts are still being read: a byte that looks like one node's so far
-- may turn out to be shared.
local function side(b)
  local l = who[b]
  if not first_pass and l and l.n == 1 then return l[1] end
  return b
end

-- The same byte for the card: the byte, then whose it is.
local function side_long(b)
  if first_pass then return b end
  local l = who[b]
  if not l then return b .. " " .. tr("(not a contact)") end
  if l.n == 1 then return b .. " " .. l[1] end
  return b .. " " .. string.format(tr("(%d contacts)"), l.n)
end

-- A hop: the repeater's name when exactly one repeater or room matches its
-- hash, the hash otherwise.
local function hop_text(h)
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
  if n == 1 then return name end
  if n > 1 then return h .. " " .. string.format(tr("(%d known)"), n) end
  return h
end

-- ---- the log ---------------------------------------------------------------
-- One received frame, heard at time t.
local function record(p, t)
  local who = p.pubkey
  if who then
    who = who:lower()
    if not seen[who] then
      if nseen >= MAXK then            -- start over with the keys still in the log
        seen, advname, nseen = {}, {}, 0
        for _, f in pairs(buf) do
          if f[2] == 4 and f[7] and not seen[f[7]] then seen[f[7]] = true; nseen = nseen + 1 end
        end
      end
      seen[who] = true
      nseen = nseen + 1
      unnamed = true
    end
  elseif p.src and p.dst then who = p.src:lower() .. ">" .. p.dst:lower() end
  local path = false
  local pt = p.path
  if pt and #pt > 0 then
    path = table.concat(pt, " ")
    -- a very long path is cut short by the firmware; the last hop is still known
    if p.last_hop and pt[#pt] ~= p.last_hop then path = path .. " .. " .. p.last_hop end
  end
  top = top + 1
  buf[(top - 1) % MAXF + 1] = { t, p.type or -1, p.rssi or 0, p.snr or 0, p.hops or 0,
                                (p.route or 9) * 1000 + (p.len or 0), who or false, path, false }
  return buf[(top - 1) % MAXF + 1]
end

local function row_title(f)
  local s = type_name(f[TY])
  local w = f[WHO]
  if not w then return s end
  if f[TY] == 4 then return s .. " " .. (advname[w] or w) end
  return s .. " " .. side(w:sub(1, 2)) .. ">" .. side(w:sub(4, 5))
end

-- ---- find ------------------------------------------------------------------
-- Whether a frame contains the search text: in its row, in the hashes of its
-- path, or in the name of a repeater one of those hashes can stand for.
local function matches(f)
  if row_title(f):lower():find(find, 1, true) then return true end
  local pa = f[PA]
  if not pa then return false end
  pa = pa:lower()
  if pa:find(find, 1, true) then return true end
  if next(near) == nil then return false end
  for h in pa:gmatch("%x+") do
    local l = near[h:sub(1, 2)]
    if l then
      for i = 1, #l do
        if l[i]:sub(1, #h) == h then return true end
      end
    end
  end
  return false
end

local paint

-- Go through the log from frame s down, CHUNK frames per step.
local function sweep(s, gen)
  if closed or gen ~= find_gen then return end
  local oldest = math.max(1, top - MAXF + 1)
  local last = math.max(oldest, s - CHUNK + 1)
  for q = s, last, -1 do
    local f = buf[(q - 1) % MAXF + 1]
    if f then f[HIT] = matches(f) and gen or false end
  end
  if last > oldest then
    timer.after(60, function() sweep(last - 1, gen) end)
    return
  end
  finding = false
  if mode == "main" then paint() end
end

-- Start the search over: a new text, or names learned since the last one.
refind = function()
  find_gen = find_gen + 1
  near = {}
  if find == "" then finding = false; return end
  for b, l in pairs(byfirst) do
    for i = 1, #l, 2 do
      if l[i + 1]:lower():find(find, 1, true) then
        local t = near[b]
        if not t then t = {}; near[b] = t end
        t[#t + 1] = l[i]
      end
    end
  end
  finding = true
  if top > 0 then sweep(top, find_gen) else finding = false end
end

-- ---- main screen -----------------------------------------------------------
-- The log is drawn a page at a time: as many rows as fit, with buttons to turn
-- the page. Nothing scrolls, so the layout is the same on every screen.
local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The name label spans the whole row and is the row's cursor stop and tap
  -- target; the figures are drawn over its empty right-hand part.
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function() build_detail(shown[i]) end)
    end)
  end
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  if col.rssi then
    row.rssi = ui.label("", col.x_rssi, ry, 12, C.sub); row.rssi:width(col.w_rssi, "right")
  end
  row.hops = ui.label("", col.x_hops, ry, 12, C.text); row.hops:width(col.w_hops, "right")
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

paint = function()
  if mode ~= "main" then return end
  local oldest = math.max(1, top - MAXF + 1)
  local vtop = hold or top
  local first = page * rows_n
  local n = 0
  for i = 1, rows_n do shown[i] = nil end
  for s = vtop, oldest, -1 do
    local f = buf[(s - 1) % MAXF + 1]
    if (filter == 1 or (CLASS[f[TY]] or OTHER) == filter)
        and (find == "" or f[HIT] == find_gen) then
      n = n + 1
      if n > first and n <= first + rows_n then shown[n - first] = f end
    end
  end
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  if page > pages - 1 then               -- the page emptied (old frames left the log)
    page = pages - 1
    if page == 0 then hold = nil end
    return paint()
  end

  local kept = top - oldest + 1
  if top == 0 then kept = 0 end
  local s
  if find ~= "" then
    s = string.format(tr("\"%s\": %d of %d"), find, n, kept)
    if filter ~= 1 then s = FILTERS[filter] .. " " .. s end
    if finding then s = s .. " .." end
  elseif filter == 1 then s = string.format(tr("%d frames"), n)
  else s = string.format(tr("%s: %d of %d"), FILTERS[filter], n, kept) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  if hold and top > hold then s = s .. string.format(tr("  +%d new"), top - hold) end
  sum_l:set(fit(s, sum_w, 12))

  local now = sys.millis()
  for i = 1, rows_n do
    local f = shown[i]
    local row = rows[i]
    if f and not row then row = make_row(i) end
    if row then
      if f then
        row.name:set(fit(row_title(f), col.w_name, 12))
        row.snr:set(string.format("%.1f", f[SN]))
        row.snr:color(limit and grade(f[SN] - limit) or C.text)
        if row.rssi then row.rssi:set(tostring(f[RS])) end
        row.hops:set(tostring(f[HO]))
        row.ago:set(fmt_ago(now - f[T]))
      else
        row.name:set(""); row.snr:set(""); row.hops:set(""); row.ago:set("")
        if row.rssi then row.rssi:set("") end
      end
    end
  end
  if n > 0 then empty_l:set("")
  elseif finding then empty_l:set(tr("Searching."))
  elseif kept > 0 and find ~= "" then empty_l:set(tr("No frame in the log contains that text."))
  elseif kept > 0 then empty_l:set(tr("No frame of this kind in the log."))
  else empty_l:set(tr("Listening. Frames appear as they arrive.")) end
end

local function next_filter()
  filter = filter % #FILTERS + 1
  page, hold = 0, nil
  paint()
end

-- Page 1 follows the radio. A later page stays on the frames it was opened
-- on, so rows do not move while they are being read; new frames are counted in
-- the summary and show on returning to page 1.
local function turn(d)
  local p = page + d
  if p <= 0 then
    page, hold = 0, nil
  else
    if not hold then hold = top end
    page = p
  end
  paint()
end

-- The Find button: a text prompt. An empty text shows every frame again.
local function ask_find()
  pcall(ui.input, tr("Find (empty: all)"), find, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    find = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    page, hold = 0, nil
    refind()
    paint()
  end, FIND_MAX)
end

build_main = function()
  mode, det, d_age = "main", nil, nil
  if ui.clear then ui.clear() end
  if ui.scroll then ui.scroll(false) end           -- the card scrolls; the log is paged
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Filter, Find and the two page buttons. Where
  -- the summary would not fit beside them, it goes on a line of its own under.
  local names = { tr("Filter"), "<", ">" }
  local acts = { next_filter, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 2, tr("Find"))
    table.insert(acts, 2, ask_find)
  end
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

  -- columns, right to left: ago, hops, RSSI (when there is room), SNR; the frame takes the rest
  col = {}
  col.w_ago  = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_hops = math.max(text_w("63", 12), text_w(tr("Hops"), 12)) + PAD
  col.w_rssi = math.max(text_w("-120", 12), text_w(tr("RSSI"), 12)) + PAD
  col.w_snr  = math.max(text_w("-12.5", 12), text_w(tr("SNR"), 12)) + PAD
  col.rssi = CW >= text_w("0", 12) * 44
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_hops = col.x_ago - col.w_hops
  col.x_rssi = col.rssi and (col.x_hops - col.w_rssi) or col.x_hops
  col.x_snr = col.x_rssi - col.w_snr
  col.x_name = X0 + PAD
  col.w_name = col.x_snr - col.x_name - G

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(fit(tr("Frame"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("SNR"), col.x_snr, col.w_snr)
  if col.rssi then hd(tr("RSSI"), col.x_rssi, col.w_rssi) end
  hd(tr("Hops"), col.x_hops, col.w_hops)
  hd(tr("Ago"), col.x_ago, col.w_ago)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  paint()
end

-- ---- detail card -----------------------------------------------------------
-- The card scrolls: the readings, then the path with one repeater to a row.
local function paint_detail()
  if mode ~= "detail" or not det or not d_age then return end
  d_age:set(string.format(tr("%s ago"), fmt_ago(sys.millis() - det[T])))
end

build_detail = function(f)
  if not f or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det = "detail", f
  ui.clear()
  if ui.scroll then ui.scroll(true) end
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(row_title(f), CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16, C.accent, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local ty, route, len = f[TY], f[RL] // 1000, f[RL] % 1000
  local who_key, who_val = tr("From > to"), f[WHO] or "--"
  if ty == 4 then
    who_key = tr("Key")
    if f[WHO] and advname[f[WHO]] then who_val = f[WHO] .. " " .. advname[f[WHO]] end
  end
  local margin, mcol = "--", C.sub
  if limit then
    local m = f[SN] - limit
    margin, mcol = string.format("%.1f dB", m), grade(m)
  end
  local air = airtime(len)
  local lines = {
    { tr("Type"), string.format("%s (%d)", TLONG[ty] or "?", ty) },
    { tr("Route"), ROUTE[route] or "?" },
    { tr("Hops"), f[HO] == 0 and tr("0, heard directly") or tostring(f[HO]) },
    { tr("SNR"), string.format("%.1f dB", f[SN]) },
    { tr("RSSI"), f[RS] .. " dBm" },
    { tr("Margin"), margin, mcol },
    { tr("Size"), string.format(tr("%d bytes"), len) },
    { tr("Airtime"), air and string.format(tr("%d ms"), air) or "--" },
    { who_key, who_val },
    { tr("Heard"), "" },
  }
  local step = LH12 + G
  -- one column of readings, or two when they would not fit a short, wide screen
  local cols = 1
  if y + #lines * step > H - M and CW >= text_w("0", 12) * 40 then cols = 2 end
  local per = (#lines + cols - 1) // cols
  local cw = (CW - 2 * PAD) // cols
  local kw = 0
  for _, l in ipairs(lines) do
    local w = text_w(l[1], 12)
    if w > kw then kw = w end
  end
  kw = math.min(kw, cw * 3 // 5) + PAD
  for i, l in ipairs(lines) do
    local cx = X0 + PAD + ((i - 1) // per) * cw
    local cy = y + ((i - 1) % per) * step
    ui.label(fit(l[1], kw - PAD, 12), cx, cy, 12, C.sub)
    local v = ui.label(fit(l[2], cw - kw, 12), cx + kw, cy, 12, l[3] or C.text)
    if i == #lines then d_age = v end
  end
  y = y + per * step + G

  local nw = CW - 2 * PAD
  local note
  if f[PA] then
    -- the path: the repeaters the frame came through, in order, one to a row
    local n = 0
    for h in f[PA]:gmatch("%S+") do
      if h ~= ".." then n = n + 1 end
    end
    ui.label(fit(string.format(tr("Path, %d repeaters, first to last:"), n), nw, 12), X0 + PAD, y, 12, C.sub)
    y = y + step
    local k = 0
    for h in f[PA]:gmatch("%S+") do
      local t
      if h == ".." then
        t = tr("... (hops the firmware left out)")
      else
        k = k + 1
        t = k .. ". " .. (first_pass and h or hop_text(h))
      end
      ui.label(fit(t, nw - PAD, 12), X0 + 2 * PAD, y, 12, C.text)
      y = y + step
    end
  elseif route == 0 or route == 1 then
    note = tr("Path: none, the sender was heard directly.")
  elseif f[WHO] and ty ~= 4 then
    note = string.format(tr("From %s, to %s. One byte of each key; several nodes can share one."),
                         side_long(f[WHO]:sub(1, 2)), side_long(f[WHO]:sub(4, 5)))
  end
  if note then
    local l = ui.label(note, X0 + PAD, y, 12, C.sub); l:width(nw)
  end
  paint_detail()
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
-- Up and down turn the page of the log. The firmware reports a finger's swipe,
-- the trackball and the arrow keys alike, but they mean opposite things: a
-- finger drags the content (swipe up for what is below), the ball and the keys
-- point at where to go (down for what is below). A swipe during or just after
-- a touch on the page is taken to be the finger's. The card scrolls by itself.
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
  if mode == "main" then turn(d) end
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
  if caps.touch then app.on_input = on_input; touch_board = true end
  read_radio()
  -- the frames from before the app opened, oldest first
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      record(p, now - (p.ago_ms or 0))
    end
  end
  local okme, me = pcall(mesh.self)
  if okme and type(me) == "table" and me.pubkey then
    add_byte(me.pubkey:lower(), me.name or tr("this radio"))
  end
  build_main()
  start_scan()
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  local f = record(p, sys.millis())
  if find ~= "" then f[HIT] = matches(f) and find_gen or false end
end

function app.on_tick(dt)
  read_radio()
  if unnamed and not scanning and sys.millis() - scan_end >= RESCAN_MS then start_scan() end
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
