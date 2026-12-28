-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- period.lua: Period tracker. Mark your period days on a month page; it estimates the next one.
--
-- Built on the Calendar app's red-and-white month page. Period days are filled red, the
-- estimated next periods are pale pink with a red outline, today has a blue dot.
-- The line under the month says where you are: "Next period in 12 days (about Wed 30 Dec)",
-- "Period day 2", or "Expected 3 days ago".
-- Tap a day (or move to it and press OK): "Period started" marks it and the days after (your
-- usual length), "Period ended" trims the rest, "Not a period day" clears one day.
-- The estimate uses the average of your last 6 cycles (28 days until you have two periods).
-- Estimates only: not for contraception or medical decisions.
--
-- Private: everything stays on this device (days.txt in the app's folder), written only when
-- you change something. It never transmits and needs no permissions. The home widget starts
-- discreet and can be shown or hidden (Menu > Widget), and Menu > Delete all data clears it all.
-- Keys: arrows move · OK open the day · , . month · T today · L menu.
-- Install: /meshcomod/apps/period.lua (+ period.json) on the SD card.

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

-- ---------- look: the Calendar's paper page ----------
local PAPER, RED, DARKRED, INK = 0xFFFFFF, 0xD62828, 0x9E1B1B, 0x1A1A1A
local GREY, SHADE, PINK, SEL = 0xB8B8B8, 0xF2F2F2, 0xFFD9D9, 0x1F4E9E
local LISTBG = C.panel or 0x16191F
local DAYS = { "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN" }
local SHORT_DAY = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local LONG_DAY = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }
local MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August",
  "September", "October", "November", "December" }
local FILE = "days.txt"
local WIDGET_MODES = { "shown", "discreet", "hidden" }

-- ---------- state ----------
local W, H = 320, 216
local TITLE_H, INFO_H, DAYS_H = 22, 18, 14
local CELL_W, CELL_H, GX
local view = "month"
local cv, list
local year, month = 2026, 1
local sel = { y = 2026, m = 1, d = 1 }
local today_n                              -- today as a day number (days since 1970)
local period = {}                          -- day number -> true, for every marked period day
local cfg = { cycle = 28, plen = 5, widget = "discreet" }
local est                                  -- worked-out estimate, see estimate()
local dirty_draw, dirty_file, file_ms = true, false, 0
local widget_key, pending_ok, ok_ms = "", false, -1e9

