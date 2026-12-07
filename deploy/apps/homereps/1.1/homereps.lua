-- Home Reps (Lua): which repeater each sender's messages enter the mesh by.
--
-- The first repeater in a channel message's path is the one that heard the
-- sender directly, so it is the repeater nearest to them. This app groups the
-- senders of channel messages by that first repeater. The first screen lists
-- the repeaters with how many senders and messages came in through each;
-- picking one lists its senders, with their message count through it and what
-- share of their messages that is.
--
-- It shows which repeaters serve many users, which serve none, and which
-- senders move between repeaters. Messages heard with no repeater in between
-- are grouped as heard directly.
--
-- Receive-only: it never transmits and saves nothing. It uses the sender's
-- name and the path of each channel message, kept in memory while it is open.
-- It never looks at, shows or keeps the text of a message, and it ignores
-- direct messages.
--
-- The firmware passes channel messages to an app only when the user has turned
-- on "Read channel messages" for it in Settings > App permissions. The app
-- cannot ask for that or tell whether it is on, so it says where the switch is
-- until the first message arrives.
--
-- A sender is the name written in the message, so two people using one name
-- are counted together. A hash is 1 to 4 bytes of a repeater's key; a name is
-- shown only when exactly one repeater or room contact matches it, and the
-- different hash sizes of that one contact count as one repeater. The contacts
-- are read before any message is counted, so that holds from the start.
--
-- Large meshes: the list holds the MAXR repeaters used most recently, each
-- with up to MAXS senders and MAXSA sender rows among them all, and names come
-- from the first MAXC repeater and room contacts (a repeater past those is
-- shown by its hash); all are bounded by the app's memory. On both screens
-- Filter keeps the rows whose hash or name contains the text typed (any case)
-- and Sort steps through the orders, by name among them.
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
local app = {}

-- A repeater costs about 0.4 KB, a sender row 0.12 KB plus its name once
-- (about 0.07 KB), a total 0.05 KB and a kept contact 0.11 KB, so 80 repeaters
-- (32 KB), 300 sender rows (56 KB), 300 totals (15 KB) and 500 contacts (55 KB)
-- come to about 160 KB of the app's 256 KB.
local MAXR = 80                        -- repeaters kept; the one used longest ago goes first
local MAXS = 40                        -- senders kept per repeater; the one heard longest ago goes first
local MAXSA = 300                      -- sender rows kept in all
local MAXT = 300                       -- senders whose overall total is kept
local MAXC = 500                       -- repeater and room contacts kept for naming
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local MAXQ = 100                       -- messages held while the contacts are read
local PAGE = 100                       -- contacts read per step
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local K_DIRECT = "\1d"
-- the orders of the two lists, and the heading each goes by (0 is the name)
local SORTS = { "senders", "name", "recent" }
local HEAD = { senders = 3, name = 0, recent = 1 }
local SSORTS = { "count", "name", "recent" }
local SHEAD = { count = 3, name = 0, recent = 1 }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
local has_ext = true
local reps, by_key, nr = {}, {}, 0
local totals, nt = {}, 0               -- sender name -> messages counted overall
local rdirty = true
local ns_all = 0                       -- sender rows kept, over every repeater
local sort_i, ssort_i = 1, 1           -- the order of the repeaters, of a repeater's senders
-- lower-case text a row must contain, "" for every row: the repeaters', the senders'
local filter, sfilter = "", ""
local view, view_n = {}, 0             -- the repeaters that pass the filter, in the order on show
local sview, sview_n = {}, 0           -- the same for the senders of the repeater on screen
local touching, touch_ms, swipe_ms = false, nil, nil
local got_any = false                  -- a channel message has arrived
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}               -- column positions, column heading labels
local sum_l, sum_w, empty_l
local byfirst = {}                     -- first hash byte (2 hex) -> { pubkey, name, pubkey, name, ... }
local alias, alias_n = {}, 0           -- path hash -> the key it is filed under
local c_off, c_kept = 0, 0
local ready = false                    -- contacts read
local queue = {}
local cur_r, slist
local build_main, build_rep, paint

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

