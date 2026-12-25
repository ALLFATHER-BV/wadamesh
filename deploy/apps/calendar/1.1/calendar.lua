-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- calendar.lua: Calendar. A classic red-and-white month page with notes on any day.
--
-- MON TUE WED ... along the top, the days in boxes below. A box drawn round a date number
-- means that day has a note; the first words of it show in the day's box. Today is shaded.
-- Tap a day (or move to it and press OK) to see its notes, add one, or open one to read,
-- edit or delete it.
-- Keys: arrows/trackball move the day (and on past the month's edge) · OK/Enter open the day
-- · , and . (or [ ]) month back/on · T today. Touch: tap a day, tap < or > by the month name,
-- tap the month name for today.
--
-- Notes are kept on this device only (notes.txt in the app's folder), written only when you
-- add, edit or delete one. It never transmits and needs no permissions.
-- Install: /meshcomod/apps/calendar.lua (+ calendar.json) on the SD card.

local app = {}
local ui, sys, store = wada.ui, wada.sys, wada.store
local fs = wada.fs
local C = ui.colors
local caps = sys.caps()
local TOUCH = caps.touch ~= false

-- Touch without app.on_tap (firmware beta_112 and older; on_tap came in beta_113): a touch then
-- reaches on_input only as "down" and "up", x and y in the app body. Rebuild the tap from those
-- and fire it on the next tick, only on the screen it began on, and not for an OK or trackball
-- click (which also sends "enter").
local tapfb = { on = TOUCH and not caps.tap, enter = -1e9 }
local function tap_input(ev, scr)                            -- true: a touch event, used here
  if not tapfb.on then return false end
  local t = ev.type
  if t == "down" then
    tapfb.down = (ev.x and ev.y) and { x = ev.x, y = ev.y, ms = sys.millis(), scr = scr } or nil
    return true
  elseif t == "up" then
    local p = tapfb.down
    tapfb.down = nil
    if p and sys.millis() - tapfb.enter > 300 then
      local ux, uy = ev.x or p.x, ev.y or p.y
      if math.abs(ux - p.x) <= 12 and math.abs(uy - p.y) <= 12 then
        tapfb.fire = { type = (sys.millis() - p.ms >= 600) and "long" or "tap", x = p.x, y = p.y, scr = p.scr }
      end
    end
    return true
  elseif t == "swipe" then tapfb.down = nil
  elseif t == "key" and ev.key == "enter" then tapfb.enter = sys.millis(); tapfb.fire = nil end
  return false
end
local function tap_tick(scr)
  local f = tapfb.fire
  if not f then return end
  tapfb.fire = nil
  if f.scr == scr and app.on_tap then app.on_tap({ type = f.type, x = f.x, y = f.y }) end
end
local floor, min, max = math.floor, math.min, math.max

-- ---------- look: classic paper calendar ----------
local PAPER, RED, DARKRED, INK = 0xFFFFFF, 0xD62828, 0x9E1B1B, 0x1A1A1A
local GREY, SHADE, TODAY, SEL = 0xB8B8B8, 0xF2F2F2, 0xFFD9D9, 0x1F4E9E
local LISTBG = C.panel or 0x16191F        -- list rows use the firmware's light theme text: they sit on dark
local DAYS = { "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN" }
local LONG_DAY = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }
local MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August",
  "September", "October", "November", "December" }
local NOTE_MAX = 200                     -- characters in one note
local FILE = "notes.txt"

-- ---------- state ----------
local W, H = 320, 216
local TITLE_H, DAYS_H = 24, 16
local CELL_W, CELL_H, GX                  -- worked out in on_open
local view = "month"                      -- "month", "day", "note", "del"
local cv, list
local year, month = 2026, 1               -- the month on show
local sel = { y = 2026, m = 1, d = 1 }    -- the chosen day
local today = { y = 2026, m = 1, d = 1 }
local notes = {}                          -- "YYYYMMDD" -> { text, text, ... }
local dirty_draw, dirty_file, file_ms = true, false, 0
local open_idx                            -- which note is open in the note view
local widget_key, toast_until, toast_msg = "", 0, ""

