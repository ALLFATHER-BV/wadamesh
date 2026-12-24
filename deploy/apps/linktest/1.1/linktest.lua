-- Link Test (Lua): trace one repeater again and again, and chart the link.
--
-- Repeater Check traces many repeaters once. This app traces one repeater many
-- times, at an interval the user picks, to show whether that link is steady. A
-- chart plots, for each trace, how well this radio heard the reply and how well
-- the repeater heard this radio, with lost traces marked; figures above give
-- the share lost and the average, best and worst round trip and signal. It is
-- for adjusting an antenna, choosing a spot for a node, or chasing a fault that
-- comes and goes.
--
-- THIS APP TRANSMITS, and only after Start is pressed. One trace goes out per
-- interval, addressed to the one repeater chosen along its known route, and
-- only that repeater answers. Nothing is posted to a channel and nothing is
-- sent as a message. The interval is 20 seconds, 1 minute or 5 minutes (the
-- firmware refuses anything under 15 seconds). A run stops on Stop, on leaving
-- the screen, when the app closes, and by itself after MAXS traces, so a
-- forgotten run cannot go on. Nothing is saved.
--
-- It needs the "Send discovery probes" permission, which the device asks for
-- the first time Start is pressed; after allowing it, press Start again.
--
-- Large meshes: the list offers MAXT repeaters, chosen from the first MAXC
-- repeater contacts (favourites are always among them); both are bounded by
-- the app's memory, and repeaters past them are not shown. Filter reads all
-- the contacts again and keeps the repeaters whose name contains the text
-- typed (any case), so any repeater among the contacts can be reached; Sort
-- steps through the orders, by name among them.
--
-- Input: everything that can be picked is one of the firmware's own cursor
-- stops (buttons, and row labels made pickable with on_press), so every board
-- drives it the way it drives the rest of the interface. On a board with a
-- touch screen the app also takes swipes: up or down turns the page (the
-- trackball and the arrow keys do the same there). A board without touch gets
-- no on_input, because the firmware would then hand its keys to the app and
-- they could no longer reach the buttons.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local MAXS = 60                        -- traces in one run; it then stops by itself
-- Repeaters offered: about 0.3 KB each (a table, its name and the lower-case
-- copy), so some 40 KB, next to the candidates below while the list is made.
local MAXT = 120
-- Candidates kept while reading the contacts: one string of about 110 bytes
-- each, some 45 KB, freed once the list is made.
local MAXC = 400
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local GAPS = { 20000, 60000, 300000 }  -- ms between traces; the firmware refuses under 15 s
local GAP_NAME = { tr("every 20 s"), tr("every minute"), tr("every 5 min") }
local GIVE_UP_MS = 26000               -- a trace with no word back at all (the firmware reports at 20 s)
local RETRY_MS = 3000                  -- after "radio busy" or "too fast"
local RETRIES = 8
local REP = mesh.NODE_REPEATER or 2
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SORTS = { "recent", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "pick", false
local can_ping, epaper = true, false
local cand, loading, c_off = {}, true, 0
local load_gen = 0                     -- a newer read makes an older one's pending step stop
local nfav = 0                         -- favourites among the candidates
local nrep = 0                         -- repeaters among the contacts read
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the repeaters offered, in the order on show
local dirty = true
local sort_i = 1
local touching, touch_ms, swipe_ms = false, nil, nil
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local limit
local tgt                              -- the repeater being traced
local gap_i = 1
local samples = {}                     -- one per trace: { ok, rtt, snr, their }
local run                              -- nil when idle
local note
local cdirty = true
local start_b, gap_l, stat = nil, nil, {}
local cv, cvw, cvh
local build_pick, build_run, paint

local function fmt_ago(s)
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

local function awake(on)
  -- ticks stop while the screen is dark, which would stall a run half way
  if sys.keep_awake then pcall(sys.keep_awake, on) end
end

-- ---- the repeaters to choose from ------------------------------------------
-- The contacts are read a page at a time. Each repeater is kept as one string
-- that starts with 0 for a favourite and 1 for the rest, then how long ago it
-- was heard, so sorting the strings (done by the firmware) puts the favourites
-- first and, within each group, the most recently heard first. A favourite is
-- kept even when the list of candidates is full, so it is always offered.
-- With a filter set, only the repeaters whose row would contain its text are
-- kept, out of all the contacts, so the filter reaches every one of them.
local function load_step(gen)
  if closed or gen ~= load_gen then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.type == REP then
      nrep = nrep + 1
      local fav = c.favorite and true or false
      local name = c.name or "?"
      if fav then name = "* " .. name end            -- as the row shows it
      if (#cand < MAXC or (fav and nfav < MAXT))
         and (filter == "" or name:lower():find(filter, 1, true)) then
        local ago = c.ago_s or 0
        if ago < 0 then ago = 0 end
        if fav then nfav = nfav + 1 end
        cand[#cand + 1] = string.format("%d%010d\1%s\1%s", fav and 0 or 1, ago, c.pubkey:lower(), name)
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then
    timer.after(80, function() load_step(gen) end)
    return
  end
  loading = false
  table.sort(cand)
  view, view_n = {}, math.min(#cand, MAXT)
  for i = 1, view_n do
    local grp, ago, pk, name = cand[i]:match("^(%d)(%d+)\1(%x+)\1(.*)$")
    local fav = grp == "0"
    view[i] = { pk = pk, name = name, ago = tonumber(ago) or 0, fav = fav,
                sname = (fav and name:sub(3) or name):lower() }   -- what the name order goes by
  end
  cand = {}
  dirty = true
end

-- Read the contacts from the start, for the filter as it now is.
local function load_list()
  load_gen = load_gen + 1
  loading, c_off, cand, nfav, nrep = true, 0, {}, 0, 0
  view, view_n, page = {}, 0, 0
  load_step(load_gen)
end

-- ---- the run ---------------------------------------------------------------
local function finish(why)
  if run then awake(false) end
  run = nil
  note = why
  if start_b then start_b:set(tr("Start")) end
end

-- Note one result and set the time of the next trace.
local function result(s, due)
  samples[#samples + 1] = s
  cdirty = true
  run.phase, run.due, run.tries = "wait", due, 0
  if #samples >= MAXS then
    finish(string.format(tr("Finished: %d traces"), MAXS))
  end
end

-- Send one trace. This is the only place the app transmits.
local function send(now)
  local tag, err = mesh.ping(tgt.pk)
  if tag then
    run.tag, run.phase, run.sent_at = tag, "sent", now
    return
  end
  if err == "permission requested" then
    finish(tr("Allow the request, then press Start"))
  elseif err == "permission denied" then
    finish(tr("Denied: see Settings > App permissions"))
    if sys.toast then sys.toast(tr("Turn on Send discovery probes for this app in Settings > App permissions."), 4000) end
  elseif err == "too fast" or err == "radio busy" then
    run.tries = run.tries + 1
    if run.tries > RETRIES then finish(tr("The radio stayed busy; stopped"))
    else run.due = now + RETRY_MS end
  elseif err == "not a repeater" then
    finish(tr("Not a repeater: it cannot be traced"))
  else
    finish(tr("This contact is gone"))
  end
end

local function tick_run(now)
  if not run then return end
  if run.phase == "sent" then
    if now - run.sent_at > GIVE_UP_MS then       -- the answer callback never came
      result({ ok = false }, run.sent_at + GAPS[gap_i])
    end
  elseif now >= run.due then
    send(now)
  end
end

local function start_stop()
  if run then
    finish(string.format(tr("Stopped after %d traces"), #samples))
    paint()
    return
  end
  if not tgt then return end
  if not can_ping then note = tr("This firmware cannot trace from apps"); paint(); return end
  samples, note, cdirty = {}, nil, true
  run = { phase = "wait", due = 0, tries = 0 }
  awake(true)
  if start_b then start_b:set(tr("Stop")) end
  tick_run(sys.millis())
  paint()
end

local function next_gap()
  gap_i = gap_i % #GAPS + 1
  if gap_l then gap_l:set(GAP_NAME[gap_i]) end
  -- during a run the new interval applies from the trace now pending
  if run and run.phase == "wait" and run.sent_at then run.due = run.sent_at + GAPS[gap_i] end
  paint()
end

-- ---- the list of repeaters -------------------------------------------------
local function make_row(i)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  -- The name label spans the whole row and is the row's cursor stop and tap
  -- target; the age is drawn over its empty right-hand part.
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  if row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function() build_run(shown[i]) end)
    end)
  end
  row.ago = ui.label("", col.x_ago, ry, 12, C.sub); row.ago:width(col.w_ago, "right")
  rows[i] = row
  return row
end

-- "recent" is the order the list is made in: favourites, then the most
-- recently heard.
local function before(a, b)
  if SORTS[sort_i] == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  else
    if a.fav ~= b.fav then return a.fav end
    if a.ago ~= b.ago then return a.ago < b.ago end
  end
  return a.pk < b.pk
end

local function paint_pick()
  if dirty then
    table.sort(view, before)
    dirty = false
  end
  local n = view_n
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if loading then s = tr("Reading contacts...")
  elseif filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, n, nrep)
  elseif n < nrep then s = string.format(tr("%d of %d repeaters"), n, nrep)
  else s = tr("Pick a repeater to trace") end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.name:color(m == "name" and C.accent or C.sub)
  head.ago:color(m == "recent" and C.accent or C.sub)
  for i = 1, rows_n do
    local t = view[page * rows_n + i]
    local row = rows[i]
    if t and not row then row = make_row(i) end
    shown[i] = t
    if row then
      if t then
        row.name:set(fit(t.name, col.w_name, 12))
        row.ago:set(fmt_ago(t.ago))
      else
        row.name:set(""); row.ago:set("")
      end
    end
  end
  if n > 0 or loading then empty_l:set("")
  elseif filter ~= "" and nrep > 0 then empty_l:set(tr("No repeater matches the filter."))
  else empty_l:set(tr("No repeater in your contacts.")) end
end

local function next_sort()
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

local function turn(d)
  page = page + d
  paint()
end

-- The Filter button: a text prompt. An empty text shows every row again. The
-- contacts are read again, so the filter finds a repeater anywhere among them.
local function ask_filter()
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    s = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    if s == filter then return end
    filter = s
    load_list()
    paint()
  end, FILTER_MAX)
end

build_pick = function()
  if run then finish(nil) end                    -- leaving the run screen ends the run
  mode, tgt, cv, start_b, gap_l = "pick", nil, nil, nil, nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Filter, Sort and the two page buttons. Where
  -- the summary would not fit beside them, it goes on a line of its own under.
  local names = { tr("Sort"), "<", ">" }
  local acts = { next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask_filter)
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

  col = {}
  col.w_ago = math.max(text_w("59m", 12), text_w(tr("Heard"), 12)) + G
  col.x_ago = X0 + CW - PAD - col.w_ago
  col.x_name = X0 + PAD
  col.w_name = col.x_ago - col.x_name - G
  head = {}
  head.name = ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.ago = ui.label(tr("Heard"), col.x_ago, y, 12, C.sub); head.ago:width(col.w_ago, "right")
  y = y + LH12 + G

  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
  paint()
end

-- ---- the run screen --------------------------------------------------------
local function draw_chart()
  if not cv or not cdirty then return end
  cdirty = false
  local lo, hi
  for i = 1, #samples do
    local s = samples[i]
    if s.ok then
      local a, b = s.snr, s.their
      if a < b then a, b = b, a end
      if not hi or a > hi then hi = a end
      if not lo or b < lo then lo = b end
    end
  end
  local ymin, ymax = lo or -10, hi or 5
  if limit then
    if limit < ymin then ymin = limit end
    if limit > ymax then ymax = limit end
  end
  ymin, ymax = math.floor(ymin) - 1, math.ceil(ymax) + 1
  if ymax - ymin < 6 then ymax = ymin + 6 end

  local gut = text_w("-20", 12) + G                -- room for the dB labels on the left
  local top, bot = LH12 // 2, cvh - LH12 // 2 - 1
  local px0, pw, ph = gut, cvw - gut - G, bot - top
  local function ypos(v) return bot - math.floor((v - ymin) * ph / (ymax - ymin) + 0.5) end
  local function xpos(i) return px0 + (i - 1) * (pw - 1) // (MAXS - 1) end

  cv:fill(C.panel)
  cv:line(px0, top, px0 + pw - 1, top, C.border or C.sub)
  cv:line(px0, bot, px0 + pw - 1, bot, C.border or C.sub)
  cv:text(0, top - LH12 // 2, tostring(ymax), C.sub, 12)
  cv:text(0, bot - LH12 // 2, tostring(ymin), C.sub, 12)
  if limit then                                    -- the decode floor, dashed
    local ly = ypos(limit)
    local dash = math.max(2, pw // 60)
    for x = px0, px0 + pw - 1 - dash, 2 * dash do
      cv:line(x, ly, x + dash, ly, C.bad)
    end
  end
  local dot = math.max(1, LH12 // 8)
  local tick = math.max(2, ph // 8)
  local px, pa, pb
  for i = 1, #samples do                           -- first trace on the left
    local s = samples[i]
    local x = xpos(i)
    if s.ok then
      local ya, yb = ypos(s.snr), ypos(s.their)
      if px then                                   -- joined only to an answered trace just before
        cv:line(px, pb, x, yb, WARN, 2)
        cv:line(px, pa, x, ya, C.accent, 2)
      end
      cv:circle(x, yb, dot, WARN)
      cv:circle(x, ya, dot, C.accent)
      px, pa, pb = x, ya, yb
    else
      cv:line(x, bot - tick, x, bot, C.bad, 2)     -- a lost trace
      px = nil
    end
  end
end

local function paint_run()
  local n = #samples
  local okn, rsum, rlo, rhi, asum, bsum = 0, 0, nil, nil, 0, 0
  for i = 1, n do
    local s = samples[i]
    if s.ok then
      okn = okn + 1
      rsum = rsum + s.rtt
      if not rlo or s.rtt < rlo then rlo = s.rtt end
      if not rhi or s.rtt > rhi then rhi = s.rtt end
      asum, bsum = asum + s.snr, bsum + s.their
    end
  end
  local now = sys.millis()
  local s
  if run then
    if run.phase == "sent" then
      s = string.format(tr("Trace %d sent..."), n + 1)
    elseif not epaper and run.due > now then       -- no countdown on e-paper: it would redraw every second
      s = string.format(tr("%d sent, next in %d s"), n, (run.due - now + 999) // 1000)
    else
      s = string.format(tr("%d sent"), n)
    end
  elseif note then
    s = note
  else
    s = tr("Press Start to trace")
  end
  stat[1]:set(fit(s, sum_w, 12))
  if stat[2] then
    if n > 0 then
      s = string.format(tr("Lost %d of %d (%d%%)"), n - okn, n, ((n - okn) * 100 + n // 2) // n)
    else
      s = ""
    end
    stat[2]:set(fit(s, sum_w, 12))
    stat[2]:color((n > 0 and okn < n) and C.bad or C.text)
  end
  if stat[3] then
    if okn > 0 then
      s = string.format(tr("Round trip avg %d, best %d, worst %d ms"), rsum // okn, rlo, rhi)
    else
      s = ""
    end
    stat[3]:set(fit(s, sum_w, 12))
  end
  if stat[4] then
    if okn > 0 then
      s = string.format(tr("Avg heard here %.1f, there %.1f dB"), asum / okn, bsum / okn)
    else
      s = ""
    end
    stat[4]:set(fit(s, sum_w, 12))
  end
  draw_chart()
end

build_run = function(t)
  if not t or not ui.clear then return end   -- older firmware cannot swap screens
  mode, tgt, samples, note, run = "run", t, {}, nil, nil
  cv, stat = nil, {}
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  local lh16 = ui.text_h(16)
  ui.label(fit(t.name, CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - lh16) // 2, 16, C.accent, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_pick)
  y = y + math.max(BH, lh16) + G

  -- the two controls, and the interval in words beside them
  local sw = math.max(BH, math.max(text_w(tr("Start"), 16), text_w(tr("Stop"), 16)) + 2 * PAD)
  start_b = ui.button(tr("Start"), X0, y, sw, BH, start_stop)
  local ew = math.max(BH, text_w(tr("Every"), 16) + 2 * PAD)
  ui.button(tr("Every"), X0 + sw + G, y, ew, BH, next_gap)
  gap_l = ui.label(GAP_NAME[gap_i], X0 + sw + ew + 2 * G + PAD, y + (BH - LH12) // 2, 12, C.sub)
  y = y + BH + G

  -- Up to four lines of figures, then the chart and its legend. On a short
  -- screen the chart keeps a minimum and the later lines and the legend go.
  sum_w = CW - 2 * PAD
  local step = LH12 + G
  local room = H - M - y
  local min_h = 4 * LH12
  local lines = 4
  while lines > 1 and room - lines * step - (2 * G) < min_h do lines = lines - 1 end
  for i = 1, lines do
    stat[i] = ui.label("", X0 + PAD, y, 12, i == 1 and C.text or C.sub)
    y = y + step
  end
  room = H - M - y
  local legend = room - step >= min_h + 2 * G
  if legend then room = room - step end
  cvw = CW - 2 * PAD
  cvh = math.min(room - 2 * G, cvw * 3 // 5)
  if ui.canvas and cvh >= 3 * LH12 then
    if ui.panel then ui.panel(X0, y, CW, cvh + 2 * G, C.panel, G) end
    cv = ui.canvas(cvw, cvh)
    cv:pos(X0 + PAD, y + G)
    y = y + cvh + 2 * G + G
    if legend then
      local a = tr("heard here")
      ui.label(a, X0 + PAD, y, 12, C.accent)
      ui.label(tr("heard there"), X0 + PAD + text_w(a, 12) + 2 * PAD, y, 12, WARN)
      local ll = ui.label(tr("red: lost"), X0 + PAD, y, 12, C.bad)
      ll:width(CW - 2 * PAD, "right")
    end
  end
  cdirty = true
  paint()
end

paint = function()
  if mode == "run" then paint_run() else paint_pick() end
end

-- A row was pressed. From keys (a board without touch) it opens at once. From
-- a finger it opens on a double tap: two taps at about the same place within
-- DOUBLE_MS. One tap does nothing, and a touch that came with a swipe is not a
-- tap: without that, every swipe that starts on a row would open it.
row_press = function(kind, open)
  if kind == "long" then return end
  if not touch_board then open(); return end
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
    if t == "down" then
      down_ms, down_x, down_y, moved = now, ev.x, ev.y, false
    elseif type(down_x) == "number" and type(ev.x) == "number"
        and (math.abs(ev.x - down_x) > BH or math.abs(ev.y - down_y) > BH) then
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
  can_ping = (mesh.ping and caps.ping) and true or false
  epaper = caps.epaper and true or false
  if caps.touch then app.on_input = on_input; touch_board = true end
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  build_pick()
  load_list()
  -- the run is paced from this tick, so it stays at a second even on e-paper
  timer.every(1000)
end

-- The answer to a trace, or word that none came.
function app.on_ping(r)
  if not run or run.phase ~= "sent" or run.tag ~= r.tag then return end
  local due = run.sent_at + GAPS[gap_i]
  if r.ok then
    result({ ok = true, rtt = r.rtt_ms or 0, snr = r.snr or 0, their = r.their_snr or 0 }, due)
  else
    result({ ok = false }, due)
  end
  paint()
end

function app.on_tick(dt)
  tick_run(sys.millis())
  local st = mesh.stats()
  local l = st and SF_LIMIT[st.sf]
  if l ~= limit then limit, cdirty = l, true end
  paint()
end

function app.on_close()
  closed = true
  if run then run = nil; awake(false) end
end

return app