-- ---------- dates (as in the Calendar) ----------
local function days_of(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  return era * 146097 + yoe * 365 + yoe // 4 - yoe // 100 + doy - 719468
end
local function from_days(n)                                 -- day number -> y, m, d
  n = n + 719468
  local era = (n >= 0 and n or n - 146096) // 146097
  local doe = n - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local d = doy - (153 * mp + 2) // 5 + 1
  local m = mp < 10 and mp + 3 or mp - 9
  return yoe + era * 400 + (m <= 2 and 1 or 0), m, d
end
local function wday(n) return (n + 3) % 7 + 1 end           -- 1 = Monday
local function month_len(y, m)
  if m == 2 then return ((y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0) and 29 or 28 end
  return (m == 4 or m == 6 or m == 9 or m == 11) and 30 or 31
end
local function add_months(y, m, n) local k = y * 12 + (m - 1) + n; return k // 12, k % 12 + 1 end
local function sel_n() return days_of(sel.y, sel.m, sel.d) end
local function short_date(n)
  local y, m, d = from_days(n)
  return SHORT_DAY[wday(n)] .. " " .. d .. " " .. MONTHS[m]:sub(1, 3)
end
local function n_days(k) return k == 1 and "1 day" or (k .. " days") end

local function read_today()
  local t = sys.datetime and sys.datetime()
  if t and t.year and t.year >= 2000 then today_n = days_of(t.year, t.month, t.day); return true end
  today_n = today_n or days_of(2026, 1, 1)
  return false
end

-- ---------- the estimate ----------
-- runs of marked days are periods; the first day of each is a cycle start
local function starts_and_lengths()
  local days = {}
  for n in pairs(period) do days[#days + 1] = n end
  table.sort(days)
  local starts, lens = {}, {}
  for i, n in ipairs(days) do
    if i == 1 or n ~= days[i - 1] + 1 then starts[#starts + 1] = n; lens[#lens + 1] = 1
    else lens[#lens] = lens[#lens] + 1 end
  end
  return starts, lens
end

local function estimate()
  local starts, lens = starts_and_lengths()
  local e = { starts = starts, cycle = cfg.cycle, plen = cfg.plen, cycles = 0 }
  -- average of the last 6 cycles, leaving out gaps that look like a missed log (over 60 days)
  local sum, k = 0, 0
  for i = #starts, 2, -1 do
    local c = starts[i] - starts[i - 1]
    if c >= 15 and c <= 60 then sum, k = sum + c, k + 1 end
    if k == 6 then break end
  end
  if k > 0 then e.cycle, e.cycles = floor(sum / k + 0.5), k end
  local ps, pk = 0, 0
  for i = #lens, max(1, #lens - 5), -1 do
    if lens[i] <= 10 then ps, pk = ps + lens[i], pk + 1 end
  end
  if pk > 0 then e.plen = max(1, floor(ps / pk + 0.5)) end
  e.last = starts[#starts]
  if e.last then
    e.next = e.last + e.cycle
    -- the period you're in, if today is marked
    if period[today_n] then
      local s = today_n
      while period[s - 1] do s = s - 1 end
      e.day_of = today_n - s + 1
    end
  end
  est = e
end

-- estimated period days: the next three cycles from the last start, never before today
local function predicted(n)
  if not (est and est.next) or period[n] then return false end
  local first = est.next
  if first < today_n and not est.day_of then first = today_n end    -- late: show it from today
  for c = 0, 2 do
    local s = (c == 0) and first or est.next + c * est.cycle
    if n >= s and n < s + est.plen then return true end
  end
  return false
end

local function status()
  if not today_n then return "Clock not set yet", GREY end
  if not (est and est.last) then return "Tap the day your last period started", DARKRED end
  if est.day_of then return "Period day " .. est.day_of, RED end
  local d = est.next - today_n
  if d > 0 then return "Next period in " .. n_days(d) .. " (about " .. short_date(est.next) .. ")", DARKRED end
  if d == 0 then return "Next period expected today", RED end
  return "Expected " .. n_days(-d) .. " ago (" .. short_date(est.next) .. ")", RED
end

-- ---------- file: one YYYYMMDD line per period day ----------
local function load_days()
  period = {}
  local data = fs and fs.read and fs.read(FILE)
  if data then
    for y, m, d in data:gmatch("(%d%d%d%d)(%d%d)(%d%d)") do
      period[days_of(tonumber(y), tonumber(m), tonumber(d))] = true
    end
  end
  cfg.cycle = min(max(tonumber(store.get("cyc", 28)) or 28, 20), 45)
  local wm = tostring(store.get("wg", "discreet"))
  cfg.widget = (wm == "shown" or wm == "hidden") and wm or "discreet"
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
  local days = {}
  for n in pairs(period) do days[#days + 1] = n end
  table.sort(days)
  local out = {}
  local y, m, d
  for i, n in ipairs(days) do                                -- the day after the last one needs no working out
    if n - 1 == days[i - 1] and d < 28 then d = d + 1 else y, m, d = from_days(n) end
    out[i] = y * 10000 + m * 100 + d .. ""
  end
  return app.lines(out)
end

local function changed()                                    -- after any edit: save soon, redraw
  dirty_file, dirty_draw, widget_key = true, true, ""
  estimate()
end

local function save_days()                                  -- one write a second at most: retry
  if not dirty_file or not (fs and fs.write) then return end
  local now = sys.millis()
  if now - file_ms < 1200 then return end
  file_ms = now
  if next(period) == nil and fs.remove then fs.remove(FILE); dirty_file = false
  elseif fs.write(FILE, file_text()) then dirty_file = false end
end

-- ---------- the month page ----------
local function cell_xy(i) return GX + (i % 7) * CELL_W, TITLE_H + INFO_H + DAYS_H + (i // 7) * CELL_H end
local function page_first() return days_of(year, month, 1) - (wday(days_of(year, month, 1)) - 1) end

local function draw_menu_btn()                               -- drawn, not a widget: on_tap checks it
  cv:rect(W - 46, 2, 42, 18, 0x2A323C, true, 6)
  cv:text(W - 25 - ui.text_w("Menu", 12) // 2, 4, "Menu", PAPER, 12)
end

local function draw_month()
  cv:fill(PAPER)
  local title = MONTHS[month] .. " " .. year
  local tw = ui.text_w(title, 14)
  cv:text(26, 3, title, DARKRED, 14)
  cv:text(8, 3, "<", RED, 14)
  cv:text(34 + tw, 3, ">", RED, 14)
  draw_menu_btn()
  local st, sc = status()
  cv:text(8, TITLE_H + 1, st, sc, 12)
  cv:rect(0, TITLE_H + INFO_H, W, DAYS_H, RED, true, 0)
  for c = 1, 7 do
    cv:text(GX + (c - 1) * CELL_W + (CELL_W - ui.text_w(DAYS[c], 10)) // 2, TITLE_H + INFO_H + 1, DAYS[c], PAPER, 10)
  end
  local first = page_first()
  local in_month_lo, in_month_hi = days_of(year, month, 1), days_of(year, month, month_len(year, month))
  for i = 0, 41 do
    local n = first + i
    local x, y = cell_xy(i)
    local out = n < in_month_lo or n > in_month_hi
    local _, _, d = from_days(n)
    local num, col = tostring(d), out and GREY or INK
    if period[n] then
      cv:rect(x + 1, y + 1, CELL_W - 1, CELL_H - 1, out and PINK or RED, true, 0)
      col = PAPER
    elseif predicted(n) then
      cv:rect(x + 1, y + 1, CELL_W - 1, CELL_H - 1, PINK, true, 0)
      cv:rect(x + 3, y + 3, CELL_W - 5, CELL_H - 5, RED, false, 3)
      col = out and GREY or DARKRED
    elseif out then
      cv:rect(x, y, CELL_W, CELL_H, SHADE, true, 0)
    end
    cv:text(x + (CELL_W - ui.text_w(num, 12)) // 2, y + (CELL_H - 15) // 2, num, col, 12)
    if n == today_n then                                    -- today: a blue dot under the number
      cv:circle(x + CELL_W // 2, y + CELL_H - 5, 3, period[n] and PAPER or SEL)
    end
  end
  local gy = TITLE_H + INFO_H + DAYS_H
  for r = 0, 6 do cv:line(GX, gy + r * CELL_H, GX + 7 * CELL_W, gy + r * CELL_H, RED) end
  for c = 0, 7 do cv:line(GX + c * CELL_W, gy, GX + c * CELL_W, gy + 6 * CELL_H, RED) end
  local si = sel_n() - first
  if si >= 0 and si <= 41 then
    local x, y = cell_xy(si)
    cv:rect(x + 1, y + 1, CELL_W - 1, CELL_H - 1, SEL, false, 0)
    cv:rect(x + 2, y + 2, CELL_W - 3, CELL_H - 3, SEL, false, 0)
  end
end

local function show_month(y, m) year, month, dirty_draw = y, m, true end
local function select_n(n)
  local y, m, d = from_days(n)
  sel = { y = y, m = m, d = d }
  if y ~= year or m ~= month then show_month(y, m) end
  dirty_draw = true
end
local function turn(k)
  local y, m = add_months(year, month, k)
  show_month(y, m)
  sel = { y = y, m = m, d = min(sel.d, month_len(y, m)) }
end
local function go_today() read_today(); select_n(today_n) end

-- ---------- screens ----------
local open_month, open_day, open_menu, sync_input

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

open_month = function()
  new_screen("month")
  dirty_draw = true
  sync_input()
end

open_day = function()
  new_screen("day")
  local n = sel_n()
  local sub
  if period[n] then
    local s = n
    while period[s - 1] do s = s - 1 end
    sub = "Period day " .. (n - s + 1)
  elseif predicted(n) then sub = "Estimated period day"
  elseif n > (today_n or n) then sub = "In the future"
  end
  heading(LONG_DAY[wday(n)] .. " " .. sel.d .. " " .. MONTHS[sel.m] .. " " .. sel.y, sub)
  make_list()
  if not period[n] then
    list:add("Period started", function()                  -- marks your usual length from here
      for k = 0, (est and est.plen or cfg.plen) - 1 do
        if k > 0 and period[n + k] then break end           -- stop at the next marked period
        period[n + k] = true
      end
      changed(); open_month()
    end)
    list:add("Mark just this day", function() period[n] = true; changed(); open_month() end)
  else
    list:add("Period ended", function()                    -- this day is the last: clear the rest
      local k = n + 1
      while period[k] do period[k] = nil; k = k + 1 end
      changed(); open_month()
    end)
    list:add("Not a period day", function() period[n] = nil; changed(); open_month() end)
  end
  list:add("Menu >", function() open_menu() end)
  list:add("< Back", open_month)
  sync_input()
end

local function draw_stats()
  cv:rect(8, 30, 140, H - 38, LISTBG, true, 10)
  local y = 38
  local function line(t, c) cv:text(16, y, t, c or C.text, 12); y = y + 16 end
  cv:text(16, y, "Average cycle", C.sub or GREY, 12); y = y + 16
  cv:text(16, y, n_days(est.cycle), PAPER, 16); y = y + 22
  line(est.cycles > 0 and ("from " .. est.cycles .. (est.cycles == 1 and " cycle" or " cycles")) or "(no history yet)", C.sub)
  y = y + 6
  cv:text(16, y, "Period length", C.sub or GREY, 12); y = y + 16
  cv:text(16, y, n_days(est.plen), PAPER, 16); y = y + 22
  if est.last then line("Last: " .. short_date(est.last), C.sub) end
  if est.next then line("Next: " .. short_date(est.next), C.sub) end
end

local function widget_label() return "Widget: " .. cfg.widget end
local function cycle_label() return "Cycle if no history: " .. cfg.cycle end

local publish
open_menu = function(page)
  new_screen("menu")
  cv:fill(PAPER)
  cv:rect(0, 0, W, 26, RED, true, 0)
  if page == "wipe" then
    cv:text(8, 4, "Delete all data?", PAPER, 16)
    local y = 40
    for _, t in ipairs({ "This clears every marked day", "and your settings from this", "device. It can't be undone." }) do
      cv:text(10, y, t, INK, 14); y = y + 20
    end
    make_list(2)
    list:add("No, keep it", function() open_menu() end)
    list:add("Yes, delete everything", function()
      period = {}
      cfg.cycle, cfg.widget = 28, "discreet"
      store.set("cyc", ""); store.set("wg", "")
      if fs and fs.remove then fs.remove(FILE) end
      dirty_file = false
      estimate(); widget_key = ""
      if caps.widget and wada.widget and wada.widget.clear then wada.widget.clear() end
      open_month()
    end)
    sync_input()
    return
  end
  cv:text(8, 4, "Menu", PAPER, 16)
  list_area(26)
  draw_stats()
  place_list(156, 30)                                        -- beside the figures: it runs off the right edge
  list:add("Help", function() open_menu("help") end)
  list:add(cycle_label(), function()                        -- 20..45, steps of 1, wraps round
    cfg.cycle = cfg.cycle >= 45 and 20 or cfg.cycle + 1
    store.set("cyc", tostring(cfg.cycle))
    estimate(); widget_key = ""
    list:set(2, cycle_label())
  end)
  list:add(widget_label(), function()
    local i = 1
    for k, m in ipairs(WIDGET_MODES) do if m == cfg.widget then i = k end end
    cfg.widget = WIDGET_MODES[i % #WIDGET_MODES + 1]
    store.set("wg", cfg.widget)
    widget_key = ""
    publish()
    list:set(3, widget_label())
  end)
  list:add("Delete all data", function() open_menu("wipe") end)
  list:add("< Back", open_month)
  sync_input()
end

-- the help page shares the menu's frame
local HELP = {
  "Tap the day a period started and pick Period started: it marks your usual length.",
  "Ended early? Tap the last day: Period ended. Tap any day to add or clear it.",
  "Pink outlined days are estimates from your last 6 cycles. Estimates only: not for contraception or medical use.",
  "Everything stays on this device. Nothing is sent.",
}
local open_help
open_help = function()
  new_screen("help")
  heading("Help")
  local y = 30
  for _, para in ipairs(HELP) do
    local line = ""
    for word in para:gmatch("%S+") do
      local try = line == "" and word or (line .. " " .. word)
      if ui.text_w(try, 12) > W - 20 and line ~= "" then cv:text(10, y, line, INK, 12); y = y + 15; line = word
      else line = try end
    end
    cv:text(10, y, line, INK, 12); y = y + 17
  end
  make_list(1)
  list:add("< Back", function() open_menu() end)
  sync_input()
end
do                                                          -- route Menu > Help to the help page
  local menu = open_menu
  open_menu = function(page) if page == "help" then open_help() else menu(page) end end
end

-- ---------- home widget ----------
publish = function()
  if not (caps.widget and wada.widget) then return end
  if cfg.widget == "hidden" then
    if widget_key ~= "hidden" then
      if wada.widget.clear then wada.widget.clear() else wada.widget.set({ title = "", value = "", line = "" }) end
      widget_key = "hidden"
    end
    return
  end
  local discreet = cfg.widget == "discreet"
  local value, line
  if not (est and est.last) then value, line = "-", discreet and "No data yet" or "Log a period to start"
  elseif est.day_of then value, line = "Day " .. est.day_of, discreet and "" or "of your period"
  else
    local d = est.next - today_n
    if d >= 0 then
      value = d == 0 and "Today" or n_days(d)
      line = d == 0 and (discreet and "" or "Period expected today") or (discreet and "" or "until your next period (est.)")
    else
      value, line = n_days(-d) .. " late", discreet and "" or "Period expected " .. short_date(est.next)
    end
  end
  local title = discreet and "Cycle" or "Period tracker"
  local k = title .. value .. line
  if k == widget_key then return end                        -- the widget is a file: only on change
  if wada.widget.set({ title = title, value = value:sub(1, 15), line = line:sub(1, 47) }) ~= false then widget_key = k end
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  CELL_W = W // 7
  GX = (W - CELL_W * 7) // 2
  CELL_H = (H - TITLE_H - INFO_H - DAYS_H - 1) // 6
  read_today()
  load_days()
  estimate()
  go_today()
  open_month()
  wada.timer.every(250)
end

local frame = 0
function app.on_tick()
  tap_tick(view)
  frame = frame + 1
  if pending_ok then pending_ok = false; if view == "month" then open_day() end end
  save_days()
  if frame % 240 == 1 then                                  -- once a minute: a new day?
    local was = today_n
    read_today()
    if today_n ~= was then estimate(); dirty_draw = true end
    publish()
  end
  if view == "month" and dirty_draw then dirty_draw = false; draw_month() end
end

local function handle_input(ev)
  if tap_input(ev, view) then return end
  if view ~= "month" then return end
  local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
  if type(d) == "string" and #d == 1 then d = d:lower() end
  -- OK on a d-pad board arrives as down, up and "enter": count it once, and open the day on the
  -- next tick so the rest of the press can't pick a row there by itself
  local ok = d == "enter" or (not TOUCH and ev.type == "up")
  if ok then
    local now = sys.millis()
    if now - ok_ms >= 400 then ok_ms = now; pending_ok = true end
    return
  end
  if d == "left" then select_n(sel_n() - 1)
  elseif d == "right" then select_n(sel_n() + 1)
  elseif d == "up" then select_n(sel_n() - 7)
  elseif d == "down" then select_n(sel_n() + 7)
  elseif d == "," or d == "[" then turn(-1)
  elseif d == "." or d == "]" then turn(1)
  elseif d == "t" then go_today()
  elseif d == "l" or d == "m" then open_menu()
  end
end
app.on_input = handle_input

sync_input = function()
  if TOUCH then return end
  local want = handle_input
  if view ~= "month" then want = nil end
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  if view ~= "month" then return end
  if ev.y < TITLE_H then
    if ev.x > W - 50 then open_menu(); return end           -- the Menu button
    local tw = ui.text_w(MONTHS[month] .. " " .. year, 14)
    if ev.x < 24 then turn(-1) elseif ev.x > 26 + tw then turn(1) else go_today() end
    return
  end
  local gy = TITLE_H + INFO_H + DAYS_H
  if ev.y < gy then return end
  local c, r = (ev.x - GX) // CELL_W, (ev.y - gy) // CELL_H
  if c < 0 or c > 6 or r < 0 or r > 5 then return end
  select_n(page_first() + r * 7 + c)
  open_day()
end

function app.on_close()
  if dirty_file and fs and fs.write then fs.write(FILE, file_text()) end
end

return app
