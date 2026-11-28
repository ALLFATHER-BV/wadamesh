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
-- Input: the app has no on_input. Everything that can be picked is one of the
-- firmware's own cursor stops (buttons, and row labels made pickable with
-- on_press), so every board drives it the way it drives the rest of the
-- interface, with nothing here that depends on which board it is.
local ui, sys, mesh, timer = wada.ui, wada.sys, wada.mesh, wada.timer
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local PAGE = 100                       -- contacts read per step
local KEEP = 1200                      -- repeaters and rooms kept
local REP  = mesh.NODE_REPEATER or 2
local ROOM = mesh.NODE_ROOM or 3
local SORTS = { "count", "hash" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12
local X0, CW                           -- the content column, capped on wide screens
local mode, closed = "main", false
-- first byte (2 hex) -> list of "key\1last heard (s)\1type\1name", one per contact
local byfirst = {}
local kept, truncated = 0, false
local c_off, loading = 0, true
local used = 0                         -- first bytes taken by at least one repeater
local ord = { {}, {} }                 -- the clashing groups in each sort order
local ngroups = 0
local sort_i = 1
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
-- the sorting is done by the firmware and costs the app almost nothing.
local function load_done()
  loading = false
  local groups, kh, kc = {}, {}, {}
  for b, l in pairs(byfirst) do
    used = used + 1
    if #l >= 2 then
      table.sort(l)
      groups[b] = { b = b, l = l, n = #l }
      ngroups = ngroups + 1
      kh[ngroups] = b
      kc[ngroups] = string.format("%04d%s", 9999 - #l, b)
    else
      byfirst[b] = nil                 -- a byte with one repeater is of no further use
    end
  end
  table.sort(kh)
  table.sort(kc)
  for i = 1, ngroups do
    ord[1][i] = groups[kc[i]:sub(5)]
    ord[2][i] = groups[kh[i]]
  end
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

-- Work out a group's details the first time it is shown: for each member the
-- number of bytes needed to tell it from the others (5 when even 4 are shared),
-- the most any member needs, and a few names for the row. The list is sorted,
-- so a member only has to be compared with the ones on either side of it.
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
  g.u, g.need = u, need
  local names = {}
  for i = 1, math.min(n, 4) do
    local _, _, _, name = parse(l[i])
    names[i] = name or "?"
  end
  g.names = table.concat(names, ", ")
end

-- ---- rows, shared by both screens ------------------------------------------
local function make_row(i, pick)
  local ry = row_y0 + (i - 1) * row_h + G
  local row = {}
  row.name = ui.label("", col.x_name, ry, 12, C.text); row.name:width(CW - 2 * PAD)
  -- on the main screen the name spans the row and is its cursor stop and tap target
  if pick and row.name.on_press then
    row.name:on_press(function(kind)
      if kind ~= "long" then build_detail(shown[i]) end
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

local function need_text(n) return n > 4 and "4+" or tostring(n) end

local function need_color(n)
  if n > 4 then return C.bad end
  if n > 2 then return WARN end
  return C.text
end

-- ---- main screen: the clashing first bytes ---------------------------------
local function paint()
  if mode ~= "main" then return end
  local list = ord[sort_i]
  local pages = math.max(1, (ngroups + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if loading then
    s = string.format(tr("Reading contacts... %d"), c_off)
  else
    s = string.format(tr("%d shared, %d of 256 free"), ngroups, 256 - used)
    if truncated then s = s .. " +" end
  end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  head.name:color(SORTS[sort_i] == "hash" and C.accent or C.sub)
  head.a:color(SORTS[sort_i] == "count" and C.accent or C.sub)
  for i = 1, rows_n do
    local g = list[page * rows_n + i]
    local row = rows[i]
    if g and not row then row = make_row(i, true) end
    shown[i] = g
    if row then
      if g then
        if not g.need then analyse(g) end
        if not g.fit then g.fit = fit(g.b .. "  " .. g.names, col.w_name, 12) end
        row.name:set(g.fit)
        row.a:set(tostring(g.n))
        row.b:set(need_text(g.need)); row.b:color(need_color(g.need))
      else
        row.name:set(""); row.a:set(""); row.b:set("")
      end
    end
  end
  if loading or ngroups > 0 then empty_l:set("")
  elseif kept == 0 then empty_l:set(tr("No repeater or room in your contacts."))
  else empty_l:set(tr("No two repeaters or rooms in your contacts share a first byte.")) end
end

local function next_sort()
  if loading then return end
  sort_i = sort_i % #SORTS + 1
  page = 0
  paint()
end

local paint_detail

local function turn(d)
  page = page + d
  if mode == "detail" then paint_detail() else paint() end
end

build_main = function()
  mode, det = "main", nil
  if ui.clear then ui.clear() end
  rows, shown, page = {}, {}, 0
  local y
  sum_l, sum_w, y = top_line(M, { tr("Sort"), "<", ">" },
                             { next_sort, function() turn(-1) end, function() turn(1) end }, 12)

  -- columns, right to left: bytes needed to tell the group apart, members
  col = {}
  col.w_b = math.max(text_w("4+", 12), text_w(tr("Bytes"), 12)) + G
  col.w_a = math.max(text_w("99", 12), text_w(tr("Nodes"), 12)) + PAD
  col.x_b = X0 + CW - PAD - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  for i = 1, ngroups do ord[1][i].fit = nil end

  head = {}
  head.name = ui.label(fit(tr("Hash and names"), col.w_name, 12), col.x_name, y, 12, C.sub)
  head.a = heading(tr("Nodes"), col.x_a, col.w_a, y)
  heading(tr("Bytes"), col.x_b, col.w_b, y)
  y = y + LH12 + G
  rows_area(y)
  paint()
end

-- ---- detail screen: the members of one group -------------------------------
paint_detail = function()
  local g = det
  if mode ~= "detail" or not g then return end
  local pages = math.max(1, (g.n + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  local s
  if g.need > 4 then s = tr("Some share all 4 bytes")
  else s = string.format(tr("Apart with %d-byte hashes"), g.need) end
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  sum_l:set(fit(s, sum_w, 12))
  local now_s = sys.millis() // 1000
  for i = 1, rows_n do
    local k = page * rows_n + i
    local x = g.l[k]
    local row = rows[i]
    if x and not row then row = make_row(i, false) end
    if row then
      if x then
        local pk, last, ty, name = parse(x)
        if ty == ROOM then name = name .. " " .. tr("(room)") end
        row.name:set(fit(name, col.w_name, 12))
        local u = g.u[k]
        row.a:set(u > 4 and (pk .. "+") or pk:sub(1, 2 * u))
        row.a:color(need_color(u))
        row.b:set(last and fmt_ago(now_s - last) or "--")
      else
        row.name:set(""); row.a:set(""); row.b:set("")
      end
    end
  end
  empty_l:set("")
end

build_detail = function(g)
  if not g or not ui.clear then return end   -- older firmware cannot swap screens
  mode, det = "detail", g
  ui.clear()
  rows, shown, page = {}, {}, 0
  local title_l, title_w, y = top_line(M, { tr("Back") }, { build_main }, 16)
  title_l:color(C.accent)
  title_l:set(fit(string.format(tr("Hash %s: %d nodes"), g.b, g.n), title_w, 16))
  sum_l, sum_w, y = top_line(y, { "<", ">" }, { function() turn(-1) end, function() turn(1) end }, 12)

  -- columns, right to left: last heard, the shortest hash that identifies the member
  col = {}
  col.w_b = math.max(text_w("59m", 12), text_w(tr("Ago"), 12)) + G
  col.w_a = math.max(text_w("00000000+", 12), text_w(tr("Unique as"), 12)) + PAD
  col.x_b = X0 + CW - PAD - col.w_b
  col.x_a = col.x_b - col.w_a
  col.x_name = X0 + PAD
  col.w_name = col.x_a - col.x_name - G
  ui.label(fit(tr("Name"), col.w_name, 12), col.x_name, y, 12, C.sub)
  heading(tr("Unique as"), col.x_a, col.w_a, y)
  heading(tr("Ago"), col.x_b, col.w_b, y)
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
  build_main()
  load_contacts()
  local caps = sys.caps and sys.caps() or {}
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
