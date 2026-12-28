-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- mhmap.lua: Maidenhead Map. Your Maidenhead locator, and the grid drawn over the map.
--
-- The header shows your locator (8 characters, e.g. IO84lk53) from GPS, or from the node's
-- set position when there's no fix. The grid draws at whatever level suits the zoom: fields
-- (IO), squares (IO84), subsquares (IO84lk) and extended squares (IO84lk53).
-- Look around with the arrows / trackball (or swipe), +/- to zoom, tap to look somewhere: the
-- crosshair's locator, distance and bearing from you show at the bottom. C (or a long-press, or
-- a trackball click) comes back to you. B, or a tap on the header, shows your locator big, with
-- the phonetic spelling for reading out on air.
--
-- Read-only: GPS and the node's set position. It never transmits, needs no permissions,
-- and stores only the zoom level (on a zoom press).
-- Keys: M zoom/pan mode (arrows: Up/Down zoom, or move the map) · +/- zoom · C back to me · B big locator.
-- No touch screen (ThinkNode M9...): starts in zoom mode, OK (or M) swaps zoom and pan, like the
-- firmware map's MAP key (which an app never gets: the firmware closes the app on it).
-- Install: /meshcomod/apps/mhmap.lua (+ mhmap.json) on the SD card.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local geo = wada.geo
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
local floor, abs, min, max = math.floor, math.abs, math.min, math.max

-- ---------- look ----------
local BG, PANEL = 0x0D121B, 0x060A18
local GOLD, CYAN, WHITE, INK = 0xFFC94A, 0x5FD7E8, 0xFFFFFF, 0x10131A
local WARN = C.warn or 0xE8A33D
-- grid levels, coarse to fine: characters, size in degrees (lon, lat), line colour
local LEVELS = {
  { n = 2, dlon = 20,      dlat = 10,      col = 0xFF8A5C, name = "field" },
  { n = 4, dlon = 2,       dlat = 1,       col = 0xFFC94A, name = "square" },
  { n = 6, dlon = 1 / 12,  dlat = 1 / 24,  col = 0x7FE0A0, name = "subsquare" },
  { n = 8, dlon = 1 / 120, dlat = 1 / 240, col = 0x5FD7E8, name = "extended" },
}
local MAX_LINES = 18                    -- a level is drawn when about this many lines (or fewer) fit
local ZOOM_MIN, ZOOM_MAX, ZOOM_DEF = 3, 17, 12

-- ---------- state ----------
local W, H, MAP_Y, MAP_H = 320, 216, 40, 146
local mapv, top, bot, cv
local view = "map"                      -- "map", "big", "nomap"
local zoom = ZOOM_DEF
local me, me_src                        -- your position { lat, lon }, and "GPS" / "node"
local look                              -- where the crosshair is when looking around, else nil (following you)
local dirty, drawn_key = true, ""
local frame, hint_until = 0, 0
local widget_key = ""
local no_tiles, tiles_ms = false, 0     -- the map only draws tiles cached on the SD card
local pan_mode = TOUCH                  -- arrows pan (true) or Up/Down zoom (false); M toggles
local mode_until, ok_ms = 0, -1e9

