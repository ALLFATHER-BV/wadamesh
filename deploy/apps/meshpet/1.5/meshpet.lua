-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- meshpet.lua: Mesh Pet, a Meshling that lives on mesh packets.
--
-- Every repeater it hears becomes a little flat node platform in a parallax landscape,
-- coloured by link quality (signal when heard directly, else distance; grey = unknown).
-- When a flooded packet arrives, the Meshling hops along the route it really took,
-- platform to platform (A > B > C > me), and the camera follows.
-- Press M for the real map: repeaters as pads at their true positions, the route drawn
-- between them, and a tiny Meshling (drawn as map dots, no box) hopping along it.
-- The Menu button (or L) changes its colour, body shape and style.
-- It eats every frame, gets a sweet from adverts, and never dies.
--
-- Read-only: uses on_packet / mesh.stats / contacts (radio metadata), so it needs
-- no permissions and never transmits.
--
-- Keys: P/Enter pet · N rename · L menu (colour, shape, style) · I info · B sky (aurora on/off) · M map · arrows/swipe look around
-- Touch: tap = pet, long-press = info, Menu button = colour, shape and style.
-- Install: /meshcomod/apps/meshpet.lua (+ meshpet.json) on the SD card.
--
-- Built to be cheap on the 100k-instruction budget: colours, text widths, star and
-- hill positions are cached; the aurora is recomputed every third frame; the tick
-- slows to 220 ms when nothing is moving; map markers are only re-placed when the
-- Meshling actually moves.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local WHITE, INK, PINK = 0xFFFFFF, 0x10131A, 0xFF8FA3
local DEFAULT_NAME = "Meshling"
local caps = sys.caps()
local sin, floor, abs = math.sin, math.floor, math.abs

local ACTIVE_MS, IDLE_MS = 120, 220                  -- tick period while animating / at rest
local HOP, REST = 7, 4                               -- frames per hop, frames resting on a tower

local W, H, cv
local GY, HY                               -- ground line for depth 1, and the horizon
local frame, tick_ms = 0, 0
local pet = {}
local seen, seen_list = {}, {}             -- repeater friends (hash strings), oldest first
local towers_by, towers = {}, {}           -- hash -> platform; platforms sorted far to near
local parts = {}
local stars = {}
local rx_last, got_since = 0, 0
local last_ms, last_save_ms, eat_ms = 0, 0, -10000
local pet_ms, toast_ms, say_until = -10000, -60000, 0
local say, say_w = "", 0
local show_info, swiped = false, false
local mood = "content"
local widget_ms, widget_mood = -60000, ""
local open_ms = 0
local activity = 0.3                       -- 0..1, drives the aurora
local camx, cam_pan = 0, 0                 -- parallax camera (world x at the screen centre)
local char = { wx = 0, z = 1, y = 0 }      -- the Meshling: world x, depth, feet y on screen
local wtarget, pdir, wander_ms = 0, 1, 0
local trip, pending_route = nil, nil
local last_route, last_route_until = nil, 0
local route_lab = nil                      -- cached label layout for the current route
local last_sx, last_my = 0, 0
local lite = true                          -- no aurora or hills unless B turns them on
local hdr = {}                             -- cached header strings and widths

-- map mode: the firmware's real OpenStreetMap view (wada.map) with a HUD on top
local mode = "scene"
local mapv, hud_top, hud_bot
local loc, loc_ms = {}, -1e9               -- path-hash prefix -> {lat, lon} from contacts
local rname = {}                           -- path-hash prefix -> repeater name from contacts
local home_ll                              -- this node's own position, if it has one
local map_dirty, tiles_ms, no_tiles = true, 0, false
local map_marks, map_lines = {}, {}        -- what the map shows besides the Meshling
local mc_x, mc_y                           -- where its markers were last placed
local MAP_Y, MAP_H = 40, 0

-- ---------- helpers ----------
local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end
local function num(k, d) return tonumber(store.get(k, tostring(d))) or d end

-- f < 1 darkens toward black, f > 1 lightens toward white
local function shade(c, f)
  local r, g, b = (c >> 16) & 255, (c >> 8) & 255, c & 255
  if f <= 1 then
    r, g, b = r * f, g * f, b * f
  else
    local t = math.min(f - 1, 1)
    r, g, b = r + (255 - r) * t, g + (255 - g) * t, b + (255 - b) * t
  end
  return (floor(r) << 16) | (floor(g) << 8) | floor(b)
end

-- colours that never change, worked out once
local TRAIL = { crumb = { shade(0x4CD98A, 0.45), shade(0x4CD98A, 0.7) },
                treat = { shade(0xFFC94A, 0.45), shade(0xFFC94A, 0.7) } }
local RING = {}
for i = 0, 8 do RING[i] = shade(C.good, 1 - i / 9) end

-- depth z: 0.3 = horizon, 1 = front of the stage
local function base_y(z) return floor(HY + (GY - HY) * (z - 0.3) / 0.7) end
local function proj(wx, z) return floor(W / 2 + (wx - camx) * z) end
local function pet_scale(z) return 0.25 + 0.75 * z * z end

local XP_SCALE = 40     -- level n needs (n-1)^2 * XP_SCALE xp: level 10 = 3240
local function level() return floor(math.sqrt(pet.xp / XP_SCALE)) + 1 end
local function level_xp(l) return (l - 1) * (l - 1) * XP_SCALE end
local function next_level_xp() return level_xp(level() + 1) end
local function stage()
  local l = level()
  if l < 3 then return 0 elseif l < 6 then return 1 elseif l < 10 then return 2 end
  return 3
end
local STAGE_NAME = { [0] = "Baby", "Kid", "Grown-up", "Elder" }
local STAGE_COLOR = { [0] = 0x7FE8D8, 0x3DD6C6, 0x2FB3D0, 0x8C7CFF }

local function speak(text, ms)
  say, say_w = text, ui.text_w(text, 14)
  say_until = sys.millis() + (ms or 1800)
end

local function toast(msg)
  local now = sys.millis()
  if now - toast_ms > 15000 then sys.toast(msg); toast_ms = now end
end

-- ---------- moods and cached looks ----------
local MOOD_COLOR = { starving = C.bad, hungry = WARN, lonely = C.sub, asleep = C.sub,
                     ecstatic = C.good, happy = C.good, content = C.text }
-- how each mood reads on screen ("Feeling Happy"); asleep reads better as Sleepy
local MOOD_WORD = { starving = "Starving", hungry = "Hungry", lonely = "Lonely", asleep = "Sleepy",
                    ecstatic = "Ecstatic", happy = "Happy", content = "Content" }
-- the Menu: body colour (Auto follows growth stage and mood), a body shape and a style
local COLOURS = { { "Auto" }, { "Teal", 0x3DD6C6 }, { "Sky", 0x4FA8FF }, { "Purple", 0x8C7CFF },
                  { "Pink", 0xFF7FB6 }, { "Red", 0xFF5A5A }, { "Orange", 0xFF9F43 }, { "Gold", 0xFFD23F },
                  { "Lime", 0x8BE04E }, { "Mint", 0x7FE8D8 }, { "Snow", 0xE3EAF2 } }
local STYLES = { "Plain", "Cat ears", "Bunny ears", "Bow", "Top hat", "Crown", "Sprout" }
-- body shapes: name, half-width and half-height as multiples of the size r (the bottom never moves)
local SHAPES = { { "Round", 1, 1 }, { "Tall", 0.8, 1.22 }, { "Wide", 1.28, 0.8 }, { "Square", 0.95, 0.95 },
                 { "Pear", 1, 1.12 }, { "Ghost", 0.92, 1.12 } }
local look_shp = 1
local look_col, look_sty = 1, 1

local pal, pal_key = {}, ""
local function palette()                   -- body colours change only with mood, stage or the Menu
  local st = stage()
  local key = mood .. st .. look_col
  if key ~= pal_key then
    pal_key = key
    local c
    if look_col == 1 and mood == "starving" then c = C.bad
    elseif look_col == 1 and mood == "hungry" then c = WARN
    else
      c = COLOURS[look_col][2] or STAGE_COLOR[st]
      if mood == "lonely" then c = shade(c, 0.6) elseif mood == "asleep" then c = shade(c, 0.75) end
    end
    pal.base, pal.dark, pal.light = c, shade(c, 0.55), shade(c, 1.35)
    pal.belly, pal.node = shade(c, 1.6), shade(c, 0.8)
  end
  return pal
end