-- ---- names -----------------------------------------------------------------
-- The repeater and room contacts whose key starts with hash h: how many, the
-- name of the first, and its key prefix.
local function match(h)
  local l = byfirst[h:sub(1, 2)]
  local n, name, pk = 0, nil, nil
  if l then
    for i = 1, #l, 2 do
      if l[i]:sub(1, #h) == h then
        n = n + 1
        if n == 1 then pk, name = l[i], l[i + 1] end
      end
    end
  end
  return n, name, pk
end

local function set_title(e)
  if e.cn == 1 then e.title = e.name               -- a known repeater by its name alone
  elseif e.cn > 1 then e.title = string.format(tr("%s  (%d known)"), e.hash, e.cn)
  else e.title = e.hash end
  -- what the filter looks in: the row's text and, though a named row does not
  -- show it, the hash
  e.lc = (e.title .. " " .. e.hash):lower()
  e.sname = (e.cn == 1 and e.name or e.hash):lower()   -- what the name order goes by
end

-- ---- counting --------------------------------------------------------------
local function new_rep(key, t)
  if nr >= MAXR then
    local vi = 1
    for i = 2, nr do
      if reps[i].last < reps[vi].last then vi = i end
    end
    local v = table.remove(reps, vi)
    by_key[v.key] = nil
    nr = nr - 1
    ns_all = ns_all - v.ns
    if v == cur_r then cur_r = nil end
  end
  local e = { key = key, n = 0, last = t, senders = {}, ns = 0, dirty = true }
  nr = nr + 1
  reps[nr] = e
  by_key[key] = e
  return e
end

-- The entry for a first-hop hash, made if needed. A hash that matches exactly
-- one contact is filed under that contact, so "4f", "4f5d" and "4f5d82" of one
-- repeater are one entry; the longest hash seen is the one shown.
local function rep_for(h, t)
  local key = alias[h]
  local n, name, pk
  if not key then
    n, name, pk = match(h)
    key = n == 1 and ("=" .. pk) or h
    if alias_n >= 256 then alias, alias_n = {}, 0 end
    alias[h] = key
    alias_n = alias_n + 1
  end
  local e = by_key[key]
  if e then
    if #h > #e.hash and e.cn == 1 then e.hash = h; set_title(e) end
    return e
  end
  if not n then n, name, pk = match(h) end
  e = new_rep(key, t)
  e.hash, e.cn, e.name = h, n, name
  set_title(e)
  return e
end

-- Drop the sender of repeater e that was heard longest ago.
local function drop_sender(e)
  local vk, vt
  for k, v in pairs(e.senders) do
    if not vt or v.last < vt then vk, vt = k, v.last end
  end
  if vk then
    e.senders[vk] = nil
    e.ns = e.ns - 1
    ns_all = ns_all - 1
    e.dirty, rdirty = true, true
  end
end

-- One channel message, received at time t (ms). Only the sender's name, the hop
-- count and the first hop of the path are used.
local function record(m, t)
  if not m.hops then return end        -- not a flood: there is no path to read
  got_any = true
  local who = m.sender
  if not who or who == "" then who = "?" end
  local e
  local first = m.path and m.path[1]
  if m.hops > 0 and first then
    e = rep_for(first:lower(), t)
  else
    e = by_key[K_DIRECT]
    if not e then
      e = new_rep(K_DIRECT, t)
      e.title = tr("(heard directly)")
      e.lc = e.title:lower()
      e.sname = e.lc
    end
  end
  e.n = e.n + 1
  e.last = t
  e.dirty, rdirty = true, true

  local s = e.senders[who]
  if not s then
    if e.ns >= MAXS then
      drop_sender(e)
    elseif ns_all >= MAXSA then
      -- every row is taken: the repeater with the most senders gives one up
      local big = reps[1]
      for i = 2, nr do
        if reps[i].ns > big.ns then big = reps[i] end
      end
      drop_sender(big)
    end
    -- lc is the lower-case name: what the filter looks in and the name order goes by
    s = { name = who, lc = who:lower(), n = 0, last = t }
    e.senders[who] = s
    e.ns = e.ns + 1
    ns_all = ns_all + 1
  end
  s.n = s.n + 1
  s.last = t

  local tot = totals[who]
  if tot then totals[who] = tot + 1
  elseif nt < MAXT then totals[who] = 1; nt = nt + 1 end
end

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  for i = 1, got do
    local c = cl[i]
    if c_kept < MAXC and c.pubkey and c.name and (c.type == REP or c.type == ROOM) then
      c_kept = c_kept + 1
      local pk = c.pubkey:lower()
      local b = pk:sub(1, 2)
      local l = byfirst[b]
      if not l then l = {}; byfirst[b] = l end
      l[#l + 1] = pk; l[#l + 1] = c.name
    end
  end
  c_off = c_off + got
  if got == PAGE and c_kept < MAXC then
    timer.after(150, load_contacts)
  else
    ready = true
    local q = queue
    queue = {}
    for i = 1, #q do record(q[i][1], q[i][2]) end   -- the messages that arrived meanwhile
  end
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

local function turn(d)
  page = page + d
  paint()
end

-- The Sort button: the next order of the list on screen.
local function next_sort()
  if mode == "rep" then
    ssort_i = ssort_i % #SSORTS + 1
    slist = nil
  else
    sort_i = sort_i % #SORTS + 1
    rdirty = true
  end
  page = 0
  paint()
end

-- The Filter button: a text prompt for the list on screen. An empty text shows
-- every row again.
local function ask_filter()
  local on = mode
  pcall(ui.input, tr("Filter (empty: all)"), on == "rep" and sfilter or filter, function(s)
    if closed or type(s) ~= "string" then return end   -- the prompt was dismissed
    s = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    if on == "rep" then sfilter, slist = s, nil else filter, rdirty = s, true end
    page = 0
    paint()
  end, FILTER_MAX)
end

-- The line of a list's buttons (Filter and Sort where the list has them, then
-- the two page buttons) and its summary. Where the summary would not fit
-- beside the buttons, it goes on a line of its own under them. Sets sum_l and
-- sum_w; returns the y below.
local function tools_line(y, names, acts)
  names[#names + 1] = "<"; acts[#acts + 1] = function() turn(-1) end
  names[#names + 1] = ">"; acts[#acts + 1] = function() turn(1) end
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
    return y + BH + G
  end
  y = y + BH + G
  sum_w = CW - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y, 12, C.text)
  return y + LH12 + G
end

-- Start a screen: the title line with a Back button (or none), then the line of
-- the list's buttons and summary; tools adds Filter and Sort to the page
-- buttons. Returns the y below them.
local function screen(title, back, tools)
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y = M
  if title then
    local tl, tw
    tl, tw, y = top_line(y, { tr("Back") }, { back }, 16)
    tl:color(C.accent)
    tl:set(fit(title, tw, 16))
  end
  local names, acts = {}, {}
  if tools then
    if ui.input then names[1], acts[1] = tr("Filter"), ask_filter end
    names[#names + 1] = tr("Sort"); acts[#acts + 1] = next_sort
  end
  return tools_line(y, names, acts)
end

-- Lay out the right-aligned figure columns (given right to left as heading and
-- widest text) and the name column, then the rows' panel.
local function columns(y, name_head, figs)
  col = { x = {}, w = {} }
  head = {}
  local x = X0 + CW - PAD
  for i, f in ipairs(figs) do
    local w = math.max(text_w(f[2], 12), text_w(f[1], 12)) + (i == 1 and G or PAD)
    x = x - w
    col.x[i], col.w[i] = x, w
    local l = ui.label(f[1], x, y, 12, C.sub)
    l:width(w, "right")
    head[i] = l
  end
  col.n = #figs
  col.x_name = X0 + PAD
  col.w_name = x - col.x_name - G
  head.name = ui.label(fit(name_head, col.w_name, 12), col.x_name, y, 12, C.sub)
  y = y + LH12 + G
  row_h = LH12 + 2 * G
  rows_n = math.max(1, math.min(16, (H - y - M - 2 * G) // row_h))
  if ui.panel then ui.panel(X0, y, CW, rows_n * row_h + 2 * G, C.panel, G) end
  row_y0 = y + G
  empty_l = ui.label("", X0 + PAD, row_y0 + G, 12, C.sub); empty_l:width(CW - 2 * PAD, "center")
end

-- Show which column the list is sorted by: heading k of columns(), 0 for the
-- name, in the accent colour.
local function accent(k)
  head.name:color(k == 0 and C.accent or C.sub)
  for i = 1, col.n do head[i]:color(k == i and C.accent or C.sub) end
end

-- A row: a name label, pickable when pick is given (it then spans the row and is
-- its cursor stop and tap target), and the figure labels drawn over it.
local function make_row(i, pick)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = { f = {} }
  row.name = ui.label("", col.x_name, ry, 12, C.text)
  if pick then
    row.name:width(CW - 2 * PAD)
    if row.name.on_press then
      row.name:on_press(function(kind)
        row_press(kind, function() pick(shown[i]) end)
      end)
    end
  end
  for k = 1, col.n do
    row.f[k] = ui.label("", col.x[k], ry, 12, k == 1 and C.sub or C.text)
    row.f[k]:width(col.w[k], "right")
  end
  rows[i] = row
  return row
end

-- Draw one page of a list. text(item) returns the name and the figures, right
-- to left as in columns().
local function draw(list, n, pick, text)
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  for i = 1, rows_n do
    local it = list[page * rows_n + i]
    local row = rows[i]
    if it and not row then row = make_row(i, pick) end
    shown[i] = it
    if row then
      if it then
        local name, a, b, c = text(it)
        row.name:set(fit(name, col.w_name, 12))
        if row.f[1] then row.f[1]:set(a or "") end
        if row.f[2] then row.f[2]:set(b or "") end
        if row.f[3] then row.f[3]:set(c or "") end
      else
        row.name:set("")
        for k = 1, col.n do row.f[k]:set("") end
      end
    end
  end
  return pages
end

local function summary(s, pages)
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
end

-- ---- the two screens -------------------------------------------------------
local function r_before(a, b)
  local m = SORTS[sort_i]
  if m == "name" then
    if a.sname ~= b.sname then return a.sname < b.sname end
  elseif m == "recent" then
    if a.last ~= b.last then return a.last > b.last end
  else
    if a.ns ~= b.ns then return a.ns > b.ns end
    if a.n ~= b.n then return a.n > b.n end
  end
  return a.key < b.key
end

local function s_before(a, b)
  local m = SSORTS[ssort_i]
  if m == "name" then
    if a.lc ~= b.lc then return a.lc < b.lc end
  elseif m == "recent" then
    if a.last ~= b.last then return a.last > b.last end
  elseif a.n ~= b.n then
    return a.n > b.n
  end
  return a.name < b.name
end

local function paint_main()
  if rdirty then
    table.sort(reps, r_before)
    view_n = 0
    for i = 1, nr do
      local e = reps[i]
      if filter == "" or e.lc:find(filter, 1, true) then
        view_n = view_n + 1
        view[view_n] = e
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    rdirty = false
  end
  accent(HEAD[SORTS[sort_i]])
  local now = sys.millis()
  local pages = draw(view, view_n, build_rep, function(e)
    return e.title, fmt_ago(now - e.last), tostring(e.n), tostring(e.ns)
  end)
  local t = string.format(tr("%d entry repeaters"), nr)
  if filter ~= "" then t = string.format(tr("\"%s\": %d of %d"), filter, view_n, nr) end
  if ready then summary(t, pages)
  else summary(tr("Reading contacts..."), pages) end
  if view_n > 0 or not ready then empty_l:set("")
  elseif nr > 0 then empty_l:set(tr("No repeater matches the filter."))
  elseif not has_ext then empty_l:set(tr("The firmware on this board does not pass messages to apps."))
  else empty_l:set(tr("No channel message yet. If none appear, turn on Read channel messages for this app in Settings > App permissions.")) end
end

local function paint_rep()
  local e = cur_r
  if not e then build_main(); return end           -- the repeater was dropped from the list
  if e.dirty or not slist then
    e.dirty = false
    slist = {}
    local n = 0
    for _, s in pairs(e.senders) do n = n + 1; slist[n] = s end
    table.sort(slist, s_before)
    sview_n = 0
    for i = 1, n do
      local s = slist[i]
      if sfilter == "" or s.lc:find(sfilter, 1, true) then
        sview_n = sview_n + 1
        sview[sview_n] = s
      end
    end
    for i = #sview, sview_n + 1, -1 do sview[i] = nil end
  end
  accent(SHEAD[SSORTS[ssort_i]])
  local now = sys.millis()
  local pages = draw(sview, sview_n, nil, function(s)
    local tot = totals[s.name]
    local share = "--"
    if tot and tot >= s.n then share = string.format("%d%%", (s.n * 100 + tot // 2) // tot) end
    return s.name, fmt_ago(now - s.last), share, tostring(s.n)
  end)
  local t = string.format(tr("%d senders, %d messages"), #slist, e.n)
  if sfilter ~= "" then t = string.format(tr("\"%s\": %d of %d"), sfilter, sview_n, #slist) end
  summary(t, pages)
  if sview_n > 0 then empty_l:set("")
  else empty_l:set(tr("No sender matches the filter.")) end
end

paint = function()
  if mode == "rep" then paint_rep() else paint_main() end
end

build_main = function()
  mode, cur_r, slist = "main", nil, nil
  local y = screen(nil, nil, true)
  columns(y, tr("First repeater"), { { tr("Ago"), "59m" }, { tr("Msgs"), "9999" }, { tr("Senders"), "99" } })
  rdirty = true
  paint()
end

build_rep = function(e)
  if not e or not ui.clear then return end   -- older firmware cannot swap screens
  mode, cur_r, slist = "rep", e, nil
  local y = screen(e.title, build_main, true)
  -- Share: how much of the sender's traffic came in through this repeater
  columns(y, tr("Sender"), { { tr("Ago"), "59m" }, { tr("Share"), "100%" }, { tr("Msgs"), "9999" } })
  paint()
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
  turn(d)                              -- both screens are paged lists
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
  if caps.touch then app.on_input = on_input; touch_board = true end
  build_main()
  load_contacts()
  -- e-paper redraws are slow and visible: refresh the ages less often there
  timer.every(caps.epaper and 5000 or 1000)
end

function app.on_message(m)
  if m.kind ~= "channel" then return end
  local t = sys.millis()
  if ready then
    record(m, t)
  elseif #queue < MAXQ then
    -- keep only what is used, so the message's text is not held
    queue[#queue + 1] = { { sender = m.sender, hops = m.hops, path = m.path }, t }
  end
end

function app.on_tick(dt)
  paint()
end

function app.on_close()
  closed = true
end

return app