-- ---------- dates ----------
-- days since 1970-01-01 (Howard Hinnant's days_from_civil), exact for any Gregorian date
local function days_of(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end
local function weekday(y, m, d) return (days_of(y, m, d) + 3) % 7 + 1 end   -- 1 = Monday .. 7 = Sunday
local function month_len(y, m)
  if m == 2 then return ((y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0) and 29 or 28 end
  return (m == 4 or m == 6 or m == 9 or m == 11) and 30 or 31
end
local function add_months(y, m, n)
  local k = y * 12 + (m - 1) + n
  return k // 12, k % 12 + 1
end
local function key_of(y, m, d) return string.format("%04d%02d%02d", y, m, d) end
local function same(a, y, m, d) return a.y == y and a.m == m and a.d == d end

local function read_today()
  local t = sys.datetime and sys.datetime()
  if t and t.year and t.year >= 2000 then today = { y = t.year, m = t.month, d = t.day }; return true end
  return false                                              -- clock not set yet
end

-- ---------- notes file ----------
local function load_notes()
  notes = {}
  if not (fs and fs.read) then return end
  local data = fs.read(FILE)
  if not data then return end
  for line in data:gmatch("[^\n]+") do
    local k, text = line:match("^(%d%d%d%d%d%d%d%d) (.*)$")
    if k and text ~= "" then
      notes[k] = notes[k] or {}
      notes[k][#notes[k] + 1] = text
    end
  end
end

-- Lines are joined this way, each ending in a new line: table.concat asks for its room without
-- clearing up first, so near the memory limit it can fail with plenty to clear.
function app.join(t, a, b)
  if a >= b then return t[a] or "" end
  local m = (a + b) // 2
  return app.join(t, a, m) .. "\n" .. app.join(t, m + 1, b)
end
function app.lines(t)
  if #t == 0 then return "\n" end
  t[#t + 1] = ""
  return app.join(t, 1, #t)
end

local function file_text()
  local keys = {}
  for k, l in pairs(notes) do if #l > 0 then keys[#keys + 1] = k end end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do
    for _, t in ipairs(notes[k]) do out[#out + 1] = k .. " " .. t end
  end
  return app.lines(out)
end

-- written only after an edit; the file system takes one write a second, so retry next tick
local function save_notes()
  if not dirty_file or not (fs and fs.write) then return end
  local now = sys.millis()
  if now - file_ms < 1200 then return end
  file_ms = now
  if fs.write(FILE, file_text()) then dirty_file = false end
end

-- how full the calendar is, of 30000: the size of its file. Before beta_113 an app gets half the
-- memory, and there a note counts for more: its text twice, and 50 for the room each one takes
local function used_bytes()
  local n, small = 1, caps.tap == nil
  for _, l in pairs(notes) do for _, t in ipairs(l) do n = n + #t + 10 + (small and #t + 50 or 0) end end
  return n
end

local function toast(m)
  toast_msg, toast_until = m, sys.millis() + 2500
  dirty_draw = true
end

-- ---------- the month page ----------
local function cell_xy(i)                                   -- i = 0..41, row by row from Monday
  return GX + (i % 7) * CELL_W, TITLE_H + DAYS_H + (i // 7) * CELL_H
end

-- the 42 days on the page: the month, with the end of the last and start of the next greyed
local function page_days()
  local first = weekday(year, month, 1)
  local py, pm = add_months(year, month, -1)
  local ny, nm = add_months(year, month, 1)
  local plen, len = month_len(py, pm), month_len(year, month)
  local t = {}
  for i = 0, 41 do
    local d = i - (first - 1) + 1
    if d < 1 then t[i] = { y = py, m = pm, d = plen + d, out = true }
    elseif d > len then t[i] = { y = ny, m = nm, d = d - len, out = true }
    else t[i] = { y = year, m = month, d = d } end
  end
  return t
end

local function snippet(s, w)                                -- the first words that fit
  if ui.text_w(s, 10) <= w then return s end
  local cut = s
  while #cut > 1 and ui.text_w(cut .. ".", 10) > w do cut = cut:sub(1, -2) end
  return (cut:gsub("%s+$", "")) .. "."
end

local function draw_month()
  cv:fill(PAPER)
  -- title: < Month Year >
  local title = MONTHS[month] .. " " .. year
  cv:text((W - ui.text_w(title, 16)) // 2, 3, title, DARKRED, 16)
  cv:text(8, 3, "<", RED, 16)
  cv:text(W - 8 - ui.text_w(">", 16), 3, ">", RED, 16)
  -- weekday band
  cv:rect(0, TITLE_H, W, DAYS_H, RED, true, 0)
  for c = 1, 7 do
    local x = GX + (c - 1) * CELL_W + (CELL_W - ui.text_w(DAYS[c], 10)) // 2
    cv:text(x, TITLE_H + 2, DAYS[c], PAPER, 10)
  end
  -- the days
  local days = page_days()
  for i = 0, 41 do
    local x, y = cell_xy(i)
    local dd = days[i]
    local is_today = same(today, dd.y, dd.m, dd.d)
    if is_today then cv:rect(x, y, CELL_W, CELL_H, TODAY, true, 0)
    elseif dd.out then cv:rect(x, y, CELL_W, CELL_H, SHADE, true, 0) end
    local wd = i % 7 + 1
    local col = dd.out and GREY or (wd == 7 and RED or INK)
    local num = tostring(dd.d)
    local nw = ui.text_w(num, 12)
    cv:text(x + 5, y + 2, num, col, 12)
    local l = notes[key_of(dd.y, dd.m, dd.d)]
    if l and #l > 0 then                                    -- a box round the number: there's a note
      local bc = dd.out and GREY or RED
      cv:rect(x + 2, y + 1, nw + 7, 16, bc, false, 2)
      cv:rect(x + 3, y + 2, nw + 5, 14, bc, false, 2)
      if #l > 1 then cv:text(x + nw + 12, y + 3, "+" .. (#l - 1), dd.out and GREY or DARKRED, 10) end
      if CELL_H >= 28 then cv:text(x + 3, y + CELL_H - 12, snippet(l[1], CELL_W - 6), dd.out and GREY or INK, 10) end
    end
  end
  -- red grid lines
  local gy = TITLE_H + DAYS_H
  for r = 0, 6 do cv:line(GX, gy + r * CELL_H, GX + 7 * CELL_W, gy + r * CELL_H, RED) end
  for c = 0, 7 do cv:line(GX + c * CELL_W, gy, GX + c * CELL_W, gy + 6 * CELL_H, RED) end
  -- the chosen day
  for i = 0, 41 do
    if same(sel, days[i].y, days[i].m, days[i].d) then
      local x, y = cell_xy(i)
      cv:rect(x + 1, y + 1, CELL_W - 1, CELL_H - 1, SEL, false, 0)
      cv:rect(x + 2, y + 2, CELL_W - 3, CELL_H - 3, SEL, false, 0)
    end
  end
  if sys.millis() < toast_until then
    local tw = ui.text_w(toast_msg, 12) + 16
    cv:rect((W - tw) // 2, H - 26, tw, 22, INK, true, 8)
    cv:text((W - tw) // 2 + 8, H - 22, toast_msg, PAPER, 12)
  end
end

local function show_month(y, m)
  year, month = y, m
  dirty_draw = true
end

-- move the chosen day, turning the page when it leaves the month
local function move_sel(n)
  local k = days_of(sel.y, sel.m, sel.d) + n
  -- back to a date: walk from the current one (n is at most a week, so this is a few steps)
  local y, m, d = sel.y, sel.m, sel.d + n
  while d < 1 do y, m = add_months(y, m, -1); d = d + month_len(y, m) end
  while d > month_len(y, m) do d = d - month_len(y, m); y, m = add_months(y, m, 1) end
  assert(days_of(y, m, d) == k)
  sel = { y = y, m = m, d = d }
  if y ~= year or m ~= month then show_month(y, m) end
  dirty_draw = true
end

local function turn(n)
  local y, m = add_months(year, month, n)
  show_month(y, m)
  sel = { y = y, m = m, d = min(sel.d, month_len(y, m)) }
end

local function go_today()
  read_today()
  sel = { y = today.y, m = today.m, d = today.d }
  show_month(today.y, today.m)
end

-- ---------- screens ----------
local open_month, open_day, open_note, sync_input           -- defined below

local function heading(t, sub)
  cv:fill(PAPER)
  cv:rect(0, 0, W, 26, RED, true, 0)
  cv:text(8, 4, t, PAPER, 16)
  if sub then cv:text(8, 27, sub, DARKRED, 12) end
end

local function list_area(y) cv:rect(0, y, W, H - y, LISTBG, true, 0); cv:line(0, y, W, y, RED) end
-- One drawing area and one list, made once and used by every screen. The firmware keeps the memory
-- of each canvas until the app closes, so a new one per screen would slowly use it all up.
local function new_screen(v)
  view = v
  if not cv then cv = ui.canvas(W, H); cv:pos(0, 0) end
  if list then list:clear(); list:pos(W + 20, 0) end        -- out of sight until a screen needs it
  cv:fill(PAPER)
end
-- where the list's dark area starts: room for n rows at the bottom, or the whole page under the title
local function list_top(n)
  if not n then return 46 end
  return max(46, H - n * ((ui.text_h and ui.text_h(12) or 15) + 14) - 8)
end
local function place_list(x, y)                              -- as tall as the tallest page needs: lower
  if not list then list = ui.list(8, 50, W - 16, H - 52) end -- down it hangs off the bottom, empty there
  list:pos(x, y)
end
local function make_list(n) local y = list_top(n); list_area(y); place_list(8, y + 4) end

local function day_title(s)
  return LONG_DAY[weekday(s.y, s.m, s.d)] .. " " .. s.d .. " " .. MONTHS[s.m] .. " " .. s.y
end

local function add_note()
  local k = key_of(sel.y, sel.m, sel.d)
  ui.input("Note for " .. sel.d .. " " .. MONTHS[sel.m]:sub(1, 3), "", function(t)
    if not t then return end
    t = t:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, NOTE_MAX)
    if t == "" then return end
    if used_bytes() + #t + 10 > 30000 then toast("Notes are full: delete some old ones"); return end
    notes[k] = notes[k] or {}
    notes[k][#notes[k] + 1] = t
    dirty_file = true
    open_day()
  end, NOTE_MAX)
end

open_month = function()
  new_screen("month")
  dirty_draw = true
  sync_input()
end

open_day = function()
  new_screen("day")
  local l = notes[key_of(sel.y, sel.m, sel.d)] or {}
  heading(day_title(sel), #l == 0 and "No notes yet" or (#l == 1 and "1 note" or #l .. " notes"))
  make_list()
  for i, t in ipairs(l) do
    list:add(snippet(t, W - 50), function() open_note(i) end)
  end
  list:add("+ Add a note", add_note)
  list:add("< Back to " .. MONTHS[month], open_month)
  sync_input()
end

local function wrap(text, x, y, w, size, col, bottom)
  local line, lh = "", (ui.text_h and ui.text_h(size) or size + 3)
  if y + lh > bottom then return end                         -- no room for even one line
  for word in text:gmatch("%S+") do
    local try = line == "" and word or (line .. " " .. word)
    if ui.text_w(try, size) > w and line ~= "" then
      if y + 2 * lh > bottom then cv:text(x, y, line .. " ...", col, size); return end
      cv:text(x, y, line, col, size); y = y + lh; line = word
    else line = try end
  end
  if line ~= "" then cv:text(x, y, line, col, size) end
end

open_note = function(i)
  local l = notes[key_of(sel.y, sel.m, sel.d)]
  if not (l and l[i]) then open_day(); return end
  new_screen("note"); open_idx = i
  heading(day_title(sel), #l > 1 and ("Note " .. i .. " of " .. #l) or nil)
  local rows = 3
  wrap(l[i], 10, 48, W - 20, 14, INK, list_top(rows))
  make_list(rows)
  list:add("Edit", function()
    ui.input("Edit note", l[i], function(t)
      if not t then return end
      t = t:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, NOTE_MAX)
      if t == "" then return end
      l[i] = t
      dirty_file = true
      open_note(i)
    end, NOTE_MAX)
  end)
  list:add("Delete", function()                             -- asks first
    new_screen("del")
    heading("Delete this note?", day_title(sel))
    wrap(l[i], 10, 48, W - 20, 12, INK, list_top(2))
    make_list(2)
    list:add("No, keep it", function() open_note(i) end)
    list:add("Yes, delete it", function()
      table.remove(l, i)
      if #l == 0 then notes[key_of(sel.y, sel.m, sel.d)] = nil end
      dirty_file = true
      open_day()
    end)
    sync_input()
  end)
  list:add("< Back", open_day)
  sync_input()
end

-- ---------- home widget ----------
local function publish()
  if not (caps.widget and wada.widget) then return end
  local l = notes[key_of(today.y, today.m, today.d)] or {}
  local value = DAYS[weekday(today.y, today.m, today.d)]:sub(1, 1) .. DAYS[weekday(today.y, today.m, today.d)]:sub(2):lower()
    .. " " .. today.d .. " " .. MONTHS[today.m]:sub(1, 3)
  local line = #l == 0 and "No notes today" or ((#l > 1 and (#l .. " notes: ") or "") .. l[1])
  line = line:sub(1, 47)
  local k = value .. "|" .. line
  if k == widget_key then return end                         -- the widget is a file: only on change
  if wada.widget.set({ title = "Calendar", value = value, line = line }) ~= false then widget_key = k end
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  CELL_W = W // 7
  GX = (W - CELL_W * 7) // 2
  CELL_H = (H - TITLE_H - DAYS_H - 1) // 6
  load_notes()
  if not read_today() then toast("Clock not set yet: showing January") end
  go_today()
  open_month()
  wada.timer.every(250)
end

local frame = 0
function app.on_tick()
  tap_tick(view)
  frame = frame + 1
  if app.pending then app.pending = nil; if view == "month" then open_day() end end
  save_notes()
  if frame % 240 == 1 then                                  -- once a minute: has the date changed?
    local was = key_of(today.y, today.m, today.d)
    read_today()
    if key_of(today.y, today.m, today.d) ~= was then dirty_draw = true end
    publish()
  end
  if view == "month" then
    if toast_until > 0 and sys.millis() >= toast_until then toast_until = 0; dirty_draw = true end
    if dirty_draw then dirty_draw = false; draw_month() end
  end
end

local function handle_input(ev)
  if tap_input(ev, view) then return end
  if view ~= "month" then return end
  local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
  if type(d) == "string" and #d == 1 then d = d:lower() end
  -- OK on a d-pad board arrives as a down/up pair and an "enter" key: count it once
  local ok = d == "enter" or (not TOUCH and ev.type == "up")
  if ok then
    local now = sys.millis()
    if now - (app.ok_ms or -1e9) < 400 then return end
    app.ok_ms = now
    -- open on the next tick: if the day opened now, the rest of this press (the M9 sends up and
    -- "enter") would go to the firmware's cursor and pick the first row by itself
    app.pending = true; return
  end
  if d == "left" then move_sel(-1)
  elseif d == "right" then move_sel(1)
  elseif d == "up" then move_sel(-7)
  elseif d == "down" then move_sel(7)
  elseif d == "," or d == "[" or d == "p" then turn(-1)
  elseif d == "." or d == "]" or d == "n" then turn(1)
  elseif d == "t" then go_today()
  end
end
app.on_input = handle_input

-- With no touch screen the firmware walks its cursor over lists only while the app has no
-- on_input: the app takes the keys on the month page and hands them back on the others.
sync_input = function()
  if TOUCH then return end
  local want = handle_input
  if view ~= "month" then want = nil end
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  if view ~= "month" then return end
  if ev.y < TITLE_H then
    if ev.x < 48 then turn(-1) elseif ev.x > W - 48 then turn(1) else go_today() end
    return
  end
  local gy = TITLE_H + DAYS_H
  if ev.y < gy then return end
  local c, r = (ev.x - GX) // CELL_W, (ev.y - gy) // CELL_H
  if c < 0 or c > 6 or r < 0 or r > 5 then return end
  local dd = page_days()[r * 7 + c]
  sel = { y = dd.y, m = dd.m, d = dd.d }
  if dd.out then show_month(dd.y, dd.m) end
  open_day()
end

function app.on_close()
  if dirty_file and fs and fs.write then fs.write(FILE, file_text()) end
end

return app
