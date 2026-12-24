-- Repeater Check (Lua): trace a set of repeaters, one after another.
--
-- The firmware can trace one repeater from a menu. This app traces a whole set
-- and puts the answers side by side: for each repeater the round-trip time, how
-- well this radio heard the reply, how well the repeater heard this radio, and
-- the hops, or that it did not answer. Picking a row shows the signal at each
-- node along the route. It is a quick check of a network, in both directions,
-- after a change or a storm.
--
-- THIS APP TRANSMITS, and only when Start is pressed. One trace goes out per
-- repeater in the set, addressed to that repeater along its known route, and
-- only that repeater answers. Nothing is posted to a channel and nothing is
-- sent as a message. The firmware allows one trace every 15 seconds, so a set
-- of ten takes about two and a half minutes; the set is limited to MAXT. A run
-- can be stopped at any time and ends when the app closes. Nothing is saved.
--
-- It needs the "Send discovery probes" permission, which the device asks for
-- the first time Start is pressed; after allowing it, press Start again.
--
-- The set is chosen with the Set button from the repeater contacts: heard in
-- the last hour, heard in the last day, the favourites, or heard at any time;
-- the most recently heard first. The repeaters listed are the ones Start
-- traces.
--
-- Large meshes: a set holds the MAXT most recently heard of its repeaters,
-- however many there are; the summary says how many were left out. Filter
-- reads all the contacts again and keeps the repeaters of the set whose name
-- contains the text typed (any case), so with the "heard at any time" set any
-- repeater among the contacts can be reached and traced. Sort steps through
-- the orders of the list, by name among them; the traces always go out the
-- most recently heard first. The set and the filter cannot be changed during
-- a run.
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

