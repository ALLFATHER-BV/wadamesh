-- Hash Clashes (Lua): repeaters that cannot be told apart in a packet path.
--
-- A packet path names each repeater by the first 1 to 4 bytes of its key. With
-- one byte there are only 256 values, so two repeaters whose keys start with
-- the same byte look like one repeater in every one-byte path. This app reads
-- the repeater and room contacts, groups them by first byte and lists the
-- groups with more than one member. Picking a group shows its members, each
-- with the shortest hash that still identifies it, and when it was last heard.
--
-- It is for choosing a key for a new repeater (pick a free first byte) and for
-- working out why a path or a trace looks wrong.
--
-- Receive-only: it never transmits and saves nothing. It works from the 8
-- character key prefix the firmware hands to apps, which it shows but does not
-- store or send. It only knows the repeaters that are in the contacts, as they
-- were when the app opened.
--
-- Large meshes: the app keeps the first KEEP repeater and room contacts, a
-- number bounded by the app's memory; the summary ends in "+" when there were
-- more, and those are not counted. Filter keeps the hashes where the hash or
-- the name of any of its repeaters contains the text typed (any case), and on
-- a hash's own screen the repeaters whose name or key does. Sort steps through
-- the orders, by name among them; a hash goes by the name of its first
-- repeater.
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

local PAGE = 100                       -- contacts read per step
-- Repeaters and rooms kept. Each is one string in a list: 60 bytes as a rule,
-- 110 with a long name and its share of the list, so 1000 take 60 to 110 KB.
-- The 256 hashes and their three orders take another 30 KB. Nothing else is
-- kept per repeater or per hash: what a row shows is worked out when it is
-- drawn.
local KEEP = 1000
local FILTER_MAX = 24                  -- bytes of filter text
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local SORTS = { "count", "hash", "name" }
local DSORTS = { "hash", "name", "recent" }   -- the orders of a hash's repeaters

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local touch_board = false              -- the app takes touches (on_input is set)
local down_ms, down_x, down_y, moved, swiped_ms   -- the touch in progress, for row_press
local DOUBLE_MS = 500                  -- two taps on a row this close together open it
local tap_ms, tap_x, tap_y             -- the last single tap on a row
local row_press

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
-- first byte (2 hex) -> list of "key\1last heard (s)\1type\1name", one per contact
local byfirst = {}
local kept, truncated = 0, false
local c_off, loading = 0, true
local used = 0                         -- first bytes taken by at least one repeater
local ord = { {}, {}, {} }             -- the clashing groups in each sort order
local ngroups = 0
local sort_i = 1
local dirty = true
local filter = ""                      -- lower-case text a row must contain; "" shows every row
local view, view_n = {}, 0             -- the rows that pass the filter, in the order on show
local dfilter, dsort_i, dpage, ddirty = "", 1, 0, true   -- the same for a hash's repeaters
local dview, dview_n = {}, 0           -- places in the group's list, in the order on show
local det_u                            -- bytes each member of the group on show needs
local touching, touch_ms, swipe_ms = false, nil, nil
local rows, rows_n, row_y0, row_h = {}, 1, 0, 0
local shown = {}
local page = 0
local col, head = {}, {}
local sum_l, sum_w, empty_l
local det
local build_main, build_detail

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

