-- Flooders (Lua): which origins put the most traffic on the mesh, as heard from
-- here, for finding a node that sends too much.
--
-- Top Talkers credits each frame to the repeater this radio heard. This credits
-- it to where it came from, as far as a frame says:
--
--   a node        an advert carries its sender's key, so the node is certain;
--   "src 4f"      an addressed frame (request, reply, direct text, ack) carries
--                 one byte of its sender's key. Several nodes can share a byte,
--                 so this is a hint, not an identity;
--   "via Name"    any other flood: the sender is not readable, but the first
--                 repeater on the path is the one nearest to it, which says
--                 where on the mesh the traffic comes in.
--
-- Frames that give none of these go to shared rows: floods heard straight from
-- an unknown sender, floods whose path does not give its first repeater, and
-- directly routed frames.
--
-- The list shows packets, estimated airtime and share per origin over the last
-- 5, 15 or 60 minutes. Every copy of a flood this radio hears is counted,
-- because each one took airtime. The Limit button sets a rate in frames per
-- hour; an origin above it is marked with "!" and a colour. Selecting a row
-- opens the origin: its frames per minute over the hour as a chart, the frame
-- types, the gap between its adverts, and the repeaters its frames come in by.
--
-- What it cannot tell: one node shows as up to three rows (its adverts, its
-- source byte, its entry repeater), because nothing in the frames ties them
-- together; and only what this radio hears is counted.
--
-- The airtime is an estimate: Semtech's time-on-air formula with coding rate
-- 4/5 and an 8-symbol preamble, which apps are not told and MeshCore uses by
-- default.
--
-- Receive-only: it never transmits and needs no permission. It reads frame
-- metadata, not content. It saves one number, the limit, when its button is
-- pressed. Counting starts when the app opens (plus the few frames in the
-- firmware's own log); the frame types and advert gaps are since then.
--
-- Large meshes: the table holds the MAXN origins heard most recently. Names are
-- not kept in a table: the contacts are read through, page by page, and matched
-- against the origins on hand, so every contact is reached whatever their
-- number. Filter keeps the rows whose text or hash contains what was typed (any
-- case); Sort steps through the orders, by name among them.
--
-- Input: the controls are firmware buttons and the rows are pickable labels, so
-- every board reaches them the way it reaches any other button. On a board with
-- a touch screen the app also takes swipes (up or down turns the page; the
-- trackball and the arrow keys do the same there), and a row opens on a tap;
-- a swipe that starts on a row does not open it. A board without
-- touch gets no on_input, because the firmware would then hand its keys to the
-- app and they could no longer reach the buttons.
local ui, sys, mesh, timer, store = wada.ui, wada.sys, wada.mesh, wada.timer, wada.store
local tr = sys.tr or function(x) return x end
local C = ui.colors
local app = {}

local MINUTES = 60                     -- buckets kept per origin, one per minute
local WINDOWS = { 5, 15, 60 }          -- what the Window button steps through
local LIMITS = { 0, 10, 30, 60, 120 }  -- frames per hour the Limit button steps through; 0 is off
local RATE_MIN = 5                     -- a rate is worked out over at least this many minutes
-- Origins kept; the one heard longest ago goes first. An entry is about 1.7 KB,
-- most of it the two arrays of 60 minute buckets, so 80 take about 140 KB.
local MAXN = 80
local MAXREP = 6                       -- entry repeaters remembered per origin
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local PASS_GAP_MS = 15000              -- at least this long between two readings of the contacts
local COPY_MS = 10000                  -- adverts closer than this are copies of one advert
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local CR, PREAMBLE = 5, 8              -- coding rate 4/5 and preamble symbols, assumed
local K_DIRECT, K_ROUTED, K_NOPATH = "x\1d", "x\1r", "x\1p"
local SORTS = { "air", "pkts", "name" }
local TN = { [0] = "REQ", [1] = "RSP", [2] = "TXT", [3] = "ACK", [4] = "ADV", [5] = "GRP", [6] = "DAT",
             [7] = "ANO", [8] = "PTH", [9] = "TRC", [10] = "MPT", [11] = "CTL", [15] = "RAW" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local mode = "main"
local tab, order, count = {}, {}, 0
local cur_min, first_min
local win_i, sort_i, limit = 1, 1, 0
local dirty = true                     -- the window's figures and the order need working out
local w_total, w_span, heard, over_n = 0, 1, 0, 0
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local touch_board = false              -- the app takes touches (on_input is set)
local touching, touch_ms, swipe_ms = false, nil, nil
local down_x, down_y                   -- where the touch in progress began
local is_tap = false                   -- a touch is in progress and no swipe came with it
local tap_ok = false                   -- the touch that just ended was a tap
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local tsym, sf_now, lowrate            -- symbol time (ms), spreading factor, low-data-rate flag
-- reading the contacts for names
local need_names, pass_on, pass_end, p_off = false, false, nil, 0
local p_det, p_det_for                 -- names wanted for the open origin's entry repeaters
-- the origin screen
local det, det_wait, det_names = nil, false, {}
local d_l, d_cv, d_cvw, d_cvh = {}, nil, 0, 0
local build_main, build_detail, row_press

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

local function fmt_n(n)
  if n < 10000 then return tostring(n) end
  return (n // 1000) .. "k"
end

-- Airtime in ms as seconds: "0.4s", "12s", then minutes.
local function fmt_air(ms)
  if ms < 10000 then return string.format("%.1fs", ms / 1000) end
  if ms < 600000 then return (ms // 1000) .. "s" end
  return (ms // 60000) .. "m"
end

-- A length of time in ms: seconds, then minutes, then hours.
local function fmt_dur(ms)
  if ms < 90000 then return string.format(tr("%d s"), ms // 1000) end
  if ms < 5400000 then return string.format(tr("%.1f min"), ms / 60000) end
  return string.format(tr("%.1f h"), ms / 3600000)
end

-- ---- airtime ---------------------------------------------------------------
-- Read the radio settings the estimate depends on.
local function read_radio()
  local st = mesh.stats()
  local sf, bw = st and st.sf, st and st.bw
  if not sf or not bw or bw <= 0 then tsym = nil; return end
  if bw > 2000 then bw = bw / 1000 end     -- given in Hz rather than kHz
  if sf < 5 then sf = 5 end
  sf_now = sf
  tsym = (1 << sf) / bw                    -- ms per symbol
  lowrate = tsym > 16 and 1 or 0           -- low-data-rate optimisation, as the radio applies it
end

-- Semtech's LoRa time on air for a frame of len bytes, in ms (explicit header,
-- CRC on).
local function airtime(len)
  if not tsym then return 0 end
  local num = 8 * len - 4 * sf_now + 28 + 16
  local den = 4 * (sf_now - 2 * lowrate)
  local pe = 0
  if num > 0 and den > 0 then pe = ((num + den - 1) // den) * CR end
  return math.floor((PREAMBLE + 4.25 + 8 + pe) * tsym + 0.5)
end

-- ---- names -----------------------------------------------------------------
-- An origin's row text, from its kind and the contacts found to match it. A
-- contact's name shows without the hex; the hex shows when no contact, or more
-- than one, matches.
local function set_title(e)
  local k, cn = e.kind, e.cn or 0
  if k == "k" then
    e.title = cn >= 1 and e.name or e.id
  elseif k == "s" then
    if cn == 1 then e.title = string.format(tr("src %s"), e.name)
    elseif cn > 1 then e.title = string.format(tr("src %s  (%d known)"), e.id, cn)
    else e.title = string.format(tr("src %s"), e.id) end
  else
    if cn == 1 then e.title = string.format(tr("via %s"), e.name)
    elseif cn > 1 then e.title = string.format(tr("via %s  (%d known)"), e.id, cn)
    else e.title = string.format(tr("via %s"), e.id) end
  end
  -- what the filter looks in: the row's text and, though a named row does not
  -- show it, the hex
  e.lc = (e.title .. " " .. e.id):lower()
  e.sname = ((cn == 1 or (k == "k" and cn >= 1)) and e.name or e.id):lower()
  e.fit, e.fit_o = nil, nil
end

local name_step

-- Read the contacts through once and match them against the origins on hand.
local function start_pass()
  if pass_on or closed then return end
  pass_on, need_names, det_wait, p_off = true, false, false, 0
  for i = 1, count do
    local e = order[i]
    if e.kind ~= "x" then e.pn, e.pname = 0, nil end
  end
  p_det, p_det_for = nil, det
  if det and det.reps then
    p_det = {}
    for h in pairs(det.reps) do p_det[h] = { n = 0 } end
  end
  name_step()
end

local function tally(e, name)
  if e and e.pn then
    e.pn = e.pn + 1
    if not e.pname then e.pname = name end
  end
end

name_step = function()
  if closed then pass_on = false; return end
  local ok, cl = pcall(mesh.contacts, p_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    local pk, name = c.pubkey, c.name
    if type(pk) == "string" and type(name) == "string" then
      pk = pk:lower()
      tally(tab["k" .. pk], name)
      tally(tab["s" .. pk:sub(1, 2)], name)
      if c.type == REP or c.type == ROOM then
        for len = 2, 8, 2 do tally(tab["r" .. pk:sub(1, len)], name) end
        if p_det then
          for h, d in pairs(p_det) do
            if pk:sub(1, #h) == h then
              d.n = d.n + 1
              if not d.name then d.name = name end
            end
          end
        end
      end
    end
  end
  p_off = p_off + got
  if got == PAGE then
    timer.after(150, name_step)
    return
  end
  -- the end of the contacts: take over what was found. An origin that arrived
  -- during the reading was not matched against all of them and waits for the next.
  for i = 1, count do
    local e = order[i]
    if e.pn then
      if e.cn ~= e.pn or e.name ~= e.pname then
        e.cn, e.name = e.pn, e.pname
        set_title(e)
      end
      e.pn, e.pname = nil, nil
    end
  end
  if p_det and p_det_for == det then det_names = p_det end
  p_det = nil
  pass_on, pass_end = false, sys.millis()
  dirty = true
end

-- ---- the tallies -----------------------------------------------------------
local function slot(m) return m % MINUTES + 1 end

-- Move to minute m, emptying every origin's buckets for the minutes in between.
local function advance(m)
  if not cur_min then cur_min, first_min = m, m end
  if m <= cur_min then return end
  local from = cur_min + 1
  if m - cur_min >= MINUTES then from = m - MINUTES + 1 end
  for k = from, m do
    local s = slot(k)
    for i = 1, count do
      local e = order[i]
      e.cnt[s], e.air[s] = 0, 0
    end
  end
  cur_min = m
  dirty = true
end

local function new_entry(key, t)
  local cnt, air = {}, {}
  for i = 1, MINUTES do cnt[i], air[i] = 0, 0 end
  local e = { key = key, last = t, cnt = cnt, air = air, wc = 0, wa = 0, types = {} }
  tab[key] = e
  count = count + 1
  order[count] = e
  return e
end

-- One of the shared rows, for frames that name no origin.
local function shared(key, title, t)
  local e = tab[key]
  if not e then
    e = new_entry(key, t)
    e.kind, e.id, e.title, e.keep = "x", "", title, true
    e.lc = title:lower()
    e.sname = e.lc
  end
  return e
end

-- The entry for an origin of kind k ("k" a node's key, "s" a source byte, "r"
-- an entry repeater's hash) and hex id, made if needed.
local function entry(k, id, t)
  local key = k .. id
  local e = tab[key]
  if e then return e end
  if count >= MAXN then
    local vi
    for i = 1, count do
      local v = order[i]
      if not v.keep and v ~= det and (not vi or v.last < order[vi].last) then vi = i end
    end
    if vi then
      local v = table.remove(order, vi)
      tab[v.key] = nil
      count = count - 1
    end
  end
  e = new_entry(key, t)
  e.kind, e.id = k, id
  if k ~= "r" then e.reps, e.reps_n, e.reps_more = {}, 0, 0 end
  set_title(e)
  need_names = true
  return e
end

local function hex(s) return type(s) == "string" and s ~= "" and not s:find("%X") end

-- One received frame, heard at time t (ms).
local function record(p, t)
  local m = t // 60000
  advance(m)
  local r = p.route
  local flood = r == 0 or r == 1
  local first = flood and type(p.path) == "table" and p.path[1] or nil
  if not hex(first) then first = nil else first = first:lower() end
  local e
  if p.type == 4 and hex(p.pubkey) then
    e = entry("k", p.pubkey:lower(), t)
    -- the gap between adverts; copies of one advert arrive close together
    if not e.adv_last or t - e.adv_last >= COPY_MS then
      if e.adv_last then
        local gap = t - e.adv_last
        if not e.adv_min or gap < e.adv_min then e.adv_min = gap end
      else
        e.adv_first = t
      end
      e.adv_n = (e.adv_n or 0) + 1
      e.adv_last = t
    end
  elseif hex(p.src) then
    e = entry("s", p.src:lower(), t)
  elseif first then
    e = entry("r", first, t)
  elseif flood and (p.hops or 0) == 0 then
    e = shared(K_DIRECT, tr("(heard directly, sender unknown)"), t)
  elseif flood then
    e = shared(K_NOPATH, tr("(flood, entry repeater not given)"), t)
  else
    e = shared(K_ROUTED, tr("(routed, sender unknown)"), t)
  end
  if t > e.last then e.last = t end
  local ty = p.type or -1
  e.types[ty] = (e.types[ty] or 0) + 1
  if first and e.reps then
    if e.reps[first] then e.reps[first] = e.reps[first] + 1
    elseif e.reps_n < MAXREP then e.reps[first] = 1; e.reps_n = e.reps_n + 1
    else e.reps_more = e.reps_more + 1 end
  end
  if cur_min - m < MINUTES then        -- a frame from the log can be older than the buckets reach
    local s = slot(m)
    e.cnt[s] = e.cnt[s] + 1
    e.air[s] = e.air[s] + airtime(p.len or 0)
  end
  dirty = true
end

-- ---- the list ---------------------------------------------------------------
local function before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  elseif m == "pkts" then
    if a.wc ~= b.wc then return a.wc > b.wc end
    if a.wa ~= b.wa then return a.wa > b.wa end
  else
    if a.wa ~= b.wa then return a.wa > b.wa end
    if a.wc ~= b.wc then return a.wc > b.wc end
  end
  return a.key < b.key
end

local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  if row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function()
        local e = view[page * rows_n + i]
        if e then build_detail(e) end
      end)
    end)
  end
  row.cnt = ui.label("", col.x_cnt, ry, 12, C.sub); row.cnt:width(col.w_cnt, "right")
  row.air = ui.label("", col.x_air, ry, 12, C.text); row.air:width(col.w_air, "right")
  row.pct = ui.label("", col.x_pct, ry, 12, C.accent); row.pct:width(col.w_pct, "right")
  rows[i] = row
  return row
end

local function paint()
  local n = WINDOWS[win_i]
  if dirty then
    local span = cur_min - first_min + 1        -- minutes counted so far
    if span > n then span = n end
    local over_at = limit * math.max(span, RATE_MIN) / 60   -- frames in the window that reach the limit
    local total = 0
    heard, over_n = 0, 0
    for i = 1, count do
      local e = order[i]
      local c, a = 0, 0
      local cnt, air = e.cnt, e.air
      for k = cur_min - span + 1, cur_min do
        local s = k % MINUTES + 1
        c = c + cnt[s]
        a = a + air[s]
      end
      e.wc, e.wa = c, a
      e.over = limit > 0 and not e.keep and c > over_at
      total = total + a
      if c > 0 then heard = heard + 1 end
      if e.over then over_n = over_n + 1 end
    end
    table.sort(order, before)
    -- the rows on show: a packet in this window, and the filter's text
    view_n = 0
    for i = 1, count do
      local e = order[i]
      if e.wc > 0 and (filter == "" or e.lc:find(filter, 1, true)) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    w_total, w_span = total, span
    dirty = false
  end
  local total = w_total

  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if filter ~= "" then
    s = string.format(tr("\"%s\": %d of %d"), filter, view_n, heard)
  elseif limit > 0 then
    s = string.format(tr("%d over %d/h, %d origins, %d min"), over_n, limit, heard, n)
  else
    s = string.format(tr("%d origins, last %d min"), heard, n)
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.air:color(m == "air" and C.accent or C.sub)
  head.cnt:color(m == "pkts" and C.accent or C.sub)
  head.name:color(m == "name" and C.accent or C.sub)

  for i = 1, rows_n do
    local e = view[page * rows_n + i]
    local row = rows[i]
    if e and not row then row = make_row(i) end
    if row then
      if e then
        if e.over then
          if not e.fit_o then e.fit_o = fit("! " .. e.title, col.w_name, 12) end
          row.name:set(e.fit_o)
          row.name:color(C.bad)
        else
          if not e.fit then e.fit = fit(e.title, col.w_name, 12) end
          row.name:set(e.fit)
          row.name:color(e.keep and C.sub or C.text)
        end
        row.cnt:set(fmt_n(e.wc))
        row.air:set(fmt_air(e.wa))
        row.pct:set(total > 0 and string.format("%d%%", (e.wa * 100 + total // 2) // total) or "--")
      else
        row.name:set(""); row.cnt:set(""); row.air:set(""); row.pct:set("")
      end
    end
  end
  if view_n > 0 then empty_l:set("")
  elseif heard > 0 then empty_l:set(tr("No origin matches the filter."))
  else empty_l:set(tr("Listening. Origins appear as packets arrive.")) end
end

local function next_window()
  win_i = win_i % #WINDOWS + 1
  dirty, page = true, 0
  paint()
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

local function next_limit()
  local i = 1
  for k = 1, #LIMITS do if LIMITS[k] == limit then i = k end end
  limit = LIMITS[i % #LIMITS + 1]
  store.set("limit", limit)
  dirty = true
  paint()
end

local function turn(d)
  page = page + d
  paint()
end

-- The Filter button: a text prompt. An empty text shows every row again.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    filter = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    dirty, page = true, 0
    if mode == "main" then paint() end
  end, FILTER_MAX)
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  if ui.scroll then ui.scroll(false) end
  rows = {}
  local y = M

  -- top line: the summary, then Filter, Sort, Window, Limit and the two page
  -- buttons. Where the summary would not fit beside them, it goes on a line of
  -- its own under; buttons that do not fit one line go on to the next.
  local names = { tr("Sort"), tr("Window"), tr("Limit"), "<", ">" }
  local acts = { next_sort, next_window, next_limit, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
  end
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  -- beside only where the longest summary fits whole
  local longest = "99/99  " .. string.format(tr("%d over %d/h, %d origins, %d min"), 99, 120, 99, 60)
  local beside = CW - total - 2 * PAD >= text_w(longest, 12)
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(names) do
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

  -- columns, right to left: share, airtime, packets; the origin takes the rest
  col = {}
  col.w_pct = math.max(text_w("100%", 12), text_w(tr("Share"), 12)) + G
  col.w_air = math.max(text_w("99.9s", 12), text_w(tr("Air"), 12)) + PAD
  col.w_cnt = math.max(text_w("9999", 12), text_w(tr("Pkts"), 12)) + PAD
  col.x_pct = X0 + CW - PAD - col.w_pct
  col.x_air = col.x_pct - col.w_air
  col.x_cnt = col.x_air - col.w_cnt
  col.x_name = X0 + PAD
  col.w_name = col.x_cnt - col.x_name - G
  for i = 1, count do order[i].fit, order[i].fit_o = nil, nil end

  local function hd(s, x, w)
    local l = ui.label(s, x, y, 12, C.sub)
    l:width(w, "right")
    return l
  end
  head = {}
  head.name = ui.label(fit(tr("Origin"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.cnt = hd(tr("Pkts"), col.x_cnt, col.w_cnt)
  head.air = hd(tr("Air"), col.x_air, col.w_air)
  hd(tr("Share"), col.x_pct, col.w_pct)
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  dirty = true
  paint()
end

-- ---- one origin --------------------------------------------------------------
-- The name of an entry repeater's hash for the origin screen: the contact's
-- name when exactly one repeater or room matches, the hash otherwise.
local function rep_name(h)
  local d = det_names[h]
  if d and d.n == 1 and d.name then return d.name end
  return h
end

local function paint_detail()
  local e = det
  if not e then return end
  local w = CW - 2 * PAD
  d_l.title:set(fit(e.title, w, 12))

  -- the hour, and the last minutes as a rate
  local hc, ha, rc, top = 0, 0, 0, 0
  local span = math.min(cur_min - first_min + 1, MINUTES)
  for a = 0, span - 1 do
    local s = slot(cur_min - a)
    local c = e.cnt[s]
    hc, ha = hc + c, ha + e.air[s]
    if a < RATE_MIN then rc = rc + c end
    if c > top then top = c end
  end
  local s = string.format(tr("%d min: %d frames, %s air, now %d/h"),
                          span, hc, fmt_air(ha), rc * 60 // RATE_MIN)
  d_l.hour:set(fit(s, w, 12))
  d_l.hour:color(e.over and C.bad or C.text)

  -- frame types since the app opened, most frequent first
  local ts = {}
  for ty, c in pairs(e.types) do ts[#ts + 1] = { TN[ty] or tostring(ty), c } end
  table.sort(ts, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
  local parts = {}
  for i = 1, #ts do parts[i] = ts[i][1] .. " " .. ts[i][2] end
  d_l.types:set(fit(tr("Types: ") .. table.concat(parts, ", "), w, 12))

  local extra = {}
  if e.kind == "k" then
    if (e.adv_n or 0) >= 2 then
      extra[#extra + 1] = string.format(tr("Adverts: %d, every %s, shortest gap %s"), e.adv_n,
          fmt_dur((e.adv_last - e.adv_first) // (e.adv_n - 1)), fmt_dur(e.adv_min))
    else
      extra[#extra + 1] = tr("Adverts: one so far, no gap to give yet")
    end
  elseif e.kind == "s" then
    extra[#extra + 1] = (e.cn or 0) > 1
        and string.format(tr("Source byte %s: %d contacts share it"), e.id, e.cn)
        or string.format(tr("Addressed frames with source byte %s"), e.id)
  elseif e.kind == "r" then
    extra[#extra + 1] = tr("Floods that come in by this repeater; senders unknown")
  else
    extra[#extra + 1] = tr("Frames that name neither a sender nor a repeater")
  end
  if e.reps and e.reps_n > 0 then
    local rs = {}
    for h, c in pairs(e.reps) do rs[#rs + 1] = { h, c } end
    table.sort(rs, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
    local ps = {}
    for i = 1, #rs do ps[i] = rep_name(rs[i][1]) .. " " .. rs[i][2] end
    if e.reps_more > 0 then ps[#ps + 1] = string.format(tr("others %d"), e.reps_more) end
    extra[#extra + 1] = tr("Comes in by: ") .. table.concat(ps, ", ")
  elseif e.reps then
    extra[#extra + 1] = tr("Comes in by: heard directly only")
  end
  for i = 1, 2 do
    if d_l["x" .. i] then d_l["x" .. i]:set(extra[i] and fit(extra[i], w, 12) or "") end
  end

  -- frames per minute over the hour, oldest minute on the left
  local c = d_cv
  if not c then return end
  local top_n = 4
  while top_n < top do top_n = top_n * 2 end
  local gl = text_w("999", 12) + G
  local y0, y1 = LH12 // 2, d_cvh - LH12 // 2 - 1
  local px0, pw, ph = gl, d_cvw - gl - G, y1 - y0
  local bwid = math.max(1, pw // MINUTES - 1)
  c:fill(C.panel)
  c:line(px0, y0, px0 + pw - 1, y0, C.border or C.sub)
  c:line(px0, y1, px0 + pw - 1, y1, C.border or C.sub)
  c:text(0, y0 - LH12 // 2, tostring(top_n), C.sub, 12)
  c:text(0, y1 - LH12 // 2, "0", C.sub, 12)
  for a = MINUTES - 1, 0, -1 do
    local v = e.cnt[slot(cur_min - a)]
    if v > 0 and a < span then
      local hgt = math.floor(v * ph / top_n + 0.5)
      if hgt < 1 then hgt = 1 end
      local x = px0 + (MINUTES - 1 - a) * (pw - bwid) // (MINUTES - 1)
      c:rect(x, y1 - hgt, bwid, hgt, e.over and C.bad or C.accent)
    end
  end
end

build_detail = function(e)
  mode, det = "detail", e
  det_names = {}
  det_wait, need_names = true, true        -- read the contacts for the entry repeaters' names
  if ui.clear then ui.clear() end
  if ui.scroll then ui.scroll(false) end
  rows = {}
  d_l, d_cv = {}, nil
  local y = M
  local bw = math.min(CW, text_w(tr("Back"), 16) + 2 * PAD)
  ui.button(tr("Back"), X0, y, bw, BH, function() build_main() end)
  d_l.title = ui.label("", X0 + bw + G + PAD, y + (BH - LH12) // 2, 12, C.accent)
  y = y + BH + G
  local function line(color)
    local l = ui.label("", X0 + PAD, y, 12, color)
    y = y + LH12 + G
    return l
  end
  -- The title sits beside Back where it fits, on its own line otherwise.
  if CW - bw - G - 2 * PAD < text_w("0", 12) * 12 then
    d_l.title:set("")
    d_l.title = line(C.accent)
  end
  d_l.hour = line(C.text)
  d_l.types = line(C.sub)
  -- the chart keeps at least a small height; the two extra lines take what is left
  local min_cv = 3 * LH12 + 2 * G
  local row = LH12 + G
  for i = 1, 2 do
    if H - M - y - row >= min_cv + G or not ui.canvas then d_l["x" .. i] = line(C.sub) end
  end
  d_cvw = CW - 2 * PAD
  d_cvh = math.min(H - M - y - 2 * G - row, d_cvw * 3 // 5)
  local with_axis = true
  if d_cvh < 3 * LH12 then                 -- give the chart the time-axis row
    d_cvh = math.min(H - M - y - 2 * G, d_cvw * 3 // 5)
    with_axis = false
  end
  if ui.canvas and d_cvh >= 2 * LH12 + G then
    if ui.panel then ui.panel(X0, y, CW, d_cvh + 2 * G, C.panel, G) end
    d_cv = ui.canvas(d_cvw, d_cvh)
    d_cv:pos(X0 + PAD, y + G)
    y = y + d_cvh + 2 * G + G
    if with_axis then
      ui.label(tr("60 min ago"), X0 + PAD, y, 12, C.sub)
      local ml = ui.label(tr("frames per minute"), X0 + PAD, y, 12, C.sub)
      ml:width(CW - 2 * PAD, "center")
      local nl = ui.label(tr("now"), X0 + PAD, y, 12, C.sub)
      nl:width(CW - 2 * PAD, "right")
    end
  end
  paint_detail()
end

-- ---- input, on touch boards only --------------------------------------------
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
  if mode == "main" then turn(d) end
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
  local saved = store.get("limit", 0)
  for k = 1, #LIMITS do if LIMITS[k] == saved then limit = saved end end
  read_radio()
  -- the frames from before the app opened, oldest first
  local now = sys.millis()
  local ok, log = pcall(mesh.rx_log)
  local held = {}
  if ok and type(log) == "table" then
    for i = #log, 1, -1 do
      local p = log[i]
      local ago = p.ago_ms or 0
      if ago < (MINUTES - 1) * 60000 then held[#held + 1] = { p, now - ago } end
    end
  end
  -- the first minute counted is that of the oldest of them
  advance((held[1] and held[1][2] or now) // 60000)
  for i = 1, #held do record(held[i][1], held[i][2]) end
  advance(now // 60000)
  build_main()
  local caps = sys.caps and sys.caps() or {}
  if caps.touch then app.on_input = on_input; touch_board = true end
  -- e-paper redraws are slow and visible: refresh less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_packet(p)
  record(p, sys.millis())
end

function app.on_tick(dt)
  local now = sys.millis()
  advance(now // 60000)
  read_radio()
  if need_names and not pass_on and (det_wait or not pass_end or now - pass_end >= PASS_GAP_MS) then
    start_pass()
  end
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