-- Repeaters in one run. This is how much the app transmits (20 traces take
-- about five minutes), not a limit of memory, so a large mesh does not raise it.
local MAXT = 20
-- Candidates kept while reading the contacts: one string of about 110 bytes
-- each, some 45 KB, freed once the set is made.
local MAXC = 400
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local PAGE = 100                       -- contacts read per step
local GAP_MS = 15500                   -- between two traces; the firmware refuses under 15 s
local GIVE_UP_MS = 26000               -- a trace with no word back at all (the firmware reports at 20 s)
local RETRY_MS = 3000                  -- after "radio busy" or "too fast"
local RETRIES = 8                      -- long enough to outlast the 15 s floor after a Stop and Start
local REP = mesh.NODE_REPEATER or 2
-- The SNR each spreading factor can still decode (Semtech SX126x datasheet).
local SF_LIMIT = { [5]=-2.5, [6]=-5, [7]=-7.5, [8]=-10, [9]=-12.5, [10]=-15, [11]=-17.5, [12]=-20 }
local SETS = {
  { name = tr("heard in the last hour"), max_ago = 3600 },
  { name = tr("heard in the last day"), max_ago = 86400 },
  { name = tr("favourites"), fav = true },
  { name = tr("heard at any time"), any = true },
}
local SORTS = { "recent", "name" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12, LH16
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local can_ping = true
local epaper = false
local set_i = 1
local targets = {}                     -- { pk, name, ago, st = state, ... }, in the order traced
local cand, load_gen, loading, c_off = {}, 0, false, 0
local set_n = 0                        -- repeaters of the set among the contacts read
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the targets, in the order on show
local dirty = true
local sort_i = 1
local touching, touch_ms, swipe_ms = false, nil, nil
-- the run: nil when idle; i is the target being traced
local run
local done_n, ok_n = 0, 0              -- of the last run: traced, answered
local note                             -- a line shown in place of the summary until the next action
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l, start_b
local limit
local det, dv = nil, {}
local build_main, build_detail, paint, paint_detail

local function fmt_ago(s)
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

local function awake(on)
  -- ticks stop while the screen is dark, which would stall a run half way
  if sys.keep_awake then pcall(sys.keep_awake, on) end
end

-- ---- the set ---------------------------------------------------------------
-- The contacts are read a page at a time. Each repeater that belongs to the set
-- is kept as one string that starts with how long ago it was heard, so sorting
-- the strings (done by the firmware) puts the most recently heard first.
-- With a filter set, only the repeaters whose name contains its text are kept,
-- out of all the contacts, so the filter reaches every repeater of the set.
local function load_done()
  loading = false
  table.sort(cand)
  targets = {}
  for i = 1, math.min(#cand, MAXT) do
    local ago, pk, name = cand[i]:match("^(%d+)\1(%x+)\1(.*)$")
    targets[i] = { pk = pk, name = name, ago = tonumber(ago) or 0,
                   sname = name:lower() }            -- what the name order goes by
  end
  cand = {}
  done_n, ok_n = 0, 0
  dirty = true
end

local function load_step(gen)
  if closed or gen ~= load_gen then return end
  local set = SETS[set_i]
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and c.type == REP then
      local ago = c.ago_s or 0
      if ago < 0 then ago = 0 end
      local take
      if set.any then take = true
      elseif set.fav then take = c.favorite and true or false
      else take = ago <= set.max_ago end
      if take then
        set_n = set_n + 1
        local name = c.name or "?"
        if #cand < MAXC and (filter == "" or name:lower():find(filter, 1, true)) then
          cand[#cand + 1] = string.format("%010d\1%s\1%s", ago, c.pubkey:lower(), name)
        end
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then
    timer.after(80, function() load_step(gen) end)
  else
    load_done()
  end
end

local function load_set()
  load_gen = load_gen + 1
  loading, c_off, cand, targets = true, 0, {}, {}
  set_n, dirty = 0, true
  page = 0
  load_step(load_gen)
end

-- ---- the run ---------------------------------------------------------------
local function finish(why)
  run = nil
  awake(false)
  note = why
  if start_b then start_b:set(tr("Start")) end
end

-- Move on to the next repeater, to be traced no sooner than `due`.
local function advance(due)
  done_n = done_n + 1
  run.i = run.i + 1
  run.phase, run.due, run.tries = "wait", due, 0
  if run.i > #targets then
    finish(string.format(tr("Done: %d of %d answered"), ok_n, #targets))
  end
end

-- Send the trace for the current repeater. This is the only place the app
-- transmits.
local function send(now)
  local t = targets[run.i]
  local tag, err = mesh.ping(t.pk)
  if tag then
    t.st, t.tag = "sent", tag
    run.phase, run.sent_at = "sent", now
    return
  end
  if err == "permission requested" then
    finish(tr("Allow the request, then press Start"))
  elseif err == "permission denied" then
    finish(tr("Denied: see Settings > App permissions"))
    if sys.toast then sys.toast(tr("Turn on Send discovery probes for this app in Settings > App permissions."), 4000) end
  elseif err == "too fast" or err == "radio busy" then
    run.tries = run.tries + 1
    if run.tries > RETRIES then
      t.st, t.err = "err", tr("busy")
      advance(now + GAP_MS)
    else
      run.due = now + RETRY_MS
    end
  else
    -- "no such contact", "not a repeater": nothing went out, so no need to wait
    t.st, t.err = "err", err == "not a repeater" and tr("not rep.") or tr("gone")
    advance(now)
  end
end

local function tick_run(now)
  if not run then return end
  if run.phase == "sent" then
    if now - run.sent_at > GIVE_UP_MS then       -- the answer callback never came
      local t = targets[run.i]
      t.st = "none"
      advance(now)
    end
  elseif now >= run.due then
    send(now)
  end
end

local function start_stop()
  if run then
    local t = targets[run.i]
    if t and t.st == "sent" then t.st = nil end
    finish(string.format(tr("Stopped after %d of %d"), done_n, #targets))
    paint()
    return
  end
  if loading or #targets == 0 then return end
  if not can_ping then note = tr("This firmware cannot trace from apps"); paint(); return end
  for i = 1, #targets do
    local t = targets[i]
    t.st, t.err, t.rtt, t.snr, t.their, t.hops, t.hop_snr, t.tag, t.at = nil
  end
  done_n, ok_n, note = 0, 0, nil
  run = { i = 1, phase = "wait", due = 0, tries = 0 }
  awake(true)
  if start_b then start_b:set(tr("Stop")) end
  tick_run(sys.millis())
  paint()
end

local function next_set()
  if run then return end                         -- not in the middle of a run
  set_i = set_i % #SETS + 1
  note = nil
  load_set()
  paint()
end

-- ---- main screen -----------------------------------------------------------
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
  row.rtt = ui.label("", col.x_rtt, ry, 12, C.text); row.rtt:width(col.w_rtt, "right")
  row.snr = ui.label("", col.x_snr, ry, 12, C.text); row.snr:width(col.w_snr, "right")
  row.their = ui.label("", col.x_their, ry, 12, C.text); row.their:width(col.w_their, "right")
  if col.hops then
    row.hops = ui.label("", col.x_hops, ry, 12, C.sub); row.hops:width(col.w_hops, "right")
  end
  rows[i] = row
  return row
end

-- What the round-trip column says for a target, and its colour.
local function state_text(t)
  if t.st == "ok" then return tostring(t.rtt), C.text end
  if t.st == "sent" then return "...", C.accent end
  if t.st == "none" then return tr("none"), C.bad end
  if t.st == "err" then return t.err or "?", C.bad end
  return "--", C.sub
end

local function snr_set(l, v)
  if v then
    l:set(string.format("%.1f", v))
    l:color(limit and grade(v - limit) or C.text)
  else
    l:set(""); l:color(C.sub)
  end
end

local function by_name(a, b)
  if a.sname ~= b.sname then return a.sname < b.sname end
  return a.pk < b.pk
end

paint = function()
  if mode ~= "main" then return end
  if dirty then
    -- "recent" is the order the set is made and traced in
    view_n = #targets
    for i = 1, view_n do view[i] = targets[i] end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    if SORTS[sort_i] == "name" then table.sort(view, by_name) end
    dirty = false
  end
  local n = view_n
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local now = sys.millis()
  local s
  if loading then
    s = tr("Reading contacts...")
  elseif run then
    s = string.format(tr("Tracing %d of %d"), run.i, n)
    -- no countdown on e-paper: it would redraw the screen every second
    if not epaper and run.phase == "wait" and run.due > now then
      s = s .. string.format(tr(", next in %d s"), (run.due - now + 999) // 1000)
    end
  elseif note then
    s = note
  elseif filter ~= "" then
    s = string.format(tr("\"%s\": %d of %d"), filter, n, set_n)
  elseif n < set_n then
    s = string.format(tr("%d of %d repeaters %s"), n, set_n, SETS[set_i].name)
  else
    s = string.format(tr("%d repeaters %s"), n, SETS[set_i].name)
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.name:color(m == "name" and C.accent or C.sub)

  for i = 1, rows_n do
    local t = view[page * rows_n + i]
    local row = rows[i]
    if t and not row then row = make_row(i) end
    shown[i] = t
    if row then
      if t then
        row.name:set(fit(t.name, col.w_name, 12))
        local txt, c = state_text(t)
        row.rtt:set(txt); row.rtt:color(c)
        snr_set(row.snr, t.snr)
        snr_set(row.their, t.their)
        if row.hops then row.hops:set(t.hops and tostring(t.hops) or "") end
      else
        row.name:set(""); row.rtt:set(""); row.snr:set(""); row.their:set("")
        if row.hops then row.hops:set("") end
      end
    end
  end
  if n > 0 or loading then empty_l:set("")
  elseif filter ~= "" and set_n > 0 then empty_l:set(tr("No repeater matches the filter."))
  else empty_l:set(string.format(tr("No repeater contact %s. Press Set for another set."), SETS[set_i].name)) end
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
  if run then return end                         -- not in the middle of a run
  pcall(ui.input, tr("Filter (empty: all)"), filter, function(s)
    if closed or run or type(s) ~= "string" then return end   -- the prompt was dismissed
    s = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    if s == filter then return end
    filter = s
    note = nil
    load_set()
    paint()
  end, FILTER_MAX)
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y = M

  -- top line: the summary, then Start, Set, Filter, Sort and the two page
  -- buttons. Where the summary would not fit beside them, it goes on a line of
  -- its own under; where the buttons do not fit one line, they take a second.
  -- Start and Stop share a button: sized for the longer word
  local names = { run and tr("Stop") or tr("Start"), tr("Set"), tr("Sort"), "<", ">" }
  local acts = { start_stop, next_set, next_sort, function() turn(-1) end, function() turn(1) end }
  if ui.input then
    table.insert(names, 3, tr("Filter"))
    table.insert(acts, 3, ask_filter)
  end
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    local tw = text_w(t, 16)
    if i == 1 then tw = math.max(text_w(tr("Start"), 16), text_w(tr("Stop"), 16)) end
    bws[i] = math.max(BH, tw + 2 * PAD)          -- at least square, for a finger
    total = total + bws[i] + G
  end
  local beside = CW - total - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(names) do
    if bx > X0 and bx + bws[i] > X0 + CW then bx, y = X0, y + BH + G end
    local b = ui.button(t, bx, y, math.min(bws[i], CW), BH, acts[i])
    if i == 1 then start_b = b end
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

  -- columns, right to left: hops (when there is room), their SNR, our SNR, round trip
  col = {}
  col.hops = CW >= text_w("0", 12) * 44
  col.w_hops = math.max(text_w("63", 12), text_w(tr("Hops"), 12)) + G
  col.w_their = math.max(text_w("-12.5", 12), text_w(tr("There"), 12)) + (col.hops and PAD or G)
  col.w_snr = math.max(text_w("-12.5", 12), text_w(tr("Here"), 12)) + PAD
  col.w_rtt = math.max(text_w("99999", 12), text_w(tr("ms"), 12), text_w(tr("not rep."), 12)) + PAD
  local x = X0 + CW - PAD
  if col.hops then x = x - col.w_hops; col.x_hops = x end
  x = x - col.w_their; col.x_their = x
  x = x - col.w_snr; col.x_snr = x
  x = x - col.w_rtt; col.x_rtt = x
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
  end
  head = {}
  head.name = ui.label(fit(tr("Repeater"), col.w_name, 12), col.x_name, y, 12, C.sub)
  hd(tr("ms"), col.x_rtt, col.w_rtt)
  hd(tr("Here"), col.x_snr, col.w_snr)
  hd(tr("There"), col.x_their, col.w_their)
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

-- ---- detail card -----------------------------------------------------------
paint_detail = function()
  local t = det
  if mode ~= "detail" or not t then return end
  local w = dv.w
  local txt, c = state_text(t)
  if t.st == "ok" then txt = string.format(tr("%d ms"), t.rtt)
  elseif t.st == "sent" then txt = tr("waiting for the answer")
  elseif t.st == "none" then txt = tr("no reply")
  elseif not t.st then txt = tr("not traced yet") end
  dv[1]:set(fit(txt, w, 12)); dv[1]:color(c)
  for i, v in ipairs({ t.snr, t.their }) do
    local l = dv[i + 1]
    if v then
      l:set(string.format("%.1f dB", v)); l:color(limit and grade(v - limit) or C.text)
    else
      l:set("--"); l:color(C.sub)
    end
  end
  dv[4]:set(t.hops and tostring(t.hops) or "--")
  local hs = "--"
  if t.hop_snr and #t.hop_snr > 0 then
    local parts = {}
    for i, v in ipairs(t.hop_snr) do parts[i] = string.format("%.1f", v) end
    hs = table.concat(parts, ", ")
  end
  dv[5]:set(fit(hs, w, 12))
  dv[6]:set(t.at and string.format(tr("%s ago"), fmt_ago((sys.millis() - t.at) // 1000)) or "--")
  dv[7]:set(string.format(tr("%s before the set was read"), fmt_ago(t.ago)))
  dv[8]:set(t.pk)
end

build_detail = function(t)
  if not t or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det, dv = "detail", t, {}
  start_b = nil
  ui.clear()
  local y = M
  local back = tr("Back")
  local bw = math.min(text_w(back, 12) + 3 * PAD, CW // 2)
  ui.label(fit(t.name, CW - bw - 3 * PAD, 16), X0 + PAD, y + (BH - LH16) // 2, 16, C.accent, true)
  ui.button(back, X0 + CW - bw, y, bw, BH, build_main)
  y = y + math.max(BH, LH16) + G

  local keys = { tr("Round trip"), tr("Heard here"), tr("Heard there"), tr("Hops"),
                 tr("SNR per hop"), tr("Traced"), tr("Last heard"), tr("Key") }
  local step = LH12 + G
  local kw = 0
  for _, k in ipairs(keys) do
    local w = text_w(k, 12)
    if w > kw then kw = w end
  end
  kw = math.min(kw, (CW - 2 * PAD) // 2) + PAD
  dv.w = CW - 2 * PAD - kw
  for i, k in ipairs(keys) do
    local cy = y + (i - 1) * step
    if cy + LH12 <= H - M then
      ui.label(fit(k, kw - PAD, 12), X0 + PAD, cy, 12, C.sub)
      dv[i] = ui.label("", X0 + PAD + kw, cy, 12, C.text)
    else
      dv[i] = { set = function() end, color = function() end }   -- no room on this screen
    end
  end
  paint_detail()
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
  can_ping = (mesh.ping and caps.ping) and true or false
  epaper = caps.epaper and true or false
  if caps.touch then app.on_input = on_input; touch_board = true end
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  build_main()
  load_set()
  -- the run is paced from this tick, so it stays at a second even on e-paper
  timer.every(1000)
end

-- The answer to a trace, or word that none came.
function app.on_ping(r)
  if not run then return end                       -- stopped meanwhile: not wanted any more
  local t = targets[run.i]
  if not t or t.tag ~= r.tag then return end
  local now = sys.millis()
  t.at = now
  if r.ok then
    t.st, t.rtt, t.snr, t.their, t.hops, t.hop_snr = "ok", r.rtt_ms, r.snr, r.their_snr, r.hops, r.hop_snr
    ok_n = ok_n + 1
  else
    t.st = "none"
  end
  advance(run.sent_at + GAP_MS)
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_tick(dt)
  tick_run(sys.millis())
  local st = mesh.stats()
  limit = st and SF_LIMIT[st.sf]
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
  if run then run = nil; awake(false) end
end

return app