-- ---- contacts --------------------------------------------------------------
-- The contacts are done: sort each first-byte list and pick out the ones with
-- more than one member. The lists are plain strings starting with the key, so
-- the sorting is done by the firmware and costs the app almost nothing. The
-- three orders of the groups are sorted the same way, as plain strings.
local function load_done()
  loading = false
  local groups, kh, kc, kn = {}, {}, {}, {}
  for b, l in pairs(byfirst) do
    used = used + 1
    if #l >= 2 then
      table.sort(l)
      groups[b] = { b = b, l = l, n = #l }
      ngroups = ngroups + 1
      kh[ngroups] = b
      kc[ngroups] = string.format("%04d%s", 9999 - #l, b)
      kn[ngroups] = (l[1]:match("\1([^\1]*)$") or ""):lower() .. "\0" .. b
    else
      byfirst[b] = nil                 -- a byte with one repeater is of no further use
    end
  end
  table.sort(kh)
  table.sort(kc)
  table.sort(kn)
  for i = 1, ngroups do
    ord[1][i] = groups[kc[i]:sub(5)]
    ord[2][i] = groups[kh[i]]
    ord[3][i] = groups[kn[i]:sub(-2)]
  end
  dirty = true
end

local function load_contacts()
  if closed then return end
  local ok, cl = pcall(mesh.contacts, c_off, PAGE)
  local got = (ok and type(cl) == "table") and #cl or 0
  local now_s = sys.millis() // 1000
  for i = 1, got do
    local c = cl[i]
    if c.pubkey and (c.type == REP or c.type == ROOM) then
      if kept >= KEEP then
        truncated = true
      else
        local pk = c.pubkey:lower()
        local b = pk:sub(1, 2)
        local l = byfirst[b]
        if not l then l = {}; byfirst[b] = l end
        local last = c.ago_s and tostring(now_s - c.ago_s) or ""
        l[#l + 1] = pk .. "\1" .. last .. "\1" .. c.type .. "\1" .. (c.name or "?")
        kept = kept + 1
      end
    end
  end
  c_off = c_off + got
  if got == PAGE then
    timer.after(80, load_contacts)
  else
    load_done()
  end
end

local function parse(s)
  local pk, last, ty, name = s:match("^(%x+)\1(-?%d*)\1(%d+)\1(.*)$")
  return pk, tonumber(last), tonumber(ty), name
end

-- How many bytes two keys have in common at the start (0 to 4).
local function common(a, b)
  local n = 0
  for len = 1, 4 do
    if a:sub(1, 2 * len) ~= b:sub(1, 2 * len) then break end
    n = len
  end
  return n
end

-- Work out a group's details: for each member the number of bytes needed to
-- tell it from the others (5 when even 4 are shared), which is returned, and
-- the most any member needs, which is kept. The list is sorted, so a member
-- only has to be compared with the ones on either side of it.
local function analyse(g)
  local l, n = g.l, g.n
  local pks = {}
  for i = 1, n do pks[i] = l[i]:sub(1, 8) end
  local u, need = {}, 1
  for i = 1, n do
    local c = 0
    if i > 1 then c = common(pks[i], pks[i - 1]) end
    if i < n then
      local d = common(pks[i], pks[i + 1])
      if d > c then c = d end
    end
    u[i] = c + 1
    if c + 1 > need then need = c + 1 end
  end
  g.need = need
  return u
end

-- What a group's row shows: its hash and a few of its names.
local function row_text(g)
  local l, names = g.l, {}
  for i = 1, math.min(g.n, 4) do
    local _, _, _, name = parse(l[i])
    names[i] = name or "?"
  end
  return g.b .. "  " .. table.concat(names, ", ")
end

-- The names of all of a group's members in lower case, for the filter. The
-- firmware joins the list, cuts the other fields out and lowers the case, so
-- this costs the app a few instructions per group.
local function names_lc(g)
  return (table.concat(g.l, "\2"):gsub("%x+\1%-?%d*\1%d+\1", "")):lower()
end

-- ---- rows, shared by both screens ------------------------------------------
local function make_row(i, pick)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  -- on the main screen the name spans the row and is its cursor stop and tap target
  if pick and row.name.on_press then
    row.name:on_press(function(kind)
      row_press(kind, function() build_detail(shown[i]) end)
    end)
  end
  row.a = ui.label("", col.x_a, ry, 12, C.text); row.a:width(col.w_a, "right")
  row.b = ui.label("", col.x_b, ry, 12, C.sub); row.b:width(col.w_b, "right")
  rows[i] = row
  return row
end

-- The top line of a screen: a text on the left, buttons on the right. Returns
-- the label, the width left for its text, and the y below the line.
local function top_line(y, names, acts, size)
  local bws, total = {}, 0
  for i, t in ipairs(names) do
    bws[i] = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    total = total + bws[i] + G
  end
  local lh = ui.text_h(size)
  -- where the text would not fit beside the buttons, it goes on a line of its own under
  local beside = CW - total - 2 * PAD >= text_w("0", 12) * 14
  local bx = beside and (X0 + CW - total + G) or X0
  for i, t in ipairs(names) do
    local bw = math.min(bws[i], X0 + CW - bx)
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bws[i] + G
  end
  if beside then
    local l = ui.label("", X0 + PAD, y + (BH - lh) // 2, size, C.text, size > 12)
    return l, CW - total - 2 * PAD, y + math.max(BH, lh) + G
  end
  y = y + BH + G
  local l = ui.label("", X0 + PAD, y, size, C.text, size > 12)
  return l, CW - 2 * PAD, y + lh + G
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

local function need_text(n) return n > 4 and "4+" or tostring(n) end

local function need_color(n)
  if n > 4 then return C.bad end
  if n > 2 then return WARN end
  return C.text
end

-- ---- main screen: the clashing first bytes ---------------------------------
local function paint()
  if mode ~= "main" then return end
  if dirty and not loading then
    local list = ord[sort_i]
    view_n = 0
    for i = 1, ngroups do
      local g = list[i]
      if filter == "" or g.b:find(filter, 1, true) or names_lc(g):find(filter, 1, true) then
        view_n = view_n + 1
        view[view_n] = g
      end
    end
    for i = #view, view_n + 1, -1 do view[i] = nil end
    dirty = false
  end
  local pages = math.max(1, (view_n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if loading then
    s = string.format(tr("Reading contacts... %d"), c_off)
  else
    s = string.format(tr("%d shared, %d of 256 free"), ngroups, 256 - used)
    if filter ~= "" then s = string.format(tr("\"%s\": %d of %d"), filter, view_n, ngroups) end
    if truncated then s = s .. " +" end
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = SORTS[sort_i]
  head.name:color((m == "hash" or m == "name") and C.accent or C.sub)
  head.a:color(m == "count" and C.accent or C.sub)
  for i = 1, rows_n do
    local g = view[page * rows_n + i]
    local row = rows[i]
    if g and not row then row = make_row(i, true) end
    shown[i] = g
    if row then
      if g then
        if not g.need then analyse(g) end
        if row.g ~= g then                 -- the row's text is made when its group changes
          row.g = g
          row.name:set(fit(row_text(g), col.w_name, 12))
        end
        row.a:set(tostring(g.n))
        row.b:set(need_text(g.need)); row.b:color(need_color(g.need))
      else
        row.g = nil
        row.name:set(""); row.a:set(""); row.b:set("")
      end
    end
  end
  if loading or view_n > 0 then empty_l:set("")
  elseif ngroups > 0 then empty_l:set(tr("No hash matches the filter."))
  elseif kept == 0 then empty_l:set(tr("No repeater or room in your contacts."))
  else empty_l:set(tr("No two repeaters or rooms in your contacts share a first byte.")) end
end

local function next_sort()
  if loading then return end
  sort_i = sort_i % #SORTS + 1
  dirty, page = true, 0
  paint()
end

local paint_detail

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
    paint()
  end, FILTER_MAX)
end

-- The buttons of a list's top line: Filter (where the firmware has a text
-- prompt), Sort and the two page buttons.
local function list_buttons(ask, sort, step)
  local names = { tr("Sort"), "<", ">" }
  local acts = { sort, function() step(-1) end, function() step(1) end }
  if ui.input then
    table.insert(names, 1, tr("Filter"))
    table.insert(acts, 1, ask)
  end
  return names, acts
end

build_main = function()
  mode, det, det_u = "main", nil, nil
  if ui.clear then ui.clear() end
  rows, shown = {}, {}
  local y
  local names, acts = list_buttons(ask_filter, next_sort, turn)
  sum_l, sum_w, y = top_line(M, names, acts, 12)

  -- columns, right to left: bytes needed to tell the group apart, members
  col = {}
  col.w_b = math.max(text_w("4+", 12), text_w(tr("Bytes"), 12)) + G
  col.w_a = math.max(text_w("99", 12), text_w(tr("Nodes"), 12)) + PAD
  col.x_b = X0 + CW - PAD - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G

  head = {}
  head.name = ui.label(fit(tr("Hash and names"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.a = heading(tr("Nodes"), col.x_a, col.w_a, y)
  heading(tr("Bytes"), col.x_b, col.w_b, y)
  y = y + LH12 + G
  rows_area(y)
  paint()
end

-- ---- detail screen: the members of one group -------------------------------
-- The members that pass the filter, in the order chosen. The group's list is
-- in key order; the other orders sort plain strings that end in the member's
-- place in the list, which the firmware does.
local function dview_build()
  local l = det.l
  local m = DSORTS[dsort_i]
  local room = " " .. tr("(room)"):lower()
  local keys = {}
  dview_n = 0
  for k = 1, det.n do
    local pk, last, ty, name = parse(l[k])
    name = (name or "?"):lower()
    if ty == ROOM then name = name .. room end
    if dfilter == "" or name:find(dfilter, 1, true) or (pk and pk:find(dfilter, 1, true)) then
      dview_n = dview_n + 1
      if m == "name" then
        keys[dview_n] = name .. "\0" .. string.format("%05d", k)
      elseif m == "recent" then
        -- the latest first; one never heard goes last (halved to stay within 32 bits)
        keys[dview_n] = string.format("%010d%05d", 0x3fffffff - (last or -0x7fffffff) // 2, k)
      else
        dview[dview_n] = k
      end
    end
  end
  if m ~= "hash" then
    table.sort(keys)
    for i = 1, dview_n do dview[i] = tonumber(keys[i]:sub(-5)) end
  end
  for i = #dview, dview_n + 1, -1 do dview[i] = nil end
  ddirty = false
end

paint_detail = function()
  local g = det
  if mode ~= "detail" or not g then return end
  if ddirty then dview_build() end
  local pages = math.max(1, (dview_n + rows_n - 1) // rows_n)
  if dpage > pages - 1 then dpage = pages - 1 end
  if dpage < 0 then dpage = 0 end
  local s
  if g.need > 4 then s = tr("Some share all 4 bytes")
  else s = string.format(tr("Apart with %d-byte hashes"), g.need) end
  if dfilter ~= "" then s = string.format(tr("\"%s\": %d of %d"), dfilter, dview_n, g.n) end
  if pages > 1 then s = string.format("%d/%d  %s", dpage + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local m = DSORTS[dsort_i]
  head.name:color(m == "name" and C.accent or C.sub)
  head.a:color(m == "hash" and C.accent or C.sub)
  head.b:color(m == "recent" and C.accent or C.sub)
  local now_s = sys.millis() // 1000
  for i = 1, rows_n do
    local k = dview[dpage * rows_n + i]
    local x = k and g.l[k]
    local row = rows[i]
    if x and not row then row = make_row(i, false) end
    if row then
      if x then
        local pk, last, ty, name = parse(x)
        if ty == ROOM then name = name .. " " .. tr("(room)") end
        row.name:set(fit(name, col.w_name, 12))
        local u = det_u[k]
        row.a:set(u > 4 and (pk .. "+") or pk:sub(1, 2 * u))
        row.a:color(need_color(u))
        row.b:set(last and fmt_ago(now_s - last) or "--")
      else
        row.name:set(""); row.a:set(""); row.b:set("")
      end
    end
  end
  empty_l:set(dview_n > 0 and "" or tr("No node matches the filter."))
end

local function dturn(d)
  dpage = dpage + d
  paint_detail()
end

local function next_dsort()
  dsort_i = dsort_i % #DSORTS + 1
  ddirty, dpage = true, 0
  paint_detail()
end

local function ask_dfilter()
  pcall(ui.input, tr("Filter (empty: all)"), dfilter, function(s)
    if closed or mode ~= "detail" or type(s) ~= "string" then return end   -- the prompt was dismissed
    dfilter = (s:lower():gsub("^%s+", ""):gsub("%s+$", ""))
    ddirty, dpage = true, 0
    paint_detail()
  end, FILTER_MAX)
end

build_detail = function(g)
  if not g or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det = "detail", g
  det_u = analyse(g)
  dfilter, dsort_i, dpage, ddirty = "", 1, 0, true
  ui.clear()
  rows, shown = {}, {}
  local title_l, title_w, y = top_line(M, { tr("Back") }, { build_main }, 16)
  title_l:color(C.accent)
  title_l:set(fit(string.format(tr("Hash %s: %d nodes"), g.b, g.n), title_w, 16))
  local names, acts = list_buttons(ask_dfilter, next_dsort, dturn)
  sum_l, sum_w, y = top_line(y, names, acts, 12)

  -- columns, right to left: last heard, the shortest hash that identifies the member
  col = {}
  col.w_b = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_a = math.max(text_w("00000000+", 12), text_w(tr("Unique as"), 12)) + PAD
  col.x_b = X0 + CW - PAD - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  head = {}
  head.name = ui.label(fit(tr("Name"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.a = heading(tr("Unique as"), col.x_a, col.w_a, y)
  head.b = heading(tr("Ago"), col.x_b, col.w_b, y)
  y = y + LH12 + G
  rows_area(y)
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
  if mode == "main" then turn(d) else dturn(d) end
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
  if caps.touch then app.on_input = on_input; touch_board = true end
  build_main()
  load_contacts()
  -- only the ages change after loading; e-paper redraws are slow and visible
  timer.every(caps.epaper and 10000 or 1000)
end

function app.on_tick(dt)
  if mode == "detail" then paint_detail() else paint() end
end

function app.on_close()
  closed = true
end

return app
