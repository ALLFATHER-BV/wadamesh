-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- meshlog.lua: Meshlog. A radio log book for licensed amateurs on a MeshCore channel (#qrz).
--
-- The channel is shown as a chat. Long-press a message (or OK on it) to work that station: the
-- callsign, locator and codes fill themselves in. Each side sends the other a random 4-character
-- code and has to send back the one it got, so a contact is logged only when messages have
-- really made it both ways. Four short lines, readable by anyone, app or not:
--   CQ DE Q0MAX IO84LK                      Max calls
--   Q0MAX DE Q7OTR IO83 K2P7 NAME Otter     Otter answers, with a code
--   Q7OTR DE Q0MAX IO84LK R K2P7 4M9X NAME Max    Max sends it back, with a code of their own
--   Q0MAX DE Q7OTR R 4M9X 73                Otter sends that back: logged on both sides
-- The name is optional. The app does the codes by itself and doesn't show them.
-- A line sent again ends in #2, #3 ... (the firmware refuses the same text twice in 10 min).
-- The codes prove the path, not who somebody is: the channel is open and anyone can read them.
-- Repeaters count: each entry keeps how many the message came through (0 = heard direct).
-- The map is a colouring sheet: each 6-character square you've worked (IO80SP, about 5 km) gets a
-- pin and a coloured outline, one colour per station; long-press it (or OK with the crosshair on
-- it) for the stats and who you've worked there.
--
-- Nothing is sent unless you pick it, and only contact lines: there's no plain chat. The app hears
-- the channel only while it's open, and only with Settings > App permissions > Meshlog > Read channel messages turned on.
-- Your callsign, name and locator go out on an open channel. Locators stop at 6 characters (about
-- 5 km); Settings can cut yours to 4 (about 100 km).
-- Keys: arrows/trackball pick a message, OK opens it. C CQ, M map, B log book,
-- I contacts in progress, F all/mine, L menu. No touch screen: Right menu, Left map.
-- Kept on this device: log.txt (the book, one line a contact), state.txt (chat, contacts in progress).
-- Install: /meshcomod/apps/meshlog.lua (+ meshlog.json) on the SD card.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local fs, geo = wada.fs, wada.geo
local C = ui.colors
local caps = sys.caps()
local TOUCH = caps.touch ~= false
local floor, min, max = math.floor, math.min, math.max

-- Touch without app.on_tap (firmware beta_112 and older): rebuild taps from "down" and "up", and
-- fire them on the next tick, only on the screen they began on, never for an OK/trackball click.
local tapfb = { on = TOUCH and not caps.tap, enter = -1e9 }
local function tap_input(ev, scr)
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

-- ---------- look ----------
local BG, PANEL, MINE, OTHER, TOME = 0x0D121B, 0x060A18, 0x17324A, 0x1B2230, 0x3A3217
local GOLD, CYAN, WHITE, GREY = 0xFFC94A, 0x5FD7E8, 0xFFFFFF, 0x8A919C
local GOOD, WARN = C.good or 0x4CD964, C.warn or 0xE8A33D
local LISTBG = C.panel or 0x16191F
local PALETTE = { 0xFF6B6B, 0x4DD07A, 0x5AA9FF, 0xFFC94A, 0xC58BFF, 0xFF9F5A, 0x3DD6C6, 0xFF7FC4,
  0xB6E05A, 0x8FA6FF, 0xE8E05A, 0xD9A273 }
local LEVELS = {                         -- grid levels: characters, degrees lon / lat, line colour
  { n = 2, dlon = 20,     dlat = 10,     col = 0x9A5A44 },
  { n = 4, dlon = 2,      dlat = 1,      col = 0x8C7440 },
  { n = 6, dlon = 1 / 12, dlat = 1 / 24, col = 0x4A7F5C },
}

-- ---------- limits ----------
local SMALL = caps.tap == nil             -- before beta_113 an app gets half the memory
local CHAT_MAX, QSO_MAX = SMALL and 30 or 40, 30
-- the log keeps the latest contacts: when it's full the oldest is cleared by itself. A file is
-- read back 32 KB at most.
local LOG_MAX, LOG_BYTES = SMALL and 150 or 450, SMALL and 12000 or 30000
-- Long texts are joined this way: table.concat asks for its room without clearing up first, so
-- near the memory limit it can fail with plenty to clear.
function app.join(t, a, b)
  a, b = a or 1, b or #t
  if a >= b then return t[a] or "" end
  local m = (a + b) // 2
  return app.join(t, a, m) .. app.join(t, m + 1, b)
end
app.gone = 0                             -- how many went that way, so stations keep their colours
app.can_export = fs and fs.export and caps.export ~= false or false
local QUIET_S = 1800                      -- no reply for this long: a contact drops off the list
local AGAIN_MS = 60000                   -- before the same line may be sent again
local CQ_GAP_S = 600
local LOG_FILE, STATE_FILE, ADIF_FILE, ROUTE_FILE = "log.txt", "state.txt", "meshlog.adi", "routes.txt"

-- ---------- state ----------
local W, H = 320, 216
local view, cv, list = "chat", nil, nil
local me = { call = nil, name = nil, loc = nil, prec = 6 }   -- loc: typed in by hand, else from the position
local chan
local chat = {}                          -- { ts, h = hops, me = bool, who, t, p = parsed line }
local feed, only_mine = {}, false        -- the messages on show: all, or just CQs and what's for you
local sel, bot, top_vis = nil, 0, 1      -- in the feed: the picked message, the lowest shown, the highest
local qsos = {}                          -- contacts in progress, newest last
-- a full book as tables filled the memory an app gets, so it stays one text, just as in log.txt
app.book = ""                            -- a line a contact, oldest first
local log = {}                           -- where each line starts in it
local stations, n_stations = {}, 0       -- callsign -> its latest line
local squares, n_squares = {}, 0         -- locator -> who was last worked there
local loading                            -- what's left of log.txt to read: a full book takes a few ticks
local routes_dirty = false
app.routes = "\n"                        -- the repeaters between, theirs first: "CALL c5,12" lines, as in routes.txt
local log_new, log_rewrite = {}, false   -- lines waiting to be written
local state_dirty_ms, file_ms = nil, 0
local dirty = true
local outbox, out_next_ms, out_wait = {}, 0, nil
local perm_said_ms, cq_ts = -1e9, 0
local heard_ever, send_state = false, "untried"
local pending_ok, ok_ms = false, -1e9
local export                             -- { i, n } while the ADIF file is being written
local mapv
local mp = { zoom = 10, pan = true, dirty = true, tiles_ms = 0 }   -- the map page
local open_chat, open_msg, open_contact, open_contacts, open_menu, open_settings, open_chan, open_help
local refeed, find_q, drop_q
local open_book, open_station, open_map, open_square, open_cq, sync_input, draw_chat

-- ---------- small helpers ----------
local function cut8(s, n)                -- at most n bytes, never half a UTF-8 character
  if #s <= n then return s end
  while n > 0 and (s:byte(n + 1) or 0) & 0xC0 == 0x80 do n = n - 1 end
  return s:sub(1, n)
end
local function clean(s, n)
  s = tostring(s or ""):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return cut8(s, n)
end
local function now_s() return (sys.epoch and sys.epoch()) or 0 end
local function toast(m) if sys.toast then sys.toast(m) end end
local function touch_state(ms) local t = sys.millis() + ms; if not state_dirty_ms or t < state_dirty_ms then state_dirty_ms = t end end

local function snippet(s, w, size)
  if ui.text_w(s, size) <= w then return s end
  local lo, hi = 1, #s
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if ui.text_w(cut8(s, mid) .. ".", size) <= w then lo = mid else hi = mid - 1 end
  end
  return cut8(s, lo) .. "."
end

local function wrap_lines(text, w, size, most)
  local out, line = {}, ""
  for word in text:gmatch("%S+") do
    while ui.text_w(word, size) > w and #word > 1 do         -- a word wider than the line
      local n = #word
      while n > 1 and ui.text_w(cut8(word, n), size) > w do n = n * 3 // 4 end
      local part = cut8(word, n)
      if part == "" then break end
      if line ~= "" then out[#out + 1] = line; line = "" end
      out[#out + 1] = part; word = word:sub(#part + 1)
    end
    local try = line == "" and word or (line .. " " .. word)
    if ui.text_w(try, size) > w and line ~= "" then out[#out + 1] = line; line = word else line = try end
  end
  if line ~= "" then out[#out + 1] = line end
  if #out > most then
    for i = #out, most + 1, -1 do out[i] = nil end
    out[most] = snippet(out[most] .. " ...", w, size)
  end
  if #out == 0 then out[1] = "" end
  return out
end

-- seconds since 1970 -> UTC y, m, d, h, min (Howard Hinnant's civil_from_days)
local function utc(ts)
  local days, sec = ts // 86400, ts % 86400
  local z = days + 719468
  local era = z // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mo = (5 * doy + 2) // 153
  local d, m = doy - (153 * mo + 2) // 5 + 1, mo < 10 and mo + 3 or mo - 9
  return yoe + era * 400 + (m <= 2 and 1 or 0), m, d, sec // 3600, sec % 3600 // 60
end
local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local function when(ts, short)
  if ts <= 0 then return "no clock" end
  local y, m, d, h, mi = utc(ts)
  if short then return string.format("%02d:%02d", h, mi) end
  return string.format("%d %s %d %02d:%02d UTC", d, MON[m], y, h, mi)
end
local function via(h) return h == nil and "" or h == 0 and "direct" or ("via " .. h) end
local function via_long(h)
  return h == nil and "path not known" or h == 0 and "heard direct" or ("via " .. h .. (h == 1 and " repeater" or " repeaters"))
end

-- ---------- callsigns and locators ----------
-- prefix, a digit, a suffix ending in a letter: G4ABC, 2E0ABC, 3DA0XYZ, W1AW; with F/ in front or
-- /P, /M, /MM, /QRP, /7 ... behind
local function call_core(s)
  return #s >= 3 and #s <= 8 and (s:match("^%w%w?%d%w*%a$") or s:match("^%w%w%w%d%w*%a$")) ~= nil
     and s:match("^%d%d") == nil and s:match("%a.*%d") ~= nil
end
local function call_ok(s)
  if type(s) ~= "string" or #s > 13 or s:find("[^A-Z0-9/]") then return false end
  local a, b, c = s:match("^([^/]+)/?([^/]*)/?([^/]*)$")
  if not a or s:sub(-1) == "/" or s:find("//", 1, true) then return false end
  if b == "" then return call_core(a) end
  if call_core(a) and #b <= 4 then return c == "" or (#c <= 4 and #b <= 4) end
  return #a <= 4 and call_core(b) and #c <= 4               -- F/G4ABC, F/G4ABC/P
end
local function loc_ok(s)
  return type(s) == "string" and (s:match("^[A-R][A-R]%d%d$") or s:match("^[A-R][A-R]%d%d[A-X][A-X]$")) ~= nil
end
local function code_ok(s) return type(s) == "string" and s:match("^[A-Z2-9][A-Z2-9][A-Z2-9][A-Z2-9]$") ~= nil end

local ALPHA = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"      -- no I, O, 0 or 1: they get misread
local function new_code()
  local t = {}
  for i = 1, 4 do local k = sys.random(1, #ALPHA); t[i] = ALPHA:sub(k, k) end
  return table.concat(t)
end

local function maiden(lat, lon, n)
  lat = min(max(lat, -90), 89.999999)
  lon = ((lon + 180) % 360) - 180
  local X, Y = floor((lon + 180) * 12), floor((lat + 90) * 24)
  return (string.char(65 + X // 240, 65 + Y // 240) .. (X % 240) // 24 .. (Y % 240) // 24
      .. string.char(65 + X % 24, 65 + Y % 24)):sub(1, n or 6)
end
-- south-west corner and size of a locator's square, in degrees
local function loc_box(s)
  local b = function(i) return s:byte(i) end
  local lon, lat = (b(1) - 65) * 20 - 180 + (b(3) - 48) * 2, (b(2) - 65) * 10 - 90 + (b(4) - 48)
  if #s >= 6 then return lat + (b(6) - 65) / 24, lon + (b(5) - 65) / 12, 1 / 24, 1 / 12 end
  return lat, lon, 1, 2
end
local function loc_mid(s) local a, o, h, w = loc_box(s); return a + h / 2, o + w / 2 end

local function dist(a1, o1, a2, o2)
  if geo and geo.distance then return geo.distance(a1, o1, a2, o2) end
  local dy = (a2 - a1) * 111320
  local dx = (o2 - o1) * 111320 * math.cos(math.rad(a1))
  return math.sqrt(dx * dx + dy * dy)
end
local CARD = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }
local function bearing(a1, o1, a2, o2)
  local d = geo and geo.bearing and geo.bearing(a1, o1, a2, o2)
    or (math.deg(math.atan((o2 - o1) * math.cos(math.rad(a1)), a2 - a1)) + 360) % 360
  return CARD[floor((d % 360) / 45 + 0.5) % 8 + 1]
end

local function position()
  local g = sys.gps and sys.gps()
  if g and g.lat_e6 and (g.lat_e6 ~= 0 or g.lon_e6 ~= 0) then return g.lat_e6 / 1e6, g.lon_e6 / 1e6, "GPS" end
  local s = mesh and mesh.self and mesh.self()
  if s and s.lat_e6 and s.lat_e6 ~= 0 then return s.lat_e6 / 1e6, s.lon_e6 / 1e6, "set position" end
end
local function my_loc()                  -- the locator that goes on air, and where it came from
  if me.loc then return me.loc:sub(1, me.prec), "typed in" end
  local a, o, src = position()
  if a then return maiden(a, o, me.prec), src end
end
local function how_far(loc, mine)        -- "64 km SE", between square centres
  mine = mine or my_loc()
  if not mine or not loc or mine == loc then return nil end
  local a1, o1 = loc_mid(mine)
  local a2, o2 = loc_mid(loc)
  return floor(dist(a1, o1, a2, o2) / 1000 + 0.5) .. " km " .. bearing(a1, o1, a2, o2)
end

-- ---------- the lines on air ----------
function app.name_of(s)                                      -- a name as it goes on air, or nil
  s = clean((tostring(s or ""):gsub("[^%w%-'%. \128-\255]", ""):gsub("%s+", " ")), 16)
  return s ~= "" and s or nil
end
-- a line -> { k = "cq" / "call" / "conf" / "final", de, to, loc, r = code sent back, code, name }, or nil
local function parse(t)
  if type(t) ~= "string" or #t > 100 then return nil end
  local again = t:match("%s#%d+%s*$")
  if again then t = t:sub(1, -#again - 1) end                -- sent again
  local body, name = t:match("^(.-)%s+[Nn][Aa][Mm][Ee]%s+(.+)$")
  if body then t, name = body, app.name_of(name) end
  local w = {}
  for x in t:upper():gmatch("%S+") do w[#w + 1] = x; if #w > 8 then return nil end end
  if w[1] == "CQ" then
    if #w == 4 and w[2] == "DE" and call_ok(w[3]) and loc_ok(w[4]) then return { k = "cq", de = w[3], loc = w[4] } end
    return nil
  end
  if #w < 5 or w[2] ~= "DE" or not call_ok(w[1]) or not call_ok(w[3]) then return nil end
  local p = { to = w[1], de = w[3], name = name, again = again and true or nil }
  if #w == 5 and loc_ok(w[4]) and code_ok(w[5]) then p.k, p.loc, p.code = "call", w[4], w[5]; return p end
  if #w == 7 and loc_ok(w[4]) and w[5] == "R" and code_ok(w[6]) and code_ok(w[7]) then
    p.k, p.loc, p.r, p.code = "conf", w[4], w[6], w[7]; return p
  end
  if #w == 6 and w[4] == "R" and code_ok(w[5]) and w[6] == "73" then p.k, p.r = "final", w[5]; return p end
end

local function line_for(kind, q, loc)
  if kind == "cq" then return "CQ DE " .. me.call .. " " .. loc end
  local s = q.call .. " DE " .. me.call .. " "
  local name = me.name and " NAME " .. me.name or ""
  if kind == "call" then s = s .. loc .. " " .. q.mine .. name
  elseif kind == "conf" then s = s .. loc .. " R " .. q.theirs .. " " .. q.mine .. name
  else s = s .. "R " .. q.theirs .. " 73" end
  return s
end

function app.say(m)                                          -- a message as shown: a contact line without its codes
  local p = m.p
  if not p or p.k == "cq" then return m.t end
  return p.to .. " DE " .. p.de .. (p.loc and " " .. p.loc or "") .. (p.k == "conf" and ", confirmed" or p.k == "final" and ", 73" or "")
    .. (p.name and ", name " .. p.name or "") .. (p.again and " (again)" or "")
end
function app.who(call, name) return name and name .. " (" .. call .. ")" or call end

-- ---------- the log ----------
local function index_one(i)
  local call, loc = app.book:match("^%d+ (%S+) (%S+)", log[i])
  if not stations[call] then n_stations = n_stations + 1 end
  stations[call] = i
  if loc_ok(loc) then
    if not squares[loc] then n_squares = n_squares + 1 end
    squares[loc] = call
  end
end
local function col_of(call) local i = stations[call]; return i and PALETTE[(i - 1 + app.gone) % #PALETTE + 1] or WHITE end

local function log_line(e)
  return table.concat({ e.ts, e.call, e.loc or "-", e.h or "-", e.mine, e.theirs, e.my_call or "-", e.my_loc or "-", e.name }, " ")   -- the name last: it may have spaces
end
local function int(s) return s and math.tointeger(tonumber(s)) or nil end

local function entry(i)                                      -- line i, unpacked
  local ts, call, loc, h, mine, theirs, mc, ml, name = app.book:match("^(%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) ?([^\n]*)", log[i])
  return { ts = int(ts) or 0, call = call, loc = loc_ok(loc) and loc or nil, h = int(h), mine = mine, theirs = theirs,
    my_call = mc ~= "-" and mc or nil, my_loc = loc_ok(ml) and ml or nil, name = name ~= "" and name or nil }
end
-- the contacts with one station, or in one square: how many, first, last, best path, and who
local function sum_up(call, loc)
  local t, seen = { n = 0, who = {} }, {}
  for i = #log, 1, -1 do                                     -- latest first
    local ts, c, l, h = app.book:match("^(%d+) (%S+) (%S+) (%S+)", log[i])
    if c == call or l == loc then
      ts, h = int(ts) or 0, int(h)
      t.n, t.first, t.last = t.n + 1, ts, t.last or ts
      if h and (not t.h or h < t.h) then t.h = h end
      if not t.loc and loc_ok(l) then t.loc = l end
      local w = seen[c]
      if not w then w = { call = c, n = 0 }; seen[c] = w; t.who[#t.who + 1] = w end
      w.n = w.n + 1
      if h and (not w.h or h < w.h) then w.h = h end
    end
  end
  return t
end

local function drop_entry(i)                                 -- take line i out, touching only what it changes
  local b, from = app.book, log[i]
  local call, loc = b:match("^%d+ (%S+) (%S+)", from)
  local after = b:find("\n", from, true) + 1
  app.book = from == 1 and b:sub(after) or b:sub(1, from - 1) .. b:sub(after)
  table.remove(log, i)
  for k = i, #log do log[k] = log[k] - (after - from) end
  for c, k in pairs(stations) do if k > i then stations[c] = k - 1 end end
  local at
  for k = #log, 1, -1 do if app.book:match("^%d+ (%S+)", log[k]) == call then at = k; break end end
  stations[call] = at
  if not at then n_stations = n_stations - 1 end
  if squares[loc] then
    local w = sum_up(nil, loc).who[1]
    squares[loc] = w and w.call
    if not w then n_squares = n_squares - 1 end
  end
  log_rewrite, mp.dirty = true, true
end

local function route_of(path)                                -- m.path as text; at most 40 characters are kept
  if type(path) ~= "table" or #path == 0 then return nil end
  for n = 6, 2, -2 do
    local t = {}
    for i, x in ipairs(path) do t[i] = tostring(x):lower():match("^%x+$") and tostring(x):lower():sub(1, n) or "00" end
    local s = table.concat(t, ",")
    if #s <= 40 then return s end
  end
end
function app.route(call)
  local _, e = app.routes:find("\n" .. call .. " ", 1, true)
  return e and app.routes:match("^[%x,]+", e + 1)
end
function app.set_route(call, path)                           -- no path: forget it
  if app.route(call) == path then return end
  local b = app.routes
  local a, e = b:find("\n" .. call .. " ", 1, true)
  if a then b = b:sub(1, a) .. b:sub(b:find("\n", e, true) + 1) end
  app.routes, routes_dirty = path and b .. call .. " " .. path .. "\n" or b, true
end

local function load_step()                                   -- 150 lines at a time, then the routes
  local b = app.book
  if loading.at > #b then
    if not loading.routes then
      loading.routes = true
      if loading.bad then                                    -- some lines are no use: keep the rest
        local o, from = {}, 1
        for i, at in ipairs(log) do o[i] = b:match("^[^\n]*\n", at) end
        for i, l in ipairs(o) do log[i] = from; from = from + #l end
        app.book = app.join(o)
      end
      app.routes = "\n" .. ((fs and fs.read and fs.read(ROUTE_FILE) or ""):match("^.*\n") or "")
    else
      loading, mp.dirty = nil, true
      for _, q in ipairs(qsos) do                            -- closed just as it was logged: the log is right
        local e = q.st ~= "done" and stations[q.call] and entry(stations[q.call])
        if e and e.mine == q.mine and e.theirs == q.theirs then q.st = "done" end
      end
    end
    return
  end
  local n = 0
  while n < 150 and loading.at <= #b do
    local ts, call = b:match("^(%d+) (%S+) %S+ %S+ %S+ %S+ %S+ %S+", loading.at)
    if ts and call_ok(call) and #log < LOG_MAX then log[#log + 1] = loading.at; index_one(#log) else loading.bad = true end
    loading.at, n = b:find("\n", loading.at, true) + 1, n + 1
  end
end
local function load_all() while loading do load_step() end end

function app.make_room(line, call)                           -- clear the oldest until this line fits
  local n = 0
  while #log > 0 and (#log >= LOG_MAX or #app.book + #line + 1 > LOG_BYTES) do
    local c = app.book:match("^%d+ (%S+)")
    n = n + 1
    drop_entry(1)
    if not stations[c] then app.set_route(c) end
    local q = find_q(c)
    if q and q.st == "done" and c ~= call then drop_q(c) end
  end
  if n > 0 then app.gone = (app.gone + n) % #PALETTE; store.set("gone", "g" .. app.gone) end
end

local function add_log(q)
  load_all()
  local e = { ts = now_s(), call = q.call, loc = q.loc, h = q.h, mine = q.mine, theirs = q.theirs, my_call = me.call, my_loc = (my_loc()), name = q.name }
  local line = log_line(e)
  app.make_room(line, q.call)
  log[#log + 1] = #app.book + 1
  app.book = app.book .. line .. "\n"
  log_new[#log_new + 1] = line .. "\n"
  app.set_route(q.call, q.path)
  index_one(#log)
  mp.dirty = true
  return true
end

-- ---------- contacts in progress ----------
-- st: "new" (our call is queued), "call" (sent, waiting), "heard" (they sent us a code: confirm),
-- "conf" (confirmed, waiting for 73), "back" (our code came back: send 73), "done" (logged)
find_q = function(call) for i, q in ipairs(qsos) do if q.call == call then return q, i end end end
drop_q = function(call) local _, i = find_q(call); if i then table.remove(qsos, i); touch_state(0) end end
local function new_q(call, loc)
  drop_q(call)
  while #qsos >= QSO_MAX do                                  -- full: the oldest finished one goes first
    local k = 1
    for i, q in ipairs(qsos) do if q.st == "done" then k = i; break end end
    table.remove(qsos, k)
  end
  local q = { call = call, loc = loc, mine = new_code(), st = "new", ts = now_s(), n = 0 }
  qsos[#qsos + 1] = q
  touch_state(0)
  return q
end
local function queued(call) for _, o in ipairs(outbox) do if o.call == call and call then return o end end end
local function owed(q)                                       -- your turn, and your line isn't already on its way
  return (q.st == "heard" or q.st == "back" or q.again) and not queued(q.call)
end
local function owed_count() local n = 0; for _, q in ipairs(qsos) do if owed(q) then n = n + 1 end end; return n end

local function drop_quiet()                                   -- called or confirmed, and nothing came back
  local now, n = now_s(), 0
  for i = #qsos, 1, -1 do
    local q = qsos[i]
    local age = now - q.ts
    if (q.st == "call" or q.st == "conf") and age >= QUIET_S and not queued(q.call) and not (view == "contact" and app.contact == q.call) then
      if age > 2592000 then q.ts = now                       -- a month: more likely the clock was just set
      else table.remove(qsos, i); n = n + 1 end
    end
  end
  if n > 0 then touch_state(0) end
  return n > 0
end

local STATUS = {
  new = "Sending your call", call = "Called. Waiting for them",
  heard = "They called you. Press Confirm", conf = "Confirmed. Waiting for their 73",
  back = "They confirmed. Press Send 73 to finish", done = "In your log",
}
local SHORT = { new = "sending", call = "waiting", heard = "confirm?", conf = "waiting for 73", back = "send 73?", done = "logged" }

-- ---------- files ----------
local function state_text()
  local out = {}
  for _, q in ipairs(qsos) do
    out[#out + 1] = table.concat({ "Q", q.call, q.loc or "-", q.mine, q.theirs or "-", q.st, q.h or "-", q.ts, q.n, q.again and 1 or 0, q.last or "-", q.path or "-", q.name }, " ")
  end
  for _, m in ipairs(chat) do
    if not m.wait then out[#out + 1] = "M " .. m.ts .. " " .. (m.h or "-") .. " " .. (m.me and 1 or 0) .. " " .. m.who .. "\t" .. m.t end
  end
  for i, l in ipairs(out) do out[i] = l .. "\n" end
  return app.join(out)
end

local function load_state()
  chat, qsos = {}, {}
  local data = fs and fs.read and fs.read(STATE_FILE)
  for l in (data or ""):gmatch("[^\n]+") do
    if l:sub(1, 2) == "Q " then
      local call, loc, mine, theirs, st, h, ts, n, ag, last, path, name = l:match("^Q (%S+) (%S+) (%S+) (%S+) (%l+) (%S+) (%d+) (%d+) (%d) (%S+) ?(%S*) ?(.*)$")
      if call and call_ok(call) and STATUS[st] and #qsos < QSO_MAX then
        -- a call that never went out: forget it
        if st ~= "new" then
          qsos[#qsos + 1] = { call = call, loc = loc_ok(loc) and loc or nil, mine = mine, theirs = theirs ~= "-" and theirs or nil,
            st = st, h = int(h), ts = int(ts) or 0, n = int(n) or 0, again = ag == "1" or nil, last = last ~= "-" and last or nil,
            path = path:match("^[%x,]+$"), name = app.name_of(name) }
        end
      end
    else
      local ts, h, mine, who, t = l:match("^M (%d+) (%S+) (%d) ([^\t]*)\t(.*)$")
      if ts and #chat < CHAT_MAX then
        chat[#chat + 1] = { ts = int(ts) or 0, h = int(h), me = mine == "1", who = who, t = t, p = parse(t) }
      end
    end
  end
  refeed()
  bot = #feed
end

local function adif_field(k, v) v = tostring(v); return "<" .. k .. ":" .. #v .. ">" .. v end
local function adif(e)
  local y, m, d, h, mi = utc(e.ts)
  local o = { adif_field("CALL", e.call), adif_field("QSO_DATE", string.format("%04d%02d%02d", y, m, d)),
    adif_field("TIME_ON", string.format("%02d%02d", h, mi)), adif_field("MODE", "PKT") }
  if e.name then o[#o + 1] = adif_field("NAME", e.name) end
  if e.loc then o[#o + 1] = adif_field("GRIDSQUARE", e.loc) end
  if e.my_call then o[#o + 1] = adif_field("STATION_CALLSIGN", e.my_call) end
  if e.my_loc then o[#o + 1] = adif_field("MY_GRIDSQUARE", e.my_loc) end
  o[#o + 1] = adif_field("COMMENT", "MeshCore LoRa mesh, " .. via_long(e.h) .. ", confirmed both ways")
  return table.concat(o) .. "<EOR>\n"
end

local function start_export()
  if export then return end
  if not app.can_export then toast("Locked: this firmware can't export. Newer ones can"); return end
  if #log == 0 then toast("The log book is empty"); return end
  export = { i = 0, skipped = 0 }
  toast("Exporting " .. #log .. "...")
end

-- one write a second: new contacts first, then the state, then an export in progress
local function save_files()
  local now = sys.millis()
  if now - file_ms < 1200 or not (fs and fs.write) then return end
  if log_rewrite then
    file_ms = now
    if fs.write(LOG_FILE, app.book) then log_rewrite, log_new = false, {} end
  elseif #log_new > 0 then
    file_ms = now
    if fs.append(LOG_FILE, app.join(log_new)) then log_new = {} end
  elseif routes_dirty then
    file_ms = now
    if fs.write(ROUTE_FILE, app.routes:sub(2)) then routes_dirty = false end
  elseif state_dirty_ms and now >= state_dirty_ms then
    file_ms = now
    if fs.write(STATE_FILE, state_text()) then state_dirty_ms = nil end
  elseif export then
    file_ms = now
    if export.i >= #log then
      local name, why = fs.export(ADIF_FILE)
      if name then toast("Saved as " .. tostring(name) .. " in transfer" .. (export.skipped > 0 and (". " .. export.skipped .. " had no date") or ""))
      else toast("Export failed: " .. tostring(why)) end
      export = nil
      return
    end
    local o = {}
    if export.i == 0 then o[1] = "Meshlog export\n" .. adif_field("ADIF_VER", "3.1.4") .. adif_field("PROGRAMID", "Meshlog") .. "<EOH>\n" end
    local last = min(export.i + 50, #log)
    local skip = 0
    for i = export.i + 1, last do
      local e = entry(i)
      if e.ts > 0 then o[#o + 1] = adif(e) else skip = skip + 1 end
    end
    local ok = (export.i == 0 and fs.write or fs.append)(ADIF_FILE, app.join(o))
    if ok then export.i, export.skipped = last, export.skipped + skip end
  end
end

-- ---------- the channel ----------
local function chan_ok(c)                                    -- any channel but Public and test ones
  if type(c) ~= "string" or c == "" then return false end
  local n = c:lower()
  return n ~= "public" and not n:find("test", 1, true)
end
local function channels()
  local out = {}
  for _, c in ipairs(mesh and mesh.channels and mesh.channels() or {}) do if chan_ok(c) then out[#out + 1] = c end end
  return out
end
local function settle_channel()
  local qrz
  for _, c in ipairs(channels()) do
    if c == chan then return end
    if c:lower() == "#qrz" then qrz = c end
  end
  chan = qrz                                                 -- not picked yet, or gone: #qrz if it's here
end

local function missing()                                     -- what's still to set up, or nil
  if not me.call then return "Set your callsign first" end
  if not chan then return "Pick a channel first" end
  if not my_loc() then return "No position: type your locator" end
end

-- ---------- chat ----------
local function for_me(m) return m.me or (m.p and m.p.to and m.p.to == me.call) or false end

refeed = function()                                      -- rebuild what's on show, staying in place
  local at, picked, follow = feed[bot], sel and feed[sel], bot >= #feed
  feed, bot, sel = {}, 0, nil
  for _, m in ipairs(chat) do
    if not only_mine or for_me(m) or not m.p or m.p.k == "cq" then   -- other people's contacts are hidden
      feed[#feed + 1] = m
      if m == at then bot = #feed end
      if m == picked then sel = #feed end
    end
  end
  if follow or bot == 0 then bot = #feed end
  dirty = true
end

local function add_chat(m)
  chat[#chat + 1] = m
  if #chat > CHAT_MAX then                                   -- full: other people's lines go before yours
    local mine, oldest = 0, nil
    for i = 1, #chat do if for_me(chat[i]) then mine = mine + 1 elseif not oldest then oldest = i end end
    table.remove(chat, mine <= CHAT_MAX // 2 and oldest or 1)
  end
  local was, n, first, last = dirty, #feed, feed[1], feed[#feed]
  refeed()
  if n > 0 and #feed == n and feed[1] == first and feed[n] == last then dirty = was end   -- a hidden one: nothing to redraw
  touch_state(120000)
  return m
end

-- ---------- sending ----------

local function queue(kind, q, text)
  if #outbox >= 6 then toast("Six waiting already: the mesh allows one a minute"); return false end
  local m = add_chat({ ts = now_s(), me = true, who = me.call or "me", t = text, p = parse(text), wait = true })
  bot, sel = #feed, nil
  local at = #outbox + 1
  if kind == "final" then                                    -- a 73 finishes a contact: it goes first
    at = 1
    while outbox[at] and outbox[at].kind == "final" do at = at + 1 end
  end
  table.insert(outbox, at, { t = text, kind = kind, call = q and q.call, m = m })
  return true
end

local function send_for(kind, q)
  local why = missing()
  if why then toast(why); return false end
  if queued(q.call) then toast("Already on its way"); return false end
  if q.sent_kind == kind and q.sent_ms and sys.millis() - q.sent_ms < AGAIN_MS then
    toast("Give it a minute: try again in " .. (AGAIN_MS - (sys.millis() - q.sent_ms)) // 1000 + 1 .. " s"); return false
  end
  local loc = my_loc()
  local text = line_for(kind, q, loc)
  if q.last == kind then q.n = q.n + 1; text = text .. " #" .. q.n + 1 else q.n = 0 end
  if not queue(kind, q, text) then return false end
  q.last = kind
  return true
end

local function sent(o)                                       -- it really went out
  o.m.wait = nil
  o.m.ts = now_s()
  local q = o.call and find_q(o.call)
  if o.kind == "cq" then cq_ts = now_s(); store.set("cq", "t" .. cq_ts) end
  if q then
    q.sent_kind, q.sent_ms, q.ts = o.kind, sys.millis(), now_s()
    if o.kind == "call" and q.st == "new" then q.st = "call"
    elseif o.kind == "conf" and q.st == "heard" then q.st = "conf"
    elseif o.kind == "final" then
      q.again = nil
      if q.st == "back" and add_log(q) then q.st = "done"; toast(app.who(q.call, q.name) .. " is in your log book") end
    end
  end
  touch_state(0)
  dirty = true
  if view == "contact" and app.refresh and app.contact == o.call then app.refresh() end
  if view == "contacts" and o.call then open_contacts() end
end

local function pump_outbox(now)
  if #outbox == 0 or now < out_next_ms then return end
  local o = outbox[1]
  if not (mesh and mesh.send) then outbox = {}; toast("This device doesn't let apps send"); return end
  if not chan_ok(chan) then outbox = {}; toast("No channel: nothing sent"); return end
  local ok, err, wait = mesh.send(chan, o.t)
  dirty, out_wait = true, nil
  if ok then
    table.remove(outbox, 1)
    out_next_ms, send_state = now + 5200, "ok"
    sent(o)
  elseif err == "permission requested" or err == "permission denied" then
    -- the first send raises the Allow prompt and fails; while it's up the answer reads as "denied"
    send_state = err == "permission requested" and "asking" or (send_state == "asking" and "asking" or "denied")
    out_next_ms, out_wait = now + 3000, "Waiting for permission to post"
    if now - perm_said_ms > 20000 then
      perm_said_ms = now
      toast(err == "permission requested" and "Tap Allow to let Meshlog post" or "Not allowed to post: Settings > App permissions > Meshlog")
    end
  elseif err == "duplicate" or err == "bad length" or err == "no such channel" then
    table.remove(outbox, 1)
    o.m.wait, o.m.failed = nil, true
    local q = o.call and find_q(o.call)
    if q and q.st == "new" then drop_q(q.call) end
    toast(err == "duplicate" and "Same text in the last 10 minutes: not sent" or err == "bad length" and "Too long to send"
          or ("No channel called " .. chan .. " on this device"))
  else                                                       -- "too fast" / "rate limited"
    local s = tonumber(wait) or 5
    out_next_ms = now + floor(s * 1000) + 200
    if s > 6 then out_wait = TOUCH and ("Sends in " .. floor(s) .. " s") or ("One a minute: sends in " .. floor(s) .. " s") end
  end
end

local function outbox_stop()                                 -- the channel or callsign changed
  for _, o in ipairs(outbox) do
    o.m.wait, o.m.failed = nil, true
    local q = o.call and find_q(o.call)
    if q and q.st == "new" then drop_q(q.call) end
  end
  outbox, out_wait = {}, nil
end

-- ---------- receiving ----------
local function handle_line(p, h, path)                             -- a line for us: moves the contact along
  local q = find_q(p.de)
  if p.k == "call" then
    if q and q.st == "done" and q.theirs == p.code then return end      -- the same one again
    if stations[p.de] and (not q or q.st == "done") then     -- one contact per station
      toast(p.de .. " called: already in your log"); return "in log"
    end
    if not q or q.st == "done" then q = new_q(p.de, p.loc); q.st = "heard"
    elseif q.st ~= "back" then q.st = "heard" end            -- we both called, or our confirm got lost
    q.theirs = p.code
    toast(app.who(p.de, p.name) .. " is calling you")
  elseif p.k == "conf" then
    if not q and stations[p.de] then                         -- logged long ago, but they missed our 73
      local e = entry(stations[p.de])
      if e.mine == p.r and e.theirs == p.code then q = new_q(p.de, p.loc); q.st, q.mine, q.theirs, q.name = "done", e.mine, e.theirs, e.name end
    end
    if not q or p.r ~= q.mine then return "wrong code" end
    if q.st == "done" then q.again = true; toast(p.de .. " missed your 73")
    else q.theirs, q.st = p.code, "back"; toast(app.who(p.de, p.name or q.name) .. " confirmed: send 73") end
  else
    if not q or p.r ~= q.mine or not q.theirs then return "wrong code" end
    if q.st == "done" then return end
    if q.st ~= "conf" and q.st ~= "back" and q.st ~= "heard" then return "wrong code" end
    q.h, q.path = h, path
    if add_log(q) then q.st, q.again = "done", nil; toast(app.who(p.de, q.name) .. " is in your log book") end
  end
  q.loc, q.name = p.loc or q.loc, p.name or q.name
  q.h, q.path, q.ts = h, path, now_s()
  touch_state(0)
  if sys.beep then sys.beep() end
end

function app.on_message(m)
  if not m or m.kind ~= "channel" or type(m.text) ~= "string" then return end
  if not chan or m.channel ~= chan then return end
  if not heard_ever then heard_ever = true; store.set("heard", "y") end
  local t = clean(m.text, 170)
  if t == "" then return end
  local who = clean(m.sender, 24):gsub("\t", " ")
  local h = type(m.hops) == "number" and floor(m.hops) or nil
  local p = parse(t)
  local c = { ts = now_s(), h = h, who = who == "" and "?" or who, t = t, p = p }
  if p and p.to and p.to == me.call and p.de ~= me.call then c.bad = handle_line(p, h, h and h > 0 and route_of(m.path) or nil) end
  add_chat(c)
  -- redraw a list only when this changed it: on a busy channel rows must not move under a finger
  if p and p.to and p.to == me.call and not c.bad then
    if view == "contacts" then open_contacts()
    elseif view == "contact" and app.refresh and app.contact == p.de then app.refresh() end
  end
end

-- the callsign and locator behind a message: from its line, else a callsign in the sender's name
local function who_is(m)
  if m.p then return m.p.de, m.p.loc end
  for w in m.who:upper():gmatch("[A-Z0-9/]+") do
    if call_ok(w) and not loc_ok(w) then return w end
  end
end
local function can_answer(m)                                 -- worth a gold edge in the chat
  if m.me or not m.p or not me.call or m.p.de == me.call then return false end
  local q = find_q(m.p.de)
  if q and owed(q) then return m.p.to == me.call end
  return m.p.k == "cq" and not (q and q.ts >= m.ts) and not stations[m.p.de]
end

-- ---------- the chat page ----------
local HEAD_H, FOOT_H = 24, 26
local function layout(m)
  if not m.lines then
    m.lines = wrap_lines(app.say(m), W - 44, 14, 4)
    m.hgt = 16 + #m.lines * 17 + 5
  end
  return m.hgt
end

local function rows_shown()                                  -- the first message that still fits above `bot`
  local room, i = H - HEAD_H - FOOT_H - 4, bot
  local first = bot
  while i >= 1 do
    room = room - layout(feed[i]) - 4
    if room < 0 and i < bot then break end
    first = i; i = i - 1
  end
  return first
end

local function empty_text()
  if not (mesh and mesh.send) then return { "Can't run here", "This device's firmware has no extended app", "support, so Meshlog can't hear or send." } end
  if not me.call then return { "Welcome to Meshlog", "A log book for contacts on a mesh channel.", (TOUCH and "Tap here" or "Press OK") .. " to put in your callsign.", "" } end
  if not chan then return { "No channel picked", "Add a channel called #qrz in WADAMESH, or", "pick another one in Menu > Settings." } end
  return { "Listening on " .. chan, "Nothing heard yet. Call CQ, or wait for one.",
    heard_ever and "" or "Hearing nothing? Turn on Read channel messages:", heard_ever and "" or "Settings > App permissions > Meshlog." }
end

draw_chat = function()
  cv:fill(BG)
  if #feed == 0 then
    local e = #chat > 0 and { "Nothing for you yet", #chat .. " other messages are hidden." } or empty_text()
    cv:text(12, 60, e[1], WHITE, 16)
    for i = 2, #e do cv:text(12, 66 + i * 17, e[i], GREY, 12) end
  else
    if sel then                                              -- keep the picked one on the page
      if sel > bot then bot = sel end
      while sel < rows_shown() and bot > 1 do bot = bot - 1 end
    end
    top_vis = rows_shown()
    local y = H - FOOT_H - 2
    for i = bot, top_vis, -1 do
      local m = feed[i]
      y = y - layout(m) - 4
      m.y = y
      local x = m.me and 26 or 6
      local w = W - 32
      local gold = can_answer(m)
      cv:rect(x, y, w, m.hgt, m.me and MINE or for_me(m) and TOME or OTHER, true, 6)
      if gold then cv:rect(x, y, 3, m.hgt, GOLD, true, 0) end
      if i == sel then cv:rect(x, y, w, m.hgt, WHITE, false, 6) end
      local call = who_is(m)
      local col = m.me and CYAN or call and stations[call] and col_of(call) or 0xB9C2CF
      local tail = m.failed and "not sent" or m.wait and "sending..." or m.bad == "in log" and "in log" or m.bad and "no match"
        or ((not m.me and m.p and m.p.k == "cq" and stations[m.p.de] and "in log  " or "") .. (m.h and via(m.h) .. "  " or "") .. when(m.ts, true))
      local tw = ui.text_w(tail, 12)
      cv:text(x + 8, y + 1, snippet(m.who, w - tw - 26, 12), col, 12)
      cv:text(x + w - tw - 7, y + 1, tail, (m.failed or m.bad == "wrong code") and WARN or m.wait and GOLD or GREY, 12)
      for k, l in ipairs(m.lines) do cv:text(x + 8, y + 16 + (k - 1) * 17, l, WHITE, 14) end
    end
  end
  -- header and footer go on top, over a bubble that sticks out
  cv:rect(0, 0, W, HEAD_H, PANEL, true, 0)
  local n = owed_count()
  local title = (chan or "no channel") .. "  " .. (me.call or "no callsign")
  local t = n == 1 and "Reply: " .. app.next_reply().call or n .. " to reply"
  local tw = n > 0 and ui.text_w(t, 12) or 0
  cv:text(8, 3, snippet(title, W - 60 - (n > 0 and tw + 18 or 0), 14), WHITE, 14)
  if n > 0 then
    cv:rect(W - 62 - tw, 4, tw + 10, 16, GOLD, true, 6)
    cv:text(W - 57 - tw, 5, t, 0x10131A, 12)
  end
  cv:rect(0, H - FOOT_H, W, FOOT_H, PANEL, true, 0)
  if not TOUCH or #outbox > 0 then
    local t = #outbox > 0 and (out_wait or "Sending...") or (bot < #feed and (#feed - bot) .. " newer below (Down)") or (n > 0 and not sel and "OK: reply  Right: menu  Left: map" or "OK: open  Right: menu  Left: map")
    if #outbox > 1 then t = t .. " (" .. #outbox .. ")" end
    cv:text(TOUCH and 58 or 8, H - FOOT_H + 6, snippet(t, (TOUCH and W - 164 or W - 16), 12), #outbox > 0 and GOLD or GREY, 12)
  elseif bot < #feed then
    cv:text(58, H - FOOT_H + 6, (#feed - bot) .. " newer", GREY, 12)
  end
  app.draw_btns()
end

-- ---------- screens ----------
-- The firmware keeps a canvas's pixels until the app closes, even after ui.clear(), so there is one
-- canvas, drawn over for every page, and ui.clear() is never called. Buttons can't be taken away
-- without it, so they are drawn here too. The one list is emptied and moved.
local function close_map()
  if mapv then pcall(function() mapv:close() end) end
  mapv = nil
end
app.btns = {}
function app.draw_btns()
  for _, b in ipairs(app.btns) do
    cv:rect(b.x, b.y, b.w, b.h, 0x2A323C, true, 6)
    cv:rect(b.x, b.y, b.w, b.h, 0x46515F, false, 6)
    cv:text(b.x + (b.w - ui.text_w(b.t, 14)) // 2, b.y + (b.h - ui.text_h(14)) // 2, b.t, WHITE, 14)
  end
end
local function button(t, x, y, w, h, fn) app.btns[#app.btns + 1] = { t = t, x = x, y = y, w = w, h = h, fn = fn } end
local function new_screen(v)
  close_map()
  view, app.refresh, app.btns = v, nil, {}
  if not cv then cv = ui.canvas(W, H); cv:pos(0, 0) end
  if list then list:clear(); list:pos(W + 20, 0) end
  cv:fill(BG)
end
local function heading(t, sub, col)
  cv:rect(0, 0, W, 26, PANEL, true, 0)
  cv:text(8, 4, snippet(t, W - 16, 16), col or WHITE, 16)
  if sub then cv:text(8, 29, snippet(sub, W - 16, 12), GREY, 12) end
end
local function tick_mark(x, y)                               -- drawn: the device fonts have no tick
  cv:line(x, y + 5, x + 4, y + 9, GOOD, 3); cv:line(x + 4, y + 9, x + 11, y, GOOD, 3)
end
local function make_list(y)
  cv:rect(0, y, W, H - y, LISTBG, true, 0)
  if not list then list = ui.list(8, 50, W - 16, H - 52) end   -- as tall as the tallest page needs
  list:pos(8, y + 4)                                         -- lower down it hangs off the bottom, empty there
end
local function bottom_list(rows) make_list(H - rows * (ui.text_h(12) + 14) - 8) end
local function add(text, fn, col) local i = list:add(text, fn); if col and list.color then list:color(i, col) end end

open_chat = function()
  new_screen("chat")
  sel, dirty = nil, true
  button("Menu", W - 50, 2, 46, 20, function() open_menu() end)
  if TOUCH then
    button(only_mine and "Mine" or "All", 6, H - FOOT_H + 3, 46, 20, function() app.show() end)
    button("CQ", W - 102, H - FOOT_H + 3, 44, 20, function() open_cq() end)
    button("Map", W - 54, H - FOOT_H + 3, 48, 20, function() open_map() end)
  end
  sync_input()
end

function app.next_reply() for _, q in ipairs(qsos) do if owed(q) then return q end end end
function app.reply()                     -- one waiting: straight to it; more: the list, longest wait first
  if owed_count() == 1 then open_contact(app.next_reply().call) else app.from_menu = false; open_contacts() end
end

function app.show()                      -- all of the channel, or just CQs, chat and what's for you
  only_mine = not only_mine
  store.set("show", only_mine and "mine" or "all")
  refeed()
  bot, sel = #feed, nil
  toast(only_mine and "Hiding other people's contacts" or "Showing the whole channel")
  open_chat()
end

open_cq = function()
  local why = missing()
  if why then toast(why); open_settings(); return end
  local ago = now_s() - cq_ts
  new_screen("cq")
  heading("Call CQ on " .. chan .. "?", "Everyone on the channel can see this:")
  cv:text(12, 56, line_for("cq", nil, (my_loc())), CYAN, 16)
  if cq_ts > 0 and ago >= 0 and ago < CQ_GAP_S then
    cv:text(12, 100, "Last CQ " .. ago // 60 .. " min ago: next in " .. (CQ_GAP_S - ago) // 60 + 1 .. " min", WARN, 12)
    bottom_list(1)
  else
    bottom_list(2)
    add("Yes, call CQ", function() queue("cq", nil, line_for("cq", nil, (my_loc()))); open_chat() end, GOLD)
  end
  add("< Back", function() open_chat() end)
  sync_input()
end

-- the contact form: callsign, name and locator fill in from the messages
open_contact = function(call, loc, h, back)
  back = back or open_chat
  local q = find_q(call)
  local st = stations[call] and entry(stations[call])
  new_screen("contact")
  app.refresh, app.contact = function() open_contact(call, loc, h, back) end, call
  loc = (q and q.loc) or loc or (st and st.loc)
  local logged = st and (not q or q.st == "done")            -- one contact per station
  heading(call, logged and (q and q.again and "In your log, but they missed your 73" or "Already in your log. Can't work this station.")
          or q and STATUS[q.st] or "Not worked yet", st and col_of(call))
  local y = 47
  local function field(k, v, col) cv:text(10, y, k, GREY, 12); cv:text(82, y - 1, snippet(v, W - 90, 14), col or WHITE, 14); y = y + 18 end
  field("MHLoc:", (loc or "not known") .. (how_far(loc) and ("   " .. how_far(loc)) or ""), loc and WHITE or GREY)
  local name = q and q.name or st and st.name
  field("Name:", name or logged and "not given" or "not known yet", name and WHITE or GREY)
  if logged then
    cv:text(10, y, "Link:", GREY, 12); tick_mark(84, y + 2); cv:text(102, y - 1, "Confirmed", GOOD, 14)
    local x = 110 + ui.text_w("Confirmed", 14)
    cv:text(x, y, snippet(via_long(st.h), W - x - 6, 12), GREY, 12)
  else field("Heard:", via_long(q and q.h or h)) end
  bottom_list(3)
  local function act(kind, item) if send_for(kind, item) then back() end end
  local fresh = function() local n = new_q(call, loc); n.h = h; if not send_for("call", n) then drop_q(call) end; open_chat() end
  if call == me.call then add("That's you", function() end)
  elseif queued(call) then add("Sending...", function() end, GOLD)
  elseif q and q.again then add("Send 73 again", function() act("final", q) end, GOLD)
  elseif logged then                                         -- no call: the log entry is below
  elseif not q or q.st == "done" then add("Call " .. call , function() local why = missing(); if why then toast(why); open_settings() else fresh() end end, GOLD)
  elseif q.st == "heard" then add("Confirm", function() act("conf", q) end, GOLD)
  elseif q.st == "back" then add("Send 73 and log it", function() act("final", q) end, GOLD)
  elseif q.st == "call" or q.st == "new" then add("Send the call again", function() act("call", q) end)
  elseif q.st == "conf" then add("Send the confirmation again", function() act("conf", q) end) end
  if logged then add("See the log entry >", function() open_station(call, function() open_contact(call, loc, h, back) end) end) end
  if q and q.st ~= "done" and not queued(call) then add((q.st == "call" or q.st == "conf") and "No reply: drop this one" or "Drop this one", function() drop_q(call); toast(call .. " dropped"); back() end) end
  add("< Back", function() back() end)
  sync_input()
end

open_msg = function(i)
  local m = feed[i]
  if not m then return end
  local call, loc = who_is(m)
  if m.me and m.p and m.p.to then call, loc = m.p.to, nil end    -- our own line: the one it was for
  if call and not (m.me and call == me.call) then open_contact(call, loc, m.h); return end
  new_screen("msg")
  heading(m.who, when(m.ts) .. (m.h and ("   " .. via_long(m.h)) or ""))
  local y = 50
  for _, l in ipairs(wrap_lines(m.t, W - 24, 14, 4)) do cv:text(12, y, l, WHITE, 14); y = y + 17 end
  bottom_list(m.me and 1 or 2)
  if not m.me then
    add("Work this station: type the callsign", function()
      ui.input("Their callsign", "", function(t)
        t = t and clean(t, 13):upper()
        if not t or t == "" then return end
        if call_ok(t) then open_contact(t, nil, m.h) else toast("That doesn't look like a callsign") end
      end, 13)
    end)
  end
  add("< Back", function() open_chat() end)
  sync_input()
end

open_contacts = function()
  new_screen("contacts")
  local open = 0
  for _, q in ipairs(qsos) do if q.st ~= "done" or q.again then open = open + 1 end end
  heading("Contacts in progress", open == 0 and "None open: answer a CQ, or call one" or "Gold ones are waiting for you")
  make_list(46)
  for pass = 1, 2 do                                         -- the ones waiting for you, longest first; then the rest
    for i = 1, #qsos do
      local q = qsos[pass == 1 and i or #qsos + 1 - i]
      local o = owed(q) and true or false
      if o == (pass == 1) and (q.st ~= "done" or q.again) then   -- logged ones are in the log book
        add(q.call .. "  " .. (q.name and q.name .. "  " or "") .. (q.loc or "") .. "  " .. (queued(q.call) and "sending" or q.again and "send 73 again?" or SHORT[q.st]), function() open_contact(q.call, nil, nil, open_contacts) end, o and GOLD or nil)
      end
    end
  end
  add("< Back", function() if app.from_menu then open_menu() else open_chat() end end)
  sync_input()
end

open_menu = function()
  new_screen("menu")
  local why = missing()
  heading("Meshlog", why or (me.call .. "  " .. my_loc() .. "  on " .. chan))
  make_list(46)
  local n = owed_count()
  if not TOUCH then
    add("Call CQ", function() open_cq() end)
    add("Grid map", function() open_map() end)
    add(only_mine and "Showing: only yours and CQs" or "Showing: everyone", function() app.show() end)
  end
  add("Contacts in progress" .. (n > 0 and ("  (" .. n .. " to reply)") or ""), function() app.from_menu = true; open_contacts() end, n > 0 and GOLD or nil)
  add("Log book  (" .. #log .. ")", function() open_book(1) end)
  add("Settings", function() open_settings() end, why and GOLD or nil)
  add("Help", function() open_help(1) end)
  add("< Back to the chat", function() open_chat() end)
  sync_input()
end

-- ---------- settings ----------
open_settings = function()
  new_screen("settings")
  local loc, src = my_loc()
  heading("Settings", missing() or "All set")
  make_list(46)
  add("Callsign: " .. (me.call or "(set it)"), function()
    ui.input("Your callsign", me.call or "", function(t)
      t = t and clean(t, 13):upper()
      if not t or t == "" then return end
      if not call_ok(t) then toast("That doesn't look like a callsign"); return end
      if t ~= me.call then me.call = t; store.set("call", "c:" .. t); outbox_stop() end
      open_settings()
    end, 13)
  end, not me.call and GOLD or nil)
  add("Name: " .. (me.name or "(optional: sent when you make a contact)"), function()
    ui.input("Your name (empty: none)", me.name or "", function(t)
      if not t then return end
      me.name = app.name_of(t)
      store.set("name", me.name and "n:" .. me.name or "")
      open_settings()
    end, 16)
  end)
  add("Channel: " .. (chan or "(pick one)"), function() open_chan() end, not chan and GOLD or nil)
  add("Locator: " .. (loc and (loc .. "  (" .. src .. ")") or "(no position: type it)"), function()
    ui.input("Locator (empty: use GPS)", me.loc or "", function(t)
      if not t then return end
      t = clean(t, 8):upper():sub(1, 6)
      if t == "" then me.loc = nil; store.set("loc", "")
      elseif loc_ok(t) then me.loc = t; store.set("loc", "l:" .. t)
      else toast("Use 4 or 6 characters, like IO84 or IO84LK"); return end
      open_settings()
    end, 8)
  end, not loc and GOLD or nil)
  add("Share: " .. (me.prec == 6 and "6 characters (about 5 km)" or "4 characters (about 100 km)"), function()
    me.prec = me.prec == 6 and 4 or 6
    store.set("prec", "p" .. me.prec)
    open_settings()
  end)
  add("Hearing the channel: " .. (heard_ever and "yes" or "not yet >"), function() open_help(2) end)
  add("< Back", function() open_menu() end)
  sync_input()
end

open_chan = function()
  new_screen("chan")
  local cs = channels()
  heading("Channel", #cs == 0 and "Add #qrz in WADAMESH, then come back" or "#qrz is the usual one. Not Public or test channels")
  make_list(46)
  for _, c in ipairs(cs) do
    add((c == chan and "* " or "") .. c, function()
      if c ~= chan then chan = c; store.set("chan", "c:" .. c); outbox_stop() end
      open_settings()
    end)
  end
  add("< Back", function() open_settings() end)
  sync_input()
end

do
local HELP = {
  { "Making a contact", { (TOUCH and "1. Tap a CQ, then Call." or "1. Pick a CQ, press OK, then Call.") .. " Or call CQ and wait.",
    TOUCH and "2. When a gold Reply button shows, tap it and do what it says." or "2. When it says OK: reply, press OK and do what it says.",
    "3. Once the 73 is sent, you're both in the log." } },
  { "Nothing happening?", { "Turn on WADAMESH Settings > App permissions > Meshlog > Read channel messages.",
    "No reply? Send it again after a minute. After 30 quiet minutes it drops off by itself." } },
  { "Map and log", { "Worked squares get a pin and an outline.",
    "Log entry: white is the distance, gold the likely route.",
    "One contact per station. The log keeps the latest " .. LOG_MAX .. ": the oldest clears by itself." } },
  { "Good to know", { "Everyone on the channel can see your callsign, name and locator.",
    TOUCH and "Keys: C CQ, M map, B log, I replies, F filter, L menu." or "Up and Down pick, OK opens, Right menu, Left map.",
    "It only hears while it's open." } },
}
open_help = function(i)
  new_screen("help")
  local pg = HELP[i]
  heading(pg[1], "Help " .. i .. " of " .. #HELP)
  local y = 45
  for _, para in ipairs(pg[2]) do
    for _, l in ipairs(wrap_lines(para, W - 20, 12, 6)) do cv:text(10, y, l, WHITE, 12); y = y + 15 end
    y = y + 4
  end
  bottom_list(2)
  add(i < #HELP and "Next page >" or "First page", function() open_help(i % #HELP + 1) end)
  add("< Back", function() open_menu() end)
  sync_input()
end

end

-- ---------- log book ----------
local PAGE = 25
open_book = function(page)
  new_screen("book")
  heading("Log book", #log == 0 and "Empty: your first contact goes here"
    or #log >= LOG_MAX and #log .. " contacts, full: a new one clears the oldest"
    or (#log .. (#log == 1 and " contact, " or " contacts, ") .. n_stations .. (n_stations == 1 and " station" or " stations")))
  make_list(46)
  local from = #log - (page - 1) * PAGE
  if page > 1 then add("< Newer", function() open_book(page - 1) end) end
  for i = from, max(1, from - PAGE + 1), -1 do
    local e = entry(i)
    local d = "no date"
    if e.ts > 0 then local _, m, dd = utc(e.ts); d = dd .. " " .. MON[m] end
    add(e.call .. "  " .. (e.name and e.name .. "  " or "") .. (e.loc or "") .. "  " .. d, function() open_station(e.call, function() open_book(page) end) end, col_of(e.call))
  end
  if from - PAGE >= 1 then add("Older >", function() open_book(page + 1) end) end
  if #log > 0 then add((app.can_export and "" or "\u{1F512} ") .. "Export (ADIF)", start_export, not app.can_export and GREY or nil) end
  add("< Back", function() open_menu() end)
  sync_input()
end

open_station = function(call, back)                          -- the log entry: on the map, or as text without one
  local last = stations[call]
  if not last then back(); return end
  if app.open_path(call, back) then return end
  local s = sum_up(call)
  new_screen("station")
  heading(entry(last).name and call .. "  " .. entry(last).name or call, s.n .. (s.n == 1 and " contact" or " contacts") .. ", first " .. when(s.first), col_of(call))
  local e = entry(last)
  local y = 48
  local function field(k, v) cv:text(10, y, k, GREY, 12); cv:text(82, y - 1, snippet(v, W - 90, 14), WHITE, 14); y = y + 18 end
  field("MHLoc:", (s.loc or "not known") .. (how_far(s.loc) and ("   " .. how_far(s.loc)) or ""))
  field("Last:", when(s.last))
  field("Best path:", via_long(s.h))
  cv:text(10, y, "Link:", GREY, 12); tick_mark(84, y + 2); cv:text(102, y - 1, "Confirmed", GOOD, 14)
  bottom_list(2)
  add("Delete the contact", function() app.ask_delete(call, back) end)
  add("< Back", back)
  sync_input()
end

function app.ask_delete(call, back)
  if not stations[call] then back(); return end              -- cleared while it was on show
  new_screen("del")
  heading("Delete this contact?", call .. "  " .. when(entry(stations[call]).ts))
  bottom_list(2)
  add("No, keep it", function() open_station(call, back) end)
  add("Yes, delete it", function()
    load_all()
    if stations[call] then drop_entry(stations[call]) end
    app.set_route(call)
    local q = find_q(call)
    if q and q.st == "done" then drop_q(call) end
    open_station(call, back)
  end)
  sync_input()
end

-- ---------- the grid map ----------
local MAP_Y, MAP_FOOT = 24, 26
local function map_h() return H - MAP_Y - MAP_FOOT end
local function centre()
  if mp.look then return mp.look[1], mp.look[2] end
  local l = my_loc()
  local a, o = position()
  if a and not me.loc then return a, o end
  if l then return loc_mid(l) end
  for i = #log, 1, -1 do local e = entry(i); if e.loc then return loc_mid(e.loc) end end
  return 54, -3
end
local function recentre() if mapv then local a, o = centre(); mapv:center(a, o, mp.zoom); mp.dirty = true end end

local function level_for(span_lat, span_lon)
  local best = 1
  for i, L in ipairs(LEVELS) do if span_lat / L.dlat <= 16 and span_lon / L.dlon <= 16 then best = i end end
  return best
end

local function rebuild_map()
  mp.dirty = false
  mapv:clear()
  local la1, lo1 = mapv:to_latlon(0, map_h())
  local la2, lo2 = mapv:to_latlon(W, 0)
  if not (la1 and la2) then return end
  la1, la2 = max(la1, -90), min(la2, 90)
  local lv = level_for(la2 - la1, lo2 - lo1)
  mp.lv = lv
  local L = LEVELS[lv]
  local a = math.ceil((la1 + 90) / L.dlat) * L.dlat - 90
  while a <= la2 do mapv:line(a, lo1, a, lo2, L.col, 1); a = a + L.dlat end
  local o = math.ceil((lo1 + 180) / L.dlon) * L.dlon - 180
  while o <= lo2 do mapv:line(la1, o, la2, o, L.col, 1); o = o + L.dlon end
  local lines, pins = 160, 200                               -- each is an object on the map: keep them few
  local function outline(loc, col, wid)
    local a1, o1, h, w = loc_box(loc)
    mapv:line(a1, o1, a1, o1 + w, col, wid); mapv:line(a1 + h, o1, a1 + h, o1 + w, col, wid)
    mapv:line(a1, o1, a1 + h, o1, col, wid); mapv:line(a1, o1 + w, a1 + h, o1 + w, col, wid)
    lines = lines - 4
  end
  local pa, po = position()
  if me.loc then pa, po = loc_mid(me.loc) end
  if pa then mapv:marker(pa, po, WHITE, 9); mapv:marker(pa, po, CYAN, 6) end
  local ca, co = centre()
  if lv == 3 then outline(maiden(ca, co, 6), 0xC8D0DC, 1) end   -- the square under the crosshair
  -- the worked squares: an outline once it's big enough to see, and a pin always
  local _, y1 = mapv:to_screen(ca, co)
  local _, y2 = mapv:to_screen(ca - 1 / 24, co)
  local small, big = y2 - y1 >= 10, (y2 - y1) * 24 >= 10     -- 6 characters, 4 characters
  local spots, taken = {}, {}
  for loc, call in pairs(squares) do
    local a1, o1 = loc_mid(loc)
    if a1 > la1 - 0.5 and a1 < la2 + 0.5 and o1 > lo1 - 1 and o1 < lo2 + 1 then
      local four = #loc == 4
      local m = four and 0.5 or 1 / 48                       -- half its height; it's twice as wide
      if a1 > la1 - m and a1 < la2 + m and o1 > lo1 - m * 2 and o1 < lo2 + m * 2 then
        if lines >= 4 and (small or four and big) then outline(loc, col_of(call), 3) end
        local x, y = mapv:to_screen(a1, o1)
        local cell = (x // 6) * 4096 + y // 6
        if not taken[cell] and #spots < pins then taken[cell] = true; spots[#spots + 1] = loc end
      end
    end
  end
  local plain = #spots > 40                                  -- crowded: heads only, a third of the objects
  for _, loc in ipairs(spots) do                               -- a pin: a stem with a round head on it
    local col, a1, o1 = col_of(squares[loc]), loc_mid(loc)
    if plain then mapv:marker(a1, o1, col, 9)
    else
      local x, y = mapv:to_screen(a1, o1)
      local ha, ho = mapv:to_latlon(x, y - 11)
      mapv:line(a1, o1, ha, ho, WHITE, 2)
      mapv:marker(ha, ho, col, 13)
      mapv:marker(ha, ho, WHITE, 5)
    end
  end
  local cx, cy = W // 2, map_h() // 2                        -- crosshair
  local ta, to_ = mapv:to_latlon(cx, cy - 8); local ba, bo = mapv:to_latlon(cx, cy + 8)
  local xa, xo = mapv:to_latlon(cx - 8, cy); local ra, ro = mapv:to_latlon(cx + 8, cy)
  mapv:line(ta, to_, ba, bo, WHITE, 2); mapv:line(xa, xo, ra, ro, WHITE, 2)
end

-- ---------- a log entry on the map ----------
-- Both squares, a straight line for the distance, and the way the message came where the repeaters
-- are in the contacts list with a position. The mesh names a repeater by the first byte or so of
-- its key, so two can look alike: of several, take the one that makes the shortest way round.
do
local PATH_FOOT = 52
local function path_h() return H - MAP_Y - PATH_FOOT end
local function merc(la) return math.deg(math.log(math.tan(math.rad(45 + la / 2)))) end   -- in degrees of longitude

function app.has_path(call)
  if not (stations[call] and caps.map and wada.map) then return false end
  local e = entry(stations[call])
  return e.loc ~= nil and (e.my_loc or my_loc()) ~= nil, e
end

local draw_path_foot
local function draw_path()
  local P = app.path
  local x1, x2, y1, y2
  local function fit(la, lo)
    local y = merc(la)
    x1, x2, y1, y2 = min(x1 or lo, lo), max(x2 or lo, lo), min(y1 or y, y), max(y2 or y, y)
  end
  fit(P.a[1], P.a[2]); fit(P.b[1], P.b[2])
  for _, k in ipairs(P.hops) do if k.la then fit(k.la, k.lo) end end
  local z = 12
  while z > 3 and ((x2 - x1) * 256 * 2 ^ z / 360 > W - 60 or (y2 - y1) * 256 * 2 ^ z / 360 > path_h() - 46) do z = z - 1 end
  local mid = math.deg(2 * math.atan(math.exp(math.rad((y1 + y2) / 2))) - math.pi / 2)
  local at = z .. " " .. mid .. " " .. (x1 + x2)
  if P.at ~= at then P.at = at; mapv:center(mid, (x1 + x2) / 2, z) end   -- moving it reloads the tiles
  mapv:clear()
  local function square(loc, col)
    local a, o, h, w = loc_box(loc)
    mapv:line(a, o, a, o + w, col, 2); mapv:line(a + h, o, a + h, o + w, col, 2)
    mapv:line(a, o, a + h, o, col, 2); mapv:line(a, o + w, a + h, o + w, col, 2)
  end
  square(P.l1, CYAN); square(P.l2, P.col)
  mapv:line(P.a[1], P.a[2], P.b[1], P.b[2], WHITE, 1)        -- the distance line
  local km, whole, last, gap = 0, #P.hops > 0, P.b, false    -- the route, from their end to yours
  local function leg(la, lo)
    mapv:line(last[1], last[2], la, lo, gap and GREY or GOLD, gap and 2 or 3)
    km = km + dist(last[1], last[2], la, lo) / 1000
    last, gap = { la, lo }, false
  end
  local named = {}
  for i, k in ipairs(P.hops) do
    if k.la then leg(k.la, k.lo) else whole, gap = false, true end
    named[i] = k.name or "?"
  end
  if P.found then leg(P.a[1], P.a[2]) end
  for _, k in ipairs(P.hops) do if k.la then mapv:marker(k.la, k.lo, GOLD, 11); mapv:marker(k.la, k.lo, PANEL, 5) end end
  for _, d in ipairs({ { P.a, CYAN }, { P.b, P.col } }) do
    mapv:marker(d[1][1], d[1][2], WHITE, 13); mapv:marker(d[1][1], d[1][2], d[2], 9)
  end
  P.whole, P.km, P.named = whole, km, named
  draw_path_foot()
end
draw_path_foot = function()
  local P = app.path
  local y = H - PATH_FOOT
  cv:rect(0, y, W, PATH_FOOT, PANEL, true, 0)
  cv:text(8, y + 3, "You " .. P.l1, CYAN, 14)
  local x = 8 + ui.text_w("You " .. P.l1, 14) + 12
  cv:text(x, y + 3, "Them " .. P.l2, P.col, 14)
  x = x + ui.text_w("Them " .. P.l2, 14) + 12
  cv:text(x, y + 3, snippet(how_far(P.l2, P.l1) or "same square", W - x - 4, 14), WHITE, 14)
  local e, t = P.e, nil
  if #P.hops == 0 then t = via_long(e.h) .. ((e.h or 0) > 0 and ", route not recorded" or "")
  elseif P.scan then t = "Looking up " .. #P.hops .. (#P.hops == 1 and " repeater..." or " repeaters...")
  elseif not P.found then t = via_long(#P.hops) .. ", not in your contacts"
  else t = (P.whole and floor(P.km + 0.5) .. " km via " or "via ") .. table.concat(P.named, " > ") end
  cv:text(8, y + 20, snippet(t, W - 16, 12), P.found and GOLD or GREY, 12)
  x = 8
  if e.name then t = snippet(e.name, W // 2, 14); cv:text(8, y + 34, t, P.col, 14); x = 18 + ui.text_w(t, 14) end
  cv:text(x, y + 35, snippet(when(e.ts) .. (mapv.tiles and mapv:tiles() == 0 and "   (no map tiles here)" or ""), W - x - 8, 12), GREY, 12)
end

-- look the repeaters up: 200 contacts a tick, read 10 at a time (100 at once would take 50 KB)
function app.path_tick()
  local P = app.path
  if P.dirty then P.dirty = false; draw_path(); return end
  for _ = 1, 20 do if not (P.scan and app.path_scan(P)) then break end end
end
function app.path_scan(P)                                    -- true: there's more to read
  local got = mesh and mesh.contacts and mesh.contacts(P.scan, 10) or {}
  for _, c in ipairs(got) do
    if c.type == 2 or c.type == 3 then
      local pk = tostring(c.pubkey or ""):lower()
      for _, k in ipairs(P.hops) do
        if pk:sub(1, #k.id) == k.id and #k.seen < 12 then
          local la, lo = c.lat_e6 or 0, c.lon_e6 or 0
          k.seen[#k.seen + 1] = { name = clean(tostring(c.name or "?"), 20), la = (la ~= 0 or lo ~= 0) and la / 1e6 or nil, lo = lo / 1e6 }
        end
      end
    end
  end
  if #got == 10 and P.scan < 3990 then P.scan = P.scan + 10; return true end
  P.scan = nil
  local at, far = P.b, 3 * dist(P.b[1], P.b[2], P.a[1], P.a[2]) + 200000
  for _, k in ipairs(P.hops) do
    local best, bd
    for _, c in ipairs(k.seen) do
      if c.la then
        local d = dist(at[1], at[2], c.la, c.lo) + dist(c.la, c.lo, P.a[1], P.a[2])
        if d < far and (not bd or d < bd) then best, bd = c, d end   -- one far off is another with the same ID
      end
    end
    if best then k.name, k.la, k.lo = best.name, best.la, best.lo; at = { k.la, k.lo }; P.found = true
    elseif #k.seen == 1 and not k.seen[1].la then k.name = k.seen[1].name end
    k.seen = nil
  end
  if #P.hops > 0 then
    app.known_n = (app.known_n or 0) + 1
    if app.known_n > 5 then app.known, app.known_n = {}, 1 end  -- only the last few: each takes memory
    app.known[P.call .. app.route(P.call)] = P.hops
  end
  if P.found then P.dirty = true else draw_path_foot() end   -- nothing new for the map itself
end

app.known = {}                           -- routes already looked up since the app opened
function app.open_path(call, back)
  local yes, e = app.has_path(call)
  if not yes then return false end
  new_screen("path")
  local ok, v = pcall(wada.map.view, 0, MAP_Y, W, path_h())
  if not ok or not v then return false end
  mapv = v
  local l1, l2 = e.my_loc or my_loc(), e.loc
  local P = { call = call, e = e, l1 = l1, l2 = l2, a = { loc_mid(l1) }, b = { loc_mid(l2) }, col = col_of(call), hops = {}, dirty = true }
  local route = app.route(call)
  local known = route and app.known[call .. route]
  if known then
    P.hops = known
    for _, k in ipairs(known) do if k.la then P.found = true end end
  else
    for id in (route or ""):gmatch("%x+") do P.hops[#P.hops + 1] = { id = id, seen = {} } end
    if #P.hops > 0 then P.scan = 0 end
  end
  app.path = P
  P.back = back
  ok_ms = sys.millis()                                       -- the press that opened this isn't for it
  cv:rect(0, 0, W, MAP_Y, PANEL, true, 0)
  tick_mark(8, 7)
  cv:text(26, 3, call, col_of(call), 16)
  cv:text(26 + ui.text_w(call, 16) + 8, 6, "Confirmed", GOOD, 12)
  if TOUCH then
    button("Delete", W - 110, 2, 56, 20, function() app.ask_delete(call, back) end)
    button("Back", W - 50, 2, 46, 20, function() P.back() end)
    app.draw_btns()
  else
    local t = "OK delete, Left back"
    cv:text(W - 6 - ui.text_w(t, 12), 6, t, GREY, 12)
  end
  sync_input()
  return true
end

end

-- the square at a point: the worked one there, else the nearest pin within a fingertip (zoomed
-- out, a 5 km square is far too small to hit), else the plain 6-character square
local function square_at(la, lo)
  local name = maiden(la, lo, 6)
  if squares[name] or not mapv then return name end
  local x, y = mapv:to_screen(la, lo)
  local a2, o2 = mapv:to_latlon(x + 26, y + 26)              -- only the ones close by need measuring
  local da, dlo = math.abs(a2 - la), math.abs(o2 - lo)
  local best, bd
  for loc in pairs(squares) do
    local a, o = loc_mid(loc)
    if a - la < da and la - a < da and o - lo < dlo and lo - o < dlo then
      local px, py = mapv:to_screen(a, o)
      local dx, dy = px - x, py - 6 - y                      -- the pin stands above its point
      local d = dx * dx + dy * dy
      if d < 18 * 18 and (not bd or d < bd) then best, bd = loc, d end
    end
  end
  return best or name
end

local function draw_map_bars()
  local la, lo = centre()
  local name = square_at(la, lo)
  local found = squares[name] and sum_up(nil, name).who or {}
  cv:rect(0, 0, W, MAP_Y, PANEL, true, 0)
  local n = n_squares
  cv:text(8, 4, n == 0 and "No squares yet" or (n .. (n == 1 and " square, " or " squares, ") .. n_stations .. (n_stations == 1 and " station" or " stations")), WHITE, 14)
  local y = H - MAP_FOOT
  cv:rect(0, y, W, MAP_FOOT, PANEL, true, 0)
  local x = 8
  cv:text(x, y + 6, name, WHITE, 14); x = x + ui.text_w(name, 14) + 8
  local tag = mp.pan and "PAN" or "ZOOM"
  local right = TOUCH and W - 8 or W - ui.text_w(tag, 12) - 14
  if not TOUCH then cv:text(right + 6, y + 6, tag, mp.pan and GOLD or CYAN, 12) end
  if #found == 0 then
    cv:text(x, y + 7, mp.no_tiles and "No map tiles: see the Map tab on Wi-Fi" or snippet(how_far(name) or "nobody yet", right - x, 12), GREY, 12)
  end
  for i, st in ipairs(found) do
    local t = i < #found and st.call .. "," or st.call
    local tw = ui.text_w(t, 14)
    if x + tw > right - 20 then cv:text(x, y + 6, "+" .. #found - i + 1, GREY, 14); break end
    cv:text(x, y + 6, t, col_of(st.call), 14); x = x + tw + 6
  end
  app.draw_btns()
end

open_map = function()
  new_screen("map")
  local ok, v = false, nil
  if caps.map and wada.map then ok, v = pcall(wada.map.view, 0, MAP_Y, W, map_h()) end
  if not ok or not v then
    view = "nomap"
    heading("Grid map", "This firmware has no map view for apps")
    bottom_list(1); add("< Back", function() open_chat() end); sync_input()
    return
  end
  mapv = v
  button("Chat", W - 50, 2, 46, 20, function() open_chat() end)
  if TOUCH then
    button("-", W - 110, 2, 26, 20, function() app.zoom(-1) end)
    button("+", W - 80, 2, 26, 20, function() app.zoom(1) end)
  end
  mp.bars = true
  recentre()
  sync_input()
end

function app.zoom(d)
  mp.zoom = min(max(mp.zoom + d, 4), 14)
  store.set("zm", tostring(mp.zoom))
  recentre()
end
local function nudge(dir)
  local la, lo = centre()
  local x, y = mapv:to_screen(la, lo)
  local dx = dir == "left" and -W // 5 or dir == "right" and W // 5 or 0
  local dy = dir == "up" and -map_h() // 5 or dir == "down" and map_h() // 5 or 0
  local a, o = mapv:to_latlon(x + dx, y + dy)
  if a then mp.look = { min(max(a, -80), 80), ((o + 180) % 360) - 180 }; recentre() end
end

open_square = function(name)
  local q = squares[name] and sum_up(nil, name)
  local found = q and q.who or {}
  new_screen("square")
  heading(name .. "   " .. (how_far(name) or "your own square"), not q and "Nobody worked here yet: work someone in it to colour it in"
    or q.n .. (q.n == 1 and " contact with " or " contacts with ") .. #found .. (#found == 1 and " station" or " stations") .. ", best " .. via_long(q.h)
      .. (#name == 4 and " (4 characters given)" or ""), q and col_of(found[1].call))
  make_list(46)
  if q then add("Last: " .. when(q.last) .. "  " .. found[1].call, function() open_station(found[1].call, function() open_square(name) end) end) end
  for i, s in ipairs(found) do
    if i > 40 then break end
    add(s.call .. "  " .. s.n .. "x  " .. via(s.h) .. "  >", function() open_station(s.call, function() open_square(name) end) end, col_of(s.call))
  end
  if not TOUCH then
    add(mp.pan and "Arrows: move the map (change to zoom)" or "Arrows: zoom (change to moving)", function() mp.pan = not mp.pan; open_map() end)
  end
  add("< Back to the map", function() open_map() end)
  add("< Back to the chat", function() open_chat() end)
  sync_input()
end

-- ---------- lifecycle ----------
local function stored(k, prefix)
  local v = tostring(store.get(k, "") or "")
  return v:sub(1, #prefix) == prefix and v:sub(#prefix + 1) or nil
end

function app.on_open(w, h)
  W, H = w, h
  local c = stored("call", "c:"); if call_ok(c) then me.call = c end
  me.name = app.name_of(stored("name", "n:"))
  local l = stored("loc", "l:"); if loc_ok(l) then me.loc = l end
  me.prec = stored("prec", "p") == "4" and 4 or 6
  chan = stored("chan", "c:")
  only_mine = tostring(store.get("show", "")) == "mine"
  heard_ever = stored("heard", "y") ~= nil
  cq_ts = int(stored("cq", "t")) or 0
  app.gone = int(stored("gone", "g")) or 0
  mp.zoom = min(max(int(store.get("zm", 10)) or 10, 4), 14)
  settle_channel()
  loading = { at = 1 }
  app.book = fs and fs.read and fs.read(LOG_FILE) or ""
  if app.book:find("[^\n]$") then app.book = app.book .. "\n" end
  local n = 0
  for _ in app.book:gmatch("\n") do n = n + 1 end
  local from = 1
  for _ = LOG_MAX + 1, n do from = app.book:find("\n", from, true) + 1 end   -- too many: the latest
  if from > 1 then app.book = app.book:sub(from) end
  load_state()
  open_chat()
  wada.timer.every(250)
end

function app.on_tick()
  if loading then load_step(); if not loading then dirty = true end return end
  tap_tick(view)
  local now = sys.millis()
  if pending_ok then
    pending_ok = false
    if view == "chat" then
      if missing() then open_settings()
      elseif not sel and owed_count() > 0 then app.reply()
      elseif #feed == 0 then open_menu() else open_msg(sel or bot) end
    elseif view == "map" then open_square(square_at(centre()))
    elseif view == "path" then app.ask_delete(app.path.call, app.path.back) end
  end
  pump_outbox(now)
  if now > (app.quiet_ms or 0) then
    app.quiet_ms = now + 10000
    if drop_quiet() then dirty = true; if view == "contacts" then open_contacts() end end
  end
  save_files()
  if view == "chat" and dirty then dirty = false; draw_chat() end
  if view == "path" and mapv then app.path_tick() end
  if view == "map" and mapv then
    if now > mp.tiles_ms and mapv.tiles then
      local none = mapv:tiles() == 0
      if none ~= mp.no_tiles then mp.no_tiles, mp.bars = none, true end
      mp.tiles_ms = now + 3000
    end
    if mp.dirty then rebuild_map(); mp.bars = true           -- the bars on the next tick: both cost a lot
    elseif mp.bars then mp.bars = false; draw_map_bars() end
  end
end

-- ---------- input ----------
local function pick(d)
  if #feed == 0 then return end
  if not sel then sel = bot else sel = max(1, min(#feed, sel + d)) end
  dirty = true
end

local function handle_input(ev)
  if tap_input(ev, view) then return end
  if view ~= "chat" and view ~= "map" and view ~= "path" then return end
  local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
  if type(d) == "string" and #d == 1 then d = d:lower() end
  -- OK arrives as down, up and "enter": count it once, and act on the next tick so the rest of the
  -- press can't pick a row on the screen it opens
  if d == "enter" or (not TOUCH and ev.type == "up") then
    local now = sys.millis()
    if now - ok_ms >= 400 then ok_ms = now; pending_ok = true end
    return
  end
  if view == "path" then
    if d == "left" or d == "l" or d == "q" or d == "backspace" then app.path.back() end
    return
  end
  if view == "map" then
    if d == "up" or d == "down" or d == "left" or d == "right" then
      if mp.pan then nudge(d) elseif d == "up" or d == "down" then app.zoom(d == "up" and 1 or -1) end
    elseif d == "+" or d == "=" then app.zoom(1)
    elseif d == "-" then app.zoom(-1)
    elseif d == "m" then mp.pan = not mp.pan; mp.bars = true
    elseif d == "c" then mp.look = nil; recentre()
    elseif d == "l" or d == "q" or d == "backspace" then open_chat() end
    return
  end
  if d == "up" then pick(-1)
  elseif d == "down" then pick(1)
  elseif d == "c" then open_cq()
  elseif d == "m" then open_map()
  elseif d == "b" then open_book(1)
  elseif d == "i" then app.from_menu = false; open_contacts()
  elseif d == "f" then app.show()
  elseif d == "l" then open_menu()
  elseif not TOUCH and d == "right" then open_menu()
  elseif not TOUCH and d == "left" then open_map() end
end
app.on_input = handle_input

-- With no touch screen the firmware walks its cursor over lists only while the app has no
-- on_input: take the keys on the chat and the map, hand them back everywhere else.
sync_input = function()
  if TOUCH then return end
  local want = handle_input
  if view ~= "chat" and view ~= "map" and view ~= "path" then want = nil end
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  for _, b in ipairs(app.btns) do
    if ev.x >= b.x - 3 and ev.x <= b.x + b.w + 3 and ev.y >= b.y - 4 and ev.y <= b.y + b.h + 4 then b.fn(); return end
  end
  if view == "chat" then
    if ev.y < HEAD_H then if ev.x < W - 50 and owed_count() > 0 then app.reply() end return end
    if ev.y > H - FOOT_H then if ev.x > 54 and ev.x < W - 106 then bot, sel, dirty = #feed, nil, true end return end
    if #feed == 0 and missing() then open_settings(); return end
    for i = bot, top_vis, -1 do
      local m = feed[i]
      if m and m.y and ev.y >= m.y and ev.y <= m.y + m.hgt then
        open_msg(i)
        return
      end
    end
  elseif view == "map" and mapv then
    local y = ev.y - MAP_Y
    if y < 0 or y > map_h() then return end
    local a, o = mapv:to_latlon(ev.x, y)
    if not a then return end
    if ev.type == "long" then open_square(square_at(a, o)) else mp.look = { a, o }; recentre() end
  end
end

function app.on_close()
  close_map()
  if not (fs and fs.write) then return end
  -- one write a second at most: a contact not yet in the book matters more than the chat
  if #log_new > 0 and not log_rewrite then fs.append(LOG_FILE, app.join(log_new))
  elseif log_rewrite then
    fs.write(LOG_FILE, app.book)
  elseif routes_dirty then fs.write(ROUTE_FILE, app.routes:sub(2))
  elseif state_dirty_ms then fs.write(STATE_FILE, state_text()) end
end

return app