-- ---------- Maidenhead ----------
-- 8 characters, worked out in whole steps of the finest square so it's exact on every device
local function maiden(lat, lon)
  lat = min(max(lat, -90), 89.999999)
  lon = ((lon + 180) % 360) - 180
  local X, Y = floor((lon + 180) * 120), floor((lat + 90) * 240)
  return string.char(65 + X // 2400, 65 + Y // 2400) .. (X % 2400) // 240 .. (Y % 2400) // 240
      .. string.char(97 + (X % 240) // 10, 97 + (Y % 240) // 10) .. X % 10 .. Y % 10
end
-- south-west corner of the square at level lv that holds (lat, lon)
local function cell(lv, lat, lon)
  local L = LEVELS[lv]
  return floor((lat + 90) / L.dlat) * L.dlat - 90, floor((lon + 180) / L.dlon) * L.dlon - 180
end

local function dist(a1, o1, a2, o2)
  if geo and geo.distance then return geo.distance(a1, o1, a2, o2) end
  local dy = (a2 - a1) * 111320
  local dx = (o2 - o1) * 111320 * math.cos(math.rad(a1))
  return math.sqrt(dx * dx + dy * dy)
end
local function bearing(a1, o1, a2, o2)
  if geo and geo.bearing then return geo.bearing(a1, o1, a2, o2) end
  return (math.deg(math.atan((o2 - o1) * math.cos(math.rad(a1)), a2 - a1)) + 360) % 360
end
local CARD = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }
local function cardinal(d) return CARD[floor((d % 360) / 45 + 0.5) % 8 + 1] end
local function km(m)
  if m < 1000 then return floor(m / 10 + 0.5) * 10 .. " m" end
  if m < 100000 then return string.format("%.1f km", m / 1000) end
  return floor(m / 1000 + 0.5) .. " km"
end

-- ---------- position ----------
local function read_position()
  local g = sys.gps and sys.gps()
  if g and g.lat_e6 and (g.lat_e6 ~= 0 or g.lon_e6 ~= 0) then
    return { lat = g.lat_e6 / 1e6, lon = g.lon_e6 / 1e6 }, "GPS"
  end
  local s = mesh and mesh.self and mesh.self()             -- only the node's set position is used
  if s and s.lat_e6 and s.lat_e6 ~= 0 then return { lat = s.lat_e6 / 1e6, lon = s.lon_e6 / 1e6 }, "node" end
  return nil, nil
end

local function centre() return look or me end

-- ---------- the map ----------
local function box(la, lo, L, col, wid)
  local la2, lo2 = la + L.dlat, lo + L.dlon
  mapv:line(la, lo, la, lo2, col, wid); mapv:line(la2, lo, la2, lo2, col, wid)
  mapv:line(la, lo, la2, lo, col, wid); mapv:line(la, lo2, la2, lo2, col, wid)
end

-- the finest level that fits on screen, given the view's span in degrees
local function fit_level(span_lat, span_lon)
  local best = 1
  for i, L in ipairs(LEVELS) do
    if span_lat / L.dlat <= MAX_LINES and span_lon / L.dlon <= MAX_LINES then best = i end
  end
  return best
end

local function grid_lines(lv, la1, lo1, la2, lo2, wid)
  local L = LEVELS[lv]
  local a = math.ceil((la1 + 90) / L.dlat) * L.dlat - 90
  while a <= la2 do mapv:line(a, lo1, a, lo2, L.col, wid); a = a + L.dlat end
  local o = math.ceil((lo1 + 180) / L.dlon) * L.dlon - 180
  while o <= lo2 do mapv:line(la1, o, la2, o, L.col, wid); o = o + L.dlon end
end

local level_shown = 1
local function rebuild()
  dirty = false
  mapv:clear()
  local la1, lo1 = mapv:to_latlon(0, MAP_H)
  local la2, lo2 = mapv:to_latlon(W, 0)
  if not (la1 and la2) then return end
  la1, la2 = max(la1, -90), min(la2, 90)
  local lv = fit_level(la2 - la1, lo2 - lo1)
  level_shown = lv
  if lv > 1 then grid_lines(lv - 1, la1, lo1, la2, lo2, 3) end   -- the level above, bolder
  grid_lines(lv, la1, lo1, la2, lo2, 1)
  -- the square you're in, at the finest level shown, and its crosshair twin
  local c = centre()
  if me then
    local a, o = cell(lv, me.lat, me.lon)
    box(a, o, LEVELS[lv], WHITE, 2)
  end
  if look then
    local a, o = cell(lv, look.lat, look.lon)
    box(a, o, LEVELS[lv], GOLD, 2)
    -- crosshair: two short lines 8 px each way, worked out from the screen
    local cx, cy = W // 2, MAP_H // 2
    local ta, to_ = mapv:to_latlon(cx, cy - 8); local ba, bo = mapv:to_latlon(cx, cy + 8)
    local la_, lo_ = mapv:to_latlon(cx - 8, cy); local ra, ro = mapv:to_latlon(cx + 8, cy)
    if ta and ba then mapv:line(ta, to_, ba, bo, GOLD, 2) end
    if la_ and ra then mapv:line(la_, lo_, ra, ro, GOLD, 2) end
  end
  if me then
    mapv:marker(me.lat, me.lon, WHITE, 9)
    mapv:marker(me.lat, me.lon, CYAN, 6)
  end
end

local function recentre()
  local c = centre()
  if not mapv or not c then return end
  mapv:center(c.lat, c.lon, zoom)
  dirty = true
end

-- ---------- header and footer ----------
app.btns = {}                                                -- drawn buttons on this screen; on_tap checks them
local function button(t, x, y, w, h, fn) app.btns[#app.btns + 1] = { t = t, x = x, y = y, w = w, h = h, fn = fn } end
local function draw_btns()
  for _, b in ipairs(app.btns) do
    cv:rect(b.x, b.y, b.w, b.h, 0x2A323C, true, 6)
    cv:text(b.x + (b.w - ui.text_w(b.t, 12)) // 2, b.y + (b.h - 15) // 2, b.t, WHITE, 12)
  end
end

local function draw_top()
  cv = top
  cv:fill(BG)
  if me then
    local loc = maiden(me.lat, me.lon)
    cv:text(6, 3, loc:sub(1, 6), WHITE, 20)
    cv:text(6 + ui.text_w(loc:sub(1, 6), 20) + 2, 3, loc:sub(7, 8), CYAN, 20)
    local ll = string.format("%.5f, %.5f", me.lat, me.lon)       -- the Menu button sits top right
    cv:text(6, 26, ll, C.sub, 10)
    cv:text(12 + ui.text_w(ll, 10), 26, me_src == "GPS" and "GPS" or "set position", me_src == "GPS" and C.good or WARN, 10)
  else
    cv:text(6, 4, "Maidenhead Map", C.text, 16)
    cv:text(6, 24, "No position yet: head outside for GPS", WARN, 12)
  end
  local L = LEVELS[level_shown]
  local g = "grid: " .. L.name
  cv:text(W - 6 - ui.text_w(g, 10), 26, g, L.col, 10)
  draw_btns()
end

local function draw_bot(now)
  cv = bot
  cv:fill(PANEL)
  cv:rect(4, 2, W - 8, 26, BG, true, 6)
  local t, col
  local tag = pan_mode and "PAN" or "ZOOM"                   -- which mode the arrows are in
  local tw = ui.text_w(tag, 10)
  cv:rect(W - 14 - tw, 7, tw + 8, 16, pan_mode and GOLD or CYAN, true, 4)
  cv:text(W - 10 - tw, 9, tag, INK, 10)
  if now < mode_until then
    local how = TOUCH and "M" or "OK/M"
    t = pan_mode and ("Pan: arrows move the map. " .. how .. ": zoom") or ("Zoom: Up/Down. " .. how .. ": pan" .. (TOUCH and "" or ". Right: menu"))
    col = pan_mode and GOLD or CYAN
  elseif now < hint_until then
    t = TOUCH and "Tap: look  +/-: zoom  M: mode  C: me" or "Up/Down: zoom  OK: pan  Right: menu"
    col = C.sub
  elseif no_tiles and (now // 3000) % 2 == 0 then
    t, col = "No map tiles: open the Map tab on Wi-Fi", WARN
  elseif look then
    t = "+ " .. maiden(look.lat, look.lon)
    if me then
      t = t .. "  " .. km(dist(me.lat, me.lon, look.lat, look.lon)) .. " " .. cardinal(bearing(me.lat, me.lon, look.lat, look.lon))
    end
    col = GOLD
  elseif me then
    t = "You're in " .. maiden(me.lat, me.lon):sub(1, LEVELS[level_shown].n)
    col = C.text
  else
    t = "Waiting for a position"
    col = WARN
  end
  cv:text(10, 8, t, col, 12)
end

-- ---------- big locator ----------
local function draw_big()
  cv:fill(BG)
  if not me then
    cv:text(12, 20, "No position yet", WARN, 20)
    cv:text(12, 50, "Head outside for a GPS fix.", C.sub, 12)
    return
  end
  local loc = maiden(me.lat, me.lon)
  cv:text(12, 8, "Your locator", C.sub, 14)
  cv:text(12, 34, loc:sub(1, 6), WHITE, 36)
  cv:text(12 + ui.text_w(loc:sub(1, 6), 36) + 4, 34, loc:sub(7, 8), CYAN, 36)
  -- phonetic spelling, all 8 characters, for reading it out on air
  local NATO = { A = "Alfa", B = "Bravo", C = "Charlie", D = "Delta", E = "Echo", F = "Foxtrot", G = "Golf",
    H = "Hotel", I = "India", J = "Juliett", K = "Kilo", L = "Lima", M = "Mike", N = "November", O = "Oscar",
    P = "Papa", Q = "Quebec", R = "Romeo", S = "Sierra", T = "Tango", U = "Uniform", V = "Victor",
    W = "Whiskey", X = "X-ray", ["0"] = "Zero", ["1"] = "One", ["2"] = "Two", ["3"] = "Three",
    ["4"] = "Four", ["5"] = "Five", ["6"] = "Six", ["7"] = "Seven", ["8"] = "Eight", ["9"] = "Nine" }
  local words = {}
  for i = 1, 8 do
    local ch = loc:sub(i, i):upper()
    words[#words + 1] = NATO[ch] or ch
  end
  local line, y = "", 90
  for _, wd in ipairs(words) do                            -- wrap the spelling to the screen
    local try = line == "" and wd or (line .. " " .. wd)
    if ui.text_w(try, 14) > W - 24 then cv:text(12, y, line, C.text, 14); y = y + 20; line = wd
    else line = try end
  end
  cv:text(12, y, line, C.text, 14)
  cv:text(12, y + 26, string.format("%.5f, %.5f  (%s)", me.lat, me.lon, me_src == "GPS" and "GPS" or "set position"), C.sub, 12)
  cv:text(12, H - 20, TOUCH and "Tap to go back to the map" or "B or OK: back to the map", C.sub, 12)
end

-- ---------- screens ----------
local function close_map()
  if mapv then pcall(function() mapv:close() end) end
  mapv, top, bot = nil, nil, nil
end

local open_menu, sync_input                                   -- defined below
local function menu_button()
  button("Menu", W - 46, 3, 42, 18, function() open_menu() end)
end

-- One full-page drawing area, two strips for the map screen and one list, made once and reused. The
-- firmware keeps the memory of each canvas until the app closes, so new ones per screen would
-- slowly use it all up. Whatever a screen doesn't need waits out of sight, to the right.
local function put_away()
  if not app.page then
    app.page = ui.canvas(W, H)
    app.strip1, app.strip2 = ui.canvas(W, MAP_Y), ui.canvas(W, 30)
  end
  if app.list then app.list:clear(); app.list:pos(W + 20, 0) end
  app.btns = {}
  app.page:pos(W + 20, 0); app.strip1:pos(W + 20, 0); app.strip2:pos(W + 20, 0)
end
local function show_page()                                   -- every screen but the map
  put_away()
  cv = app.page; cv:pos(0, 0); cv:fill(BG)
end
local function show_strips()                                 -- above and below the map
  put_away()
  app.strip1:pos(0, 0); app.strip2:pos(0, H - 30)
  return app.strip1, app.strip2
end

local function open_map()
  close_map()
  local ok, v = false, nil
  if caps.map and wada.map and ui.clear then ok, v = pcall(wada.map.view, 0, MAP_Y, W, MAP_H) end
  if not ok or not v then
    view = "nomap"
    show_page()
    menu_button()
    sync_input()
    return
  end
  mapv = v
  top, bot = show_strips()
  view = "map"
  menu_button()
  sync_input()
  recentre()
end

local function open_big()
  close_map()
  view = "big"
  show_page()
  draw_big()
  sync_input()
end

-- ---------- moving around ----------
local function set_zoom(z)
  zoom = min(max(z, ZOOM_MIN), ZOOM_MAX)
  store.set("zm", tostring(zoom))                           -- only on a zoom press
  recentre()
end

local function look_at(lat, lon)
  if not lat then return end
  look = { lat = min(max(lat, -85), 85), lon = ((lon + 180) % 360) - 180 }
  recentre()
end

local function back_to_me()
  look = nil
  if not me then return end
  recentre()
end

-- arrows / trackball / swipe: look a quarter of the screen that way
local function nudge(dir)
  local c = centre()
  if not (mapv and c) then return end
  local cx, cy = W // 2, MAP_H // 2
  local dx = dir == "left" and -W // 4 or dir == "right" and W // 4 or 0
  local dy = dir == "up" and -MAP_H // 4 or dir == "down" and MAP_H // 4 or 0
  local x0, y0 = mapv:to_screen(c.lat, c.lon)                -- where the centre really is now
  local la, lo = mapv:to_latlon((x0 or cx) + dx, (y0 or cy) + dy)
  look_at(la, lo)
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  MAP_H = H - MAP_Y - 30
  zoom = min(max(floor(tonumber(store.get("zm", ZOOM_DEF)) or ZOOM_DEF), ZOOM_MIN), ZOOM_MAX)
  me, me_src = read_position()
  hint_until = sys.millis() + 5000
  open_map()
  wada.timer.every(250)
end

local function publish()
  if not (caps.widget and wada.widget and me) then return end
  local loc = maiden(me.lat, me.lon)
  local key = loc .. me_src
  if key == widget_key then return end                       -- the widget is a file: only on change
  if wada.widget.set({ title = "Maidenhead", value = loc:sub(1, 6), line = loc .. (me_src == "GPS" and "  (GPS)" or "  (set position)") }) ~= false then
    widget_key = key
  end
end

function app.on_tick()
  tap_tick(view)
  local now = sys.millis()
  frame = frame + 1
  if frame % 4 == 0 then                                     -- position once a second
    local p, src = read_position()
    if p then
      local moved = not me or dist(me.lat, me.lon, p.lat, p.lon) > 3
      if moved or src ~= me_src then
        local first = not me
        me, me_src = p, src
        if first and not look then recentre() end
        if not look and mapv then
          local x, y = mapv:to_screen(me.lat, me.lon)        -- follow you when you near the edge
          if x and (x < W * 0.2 or x > W * 0.8 or y < MAP_H * 0.2 or y > MAP_H * 0.8) then recentre() end
        end
        dirty = true
        if view == "big" then draw_big() end
      end
    end
    if frame % 40 == 0 then publish() end                    -- every 10 s it checks; writes only on change
  end
  if view == "map" and mapv then
    if dirty then rebuild() end
    if now > tiles_ms and mapv.tiles then no_tiles = mapv:tiles() == 0; tiles_ms = now + 3000 end
    draw_top()
    draw_bot(now)
  elseif view == "nomap" then
    cv:fill(BG)
    top = cv; draw_top()
    cv:text(12, 60, "This firmware has no map view for apps.", C.sub, 12)
    cv:text(12, 80, "Your locator is shown above. B: big view.", C.sub, 12)
  end
end

-- Zoom and pan modes, like the firmware's own map on the M9 (where its MAP key toggles pan mode).
-- That MAP key closes the app before an app sees it, so here M toggles, and on boards with no
-- touch screen OK does too. Zoom mode: Up/Down zoom. Pan mode: the arrows move the map.
local function toggle_mode()
  pan_mode = not pan_mode
  mode_until = sys.millis() + 2500                          -- say which mode for a moment
end

-- ---------- menu ----------
local menu_list, open_help
local function mode_text() return pan_mode and "Arrows: pan (M)" or "Arrows: zoom (M)" end

local function draw_menu_panel()
  cv:fill(BG)
  cv:text(8, 6, "Menu", C.text, 16)
  cv:rect(8, 30, 140, H - 38, PANEL, true, 10)
  local y = 38
  if me then
    local loc = maiden(me.lat, me.lon)
    cv:text(16, y, "You're in", C.sub, 12); y = y + 16
    cv:text(16, y, loc:sub(1, 6), WHITE, 16)
    cv:text(16 + ui.text_w(loc:sub(1, 6), 16) + 1, y, loc:sub(7, 8), CYAN, 16); y = y + 24
    cv:text(16, y, string.format("%.5f", me.lat), C.text, 12); y = y + 15
    cv:text(16, y, string.format("%.5f", me.lon), C.text, 12); y = y + 15
    cv:text(16, y, me_src == "GPS" and "from GPS" or "set position", me_src == "GPS" and C.good or WARN, 12); y = y + 22
  else
    cv:text(16, y, "No position yet", WARN, 12); y = y + 30
  end
  cv:text(16, y, "Zoom " .. zoom, C.sub, 12); y = y + 15
  cv:text(16, y, "Grid: " .. LEVELS[level_shown].name, LEVELS[level_shown].col, 12)
end

local function close_menu() menu_list = nil; open_map() end

open_menu = function()
  close_map()
  view = "menu"
  show_page()
  draw_menu_panel()
  if not app.list then app.list = ui.list(156, 30, W - 160, H - 34) end
  menu_list = app.list; menu_list:pos(156, 30)
  menu_list:add(mode_text(), function() toggle_mode(); menu_list:set(1, mode_text()) end)
  menu_list:add("Big locator", function() menu_list = nil; open_big() end)
  menu_list:add("Back to me", function() look = nil; close_menu() end)
  menu_list:add("User guide", function() open_help() end)
  menu_list:add("Back to map", close_menu)
  sync_input()                                               -- no touch: let the d-pad walk the list
end

-- ---------- user guide ----------
local HELP = {
  { "Locators", {
    "A Maidenhead locator names a square on the map. Each pair of characters makes it smaller:",
    "IO: field, 20 x 10 degrees.  IO84: square, 2 x 1 degrees (about 130 x 110 km in the UK).",
    "IO84lk: subsquare (about 5 x 4.6 km).  IO84lk43: extended (about 500 x 460 m)." } },
  { "Your position", {
    "The header shows your locator, worked out on the device from GPS.",
    "No GPS fix? It uses the position set for your node, and says \"set position\" in orange.",
    "B, or a tap on the header, shows it big, with the phonetic spelling for reading out on air." } },
  { "The grid", {
    "The grid draws at the level that suits the zoom: fields, squares, subsquares, then extended squares.",
    "The level above is drawn in bold. The white box is the square you're in.",
    "Look somewhere else and the bottom line gives its locator, distance and direction from you." } },
  { "Moving around", TOUCH and {
    "Tap the map to look there (gold box). Long-press, C or a trackball click comes back to you.",
    "+ and - zoom. M swaps the trackball between pan (moves the map) and zoom (up/down zooms).",
    "The tag at the bottom right shows PAN or ZOOM." } or {
    "OK (or M) swaps between ZOOM and PAN, like the MAP key on the firmware's own map.",
    "ZOOM: Up/Down zoom, Right opens this menu, Left comes back to you.",
    "PAN: the arrows move the map. The tag at the bottom right shows which." } },
  { "Keys", {
    "M zoom/pan.  + and - zoom.  C back to you.  B big locator.  L menu.",
    "In the guide, Left and Right turn the pages." } },
  { "Map tiles", {
    "The map draws tiles saved on the SD card. If an area is blank, open the Map tab on Wi-Fi and look over it at a few zoom levels first.",
    "The locator and grid work with no tiles at all." } },
  { "Privacy", {
    "This app never transmits and asks for no permissions.",
    "Your position stays on the device. It saves only the zoom level." } },
}
local help_page = 1
local HELP_KEYS = not TOUCH and "Left/Right: page   Up: menu" or nil

local function draw_help()
  cv:fill(BG)
  local pg = HELP[help_page]
  cv:text(8, 6, "User guide", C.text, 16)
  cv:text(8, 28, help_page .. "/" .. #HELP .. "  " .. pg[1], GOLD, 14)
  local y, maxw = 50, W - 20
  for _, para in ipairs(pg[2]) do
    local line = ""
    for word in para:gmatch("%S+") do                       -- wrap to the screen width
      local try = line == "" and word or (line .. " " .. word)
      if ui.text_w(try, 12) > maxw and line ~= "" then
        cv:text(10, y, line, C.text, 12); y = y + 15; line = word
      else line = try end
    end
    cv:text(10, y, line, C.text, 12); y = y + 19
  end
  draw_btns()
  if HELP_KEYS then cv:text(W - 8 - ui.text_w(HELP_KEYS, 12), 8, HELP_KEYS, CYAN, 12) end
end

local function help_turn(dlt)
  help_page = min(max(help_page + dlt, 1), #HELP)
  draw_help()
end

open_help = function()
  view, help_page = "help", 1
  menu_list = nil
  show_page()
  if TOUCH then
    button("Back", W - 46, 3, 42, 18, function() open_menu() end)
    button("< Prev", 8, H - 28, 70, 24, function() help_turn(-1) end)
    button("Next >", W - 78, H - 28, 70, 24, function() help_turn(1) end)
  end
  ok_ms = sys.millis()                                       -- the rest of the press that opened it is not "next"
  draw_help()
  sync_input()
end

-- ---------- input ----------
local function handle_input(ev)
  if tap_input(ev, view) then return end
  local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
  if type(d) == "string" and #d == 1 then d = d:lower() end
  if ev.type == "key" and ev.code == 0x85 then d = "m" end  -- the M9 MAP key, if a firmware passes it on
  -- OK on a d-pad board arrives as a down/up pair and an "enter" key: count it once
  local ok = d == "enter" or (not TOUCH and ev.type == "up")
  if ok then
    local now = sys.millis()
    if now - ok_ms < 400 then return end
    ok_ms = now
  elseif ev.type == "down" or ev.type == "up" then return end
  if view == "help" then                                     -- keys turn the pages
    if d == "left" or d == "," then help_turn(-1)
    elseif d == "right" or d == "." or ok then help_turn(1)
    elseif d == "l" or d == "q" or d == "backspace" or (not TOUCH and d == "up") then open_menu() end
    return
  end
  if view == "menu" then
    if d == "l" or d == "q" or d == "backspace" then close_menu() end
    return
  end
  if view == "big" then
    if d == "b" or ok or d == "q" or d == "backspace" or d == "m" then open_map() end
    return
  end
  if ok then
    if TOUCH then back_to_me() else toggle_mode() end       -- trackball click: back to you; M9 OK: mode
    return
  end
  if d == "l" then open_menu()
  elseif d == "m" then toggle_mode()
  elseif not pan_mode and not TOUCH and d == "right" then open_menu()   -- M9 zoom mode: Right menu
  elseif not pan_mode and not TOUCH and d == "left" then back_to_me()   -- and Left back to you
  elseif (d == "up" or d == "down") and not pan_mode then set_zoom(zoom + (d == "up" and 1 or -1))
  elseif d == "left" or d == "right" or d == "up" or d == "down" then
    if pan_mode then nudge(d) end
  elseif d == "+" or d == "=" then set_zoom(zoom + 1)
  elseif d == "-" then set_zoom(zoom - 1)
  elseif d == "c" then back_to_me()
  elseif d == "b" then open_big()
  end
end
app.on_input = handle_input

-- With no touch screen the firmware walks its cursor over lists and buttons only while the app
-- has no on_input: hand the keys back on the menu.
sync_input = function()
  if TOUCH then return end
  local want = handle_input
  if view == "menu" then want = nil end
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  for _, b in ipairs(app.btns) do                            -- a little slack round each drawn button
    if ev.x >= b.x - 4 and ev.x < b.x + b.w + 4 and ev.y >= b.y - 4 and ev.y < b.y + b.h + 4 then b.fn(); return end
  end
  if view == "big" then open_map(); return end
  if view ~= "map" or not mapv then return end
  local y = ev.y - MAP_Y
  if ev.y < MAP_Y then                                       -- tap the header: big locator
    if ev.x < W - 52 then open_big() end                    -- (not the Menu button's corner)
    return
  end
  if y < 0 or y > MAP_H then return end
  if ev.type == "long" then back_to_me(); return end         -- long-press: back to you
  look_at(mapv:to_latlon(ev.x, y))
end

function app.on_close()
  close_map()
end

return app