local function refresh_header()            -- call when the name, level or mood changes
  hdr.name = pet.name .. "  Lv" .. level()
  hdr.mood = "Feeling " .. MOOD_WORD[mood]
  -- the middle slot runs from after the name to before the Menu button; centre in the screen if it fits
  hdr.mid_l, hdr.mid_r = ui.text_w(hdr.name, 16) + 14, W - 52
  local room = hdr.mid_r - hdr.mid_l
  local size = 10                                        -- dynamic size: 14, 12, 11, else 10
  for _, sz in ipairs({ 14, 12, 11 }) do
    if ui.text_w(hdr.mood, sz) <= room then size = sz; break end
  end
  if ui.text_w(hdr.mood, size) > room then hdr.mood = MOOD_WORD[mood] end   -- very long pet name: drop "Feeling"
  local mw = ui.text_w(hdr.mood, size)
  hdr.mood_size, hdr.mood_y = size, 4 + (16 - size) // 2 + 2
  hdr.mood_x = clamp(W // 2 - mw // 2, hdr.mid_l, hdr.mid_r - mw)
  hdr.hop_key = nil
  hdr.mood_c = MOOD_COLOR[mood] or C.text
end

local function asleep()
  if not sys.epoch() then return false end          -- clock not set yet
  local d = sys.datetime()
  return d ~= nil and (d.hour >= 23 or d.hour < 7)
end

local function compute_mood()
  if asleep() then return "asleep" end
  if pet.food < 15 then return "starving" end
  if pet.food < 40 then return "hungry" end
  if pet.joy < 25 then return "lonely" end
  if pet.food >= 60 and pet.joy >= 75 then return "ecstatic" end
  if pet.joy >= 50 then return "happy" end
  return "content"
end

-- elapsed seconds of time passing; "away" = app closed or screen asleep (gentler)
local function decay(sec, away)
  if sec <= 0 then return end
  local slow = (mood == "asleep") and 2 or 1
  if away then
    pet.food = math.max(math.min(pet.food, 10), pet.food - sec / (240 * slow))
    pet.joy  = math.max(math.min(pet.joy, 15),  pet.joy  - sec / (300 * slow))
  else
    pet.food = clamp(pet.food - sec / (90 * slow), 0, 100)
    pet.joy  = clamp(pet.joy  - sec / (60 * slow), 0, 100)
  end
end

-- ---------- repeaters it knows: flat node platforms in the scene, pads on the map ----------
-- Colour = link quality, red (poor) to green (good). Signal (SNR) when the radio heard the
-- repeater directly; otherwise distance from home if both positions are known; grey if neither.
local LINK = { 0xFF4A4A, 0xFF8A3D, 0xFFC94A, 0xA6E05A, 0x4CD98A }
local UNKNOWN = 0x5C6B82
local function snr_step(snr)
  if snr >= 6 then return 5 elseif snr >= 2 then return 4 elseif snr >= -2 then return 3
  elseif snr >= -6 then return 2 end
  return 1
end
local function km_step(km)
  if km < 3 then return 5 elseif km < 8 then return 4 elseif km < 15 then return 3
  elseif km < 30 then return 2 end
  return 1
end

local function recolour(t)
  local c = UNKNOWN
  if t.snr then
    c = LINK[snr_step(t.snr)]
  else
    local p = loc[t.h]
    if p and home_ll then
      local dx = (p.lon - home_ll.lon) * math.cos(math.rad(home_ll.lat)) * 111.3
      local dy = (p.lat - home_ll.lat) * 111.3
      c = LINK[km_step(math.sqrt(dx * dx + dy * dy))]
    end
  end
  t.col, t.side, t.glow = shade(c, 0.85), shade(c, 0.4), shade(c, 1.4)
end

local function add_tower(h)
  if towers_by[h] then return end
  local hv = tonumber(h:sub(1, 4), 16) or 0
  local z = 0.35 + ((hv * 53) % 61) / 100
  local pw, ph = math.max(6, floor(22 * z)), math.max(3, floor(5 * z))   -- small: lots fit on screen
  local by = base_y(z)
  local lift = floor(10 * z)
  local t = { h = h, wx = (hv * 97) % 520 - 260, z = z, flash = -1e9, by = by,
              pw = pw, ph = ph, lift = lift, top = by - lift - ph, born = sys.millis() }
  t.stand = t.top + ph // 2                                -- where feet land
  recolour(t)
  towers_by[h] = t
  local i = #towers + 1                                   -- keep far-to-near order
  while i > 1 and towers[i - 1].z > z do towers[i] = towers[i - 1]; i = i - 1 end
  towers[i] = t
end

-- ---------- persistence ----------
local function load()
  pet.name    = tostring(store.get("name", DEFAULT_NAME))
  if pet.name == "Pip" then pet.name = DEFAULT_NAME end      -- the old default
  pet.food    = num("food", 70)
  pet.joy     = num("joy", 70)
  pet.xp      = num("xp", 0)
  pet.eaten   = num("eaten", 0)
  pet.adverts = num("adverts", 0)
  pet.born    = num("born", 0)
  pet.last    = num("last", 0)
  pet.rx      = num("rx", -1)
  lite        = num("lt", 1) == 1             -- new key: lite is the default now
  look_col    = clamp(floor(num("col", 1)), 1, #COLOURS)
  look_sty    = clamp(floor(num("sty", 1)), 1, #STYLES)
  look_shp    = clamp(floor(num("shp", 1)), 1, #SHAPES)
  -- "h:" prefix keeps the store from turning an all-digit list into a number
  for h in tostring(store.get("seen", "")):gmatch("%x+") do
    if not seen[h] then seen[h] = true; seen_list[#seen_list + 1] = h; add_tower(h) end
  end
  -- retired keys from older versions: clear them once, not on every save
  for _, k in ipairs({ "spark", "lite" }) do
    local v = store.get(k, "")
    if v ~= nil and v ~= "" then store.set(k, "") end
  end
  -- what's stored now, so the next save only writes what changed
  hdr.saved = {}
  for _, k in ipairs({ "name", "food", "joy", "xp", "eaten", "adverts", "born", "rx", "lt", "last", "seen" }) do
    local v = store.get(k, nil)
    if v ~= nil then hdr.saved[k] = tostring(v) end
  end
end

-- Only values that changed since the last save are written, to spare the flash. "last" (the
-- clock) and "rx" (the packet counter) always change, so they go out with each save: every
-- 15 min while open, and on close or rename.
local function save()
  local done = hdr.saved or {}
  hdr.saved = done
  local function put(k, v) if done[k] ~= v then store.set(k, v); done[k] = v end end
  put("name", pet.name)
  put("food", tostring(floor(pet.food)))
  put("joy", tostring(floor(pet.joy)))
  put("xp", tostring(pet.xp))
  put("eaten", tostring(pet.eaten))
  put("adverts", tostring(pet.adverts))
  put("born", tostring(pet.born))
  put("rx", tostring(rx_last))
  put("lt", lite and "1" or "0")
  local now = sys.epoch()
  if now then put("last", tostring(now)) end
  -- each stored line must stay under 192 bytes: keep the newest friends
  while #seen_list > 0 and #table.concat(seen_list, ",") > 150 do
    seen[table.remove(seen_list, 1)] = nil
  end
  put("seen", "h:" .. table.concat(seen_list, ","))
  last_save_ms = sys.millis()
end

-- ---------- particles ----------
local function spawn(kind, x, y, extra)
  if #parts >= 20 then table.remove(parts, 1) end
  local p = { kind = kind, sx = floor(x), sy = floor(y), t = 0 }   -- drawing takes whole pixels
  if extra then for k, v in pairs(extra) do p[k] = v end end
  parts[#parts + 1] = p
end

local function spawn_crumb(big)
  local side = sys.random(1, 2)
  spawn(big and "treat" or "crumb", side == 1 and 4 or W - 4, sys.random(30, HY))
end

-- ---------- route hopping ----------
local function can_travel() return mood ~= "asleep" and mood ~= "starving" end

local function stop_pos(s)
  if s == "home" then return wtarget, 1, GY end
  local t = towers_by[s]
  return t.wx, t.z, t.stand
end

local function layout_route(stops)          -- text widths once per route, not per frame
  local lab, x = {}, 6
  for k, s in ipairs(stops) do
    local name = (s == "home") and "me" or s
    lab[k] = { name = name, x = x }
    x = x + ui.text_w(name, 12)
    if k < #stops then lab[k].sep = x + 3; x = x + 14 end
  end
  return lab
end

local function start_trip(route)
  local stops = {}
  for _, h in ipairs(route) do if towers_by[h] then stops[#stops + 1] = h end end
  if #stops == 0 then return end
  stops[#stops + 1] = "home"
  wtarget = floor(char.wx)                        -- the dance happens where it stands
  trip = { stops = stops, i = 1, t = 0, fx = char.wx, fz = char.z, fy = char.y, pause = 0, from_s = "home" }
  last_route = stops
  route_lab = layout_route(stops)
  map_dirty = true
end

local function update_trip(now)
  if not trip then return end
  if trip.pause > 0 then trip.pause = trip.pause - 1; return end
  local s = trip.stops[trip.i]
  local tx, tz, ty = stop_pos(s)
  trip.t = trip.t + 1
  local f = trip.t / HOP
  char.wx = trip.fx + (tx - trip.fx) * f
  char.z = trip.fz + (tz - trip.fz) * f
  char.y = trip.fy + (ty - trip.fy) * f - sin(f * 3.1416) * (16 + abs(ty - trip.fy) * 0.5)
  pdir = (tx >= trip.fx) and 1 or -1
  if trip.t >= HOP then
    char.wx, char.z, char.y = tx, tz, ty
    if s ~= "home" then towers_by[s].flash = now end
    trip.i, trip.t, trip.pause = trip.i + 1, 0, REST
    trip.fx, trip.fz, trip.fy = tx, tz, ty
    trip.from_s = s
    if trip.i > #trip.stops then
      trip = nil
      last_route_until = now + 8000
      map_dirty = true
      if pending_route and can_travel() then
        local r = pending_route; pending_route = nil; start_trip(r)
      end
    end
  end
end

-- ---------- feeding ----------
local function grew(before)
  if level() > before then
    speak("Level " .. level() .. "!", 2500)
    toast(pet.name .. " is now Level " .. level() .. " (" .. STAGE_NAME[stage()] .. ")")
    refresh_header()
  end
end

local function befriend(h)
  if seen[h] then return false end
  seen[h] = true
  seen_list[#seen_list + 1] = h
  add_tower(h)
  while #towers > 60 do                                      -- a busy mesh: the longest-known one makes room
    local o = 1
    for i = 2, #towers do if towers[i].born < towers[o].born then o = i end end
    local old = towers[o].h
    if trip then for _, s in ipairs(trip.stops) do if s == old then old = nil; break end end end
    if not old then break end                                -- it's being visited: next time
    table.remove(towers, o); towers_by[old], seen[old] = nil, nil
    for i, s in ipairs(seen_list) do if s == old then table.remove(seen_list, i); break end end
  end
  map_dirty = true
  loc_ms = -1e9                                      -- look its position up on the next map frame
  pet.joy = clamp(pet.joy + 15, 0, 100)
  pet.xp = pet.xp + 5
  return true
end

local function feed_packet(p)
  local lv = level()
  local now = sys.millis()
  pet.eaten = pet.eaten + 1
  pet.xp = pet.xp + 1
  pet.food = clamp(pet.food + 1, 0, 100)
  pet.joy = clamp(pet.joy + 0.5, 0, 100)
  activity = math.min(1, activity + 0.12)
  local advert = p.pubkey ~= nil                     -- an advert (only checked, never kept): a sweet
  if advert then
    pet.adverts = pet.adverts + 1
    pet.xp = pet.xp + 2
    pet.food = clamp(pet.food + 3, 0, 100)
    if mode == "scene" then spawn("shoot", sys.random(W // 3, W + 20), sys.random(8, 50)) end
  end

  local route = p.path
  if (not route or #route == 0) and p.last_hop then route = { p.last_hop } end
  if route and #route > 0 then
    local fresh
    for _, h in ipairs(route) do if befriend(h) then fresh = h end end
    local lh = p.last_hop and towers_by[p.last_hop]          -- heard directly: colour it by signal
    if lh and p.snr then lh.snr = p.snr; recolour(lh) end
    if fresh then
      speak("New node " .. fresh .. "!", 2200)
      if mode == "scene" then spawn("heart", last_sx, last_my - 30) end
    end
    if can_travel() then
      if trip then pending_route = route else start_trip(route) end
    end
  end
  eat_ms = now
  if mode == "scene" then spawn_crumb(advert) end
  grew(lv)
end

-- away = heard while the app was closed: it was fed, but learns less watching nothing
local function feed_bulk(n, away)
  if n <= 0 then return end
  local lv = level()
  pet.eaten = pet.eaten + n
  pet.xp = pet.xp + (away and n // 5 or n)
  pet.food = clamp(pet.food + math.min(n, 40), 0, 100)
  pet.joy = clamp(pet.joy + math.min(n, 20) * 0.5, 0, 100)
  activity = math.min(1, activity + math.min(n, 5) * 0.1)
  if mode == "scene" then for _ = 1, math.min(n, 3) do spawn_crumb(false) end end
  eat_ms = sys.millis()
  grew(lv)
end

-- ---------- interaction ----------
local function do_pet()
  local now = sys.millis()
  if now - pet_ms > 3000 then
    pet.joy = clamp(pet.joy + 6, 0, 100)
    local lines = { "Purr", "Hehe", "<3", "More!", "Boop", "Beep boop" }
    speak(lines[sys.random(1, #lines)])
  else
    pet.joy = clamp(pet.joy + 1, 0, 100)
  end
  pet_ms = now
  if not trip then wtarget = char.wx end            -- stop wandering to enjoy it
  if mode == "scene" then
    for _ = 1, 3 do spawn("heart", last_sx + sys.random(-18, 18), last_my - 30) end
  end
end

local function rename()
  ui.input("Name your Meshling", pet.name, function(t)
    if t and #t > 0 then pet.name = t:sub(1, 16); save(); refresh_header() end
  end, 16)
end

-- ---------- home widget: plain text stats ----------
-- The widget is saved to a file, so it's only rewritten when its text changes, and at most
-- once a minute (food and joy in 10% steps, so they don't change it every few seconds).
local function publish(force)
  if not (caps.widget and wada.widget) then return end
  local now = sys.millis()
  if not force and now - widget_ms < 60000 then return end
  local r10 = function(v) return floor(v / 10 + 0.5) * 10 end
  local line = ("Food " .. r10(pet.food) .. "%  Joy " .. r10(pet.joy) .. "%  " .. #seen_list .. " Repeaters"):sub(1, 47)
  local value = ("Lv" .. level() .. " " .. MOOD_WORD[mood]):sub(1, 15)
  local key = pet.name .. "|" .. value .. "|" .. line
  if key == widget_mood then return end                         -- nothing new to show
  wada.widget.set({ title = pet.name, value = value, line = line })
  widget_ms, widget_mood = now, key
end

-- ---------- scenery (cached: recomputed only when the camera moves or every few frames) ----------
-- The sky follows the device clock: hour, sky colour at the top, at the horizon, and daylight
-- (0 night .. 1 day). Colours are worked out once a minute, so this costs nothing per frame.
local SKY_KEYS = {
  { 0,    0x060A18, 0x0B1430, 0 },
  { 5,    0x060A18, 0x0B1430, 0 },
  { 6.5,  0x1C2450, 0x9A5868, 0.3 },                     -- dawn
  { 8,    0x2C5A96, 0x8DB6D6, 1 },
  { 17,   0x2F64A8, 0x95BEDC, 1 },
  { 19,   0x2A2858, 0xD0703C, 0.5 },                     -- sunset
  { 20.5, 0x0E1230, 0x2A2448, 0.1 },
  { 22,   0x060A18, 0x0B1430, 0 },
  { 24,   0x060A18, 0x0B1430, 0 },
}
local function mix(a, b, f)                               -- blend two 0xRRGGBB colours, f 0..1
  local r = floor(((a >> 16) & 255) * (1 - f) + ((b >> 16) & 255) * f)
  local g = floor(((a >> 8) & 255) * (1 - f) + ((b >> 8) & 255) * f)
  local u = floor((a & 255) * (1 - f) + (b & 255) * f)
  return (r << 16) | (g << 8) | u
end
local sky = { min = -1, band = {}, hour = 0, day = 0 }
local GRID_Z = {}
local star_key, hill_key, hills = nil, nil, {}
local au_top, au_a, au_len, au_c1, au_c2, au_k = {}, {}, {}, 0, 0, -1

local function make_stars()
  for i = 1, 16 do
    local near = i > 12
    stars[i] = { x = sys.random(0, W + 40), y = sys.random(2, HY - 24), tw = sys.random(0, 30), near = near,
                 sz = near and 2 or 1, col = near and WHITE or 0x9AA6C8, sx = 0 }
  end
  for i, z in ipairs({ 0.4, 0.55, 0.75, 1.0 }) do GRID_Z[i] = base_y(z) end
end

local function update_aurora(t)
  local kb = floor(activity * 8)
  if kb ~= au_k then
    au_k = kb
    local k = 0.25 + 0.5 * kb / 8
    au_c1, au_c2 = shade(0x14805F, k), shade(0x42F5A7, k)
  end
  local off = camx * 0.12 + t * 8
  local i = 0
  for x = 0, W, 16 do
    i = i + 1
    local wx = x + off
    local len = floor(18 + sin(wx * 0.031 + t) * 6 + activity * 10)
    au_top[i] = floor(38 + sin(wx * 0.018 + t * 0.6) * 10 + sin(wx * 0.047 - t * 0.9) * 4)
    au_len[i], au_a[i] = len, len * 2 // 3
  end
end

local function update_sky()
  local d = sys.epoch() and sys.datetime()
  local h = (d and d.hour) and (d.hour + (d.min or 0) / 60) or 0   -- clock not set yet: night
  local m = floor(h * 60)
  if m == sky.min then return end
  sky.min, sky.hour = m, h
  local i = 1
  while SKY_KEYS[i + 1][1] <= h do i = i + 1 end
  local a, b = SKY_KEYS[i], SKY_KEYS[i + 1]
  local f = (h - a[1]) / (b[1] - a[1])
  local top, hor = mix(a[2], b[2], f), mix(a[3], b[3], f)
  local day = a[4] + (b[4] - a[4]) * f
  for k = 1, 3 do sky.band[k] = mix(top, hor, (k - 1) / 2) end
  sky.day = day
  sky.hills  = mix(0x0B1526, 0x4A7088, day)
  sky.ground = mix(0x08140E, 0x1F4A2C, day)
  sky.grid   = mix(0x123A28, 0x2F6E44, day)
  if h >= 6 and h < 20 then                               -- the sun: low and orange, high and pale
    local p = (h - 6) / 14
    local up = sin(p * 3.1416)
    sky.sun = mix(0xFF8A3C, 0xFFF0B0, up)
    sky.halo = mix(hor, sky.sun, 0.35)
    sky.sx = floor(16 + p * (W - 32))
    sky.sy = floor(HY - 10 - up * (HY - 62))              -- highest at noon, still under the header
  else
    sky.sun = nil
  end
end

local function draw_sky(t)
  update_sky()
  local b = sky.band                                      -- three soft bands, top to horizon
  cv:fill(b[1])
  cv:rect(0, HY // 3, W, HY // 3, b[2], true)
  cv:rect(0, HY * 2 // 3, W, HY - HY * 2 // 3, b[3], true)
  local cx = floor(camx)
  if sky.sun then
    local x = sky.sx - cx // 25
    cv:circle(x, sky.sy, 12, sky.halo)
    cv:circle(x, sky.sy, 8, sky.sun)
  else
    local mx = W - 46 - cx // 25
    cv:circle(mx, 30, 11, 0xE9E4CF)
    cv:circle(mx + 4, 27, 3, 0xCFC9B0)
  end

  if sky.day < 0.35 then                                  -- stars only in the dark
    if cx ~= star_key then                                -- stars move only when the camera does
      star_key = cx
      local span = W + 40
      for _, s in ipairs(stars) do s.sx = floor((s.x - camx * (s.near and 0.2 or 0.08)) % span) - 20 end
    end
    for _, s in ipairs(stars) do
      if not (lite and s.near) then
        cv:rect(s.sx, s.y, s.sz, s.sz, ((frame + s.tw) % 30 < 2) and 0x3A4460 or s.col, true)
      end
    end
    if not lite and sky.day < 0.15 then                   -- the aurora: Full sky, at night
      if frame % 3 == 0 or au_k < 0 then update_aurora(t) end
      local x = 0
      for i = 1, #au_top do
        local top, a = au_top[i], au_a[i]
        cv:rect(x, top, 16, a, au_c1, true)
        cv:rect(x, top + a, 16, au_len[i] - a, au_c2, true)
        x = x + 16
      end
    end
  end

  local hk = floor(camx * 0.25)
  if hk ~= hill_key then                                  -- far hills: 12 wide strips, moved with the camera
    hill_key = hk
    local i = 0
    for hx = 0, W, 28 do
      i = i + 1
      local wx = hx + hk
      hills[i] = floor(HY - 6 - sin(wx * 0.02 + 1.7) * 7 - sin(wx * 0.055) * 3)
    end
  end
  local x = 0
  for i = 1, #hills do cv:rect(x, hills[i], 28, HY - hills[i] + 1, sky.hills, true); x = x + 28 end
end

-- the ground is the mesh: a perspective grid that slides with the camera
local function draw_ground()
  cv:rect(0, HY, W, H - HY, sky.ground, true)
  for i = 1, #GRID_Z do cv:rect(0, GRID_Z[i], W, 1, sky.grid, true) end
  local x0 = floor((camx - 400) / 80) * 80
  for wx = x0, x0 + 800, 80 do
    local a, b = proj(wx, 1), proj(wx, 0.3)
    if not ((a < -40 and b < -40) or (a > W + 40 and b > W + 40)) then cv:line(a, GY, b, HY, sky.grid, 1) end
  end
end

local function ring(x, y, r, c)                          -- a dotted radio-wave ring (8 dots)
  local d = floor(r * 0.7)
  cv:rect(x + r, y, 2, 2, c, true); cv:rect(x - r, y, 2, 2, c, true)
  cv:rect(x, y + r, 2, 2, c, true); cv:rect(x, y - r, 2, 2, c, true)
  cv:rect(x + d, y + d, 2, 2, c, true); cv:rect(x - d, y + d, 2, 2, c, true)
  cv:rect(x + d, y - d, 2, 2, c, true); cv:rect(x - d, y - d, 2, 2, c, true)
end

-- a small flat node platform: thin post, deck (edge + top), a node light. 4 plain rects at most:
-- the T-Deck draws every one of these every frame, so no shadow and no rounded corners.
local function draw_platform(t, now, on_route)
  local sx = proj(t.wx, t.z)
  local pw, ph = t.pw, t.ph
  if sx < -pw or sx > W + pw then return end
  local g = (now - t.born) / 800                          -- new ones pop up out of the ground
  local top = t.top + (g < 1 and floor((1 - g) * (t.lift + ph + 4)) or 0)
  local x0 = sx - pw // 2
  local post = t.by - top - ph
  if post > 0 then cv:rect(sx - 1, top + ph, 2, post, t.side, true) end
  cv:rect(x0, top + 1, pw, ph, t.side, true)              -- deck edge
  cv:rect(x0, top, pw, ph - 1, t.col, true)               -- deck top
  local fl = now - t.flash
  if fl < 900 then                                        -- relayed our packet: bright node and a ring
    cv:rect(sx - 3, top, 6, 2, WHITE, true)
    ring(sx, top, 3 + fl // 60, RING[fl // 100])
  elseif pw >= 10 then                                    -- far-off decks are too small for a light
    cv:rect(sx - 2, top, 4, 1, t.glow, true)
  end
  if on_route or show_info then cv:text(sx - 7, top - 15, t.h, on_route and C.text or C.sub, 12) end
end

-- ---------- the Meshling ----------
local function arc(cx, y, half, depth, col)           -- a smile (depth > 0) or frown, 3 px steps
  if half < 1 then return end
  local lx, ly
  local hh = half * half
  for x = -half, half, 3 do
    local yy = y + floor(depth * (1 - (x * x) / hh))
    if lx then cv:line(lx, ly, cx + x, yy, col, 2) end
    lx, ly = cx + x, yy
  end
end

local function heart(x, y, c)
  cv:circle(x - 3, y, 3, c)
  cv:circle(x + 3, y, 3, c)
  cv:rect(x - 5, y + 1, 10, 2, c, true)
  cv:rect(x - 3, y + 3, 6, 2, c, true)
  cv:rect(x - 1, y + 5, 2, 2, c, true)
end

-- food: a data-packet capsule (ordinary frames) and a wrapped sweet (adverts)
local function draw_packet(x, y, t)
  local wob = t % 2
  cv:rect(x - 5, y - 3 + wob, 10, 7, 0x1E7A4C, true, 3)        -- casing
  cv:rect(x - 4, y - 2 + wob, 8, 5, 0x4CD98A, true, 2)         -- glowing body
  cv:rect(x - 1, y - 2 + wob, 2, 5, 0x1E7A4C, true)            -- header seam
end

local function draw_sweet(x, y, t)
  local a, b = 0xFF8FA3, 0xFF6B9A
  if (t // 2) % 2 == 0 then a, b = b, a end
  cv:rect(x - 9, y - 3, 3, 7, a, true)                          -- twisted wrapper ends
  cv:rect(x + 6, y - 3, 3, 7, b, true)
  cv:circle(x, y, 5, 0xC9851B)
  cv:circle(x, y, 4, 0xFFC94A)
  cv:rect(x - 3, y - 1, 7, 2, 0xFFE9A0, true)                   -- stripe
  if t % 4 < 2 then cv:rect(x + 3, y - 6, 3, 1, WHITE, true) end
end

-- ---------- styles from the Menu ----------
local function tri(cx, by, hw, h, c)                    -- a filled triangle pointing up, 2 px rows
  for k = 0, h - 1, 2 do
    local w = hw * (h - k) // h
    cv:rect(cx - w, by - k - 2, 2 * w + 1, 2, c, true)
  end
end

local function ears(x, cy, r, p)                        -- drawn behind the body
  if look_sty == 2 then                                 -- cat ears
    local hw, h = math.max(2, r * 2 // 5), math.max(4, r * 4 // 5)
    for sd = -1, 1, 2 do
      local ex = x + sd * (r * 11 // 20)
      tri(ex, cy - r // 2, hw + 1, h + 2, p.dark)
      tri(ex, cy - r // 2, hw - 1, h - 2, p.base)
      tri(ex, cy - r // 2 - 1, hw // 2, h // 2, PINK)
    end
  else                                                  -- bunny ears
    local er = math.max(2, r // 4)
    for sd = -1, 1, 2 do
      local ex = x + sd * (r * 2 // 5)
      for q = 0, 1 do
        local ey = cy - r - q * er * 3 // 2
        cv:circle(ex, ey, er + 2, p.dark)
        cv:circle(ex, ey, er, p.base)
      end
      cv:rect(ex - er // 3, cy - r - er * 2, math.max(2, er * 2 // 3), er * 2, PINK, true, 2)
    end
  end
end

local function headwear(x, cy, r)                       -- drawn over the body
  local top = cy - r
  if look_sty == 4 then                                 -- bow
    local bx, br = x + r * 9 // 20, math.max(2, r // 5)
    cv:circle(bx - br, top + br, br, 0xFF5C8A)
    cv:circle(bx + br, top + br, br, 0xFF5C8A)
    cv:circle(bx, top + br, math.max(1, br // 2), 0xC2185B)
  elseif look_sty == 5 then                             -- top hat
    local bw, ch = r * 6 // 5, r * 3 // 5
    cv:rect(x - bw // 2, top + 1, bw, math.max(2, r // 8), INK, true)
    cv:rect(x - bw * 3 // 10, top + 1 - ch, bw * 3 // 5, ch, INK, true)
    cv:rect(x - bw * 3 // 10, top - 2 - math.max(1, r // 10), bw * 3 // 5, math.max(1, r // 8), 0xC0392B, true)
  elseif look_sty == 6 then                             -- crown
    local bw, bh = r * 9 // 10, math.max(3, r // 4)
    local gold = 0xFFD23F
    for q = -1, 1 do tri(x + q * bw // 3, top + 2, math.max(2, bw // 6), math.max(4, r * 2 // 5), gold) end
    cv:rect(x - bw // 2, top, bw, bh, gold, true)
    cv:circle(x, top + bh // 2, math.max(1, r // 12), 0xFF4A4A)
  else                                                  -- sprout
    local sh = math.max(4, r * 2 // 5)
    cv:line(x, top + 2, x, top - sh, 0x2E8B3E, 2)
    cv:circle(x - math.max(2, r // 6), top - sh, math.max(2, r // 6), 0x6BD66B)
    cv:circle(x + math.max(2, r // 6), top - sh - 1, math.max(2, r // 6), 0x4CC24C)
  end
end

-- the body in the chosen shape; g grows it outward (2 = the dark outline)
local function body_shape(x, bc, hw, hh, r, c, g)
  local sh = look_shp
  if sh == 1 then
    cv:circle(x, bc, r + g, c)
  elseif sh == 4 then                                                     -- square, soft corners
    cv:rect(x - hw - g, bc - hh - g, 2 * (hw + g), 2 * (hh + g), c, true, r * 2 // 5 + g)
  elseif sh == 5 then                                                     -- pear: small top, big bottom
    local tr = r * 7 // 10
    cv:circle(x, bc + hh - r, r + g, c)
    cv:circle(x, bc - hh + tr, tr + g, c)
  elseif sh == 6 then                                                     -- ghost: dome and a wavy hem
    local y0, bump = bc - hh + hw, math.max(2, hw // 3)
    cv:circle(x, y0, hw + g, c)
    cv:rect(x - hw - g, y0, 2 * (hw + g), bc + hh - bump - y0, c, true)
    for k = -1, 1 do cv:circle(x + k * (hw * 2 // 3), bc + hh - bump, bump + g, c) end
  else                                                                    -- tall and wide: a capsule
    cv:rect(x - hw - g, bc - hh - g, 2 * (hw + g), 2 * (hh + g), c, true, math.min(hw, hh) + g)
  end
end

-- x = screen centre, fy = feet y, s = scale from depth (far = smaller)
local function draw_pet(now, x, fy, s)
  local st = stage()
  local p = palette()
  local sleeping = mood == "asleep"
  local r = math.max(7, floor((18 + st * 5) * s))
  local airborne = trip ~= nil and trip.t > 0
  local walking = not trip and abs(wtarget - char.wx) > 2
  local bob = 0
  if not airborne then bob = floor(sin(frame * (sleeping and 0.08 or (walking and 0.6 or 0.25))) * 2) end
  local cy = fy - r - math.max(2, floor(6 * s)) + bob
  local dark = p.dark
  local eating = now - eat_ms < 400
  local glow = now - eat_ms < 600

  -- the body's box for the chosen shape; its bottom stays where a round body's would be
  local shp = SHAPES[look_shp]
  local hw, hh = floor(r * shp[2]), floor(r * shp[3])
  local bc = cy + r - hh                                 -- body centre
  local top = bc - hh
  local ghost = look_shp == 6

  -- shadow and feet (tucked up while airborne; a ghost floats and has none)
  if not airborne then cv:rect(x - hw, fy - 2, 2 * hw, 4, 0x050D08, true, 2) end
  local fr = r // 4 + 1
  if not ghost then
    local fo = math.max(2, floor(5 * s)) + (airborne and 3 or 0)
    local lift = (walking and (frame // 3) % 2 == 0) and 2 or 0
    cv:circle(x - hw // 2, fy - fo - lift, fr, dark)
    cv:circle(x + hw // 2, fy - fo - (walking and 2 - lift or 0), fr, dark)
  end

  -- antenna: grows with the kid stage, a second tip for elders (hidden under hats and long ears)
  local tipy = top - floor((8 + st * 3) * s)
  if look_sty >= 2 and look_sty <= 3 then ears(x, top + r, r, p) end
  if st >= 1 and (look_sty == 1 or look_sty == 2 or look_sty == 4) then
    local tr = math.max(2, floor(4 * s))
    local dx = r // 4
    cv:line(x + dx // 2, top + 3, x + dx, tipy, dark, 2)
    cv:circle(x + dx, tipy, tr, glow and C.good or p.light)
    if st == 3 then
      cv:line(x - dx // 2, top + 3, x - dx, tipy, dark, 2)
      cv:circle(x - dx, tipy, tr, glow and C.good or p.light)
    end
  end

  -- arms wave while being petted, and fly up mid-hop
  local wave = (now - pet_ms < 1200) and floor(sin(frame * 1.3) * 4) or 0
  local ay = bc + hh // 4 + (airborne and -r // 3 or 0)
  cv:circle(x - hw + 1, ay + wave, fr, dark)
  cv:circle(x + hw - 1, ay - wave, fr, dark)

  -- outline, body, gloss
  body_shape(x, bc, hw, hh, r, dark, 2)
  body_shape(x, bc, hw, hh, r, p.base, 0)
  local gx, gy = x - (hw * 11) // 20, top + hh // 2
  cv:circle(gx, gy, math.max(2, r // 5), p.light)
  cv:circle(gx - 1, gy - 1, math.max(1, r // 10), WHITE)
  if look_sty >= 4 then headwear(x, top + r, r) end

  -- the face sits in the middle of the body (in a pear's big lower part, a ghost's dome)
  if look_shp == 5 then cy = bc + hh - r elseif ghost then cy = bc - hh // 6 else cy = bc end
  local fw = math.min(hw, hh, r)                        -- room for the face and belly

  -- belly with a little mesh: three nodes that light up when it eats
  local by = cy + (math.min(hh, r) * 3) // 5
  cv:circle(x, by, (fw * 2) // 5, p.belly)
  if r > 10 then
    local nc = glow and C.good or p.node
    local n1x, n2x, ny, n3y = x - r // 5, x + r // 5, by + r // 8, by - r // 6
    cv:line(n1x, ny, n2x, ny, nc, 1)
    cv:line(n1x, ny, x, n3y, nc, 1)
    cv:line(n2x, ny, x, n3y, nc, 1)
  end

  -- eyes look where it goes, blink now and then
  local ex, ey, er = (math.min(hw, r) * 2) // 5, cy - fw // 5, math.max(2, r // 4)
  local blink = sleeping or (frame % 45 < 2)
  local look = (walking or airborne) and pdir * math.max(1, er // 2) or 0
  local pr = math.max(1, (er * 3) // 5)
  for sd = -1, 1, 2 do
    local ecx = x + sd * ex
    if blink then
      cv:line(ecx - er, ey, ecx + er, ey, INK, 2)
    else
      cv:circle(ecx, ey, er, WHITE)
      cv:circle(ecx + look, ey, pr, INK)
    end
  end

  -- cheeks and mouth
  local my = cy + r // 8
  if mood == "happy" or mood == "ecstatic" then
    local cr = math.max(1, floor(3 * s))
    cv:circle(x - ex - er + 1, my, cr, PINK)
    cv:circle(x + ex + er - 1, my, cr, PINK)
  end
  if eating or airborne then
    cv:circle(x, my + 2, math.max(2, r // 7), INK)       -- "wheee" / chomp
  elseif sleeping then
    cv:line(x - 3, my + 2, x + 3, my + 2, INK, 2)
  elseif mood == "ecstatic" or mood == "happy" then
    arc(x, my, r // 4, mood == "ecstatic" and 5 or 4, INK)
  elseif mood == "content" then
    arc(x, my, r // 5, 2, INK)
  else
    arc(x, my + 4, r // 5, -3, INK)                    -- frown
  end

  return tipy, my
end

local function current_stops(now)
  if trip then return trip.stops end
  if now < last_route_until then return last_route end
  return nil
end

local function draw_route_label(stops)
  if not (stops and route_lab) then return false end
  for k, l in ipairs(route_lab) do
    local c = C.good
    if trip then c = (k < trip.i) and C.good or ((k == trip.i) and WARN or C.sub) end
    cv:text(l.x, 24, l.name, c, 12)
    if l.sep then cv:text(l.sep, 24, ">", C.sub, 12) end
  end
  return true
end

local function draw_bar(x, y, w, label, val, col)
  cv:text(x, y, label, C.sub, 12)
  cv:rect(x + 34, y + 4, w - 34, 7, 0x2A3140, true, 3)
  local fw = floor((w - 34) * clamp(val, 0, 100) / 100)
  if fw > 2 then cv:rect(x + 34, y + 4, fw, 7, col, true, 3) end
end

-- boards with no touch screen (ThinkNode M9, T-LoRa Pager...): the d-pad and OK drive everything
local TOUCH = caps.touch ~= false                          -- hdr.sync_input is defined with the input handler
local HINT = TOUCH and "P pet  N name  L menu  M map  B sky" or "OK pet  Up menu  Down map  </> look"

-- One full-page drawing area, two strips for the map screen and one list, made once and reused. The
-- firmware keeps the memory of each canvas until the app closes, so new ones per screen would
-- slowly use it all up. Whatever a screen doesn't need waits out of sight, to the right.
function app.put_away()
  if not app.page then
    app.page = ui.canvas(W, H)
    app.strip1, app.strip2 = ui.canvas(W, MAP_Y), ui.canvas(W, 30)
  end
  if app.list then app.list:clear(); app.list:pos(W + 20, 0) end
  for _, b in pairs(app.btns) do b.w:pos(W + 20, 0) end
  app.page:pos(W + 20, 0); app.strip1:pos(W + 20, 0); app.strip2:pos(W + 20, 0)
end
function app.show_page()                                   -- every screen but the map
  app.put_away()
  cv = app.page; cv:pos(0, 0); cv:fill(0x0D121B)
end
function app.show_strips()                                 -- above and below the map
  app.put_away()
  app.strip1:pos(0, 0); app.strip2:pos(0, H - 30)
  return app.strip1, app.strip2
end
-- Buttons are made once too, for touch screens. Without one the d-pad cursor would stop on the ones
-- waiting out of sight, so there they are only drawn (the keys do the same jobs).
app.btns = {}
function app.button(t, x, y, w, h, fn)
  if not (TOUCH and ui.button) then return end
  local b = app.btns[t]
  if not b then b = {}; app.btns[t] = b; b.w = ui.button(t, x, y, w, h, function() b.fn() end) end
  b.fn = fn; b.w:pos(x, y)
end
function app.draw_menu_btn()                               -- no touch screen: a label for the menu key
  if TOUCH then return end
  cv:rect(W - 46, 3, 42, 18, 0x2A323C, true, 6)
  cv:text(W - 25 - ui.text_w("Menu", 12) // 2, 5, "Menu", WHITE, 12)
end

-- name, mood and the route (or a hint) along the top; shared by both modes
-- "From name > To name" for the hop in progress; worked out once per hop
-- the name of the repeater it is standing on (or just hopped off); worked out once per landing
local function hop_line()
  local s = trip.from_s
  if s == "home" then return nil end                       -- not landed anywhere yet: show the mood
  if s ~= hdr.hop_key then
    hdr.hop_key = s
    local w = hdr.mid_r - hdr.mid_l
    local t = rname[s:lower()] or s
    -- dynamic size: the largest of 12 / 11 / 10 that fits whole; only trim if even 10 is too wide
    local size
    for _, sz in ipairs({ 12, 11, 10 }) do
      size = sz
      if ui.text_w(t, sz) <= w then break end
    end
    if ui.text_w(t, size) > w then
      while #t > 1 and ui.text_w(t .. "..", size) > w do
        local cut = utf8 and utf8.offset(t, -1) or #t      -- never split a multi-byte character
        t = t:sub(1, (cut or #t) - 1)
      end
      t = t .. ".."
    end
    local tw = ui.text_w(t, size)
    hdr.hop_text, hdr.hop_size = t, size
    hdr.hop_x = clamp(W // 2 - tw // 2, hdr.mid_l, hdr.mid_r - tw)
    hdr.hop_y = 4 + (16 - size) // 2 + 2                     -- keep it level with the pet's name
  end
  return hdr.hop_text
end

local function draw_header(now, stops, extra)
  cv:text(6, 4, hdr.name, C.text, 16)
  if trip and mode ~= "menu" and hop_line() then         -- hopping: the repeater's name replaces the mood
    cv:text(hdr.hop_x, hdr.hop_y, hdr.hop_text, C.text, hdr.hop_size)
  else
    cv:text(hdr.mood_x, hdr.mood_y, hdr.mood, hdr.mood_c, hdr.mood_size)
  end
  app.draw_menu_btn()
  if draw_route_label(stops) then return end
  if extra then
    cv:text(6, 24, extra, C.sub, 12)
  elseif mode == "map" and now < say_until then
    cv:text(6, 24, say, C.sub, 12)
  elseif now - open_ms < 6000 then
    hdr.hint_x = hdr.hint_x or (W - ui.text_w(HINT, 12)) // 2
    cv:text(hdr.hint_x, 24, HINT, C.sub, 12)
  end
end

-- food, joy and the xp line; y0 is the panel's top
local function draw_panel(y0)
  cv:rect(4, y0, W - 8, 26, 0x0D121B, true, 6)
  local bw = (W - 30) // 2
  draw_bar(10, y0 + 4, bw, "Food", pet.food, pet.food < 40 and WARN or C.good)
  draw_bar(20 + bw, y0 + 4, bw, "Joy", pet.joy, pet.joy < 25 and C.sub or C.accent)
  local lo = level_xp(level())
  local prog = (pet.xp - lo) / math.max(1, next_level_xp() - lo)
  cv:rect(8, y0 + 23, floor((W - 16) * clamp(prog, 0, 1)), 2, C.accent, true)
end

local function draw_particles(sx, my, tipy)
  for j = #parts, 1, -1 do
    local p = parts[j]
    local t = p.t + 1
    p.t = t
    local k = p.kind
    if k == "crumb" or k == "treat" then
      -- arcs in, then dips into the mouth; two trail dots behind it
      local dx, dy = sx - p.sx, my - p.sy
      local tc = TRAIL[k]
      for q = 2, 1, -1 do
        local f = (t - q) / 10
        if f > 0 then cv:circle(p.sx + floor(dx * f), p.sy + floor(dy * f - sin(f * 3.1416) * 18), 3 - q, tc[3 - q]) end
      end
      local f = t / 10
      if f > 1 then f = 1 end
      local x, y = p.sx + floor(dx * f), p.sy + floor(dy * f - sin(f * 3.1416) * 18)
      if k == "treat" then draw_sweet(x, y, t) else draw_packet(x, y, t) end
      if t >= 10 then
        table.remove(parts, j)
        if stage() >= 1 then spawn("wave", 0, 0) end
        spawn("bit", sx - 4, my, { dx = -2, col = tc[2] })
        spawn("bit", sx + 4, my, { dx = 2, col = tc[2] })
      end
    elseif k == "bit" then                                            -- chomp: crumbs fly off
      cv:rect(p.sx + p.dx * t, p.sy - 3 * t + (t * t) // 2, 2, 2, p.col, true)
      if t >= 6 then table.remove(parts, j) end
    elseif k == "wave" then                                           -- radio ring from its antenna
      ring(sx + 5, tipy, 4 + t * 2, RING[t])
      if t >= 7 then table.remove(parts, j) end
    elseif k == "shoot" then                                          -- an advert streaks across the sky
      local x, y = p.sx - t * 9, p.sy + t * 3
      cv:line(x, y, x + 18, y - 6, 0x9AA6C8, 1)
      if t >= 16 then table.remove(parts, j) end
    elseif k == "heart" then
      heart(p.sx, p.sy - t * 2, PINK)
      if t >= 18 then table.remove(parts, j) end
    else                                                              -- "z"
      cv:text(p.sx + t, p.sy - t * 2, "z", C.sub, 14)
      if t >= 18 then table.remove(parts, j) end
    end
  end
end

local function draw()
  local now = sys.millis()
  draw_sky(frame * 0.04)
  draw_ground()

  -- platforms far to near, with the Meshling slotted in at its own depth
  local stops = current_stops(now)
  local on = {}
  if stops then for _, s in ipairs(stops) do on[s] = true end end
  local cz = char.z
  local i, n = 1, #towers
  while i <= n and towers[i].z <= cz do draw_platform(towers[i], now, on[towers[i].h]); i = i + 1 end
  local sx = proj(char.wx, cz)
  local tipy, my = draw_pet(now, sx, floor(char.y), pet_scale(cz))
  last_sx, last_my = sx, my
  while i <= n do draw_platform(towers[i], now, on[towers[i].h]); i = i + 1 end

  draw_particles(sx, my, tipy)

  if now < say_until then                                           -- speech bubble
    local bx = clamp(sx + 22, 4, W - say_w - 12)
    local by = clamp(tipy - 22, 40, GY - 40)
    cv:rect(bx - 5, by - 2, say_w + 10, 20, 0x1B2233, true, 7)
    cv:text(bx, by, say, C.text, 14)
  end

  draw_header(now, stops)
  draw_panel(H - 30)

  if show_info then
    cv:rect(10, 40, W - 20, GY - 50, C.panel or C.bg, true, 8)
    local lines = {
      STAGE_NAME[stage()] .. ", Level " .. level() .. "  (" .. pet.xp .. "/" .. next_level_xp() .. " XP)",
      "Packets eaten: " .. pet.eaten,
      "Advert sweets: " .. pet.adverts,
      "Repeaters met: " .. #seen_list,
    }
    local e = sys.epoch()
    if e and pet.born > 0 then
      lines[#lines + 1] = "Age: " .. ((e - pet.born) // 86400) .. " days"
    end
    for q, line in ipairs(lines) do cv:text(20, 46 + (q - 1) * 18, line, C.text, 14) end
  end
end

-- ---------- map mode ----------
-- Repeaters that advertise a position are in Contacts with lat/lon. A path entry is
-- the first 1-3 bytes of a node's key, so index each repeater by 2, 4 and 6 hex chars.
-- Only that 6-hex prefix (the same code every packet's route carries in the clear) is kept,
-- and only in memory: the rest of the key is dropped straight away, never stored or sent.
local function refresh_locations(now)
  if now - loc_ms < 60000 or not mesh.contacts then return end
  loc_ms = now
  loc, rname = {}, {}
  local want, best = {}, {}                                  -- only the repeaters it has met: every contact's
  for _, t in ipairs(towers) do want[t.h:lower()] = true end -- name and place would fill the app's memory
  local n = math.min(mesh.contact_count and mesh.contact_count() or 100, 300)
  local off = 0
  while off < n do
    local list = mesh.contacts(off, 10)                      -- a few at a time: 100 at once is 50 KB
    if not list or #list == 0 then break end
    for _, c in ipairs(list) do
      if (c.type == 2 or c.type == 3) and c.pubkey then         -- repeaters and room servers
        local pk, age = tostring(c.pubkey):sub(1, 6):lower(), c.ago_s or 1e9   -- route prefix only
        local has_pos = c.lat_e6 and c.lat_e6 ~= 0
        for L = 2, 6, 2 do
          local k = pk:sub(1, L)
          if want[k] and (not best[k] or age < best[k]) then  -- two keys share a prefix: trust the freshest
            best[k] = age
            rname[k] = c.name
            loc[k] = has_pos and { lat = c.lat_e6 / 1e6, lon = c.lon_e6 / 1e6 } or nil
          end
        end
      end
    end
    off = off + 10
  end
  hdr.hop_key = nil                                          -- names may have changed
  local me = mesh.self and mesh.self()
  if me and me.lat_e6 and me.lat_e6 ~= 0 then
    home_ll = { lat = me.lat_e6 / 1e6, lon = me.lon_e6 / 1e6 }
  elseif sys.gps then
    local g = sys.gps()
    if g and g.lat_e6 then home_ll = { lat = g.lat_e6 / 1e6, lon = g.lon_e6 / 1e6 } end
  end
  for _, t in ipairs(towers) do if not t.snr then recolour(t) end end   -- distance colours
  map_dirty = true
end

local function ll_of(s)
  if s == "home" then return home_ll end
  return loc[s:lower()]
end

-- centre and zoom the map so every point fits
local function fit(points)
  local la1, la2, lo1, lo2 = 90, -90, 180, -180
  for _, p in ipairs(points) do
    la1, la2 = math.min(la1, p.lat), math.max(la2, p.lat)
    lo1, lo2 = math.min(lo1, p.lon), math.max(lo2, p.lon)
  end
  local clat, clon = (la1 + la2) / 2, (lo1 + lo2) / 2
  local stretch = 1 / math.cos(math.rad(clat))
  local z = 12
  while z > 5 do
    local scale = 256 * (2 ^ z) / 360                     -- pixels per degree of longitude
    if (lo2 - lo1) * scale <= W * 0.8 and (la2 - la1) * scale * stretch <= MAP_H * 0.7 then break end
    z = z - 1
  end
  -- moving the view makes the T-Deck load tiles from the SD card, so only move it when the
  -- zoom changes or the centre drifts by more than a tenth of the screen
  local v = hdr.view
  local span = W * 360 / (256 * (2 ^ z))                   -- degrees of longitude across the screen
  if v and v.z == z and abs(v.lat - clat) < span / 10 and abs(v.lon - clon) < span / 10 then return end
  hdr.view = { lat = clat, lon = clon, z = z }
  mapv:center(clat, clon, z)
end

-- the Meshling as map dots, so there is no box around it: about 12 px tall
-- the map Meshling's body per shape, as dots {dx, dy, outline size}; top = body's top edge
local MAP_SHAPES = {
  { top = -12, face = -8,  body = { { 0, -6, 12 } } },                                       -- round
  { top = -14, face = -10, body = { { 0, -5, 10 }, { 0, -9, 10 } } },                        -- tall
  { top = -10, face = -6,  body = { { -2, -5, 10 }, { 2, -5, 10 } } },                       -- wide
  { top = -12, face = -7,  body = { { -2, -4, 8 }, { 2, -4, 8 }, { -2, -8, 8 }, { 2, -8, 8 } } }, -- square
  { top = -15, face = -6,  body = { { 0, -6, 12 }, { 0, -11, 8 } } },                        -- pear
  { top = -13, face = -9,  body = { { 0, -8, 10 }, { 0, -4, 8 }, { -3, -3, 5 }, { 0, -3, 5 }, { 3, -3, 5 } } }, -- ghost
}

local function char_markers(cx, cy)
  local p = palette()
  -- two map lookups, then plain sums for every dot (the map is flat at this scale), instead of
  -- one lookup per dot
  local la0, lo0 = mapv:to_latlon(cx, cy)
  local la1, lo1 = mapv:to_latlon(cx + 20, cy + 20)
  if not (la0 and la1) then return end
  local dla, dlo = (la1 - la0) / 20, (lo1 - lo0) / 20
  local function dot(dx, dy, c, s) mapv:marker(la0 + dy * dla, lo0 + dx * dlo, c, s) end
  -- Everything is small dots (pixel art), never lines: a map may draw lines under markers.
  -- The body's top edge is at y = -12; things behind it go first, things on top go last.
  local sty = look_sty
  local sh = MAP_SHAPES[look_shp]
  local function acc(dx, dy, c, s) dot(dx, dy + sh.top + 12, c, s) end   -- sits on the shape's top
  if stage() >= 1 and (sty == 1 or sty == 2 or sty == 4) then         -- antenna, like the scene view
    acc(1, -12, p.dark, 1); acc(2, -13, p.dark, 1); acc(2, -14, p.dark, 1)
    acc(3, -16, (sys.millis() - eat_ms < 600) and C.good or p.light, 3)
  end
  if sty == 2 then                                                     -- cat ears: pointy triangles
    for sd = -1, 1, 2 do
      acc(sd * 4, -11, p.dark, 4); acc(sd * 4, -13, p.dark, 3); acc(sd * 5, -15, p.dark, 1)
      acc(sd * 4, -12, PINK, 1)
    end
  elseif sty == 3 then                                                 -- bunny ears: tall and thin
    for sd = -1, 1, 2 do
      acc(sd * 2, -12, p.dark, 3); acc(sd * 3, -14, p.dark, 3); acc(sd * 3, -16, p.dark, 3); acc(sd * 3, -18, p.dark, 3)
      acc(sd * 3, -15, PINK, 1); acc(sd * 3, -17, PINK, 1)
    end
  end
  -- the body in the chosen shape: { outline dots }, then fills 2 px smaller; face y; top y
  for _, d in ipairs(sh.body) do dot(d[1], d[2], p.dark, d[3]) end
  for _, d in ipairs(sh.body) do dot(d[1], d[2], p.base, d[3] - 2) end
  local fy = sh.face
  local look = (trip and trip.t > 0) and pdir or 0
  dot(-2, fy, WHITE, 3); dot(2, fy, WHITE, 3)             -- eyes
  dot(-2 + look, fy, INK, 1); dot(2 + look, fy, INK, 1)
  dot(0, fy + 4, INK, 1)                                  -- a small mouth
  if sty == 4 then                                        -- bow: two loops and a knot
    acc(2, -11, 0xFF5C8A, 3); acc(6, -11, 0xFF5C8A, 3); acc(4, -11, 0xC2185B, 2)
  elseif sty == 5 then                                    -- top hat: wide brim, tall crown, red band
    for x = -4, 4, 2 do acc(x, -12, INK, 2) end
    for x = -2, 2, 2 do acc(x, -14, 0xC0392B, 2); acc(x, -16, INK, 2); acc(x, -18, INK, 2) end
  elseif sty == 6 then                                    -- crown: gold band, three points, a gem
    for x = -4, 4, 2 do acc(x, -12, 0xFFD23F, 2) end
    for x = -4, 4, 4 do acc(x, -14, 0xFFD23F, 2); acc(x, x == 0 and -16 or -15, 0xFFD23F, 1) end
    acc(0, -12, 0xFF4A4A, 1)
  elseif sty == 7 then                                    -- sprout: a stem and two leaves
    acc(0, -13, 0x2E8B3E, 1); acc(0, -14, 0x2E8B3E, 1); acc(0, -15, 0x2E8B3E, 1)
    acc(-2, -16, 0x6BD66B, 3); acc(2, -17, 0x4CC24C, 3)
  end
end

-- re-place everything: towers, home, route lines, then the Meshling on top
local function place_markers(cx, cy)
  mapv:clear()
  for _, l in ipairs(map_lines) do mapv:line(l[1], l[2], l[3], l[4], C.accent, 1) end
  for _, m in ipairs(map_marks) do                         -- a little landing pad: dark rim, coloured top
    mapv:marker(m[1], m[2], INK, 7)
    mapv:marker(m[1], m[2], m[3], 5)
  end
  if cx then char_markers(cx, cy) end
  mc_x, mc_y = cx, cy
end

local function rebuild_map()
  map_dirty = false
  local route = trip and trip.stops or nil
  -- one steady view that fits every known node, so a new route doesn't move the map
  local on, pts = {}, {}
  if route then for _, s in ipairs(route) do on[s] = true end end
  for _, h in ipairs(seen_list) do local p = loc[h]; if p then pts[#pts + 1] = p end end
  if home_ll then pts[#pts + 1] = home_ll end
  if #pts > 0 then fit(pts) end                            -- markers only land inside the current view
  map_marks, map_lines = {}, {}
  for _, h in ipairs(seen_list) do
    local p = loc[h]
    local x = p and mapv:to_screen(p.lat, p.lon)
    if x and x >= -8 and x <= W + 8 then                    -- skip pads off the screen
      map_marks[#map_marks + 1] = { p.lat, p.lon, on[h] and C.accent or towers_by[h].col }
    end
  end
  if home_ll then map_marks[#map_marks + 1] = { home_ll.lat, home_ll.lon, C.good } end
  if route then
    local prev
    for _, s in ipairs(route) do
      local p = ll_of(s)
      if p then
        if prev then map_lines[#map_lines + 1] = { prev.lat, prev.lon, p.lat, p.lon } end
        prev = p
      end
    end
  end
  hdr.mc_force = true                                      -- markers were cleared: re-place everything
  tiles_ms = sys.millis() + 2500                           -- give tiles a moment before judging
end

-- where the Meshling is on the map: on the node it last landed on, no animation in between.
-- Every move redraws all the map markers, which is slow on the T-Deck, so it moves once per node.
-- nil for a node with no position: it then stays where it was shown.
local function map_char_pos()
  if not trip then return home_ll, 0 end
  return ll_of(trip.from_s), 0
end

local open_look                                            -- defined below; the header button calls it
local function look_button() app.button("Menu", W - 46, 3, 42, 18, function() open_look() end) end

local function build_scene()
  app.show_page()
  star_key, hill_key, au_k = nil, nil, -1
  look_button()
end

local function leave_map()
  if mapv then pcall(function() mapv:close() end) end
  mapv, hud_top, hud_bot = nil, nil, nil
  mode = "scene"
  build_scene()
end

local function enter_map()
  if not (caps.map and wada.map and ui.clear) then toast("This firmware has no map view for apps"); return end
  if mapv then pcall(function() mapv:close() end); mapv = nil end
  local ok, v = pcall(wada.map.view, 0, MAP_Y, W, MAP_H)
  if not ok or not v then
    toast("Map view unavailable: " .. tostring(v))
    mode = "scene"; build_scene(); return
  end
  mapv = v
  hud_top, hud_bot = app.show_strips()
  look_button()
  mode = "map"
  parts = {}
  loc_ms = -1e9
  hdr.view, hdr.mc_ll = nil, nil                           -- a new map view: centre it afresh
end

-- ---------- the Menu: a live preview on the left, choices on the right ----------
local look_back, look_list = "scene", nil
local function look_text(i)
  if i == 1 then return "Colour: " .. COLOURS[look_col][1] end
  if i == 2 then return "Shape: " .. SHAPES[look_shp][1] end
  return "Style: " .. STYLES[look_sty]
end

local function close_look()
  store.set("col", tostring(look_col)); store.set("sty", tostring(look_sty))
  store.set("shp", tostring(look_shp))
  look_list = nil
  if look_back == "map" then enter_map() end
  if mode ~= "map" then mode = "scene"; build_scene() end
end

local function cycle(which)
  if which == 1 then look_col = look_col % #COLOURS + 1
  elseif which == 2 then look_shp = look_shp % #SHAPES + 1
  else look_sty = look_sty % #STYLES + 1 end
  if look_list then look_list:set(which, look_text(which)) end
end

open_look = function()
  look_back = mode
  if mapv then pcall(function() mapv:close() end) end
  mapv, hud_top, hud_bot = nil, nil, nil
  mode = "menu"
  parts = {}
  app.show_page()
  if not app.list then app.list = ui.list(156, 34, W - 162, H - 40) end
  look_list = app.list; look_list:pos(156, 34)
  look_list:add(look_text(1), function() cycle(1) end)
  look_list:add(look_text(2), function() cycle(2) end)
  look_list:add(look_text(3), function() cycle(3) end)
  look_list:add("Done", close_look)
  hdr.sync_input()                                         -- no touch: let the d-pad walk the list
end

local function draw_look(now)
  cv:fill(0x0D121B)
  cv:text(8, 6, "Menu", C.text, 16)
  cv:text(8, H - 18, TOUCH and "C colour  H shape  S style  L done" or "Up/Down pick  OK change", C.sub, 12)
  cv:rect(14, 40, 130, H - 66, 0x060A18, true, 10)        -- a little stage for the preview
  cv:rect(34, H - 52, 90, 4, 0x123A28, true, 2)
  draw_pet(now, 79, H - 50, 30 / (18 + stage() * 5))
end

local function draw_map(now)
  refresh_locations(now)
  if map_dirty then rebuild_map() end

  -- move the Meshling's dots only when it actually moved
  local ll = map_char_pos() or hdr.mc_ll                   -- a node with no position: stay put
  hdr.mc_ll = ll
  local cx, cy
  if ll then
    local x, y = mapv:to_screen(ll.lat, ll.lon)
    if x then cx, cy = floor(x), floor(y) end
  end
  if hdr.mc_force or cx ~= mc_x or cy ~= mc_y then hdr.mc_force = false; place_markers(cx, cy) end

  if now > tiles_ms then no_tiles = mapv:tiles() == 0; tiles_ms = now + 3000 end

  -- the HUD strips: redrawn when the route moves on, otherwise every 6th frame
  local ti = trip and trip.i or 0
  if ti ~= hdr.trip_i or frame % 6 == 0 then
    hdr.trip_i = ti
    local scene_cv = cv
    cv = hud_top
    cv:fill(0x0D121B)
    local note
    if no_tiles then note = "No map tiles here yet: open the Map tab on Wi-Fi"
    elseif not next(loc) then note = "No repeater has shared a position yet" end
    draw_header(now, current_stops(now), note)
    cv = hud_bot
    cv:fill(0x060A18)
    draw_panel(2)
    cv = scene_cv
  end
end

-- ---------- idle wandering at home ----------
local function wander(now)
  if trip then return end
  if mood == "asleep" or mood == "starving" or now - pet_ms < 3000 then wtarget = char.wx; return end
  if now > wander_ms then
    wtarget = sys.random(-50, 50)
    wander_ms = now + sys.random(6000, 14000)
  end
  local d = wtarget - char.wx
  if abs(d) > 2 then
    pdir = d > 0 and 1 or -1
    char.wx = char.wx + pdir * ((mood == "hungry") and 0.5 or 1)
  end
end

local function set_rate(active)
  local want = active and ACTIVE_MS or IDLE_MS
  if want ~= tick_ms then tick_ms = want; wada.timer.every(want) end
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  GY = H - 40
  HY = GY - 62
  MAP_H = H - MAP_Y - 30
  build_scene()
  load()
  make_stars()
  char.wx, char.z, char.y = 0, 1, GY
  wtarget = 0

  local now_e = sys.epoch()
  if pet.born == 0 and now_e then pet.born = now_e end
  mood = compute_mood()
  if now_e and pet.last > 0 and now_e > pet.last then decay(now_e - pet.last, true) end

  local rx = (mesh.stats().rx_pkts) or 0
  local away = 0
  if pet.rx >= 0 then away = (rx >= pet.rx) and (rx - pet.rx) or rx end   -- smaller = device restarted
  rx_last = rx
  if away > 0 then
    feed_bulk(away, true)
    speak("Yum, " .. away .. " packets!", 2500)
  elseif pet.eaten == 0 then
    speak("Hi! I'm a Meshling.", 3000)
  end

  mood = compute_mood()
  refresh_header()
  last_ms = sys.millis()
  open_ms, last_save_ms, wander_ms = last_ms, last_ms, last_ms + 4000
 set_rate(true)
  publish(true)
end

function app.on_packet(p)
  got_since = got_since + 1
  feed_packet(p)
end

function app.on_tick()
  hdr.sync_input()
  local now = sys.millis()
  local dt = now - last_ms
  if dt < 0 then dt = 0 end
  last_ms = now
  local slept = dt > 60000                           -- long gap = screen was asleep
  decay(dt / 1000, slept)
  frame = frame + 1

  -- catch frames on_packet did not deliver (screen asleep, older firmware): every 4th tick is plenty
  if slept or frame % 4 == 0 then
    local rx = mesh.stats().rx_pkts or rx_last
    local delta = math.max(0, rx - rx_last)
    local missed = delta - got_since
    got_since = math.max(0, got_since - delta)
    rx_last = rx
    if missed > 0 then feed_bulk(missed, slept) end
    if slept and missed > 0 then speak("Yum, " .. missed .. " packets!", 2500) end
  end

  activity = math.max(0.15, activity * 0.997)
  update_trip(now)
  wander(now)
  local target = char.wx + cam_pan
  local moving = abs(target - camx) > 0.5
  if moving then camx = camx + (target - camx) * 0.12 end

  if frame % 8 == 0 then
    local m = compute_mood()
    if m ~= mood then
      if m == "hungry" or m == "starving" then toast(pet.name .. " is " .. m .. ". It needs mesh traffic.") end
      mood = m
      refresh_header()
    end
    if mood == "asleep" and mode == "scene" and frame % 24 == 0 then spawn("z", last_sx + 16, last_my - 40) end
    publish(false)
  end
  if now - last_save_ms > 900000 then save() end          -- every 15 min (and on close / rename)

  if mode == "scene" then refresh_locations(now) end     -- positions for distance colours (once a minute)
  if mode == "map" and mapv then draw_map(now)
  elseif mode == "menu" then draw_look(now)
  else draw() end

  -- fast ticks only while something is moving; a resting Meshling ticks at 220 ms
  set_rate(trip ~= nil or #parts > 0 or moving or now < say_until or now - pet_ms < 1500
           or abs(wtarget - char.wx) > 2)
end

local function pan(dir)
  cam_pan = clamp(cam_pan + (dir == "left" and -60 or 60), -240, 240)
end

local function on_button(x, y) return x and y and x > W - 50 and y < 24 end

function app.on_input(ev)
  local function dpad_updown(d)          -- no touch: Up opens the menu, Down swaps scene and map
    if d == "up" then open_look()
    elseif mode == "map" then leave_map() else enter_map() end
  end
  if mode == "menu" then                                    -- the list handles touch and the trackball
    if ev.type == "key" then
      local k = (ev.key or ""):lower()
      if k == "c" then cycle(1) elseif k == "h" then cycle(2) elseif k == "s" then cycle(3) elseif k == "l" or k == "q" then close_look() end
    end
    return
  end
  if ev.type == "key" then
    local k = ev.key or ""
    if #k == 1 then k = k:lower() end
    if not TOUCH and (k == "up" or k == "down") then dpad_updown(k)
    elseif k == "p" or k == "enter" then do_pet()
    elseif k == "l" then open_look()
    elseif k == "n" then rename()
    elseif k == "i" then show_info = not show_info
    elseif k == "b" then lite = not lite; toast(lite and "Sky: Lite" or "Sky: Full aurora")
    elseif k == "m" then if mode == "map" then leave_map() else enter_map() end
    elseif k == "left" or k == "right" then pan(k) end
  elseif ev.type == "down" then
    swiped = false
  elseif ev.type == "swipe" then
    swiped = true
    if ev.dir == "left" or ev.dir == "right" then pan(ev.dir)
    elseif not TOUCH then dpad_updown(ev.dir)
    elseif ev.dir == "up" or ev.dir == "down" then cam_pan = 0 end   -- recentre
  elseif ev.type == "up" and not caps.tap then              -- no touch: OK arrives as down + up mid-screen
    if not swiped and not on_button(ev.x, ev.y) then do_pet() end
  end
end
hdr.input = app.on_input

-- With no touch screen the firmware walks the cursor over lists and buttons only while the app
-- has no on_input, so hand the keys back to it on the menu and take them again elsewhere.
hdr.sync_input = function()
  if TOUCH then return end
  local want = mode ~= "menu" and hdr.input or nil
  if app.on_input ~= want then app.on_input = want end
end

if caps.tap then
  function app.on_tap(ev)
    if mode == "menu" or on_button(ev.x, ev.y) then return end
    if ev.type == "tap" then do_pet() elseif ev.type == "long" then show_info = not show_info end
  end
end

function app.on_close()
  save()
  publish(true)
  if mapv then pcall(function() mapv:close() end); mapv = nil end   -- hand the map view back cleanly
end

return app
