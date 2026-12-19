-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- meshturf.lua: Mesh Turf, a real-world territory game over MeshCore.
--
-- The map is cut into zones: 8-character Maidenhead squares (e.g. IO84nk55), about 500 m across.
-- The app drops a surprise pin near you. Go there in person and push, and that pin's zone is
-- captured for your team (RED or BLUE). Each push is a short [MT1] line on the game channel,
-- so everyone's map updates live.
--
-- Made for a small group of friends in one area (about 10 km), roughly 10-15 out at once:
-- every line is repeated across the whole mesh, so it isn't for big public games.
-- Setup: the group makes a private channel in WADAMESH and everyone picks it in the app. Public,
-- #hashtag and test channels are never used. The app only transmits when you ask it to: a push,
-- a catch-up request, or sharing your map with someone who asked.
-- Your team is chosen once and locked. Stats are yours and start at zero.
-- Keys: L menu · P capture & send · N new pin · U get missed zones · S send zones · C centre · +/- zoom.
-- Install: /meshcomod/apps/meshturf.lua (+ meshturf.json) on the SD card. See meshturf-PLAN.md.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local fs, geo = wada.fs, wada.geo
local C = ui.colors
local caps = sys.caps()
-- boards with no touch screen (ThinkNode M9, T-LoRa Pager...): the d-pad, OK and keys drive everything
local TOUCH = caps.touch ~= false
local sync_input                                           -- defined with the input handler
local floor, abs, min, max = math.floor, math.abs, math.min, math.max
local clear = ui.clear or function() end

-- ---------- rules (see meshturf-PLAN.md) ----------
local MAXS = 1                    -- a zone is BLUE (-1), nobody's (0) or RED (+1): one push captures it
local ARRIVE_M = 40               -- how close counts as "at the pin"
local REROLL_S = 1200             -- a new pin every 20 minutes at most
local PIN_LIFE_S = 86400
local ZONE_CD_S = 3600            -- one push per zone per hour
local FLIP_BONUS = 3
local MT_EPOCH = 1704067200       -- 2024-01-01: message times are minutes since this, base 36
local MODES = { { "Walk", 300, 1000, "0.3-1 km" }, { "Cycle", 1000, 3000, "1-3 km" }, { "Drive", 3000, 8000, "3-8 km" } }
local ZLAT, ZLON = 1 / 240, 1 / 120 -- a zone's size in degrees (about 460 x 580 m in the UK)
local ZOOM_MIN, ZOOM_MAX, ZOOM_DEF = 10, 17, 14   -- 14 shows about 3 x 2 zones; grid from 12 up
local MAX_ZONES = 900             -- zones.txt keeps the newest this many (the 32 KB file cap)
local SAVE_GAP_MS = 120000        -- zones.txt is rewritten at most every 2 min (and on push / close)
local BUSY_PLAYERS = 15           -- more players than this heard in 2 hours: say the game is too big

-- fair play: what every app checks, for its own pushes and everyone else's
local FAIR = {
  dwell_ms = 10000,               -- stand at the pin this long before it counts
  jump_mps = 70,                  -- faster than this between GPS fixes (~250 km/h) is a jump
  jump_hold_ms = 120000,          -- a jump pauses arrival for 2 minutes
  km_per_min = 2,                 -- a player's pushes can't be further apart than 120 km/h allows...
  slack_km = 10,                  -- ...plus this, for zone sizes and GPS error
  per_hour = 8,                   -- at most this many of a player's pushes count in any hour
  team_lock_min = 10080,          -- a player who switches team is ignored for 7 days
  future_min = 10,                -- stamps further ahead than this are ignored
  key = "MeshTurf/1",
}

local RED, BLUE, GOLD, GREY = 0xFF4A4A, 0x4FA8FF, 0xFFC94A, 0x5C6B82
local TEAM_C = { RED = RED, BLUE = BLUE }
local INK, WHITE = 0x10131A, 0xFFFFFF
local WARN = C.warn or 0xE8A33D

-- ---------- state ----------
local W, H, MAP_Y, MAP_H = 320, 216, 40, 146
local view = "map"                -- "team" (first run), "map", "menu", "nomap"
local mapv, hud_top, hud_bot, cv, menu_list
local team                        -- "RED" / "BLUE", nil until chosen
local me = { id = "0000", name = "" }
local stat = { score = 0, pushes = 0, flips = 0, visits = 0 }
local pin                         -- { lat, lon, zone, mode, t }
local arrived, arrived_ms = false, 0
local zones = {}                  -- "IO84nk" -> { s = score, t = minute stamp, my = epoch of my last push }
local zones_dirty, zones_saved_ms = false, 0
local held = 0
local chan                        -- the game channel's name
local outbox, out_next_ms = {}, 0
local heard = false                -- any line heard on the game channel (so reading is switched on)
local fix                         -- last GPS fix { lat, lon }
local home                        -- the node's set position, when there is no fix
local map_dirty, drawn_x, drawn_y = true, nil, nil
local zoom = ZOOM_DEF
local events = {}                 -- recent game news, newest first
local news, news_until = nil, 0
local pin_mode = 1
local frame = 0
local centre_map                  -- defined with the map drawing below
local players, players_dirty = {}, false  -- other players by id: { team, seen, lz, lt, recent = {stamps} }
local gpsq = { ms = 0, jump_until = 0, near_since = nil, tiles_ms = 0 }  -- GPS sanity, pin dwell, tile check
local my_recent = {}              -- minute stamps of my last pushes (hourly cap)
local menu_page = "main"

-- ---------- helpers ----------
local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end
local function num(k, d) return tonumber(store.get(k, tostring(d))) or d end
local function toast(m) sys.toast(m) end
local function sign(s) if s > 0 then return 1 elseif s < 0 then return -1 end return 0 end
local function owner(s) if s > 0 then return "RED" elseif s < 0 then return "BLUE" end return nil end
local function sstr(s) if s > 0 then return "R" .. s elseif s < 0 then return "B" .. -s end return "N0" end

local function b36(n)
  local d, s = "0123456789abcdefghijklmnopqrstuvwxyz", ""
  repeat local r = n % 36; s = d:sub(r + 1, r + 1) .. s; n = n // 36 until n == 0
  return s
end
local function now_min()
  local e = sys.epoch()
  return e and (e - MT_EPOCH) // 60 or nil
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
local function km(m) if m < 1000 then return floor(m / 10 + 0.5) * 10 .. " m" end return string.format("%.1f km", m / 1000) end

-- ---------- Maidenhead zones ----------
-- 8 characters (IO84nk55): a 6-character square cut 10 x 10, so a zone is 1/120 degree of
-- longitude by 1/240 of latitude, about 580 x 460 m in the UK. Worked out in whole steps of a
-- zone (X, Y), so the codes come out exactly the same on every device.
local function maiden_xy(X, Y)                            -- the zone in column X, row Y (zone steps)
  return string.char(65 + X // 2400, 65 + Y // 2400) .. (X % 2400) // 240 .. (Y % 2400) // 240
      .. string.char(97 + (X % 240) // 10, 97 + (Y % 240) // 10) .. X % 10 .. Y % 10
end
local function maiden(lat, lon) return maiden_xy(floor((lon + 180) * 120), floor((lat + 90) * 240)) end
local function norm_zone(z)                               -- "io84NK55" -> "IO84nk55", or nil if not a zone
  if type(z) ~= "string" or #z ~= 8 then return nil end
  z = z:sub(1, 2):upper() .. z:sub(3, 4) .. z:sub(5, 6):lower() .. z:sub(7, 8)
  if not z:match("^[A-R][A-R]%d%d[a-x][a-x]%d%d$") then return nil end
  return z
end
local function zone_xy(z)                                 -- a zone's column and row, in zone steps
  local a, b, c, d, e, f, g, h = z:byte(1, 8)
  return (a - 65) * 2400 + (c - 48) * 240 + (e - 97) * 10 + (g - 48),
         (b - 65) * 2400 + (d - 48) * 240 + (f - 97) * 10 + (h - 48)
end
local function zone_sw(z)                                 -- south-west corner of a zone
  local X, Y = zone_xy(z)
  return Y / 240 - 90, X / 120 - 180
end

-- ---------- fair play ----------
-- A 4-hex check code on every game line. It stops lines typed by hand (from any MeshCore
-- client) from counting. Small sums only, so it gives the same answer on the T-Deck
-- (32-bit numbers), in the emulator and in the offline tests.
local function sig(body)
  local h1, h2 = 7, 11
  local s = FAIR.key .. body
  for i = 1, #s do
    local b = s:byte(i)
    h1 = (h1 * 131 + b) % 65521
    h2 = (h2 * 137 + b + h1) % 65519
  end
  return string.format("%04x", (h1 ~ h2) & 0xFFFF)
end

-- why another player's push should be ignored, or nil if it looks fair
local function vet(pid, tm, z, ts)
  local now = now_min()
  if now and ts > now + FAIR.future_min then return "time in the future" end
  local p = players[pid]
  if not p then return nil end
  if p.team ~= tm and ts - p.seen < FAIR.team_lock_min then return "switched team" end
  if p.lz and ts >= p.lt then
    if z == p.lz and ts - p.lt < 60 then return "same zone twice in an hour" end
    local a1, o1 = zone_sw(p.lz)
    local a2, o2 = zone_sw(z)
    if dist(a1, o1, a2, o2) / 1000 > FAIR.slack_km + FAIR.km_per_min * (ts - p.lt) then return "too far, too fast" end
  end
  local n = 0
  for _, r in ipairs(p.recent) do if ts - r < 60 and ts >= r then n = n + 1 end end
  if n >= FAIR.per_hour then return "over " .. FAIR.per_hour .. " captures an hour" end
  return nil
end

local function note_player(pid, tm, z, ts)
  local p = players[pid]
  if not p then p = { recent = {}, seen = 0 }; players[pid] = p end
  p.team, p.seen = tm, max(p.seen, ts)
  if not p.lt or ts >= p.lt then p.lz, p.lt = z, ts end
  p.recent[#p.recent + 1] = ts
  if #p.recent > FAIR.per_hour then table.remove(p.recent, 1) end
  players_dirty = true
end

-- ---------- saving ----------
local function save_store()
  store.set("team", team or "")
  for k, v in pairs(stat) do store.set(k, tostring(v)) end
  store.set("chan", chan and ("c:" .. chan) or "")
  store.set("zm", tostring(zoom))                       -- "zm": zoom for the smaller zones
  store.set("pmode", tostring(pin_mode))
  if pin then store.set("pin", string.format("%d,%d,%d,%d", floor(pin.lat * 1e6), floor(pin.lon * 1e6), pin.mode, pin.t))
  else store.set("pin", "") end
  store.set("rec", table.concat(my_recent, ","))
end

-- one file (fs allows about one write a second): zone lines, then "P" lines for other players
local function save_zones(force)
  if not (fs and fs.write) or not (zones_dirty or players_dirty) then return end
  local now = sys.millis()
  if not force and now - zones_saved_ms < SAVE_GAP_MS then return end  -- spare the flash
  local out, list = {}, {}
  for z in pairs(zones) do list[#list + 1] = z end
  if #list > MAX_ZONES then                                 -- too many for the file: drop the stalest
    table.sort(list, function(a, b) return zones[a].t > zones[b].t end)
    for i = MAX_ZONES + 1, #list do zones[list[i]] = nil end
  end
  for pid, p in pairs(players) do
    out[#out + 1] = "P " .. pid .. " " .. p.team .. " " .. p.seen .. " " .. (p.lz or "-") .. " " .. (p.lt or 0)
  end
  for z, v in pairs(zones) do out[#out + 1] = z .. " " .. v.s .. " " .. v.t .. " " .. (v.my or 0) end
  local data = table.concat(out, "\n")
  if #data > 32000 then data = data:sub(1, 32000) end     -- the 32 KB file cap
  if fs.write("zones.txt", data) then zones_dirty, players_dirty, zones_saved_ms = false, false, now end
end

local function count_held()
  held = 0
  for _, v in pairs(zones) do if owner(v.s) == team then held = held + 1 end end
end

local function load()
  local t = store.get("team", "")
  team = (t == "RED" or t == "BLUE") and t or nil
  for k in pairs(stat) do stat[k] = num(k, 0) end
  -- the store hands back anything that looks like a number as a number ("4821" -> 4821.0)
  local c = tostring(store.get("chan", ""))
  if c:sub(1, 2) == "c:" then c = c:sub(3) end
  chan = c ~= "" and c or nil
  heard = tostring(store.get("heard", "")) == "h1"
  zoom = clamp(floor(num("zm", ZOOM_DEF)), ZOOM_MIN, ZOOM_MAX)
  pin_mode = clamp(floor(num("pmode", 1)), 1, 3)
  local p = tostring(store.get("pin", ""))
  local la, lo, md, pt = p:match("^(-?%d+),(-?%d+),(%d+),(%d+)$")
  if la then
    pin = { lat = tonumber(la) / 1e6, lon = tonumber(lo) / 1e6, mode = tonumber(md), t = tonumber(pt) }
    pin.zone = maiden(pin.lat, pin.lon)
    local e = sys.epoch()
    if e and e - pin.t > PIN_LIFE_S then pin = nil end   -- expired
  end
  if fs and fs.read then
    local data = fs.read("zones.txt")
    if data then
      for line in data:gmatch("[^\n]+") do
        local pid, pt, seen, lz, lt = line:match("^P (%x+) (%u+) (%d+) (%S+) (%d+)$")
        if pid then
          local z = norm_zone(lz)                            -- an old 6-character zone: forget it
          players[pid] = { team = pt, seen = tonumber(seen), lz = z,
                           lt = z and tonumber(lt) ~= 0 and tonumber(lt) or nil, recent = {} }
        else
          local z, s, tm, my = line:match("^(%w+) (%-?%d+) (%d+) (%d+)$")
          if z and norm_zone(z) == z then
            zones[z] = { s = clamp(tonumber(s), -MAXS, MAXS), t = tonumber(tm), my = tonumber(my) ~= 0 and tonumber(my) or nil }
          elseif z then
            gpsq.old_zones = true                            -- saved before zones got smaller
          end
        end
      end
    end
  end
  local rec = store.get("rec", "")
  if type(rec) == "number" then rec = string.format("%d", rec) end   -- one entry came back as a number
  for r in tostring(rec):gmatch("%d+") do my_recent[#my_recent + 1] = tonumber(r) end
  count_held()
end

-- ---------- the game channel ----------
-- A private channel the group made for the game. Never Public, a #hashtag channel (anyone can
-- join one just by knowing its name) or a test channel. The app only sees channel names, never
-- their secrets, so this goes by the name.
local function chan_ok(c)
  if type(c) ~= "string" or c == "" then return false end
  local n = c:lower()
  return n ~= "public" and n:sub(1, 1) ~= "#" and not n:find("test", 1, true)
end

local function playable_channels()
  local out = {}
  for _, c in ipairs(mesh.channels and mesh.channels() or {}) do
    if chan_ok(c) then out[#out + 1] = c end
  end
  return out
end

-- keeps the channel you picked if it's still there and allowed; true if we have one. The app
-- never picks one for you: which private channel is the game is the group's choice.
local function settle_channel()
  for _, c in ipairs(playable_channels()) do if c == chan then return true end end
  if chan then chan = nil; store.set("chan", "") end
  return false
end

-- ---------- news ----------
local function add_event(text, color)
  table.insert(events, 1, { text = text, c = color or C.text })
  if #events > 6 then events[7] = nil end
  news, news_until = events[1], sys.millis() + 6000
end

-- ---------- sending ----------
-- A channel post goes out as "NodeName: text" and MeshCore cuts the whole thing at 160
-- characters. A cut line fails its check code, so others would silently drop it.
local function room()
  local nm = ""
  if mesh and mesh.self then
    local ok, me_ = pcall(mesh.self)
    if ok and type(me_) == "table" and type(me_.name) == "string" then nm = me_.name end
  end
  return max(90, min(158, 160 - #nm - 2))
end

local function queue(text)
  outbox[#outbox + 1] = text
  if #outbox > 6 then table.remove(outbox, 1) end
  out_next_ms = 0
end

local perm_said_ms = -1e9
local function pump_outbox(now)
  if #outbox == 0 or now < out_next_ms then return end
  if not chan_ok(chan) then out_next_ms = now + 15000; return end   -- never post to Public or test
  local ok, err, wait = mesh.send(chan, outbox[1])
  if ok then
    table.remove(outbox, 1)
    out_next_ms = now + 5200
  elseif err == "permission requested" or err == "permission denied" then
    -- the first send raises WADAMESH's Allow prompt and fails, and while it is up the answer reads
    -- "denied": keep the line and try again every few seconds while the app is open
    out_next_ms = now + 3000
    if now - perm_said_ms > 20000 then
      perm_said_ms = now
      toast(err == "permission requested" and "Tap Allow so Mesh Turf can post"
            or "Mesh Turf can't post: Settings > App permissions > Mesh Turf")
    end
  elseif err == "duplicate" or err == "bad length" or err == "no such channel" then
    table.remove(outbox, 1)
  else                                                     -- "too fast" / "rate limited": wait and retry
    out_next_ms = now + ((tonumber(wait) or 5) * 1000) + 200
  end
end

-- ---------- zone updates ----------
-- the newer stamp wins; returns true if anything changed.
-- Same minute, different scores: every app picks the same one (higher score on even minutes,
-- lower on odd, so neither team is favoured), so radios that heard them in a different order agree.
local function apply(z, s, t)
  local cur = zones[z]
  s = clamp(s, -MAXS, MAXS)                                   -- before comparing, so R3 and R1 count as the same
  if cur then
    if cur.t > t or (cur.t == t and (cur.s == s or (t % 2 == 0) == (cur.s > s))) then return false end
  end
  zones[z] = { s = clamp(s, -MAXS, MAXS), t = t, my = cur and cur.my }
  zones_dirty, map_dirty = true, true
  count_held()
  return true
end

local function push()
  if not team then return end
  if not pin then toast("No pin yet. Press N for one"); return end
  if not arrived then
    local now = sys.millis()
    if now < gpsq.jump_until then
      toast("GPS jumped. Pins paused for " .. ((gpsq.jump_until - now) // 1000 + 1) .. " s")
    elseif gpsq.near_since then
      toast("Hold still a few more seconds")
    else
      toast("Get to the pin first (" .. km(dist(fix and fix.lat or pin.lat, fix and fix.lon or pin.lon, pin.lat, pin.lon)) .. " to go)")
    end
    return
  end
  local e, tm = sys.epoch(), now_min()
  if not e then toast("Waiting for the clock (GPS time)"); return end
  local z = pin.zone
  local cur = zones[z] or { s = 0, t = 0 }
  if cur.my and e - cur.my < ZONE_CD_S then
    toast("You captured " .. z .. " recently. Try again in " .. ((ZONE_CD_S - (e - cur.my)) // 60 + 1) .. " min")
    return
  end
  local n = 0
  for _, r in ipairs(my_recent) do if tm - r < 60 then n = n + 1 end end
  if n >= FAIR.per_hour then
    toast(FAIR.per_hour .. " captures this hour already. Others' apps would ignore more. Rest a while!")
    return
  end
  local dir = team == "RED" and 1 or -1
  local s = dir                                               -- one push captures the zone outright
  local flipped = sign(cur.s) ~= dir
  stat.visits = stat.visits + 1
  stat.pushes = stat.pushes + 1
  stat.score = stat.score + 1 + (flipped and FLIP_BONUS or 0)
  if flipped then stat.flips = stat.flips + 1 end
  -- a visit to a zone your team already holds changes nothing others need to hear, so its stamp
  -- stays as it was (a new stamp only we knew would make every map differ until the next sync)
  zones[z] = { s = s, t = s ~= cur.s and max(tm, cur.t + 1) or cur.t, my = e }
  zones_dirty, map_dirty = true, true
  count_held()
  my_recent[#my_recent + 1] = max(tm, zones[z].t)
  if #my_recent > FAIR.per_hour then table.remove(my_recent, 1) end
  if s ~= cur.s then
    local body = string.format("[MT1] %s %s %s to %s (%s %s", team, flipped and "flipped" or "pushed", z, sstr(s), me.id, b36(zones[z].t))
    queue(body .. " " .. sig(body) .. ")")
    store.set("lastpush", tostring(zones[z].t))               -- others last saw us on this team now
  end
  add_event(flipped and ("You captured " .. z .. " for " .. team) or (z .. " was already " .. team), TEAM_C[team])
  centre_map()
  toast(flipped and ("Captured " .. z .. "! +" .. (1 + FLIP_BONUS) .. ", sending to " .. chan)
        or (z .. " is already " .. team .. "'s. +1, nothing to send"))
  if sys.beep then sys.beep() end
  pin, arrived = nil, false
  save_store()
  save_zones(true)
end

local function new_pin(mi)
  if not team then return end
  if not fix then toast("Need a GPS fix to drop a pin. Head outside"); return end
  local e = sys.epoch() or 0
  if pin and e - pin.t < REROLL_S then
    toast("New pin in " .. ((REROLL_S - (e - pin.t)) // 60 + 1) .. " min. Go and find this one!")
    return
  end
  local m = MODES[mi]
  local d, b = sys.random(m[2], m[3]), math.rad(sys.random(0, 359))
  local lat = fix.lat + d * math.cos(b) / 111320
  local lon = fix.lon + d * math.sin(b) / (111320 * math.cos(math.rad(fix.lat)))
  pin = { lat = lat, lon = lon, zone = maiden(lat, lon), mode = mi, t = e }
  pin_mode, arrived, map_dirty = mi, false, true
  save_store()
  add_event(m[1] .. " pin: " .. km(d) .. " " .. cardinal(math.deg(b)) .. " in " .. pin.zone, GOLD)
end

-- ---------- sharing ----------
local function n_of(n, one, many) return n .. " " .. (n == 1 and one or many) end

-- a signed "[MT1] map" line from zone codes in order of preference: up to 10, as many as fit
local function build_share(list)
  local text, n, cap = "[MT1] map", 0, room()
  for _, z in ipairs(list) do
    local part = " " .. z .. " " .. sstr(zones[z].s) .. " " .. b36(zones[z].t)
    if n >= 10 or #text + #part > cap - 6 then break end      -- room for " ~sig"
    text, n = text .. part, n + 1
  end
  if n == 0 then return nil, 0 end
  return text .. " ~" .. sig(text), n
end

-- ---------- catch-up (only when a player asks) ----------
-- Packets get lost, and apps only hear the mesh while they're open. Nothing goes out unless a
-- player presses something:
--  * Catch up (Menu, or U) posts a "sync" line: up to 4 six-character squares near you (about
--    5 km each) and a 3-hex summary for each of their 10 rows of zones.
--  * Anyone whose map has something that player is missing gets an offer: "Bravo is behind:
--    press S (Menu > Share) to send N updates". Share sends one map line with just those rows.
--    If someone else shares first, the offer goes away, so one answer is usually enough.
--  * A share with zones older than ours means its sender is behind: that's an offer too.
local SYNC = { gap_s = 300, offer_ms = 900000 }               -- catch up at most every 5 min; offers last 15 min
local sync = { want = {}, first = {}, sent = {}, asked_ms = -1e9, diff = {}, rot = 0,
               offer_from = nil, offer_ms = 0, more = false }

-- The (up to 4) 6-character squares a sync line covers, all within 2 squares (~10 km) of you:
-- yours first; then squares where we heard someone's map differs from ours (even if we know
-- nothing there: that's how we get told); then squares we hold zones in, taking turns; then the
-- three around the corner of your square you're nearest.
local function near_sq(sq)
  local p = fix or home
  if not p then return false end
  local X, Y = zone_xy(sq .. "00")
  return abs(X // 10 - floor((p.lon + 180) * 12)) <= 2 and abs(Y // 10 - floor((p.lat + 90) * 24)) <= 2
end
local function sync_squares()
  local p = fix or home
  if not p then return nil end
  local X, Y = floor((p.lon + 180) * 120), floor((p.lat + 90) * 240)
  local out, seen = {}, {}
  local function add(s) if not seen[s] and #out < 4 then seen[s] = true; out[#out + 1] = s end end
  local q = function(a, b) return maiden_xy(a, b):sub(1, 6) end
  add(q(X, Y))
  local d = {}
  for s in pairs(sync.diff) do if near_sq(s) then d[#d + 1] = s else sync.diff[s] = nil end end
  table.sort(d)
  for _, s in ipairs(d) do add(s) end
  local held_sq, hl = {}, {}
  for z in pairs(zones) do local s = z:sub(1, 6); if not held_sq[s] then held_sq[s] = true; hl[#hl + 1] = s end end
  table.sort(hl)
  for i = 1, #hl do local s = hl[(i + sync.rot) % #hl + 1]; if near_sq(s) then add(s) end end
  local dx, dy = (X % 10 < 5) and -10 or 10, (Y % 10 < 5) and -10 or 10
  add(q(X + dx, Y)); add(q(X, Y + dy)); add(q(X + dx, Y + dy))
  return out
end

-- order-free summary of the zones in a square, one 3-hex code per row of zones (the last digit
-- of the zone code), joined: 30 hex, "000" for an empty row. Two small sums per row, so no
-- sorting and no big numbers. digests({ sq, ... }) -> { [sq] = 30 hex }: all the squares in one
-- pass over the map, so even a full map stays well inside the per-callback instruction budget.
local function digests(sqs)
  local acc = {}
  for _, sq in ipairs(sqs) do acc[sq] = { a = {}, b = {} } end
  for z, v in pairs(zones) do
    local d = acc[z:sub(1, 6)]
    if d then
      local X, Y = zone_xy(z)                                -- each below 43200: products stay small
      local id = (X * 241 + Y * 7) % 65521
      local f = (id * 131 + (v.s + 6) * 977 + v.t % 65521) % 65521
      local g = f % 46000
      local r = z:byte(8) - 48
      d.a[r], d.b[r] = ((d.a[r] or 0) + f) % 65521, ((d.b[r] or 0) + g * g % 65519) % 65519
    end
  end
  local res = {}
  for sq, d in pairs(acc) do
    local out = {}
    for r = 0, 9 do out[r + 1] = string.format("%03x", ((d.a[r] or 0) ~ (d.b[r] or 0)) & 0xFFF) end
    res[sq] = table.concat(out)
  end
  return res
end

-- the zones we'd send if the player pressed Share now: what others are behind on first, then
-- ones we've sent least often, newest first, so share after share works through everything
local function share_list()
  local want, first, sent, list = sync.want, sync.first, sync.sent, {}
  for z in pairs(zones) do
    local w = want[z:sub(1, 6)]
    if first[z] or (w and (w == "all" or w[z:byte(8) - 48])) then list[#list + 1] = z end
  end
  table.sort(list, function(x, y)
    if (first[x] or false) ~= (first[y] or false) then return first[x] == true end
    if (sent[x] or 0) ~= (sent[y] or 0) then return (sent[x] or 0) < (sent[y] or 0) end
    return zones[x].t > zones[y].t
  end)
  return list
end

-- is there anything to share? (no sorting: cheap enough to call while a message is handled)
local function has_share()
  local want, first = sync.want, sync.first
  if next(first) then return true end
  for z in pairs(zones) do
    local w = want[z:sub(1, 6)]
    if w and (w == "all" or w[z:byte(8) - 48]) then return true end
  end
  return false
end

local function offer_open() return sync.offer_from ~= nil and sys.millis() < sync.offer_ms end
local function clear_offer() sync.offer_from, sync.want, sync.first = nil, {}, {} end

-- someone is missing zones we have, in square sq (rows: { [digit] = true }, or nil for all)
local function add_offer(who, sq, rows)
  if sq then
    local w = sync.want[sq]
    if w == nil and rows then sync.want[sq] = rows
    elseif not rows then sync.want[sq] = "all"
    elseif w ~= "all" then for r in pairs(rows) do w[r] = true end end
  end
  if not has_share() then return end
  local fresh = not offer_open()
  sync.offer_from, sync.offer_ms = who, sys.millis() + SYNC.offer_ms
  if fresh then
    add_event(who .. " wants zones: " .. (TOUCH and "Menu > Send" or "press S"), GOLD)
    if sys.beep then sys.beep() end
  end
end

-- Menu > Catch up (U): ask the group what we've missed
local function catch_up()
  if not team or not chan then return end
  local e = sys.epoch()
  if not e then toast("Waiting for the clock (GPS time)"); return end
  local wait = num("syncq", 0) + SYNC.gap_s - e
  if wait > 0 then toast("Asked recently. Try again in " .. (wait // 60 + 1) .. " min"); return end
  local sqs = sync_squares()
  if not sqs then toast("Need a GPS fix to ask for zones"); return end
  local fit = max(1, (room() - 17) // 38)                     -- each square is 38 characters
  while #sqs > fit do table.remove(sqs) end
  local dgs, parts = digests(sqs), {}
  for i, sq in ipairs(sqs) do parts[i] = sq .. " " .. dgs[sq] end
  local body = "[MT1] sync " .. table.concat(parts, " ")      -- 3 squares: 131 characters with the code
  queue(body .. " ~" .. sig(body))
  store.set("syncq", tostring(e))
  for _, sq in ipairs(sqs) do sync.diff[sq] = nil end         -- asked: answers will come if they differ
  sync.rot, sync.asked_ms, sync.more = sync.rot + 1, sys.millis(), false
  add_event("Asked your group for missed zones", C.sub)
end

-- Menu > Share (S): send what the player who asked is missing
local function share_now()
  if not offer_open() then toast("Nobody has asked for zones"); return end
  local list = share_list()
  local text, n = build_share(list)
  if not text then clear_offer(); toast("They have all your zones already"); return end
  queue(text)
  for i = 1, n do sync.sent[list[i]] = (sync.sent[list[i]] or 0) + 1 end
  local who = sync.offer_from
  clear_offer()
  add_event("Sent " .. who .. " " .. n_of(n, "zone", "zones"), C.sub)
end

-- ---------- receiving ----------
-- WADAMESH never asks for "Read channel messages": until it is ON in Settings > App permissions,
-- nothing arrives here. Any line on the game channel proves it's on.
function app.on_message(m)
  if m.kind ~= "channel" or not m.text then return end
  if not chan or m.channel ~= chan then return end            -- only the game channel
  if not heard then heard = true; store.set("heard", "h1") end   -- reading works
  local t = m.text
  if t:sub(1, 6) ~= "[MT1] " then return end
  local who = m.sender or "?"
  local body, tm_, verb, z, side, n, pid, ts, code =
    t:match("^(%[MT1%] (%u+) (%a+) (%w+) to ([RBN])(%d) %((%x+) (%w+)) (%x+)%)$")
  if body then
    z = norm_zone(z)
    if not z or pid == me.id then return end               -- our own echo
    if (tm_ ~= "RED" and tm_ ~= "BLUE") or code ~= sig(body) then
      add_event("Ignored a hand-typed capture from " .. who, C.sub); return
    end
    local s = (side == "R" and 1 or side == "B" and -1 or 0) * tonumber(n)
    local tsn = tonumber(ts, 36) or 0
    local why = vet(pid, tm_, z, tsn)
    if why then add_event("Ignored " .. who .. ": " .. why, C.sub); return end
    note_player(pid, tm_, z, tsn)
    if not gpsq.busy_said and tsn then                         -- made for small groups: say so if it isn't one
      local n = 0
      for _, p in pairs(players) do if tsn - p.seen < 120 then n = n + 1 end end
      if n > BUSY_PLAYERS then
        gpsq.busy_said = true
        add_event(n .. " players heard: Mesh Turf is made for small groups", WARN)
      end
    end
    if apply(z, s, tsn) then
      add_event(who .. (s == 0 and " cleared " .. z or " captured " .. z .. " for " .. owner(s)), TEAM_C[tm_])
    end
    return
  end
  local mbody, mcode = t:match("^(%[MT1%] map .-) ~(%x+)$")
  if mbody then
    if mcode ~= sig(mbody) then add_event("Ignored a hand-typed map from " .. who, C.sub); return end
    local changed, behind, now, n = 0, false, now_min(), 0
    for zz, sd, nn, tt in mbody:sub(11):gmatch("(%w+) ([RBN])(%d) (%w+)") do
      zz = norm_zone(zz)
      local tn = tonumber(tt, 36) or 0
      if zz and not (now and tn > now + FAIR.future_min) then
        n = n + 1
        local w = sync.want[zz:sub(1, 6)]
        if w and (w == "all" or w[zz:byte(8) - 48]) then      -- someone else answered about this square:
          sync.want[zz:sub(1, 6)] = nil                       -- leave it to them
        end
        local cur = zones[zz]
        if cur and cur.t > tn then                            -- they're behind on this one
          behind = true; sync.first[zz] = true
        elseif apply(zz, (sd == "R" and 1 or sd == "B" and -1 or 0) * tonumber(nn), tn) then
          changed = changed + 1
        end
      end
    end
    if offer_open() and not has_share() then clear_offer() end  -- answered already: nothing left to send
    if changed > 0 then
      add_event(who .. " sent " .. n_of(changed, "zone", "zones"), C.sub)
      -- a full answer to our own catch-up: there may be more where that came from
      if sys.millis() - sync.asked_ms < 180000 and n >= 9 then sync.more = true end
    end
    if behind then add_offer(who) end
    return
  end
  local sbody, scode = t:match("^(%[MT1%] sync .-) ~(%x+)$")
  if sbody then
    if scode ~= sig(sbody) then return end
    local theirs, list = {}, {}
    for sq, dg in sbody:sub(12):gmatch("(%u%u%d%d%l%l) (%x+)") do
      if #dg == 30 and not theirs[sq] and #list < 4 then theirs[sq] = dg; list[#list + 1] = sq end
    end
    local ours_all = digests(list)
    for _, sq in ipairs(list) do
      local dg, mine = theirs[sq], ours_all[sq]
      local rows, any = {}, false                               -- rows where we know zones and they differ
      for r = 0, 9 do
        local ours = mine:sub(r * 3 + 1, r * 3 + 3)
        if ours ~= "000" and ours ~= dg:sub(r * 3 + 1, r * 3 + 3) then rows[r], any = true, true end
      end
      if any then add_offer(who, sq, rows) end                  -- the player decides whether to share
      -- they may know something we don't: include that square in our next catch-up. No prompt:
      -- the answers to their request reach us too, and that usually covers it.
      if mine ~= dg and near_sq(sq) then sync.diff[sq] = true end
    end
    return
  end
  if t:match("^%[MT1%] map ") or t:match("^%[MT1%] %u+ %a+ %w+ to ") then
    add_event("Ignored a hand-typed line from " .. who, C.sub)
  end                                                          -- anything else: ordinary chat, not ours
end

-- ---------- widget ----------
local widget_ms, widget_key = -60000, {}
local function publish(force)
  if not (caps.widget and wada.widget) or not team then return end
  -- the widget is saved to a file: rewrite it only when its text changes, at most once a minute
  -- unless the score, held count or pin changed (those show straight away)
  local now = sys.millis()
  local big = stat.score .. "/" .. held .. "/" .. (pin and pin.zone or "")
  local line = n_of(stat.flips, "flip", "flips") .. ", " .. held .. " held"
  if pin and fix then                                         -- distance in 100 m steps (km() is finer)
    local d = dist(fix.lat, fix.lon, pin.lat, pin.lon)
    line = line .. ", pin " .. (d < 1000 and (floor(d / 100 + 0.5) * 100 .. " m") or string.format("%.1f km", d / 1000))
  end
  line = line:sub(1, 47)
  local title, value = "Mesh Turf " .. team, stat.score .. " pts"
  local text = title .. "|" .. value .. "|" .. line
  if text == widget_key.text then return end                  -- nothing new to show
  if not force and big == widget_key.big and now - widget_ms < 60000 then return end
  if wada.widget.set({ title = title, value = value, line = line }) ~= false then
    widget_ms, widget_key = now, { text = text, big = big }
  end
end

-- ---------- map drawing ----------
local function corner(sx, sy) return mapv:to_latlon(sx, sy) end

local function zone_box(z, col, width, inset)
  local la, lo = zone_sw(z)
  local a, b = la + inset * ZLAT, lo + inset * ZLON
  local c, d = la + ZLAT - inset * ZLAT, lo + ZLON - inset * ZLON
  mapv:line(a, b, a, d, col, width); mapv:line(c, b, c, d, col, width)
  mapv:line(a, b, c, b, col, width); mapv:line(a, d, c, d, col, width)
end

local function rebuild_map(cx, cy)
  map_dirty = false
  mapv:clear()
  -- the zone grid over the visible area
  local la1, lo1 = corner(0, MAP_H)
  local la2, lo2 = corner(W, 0)
  if la1 and la2 then
    -- the grid only when zones are big enough to see (zoomed out it would be a lot of lines)
    local close = (la2 - la1) / ZLAT <= 16 and (lo2 - lo1) / ZLON <= 24
    if close then
      local g = 0x2A3448
      local lat = (floor((la1 + 90) / ZLAT)) * ZLAT - 90
      while lat <= la2 do mapv:line(lat, lo1, lat, lo2, g, 1); lat = lat + ZLAT end
      local lon = (floor((lo1 + 180) / ZLON)) * ZLON - 180
      while lon <= lo2 do mapv:line(la1, lon, la2, lon, g, 1); lon = lon + ZLON end
    end
    -- captured zones in team colour
    for z, v in pairs(zones) do
      local sla, slo = zone_sw(z)
      if sla + ZLAT >= la1 and sla <= la2 and slo + ZLON >= lo1 and slo <= lo2 then
        local o = owner(v.s)
        if o then                                             -- zoomed out: just the dot
          if close then zone_box(z, TEAM_C[o], 2, 0.04) end
          mapv:marker(sla + ZLAT / 2, slo + ZLON / 2, TEAM_C[o], close and 7 or 4)
        elseif close then
          mapv:marker(sla + ZLAT / 2, slo + ZLON / 2, GREY, 4)
        end
      end
    end
  end
  -- the pin, its zone, and a line from you to it
  if pin then
    zone_box(pin.zone, GOLD, 1, 0.1)
    if fix then mapv:line(fix.lat, fix.lon, pin.lat, pin.lon, GOLD, 1) end
    mapv:marker(pin.lat, pin.lon, INK, 11)
    mapv:marker(pin.lat, pin.lon, GOLD, 9)
    mapv:marker(pin.lat, pin.lon, INK, 3)
  end
  -- you
  local p = fix or home
  if p then
    mapv:marker(p.lat, p.lon, WHITE, 9)
    mapv:marker(p.lat, p.lon, team and TEAM_C[team] or GREY, 6)
  end
end

centre_map = function()
  local p = fix or home
  if not mapv or not p then return end
  if pin then
    -- fit you and the pin: zoom out until both are well inside the view
    local z = zoom
    mapv:center((p.lat + pin.lat) / 2, (p.lon + pin.lon) / 2, z)
    while z > ZOOM_MIN do
      local x1, y1 = mapv:to_screen(p.lat, p.lon)
      local x2, y2 = mapv:to_screen(pin.lat, pin.lon)
      if x1 and x2 and x1 > 16 and x2 > 16 and x1 < W - 16 and x2 < W - 16 and y1 > 12 and y2 > 12 and y1 < MAP_H - 12 and y2 < MAP_H - 12 then break end
      z = z - 1
      mapv:center((p.lat + pin.lat) / 2, (p.lon + pin.lon) / 2, z)
    end
  else
    mapv:center(p.lat, p.lon, zoom)
  end
  map_dirty = true
  gpsq.tiles_ms = sys.millis() + 2500                         -- new view: give its tiles a moment to load
end

-- ---------- screens ----------
local function menu_button(fn)
  if ui.button then ui.button("Menu", W - 46, 3, 42, 18, fn) end
end

local open_menu, build_map, build_chan                       -- defined below

local function header(status, scol)
  cv = hud_top
  cv:fill(0x0D121B)
  cv:text(6, 4, "Mesh Turf", C.text, 16)
  if team then
    local t = "Team " .. team
    local tw = ui.text_w(t, 14)
    cv:text(clamp(W // 2 - tw // 2, 100, W - 52 - tw), 6, t, TEAM_C[team], 14)
  end
  if status then
    local size = ui.text_w(status, 12) <= W - 12 and 12 or 10
    cv:text(6, 24, status, scol or C.sub, size)
  end
end

local function status_line(now)
  if news and now < news_until then return news.text, news.c end
  if offer_open() and (now // 4000) % 2 == 0 then           -- someone asked: keep reminding, gently
    return sync.offer_from .. " wants zones: " .. (TOUCH and "Menu > Send zones" or "press S to send"), GOLD
  end
  if not fix then return "Waiting for GPS fix: head outside", WARN end
  if not pin then return "No pin: press N (Menu > New pin)", C.sub end
  local d = dist(fix.lat, fix.lon, pin.lat, pin.lon)
  if arrived then return "At the pin! P captures & sends " .. pin.zone, C.good end
  return "Pin " .. km(d) .. " " .. cardinal(bearing(fix.lat, fix.lon, pin.lat, pin.lon)) .. " in " .. pin.zone, GOLD
end

local function footer()
  cv = hud_bot
  cv:fill(0x060A18)
  cv:rect(4, 2, W - 8, 26, 0x0D121B, true, 6)
  local p = fix or home
  local here = p and maiden(p.lat, p.lon) or "--------"
  local v = zones[here]
  local t = string.format("Pts %d  Flips %d  Held %d  Visits %d", stat.score, stat.flips, held, stat.visits)
  cv:text(10, 8, t, C.text, 12)
  local zt = here .. " " .. (v and sstr(v.s) or "N0")
  local zc = v and owner(v.s) and TEAM_C[owner(v.s)] or C.sub
  cv:text(W - 10 - ui.text_w(zt, 12), 8, zt, zc, 12)
end

build_map = function()
  clear()
  if not (caps.map and wada.map and ui.clear) then
    view = "nomap"
    cv = ui.canvas(W, H); cv:pos(0, 0)
    menu_button(function() open_menu() end)
    return
  end
  local ok, v = pcall(wada.map.view, 0, MAP_Y, W, MAP_H)
  if not ok or not v then
    view = "nomap"
    cv = ui.canvas(W, H); cv:pos(0, 0)
    menu_button(function() open_menu() end)
    return
  end
  mapv = v
  hud_top = ui.canvas(W, MAP_Y); hud_top:pos(0, 0)
  hud_bot = ui.canvas(W, 30); hud_bot:pos(0, H - 30)
  menu_button(function() open_menu() end)
  view = "map"
  centre_map()
end

local function close_map()
  if mapv then pcall(function() mapv:close() end) end
  mapv, hud_top, hud_bot = nil, nil, nil
end

-- no game channel yet: say how to make one, and list the private channels already there
build_chan = function()
  close_map()
  clear()
  view = "chan"
  cv = ui.canvas(W, H); cv:pos(0, 0)
  cv:fill(0x0D121B)
  cv:text(12, 8, "Pick your group's channel", C.text, 18)
  local y = 34
  for _, l in ipairs({
    "Mesh Turf is for a small group in one area.",
    "One of you makes a private channel in WADAMESH",
    "and shares it with the group. Everyone picks it",
    "here. Not Public, #hashtag or test channels." }) do
    cv:text(12, y, l, C.sub, 12); y = y + 15
  end
  menu_list = ui.list(12, y + 4, W - 24, H - y - 10)
  for _, c in ipairs(playable_channels()) do
    menu_list:add("Play on " .. c, function()
      chan = c; save_store(); toast("Playing on " .. c .. ". Have fun!"); build_map()
      if not heard then add_event("To see others: Settings > App permissions > Mesh Turf: Read channel messages ON", WARN) end
    end)
  end
  menu_list:add("Check again", function()
    if #playable_channels() > 0 then build_chan() else toast("No private channel yet") end
  end)
end

-- how long until someone who last played `prev` may join the other team: 7 days after their
-- last push, the same rule every other player's app applies. Minutes, and as words.
local function team_wait(prev)
  local now = now_min()
  local m = (prev and prev ~= "" and now) and (num("lastpush", 0) + FAIR.team_lock_min - now) or 0
  return m, m >= 1440 and n_of((m + 1439) // 1440, "day", "days") or n_of((m + 59) // 60, "hour", "hours")
end

-- first run: pick a team, once
local function build_team()
  clear()
  view = "team"
  cv = ui.canvas(W, H); cv:pos(0, 0)
  cv:fill(0x0D121B)
  cv:text(12, 8, "Mesh Turf", C.text, 20)
  cv:text(12, 36, "Pick your team. It's locked, so choose well:", C.sub, 12)
  cv:text(12, 52, "Menu > Start over resets you, but the other", C.sub, 12)
  cv:text(12, 68, "team opens 7 days after your last capture.", C.sub, 12)
  cv:text(12, 152, "To see others: Settings > App permissions >", C.sub, 12)
  cv:text(12, 168, "Mesh Turf > Read channel messages ON.", C.sub, 12)
  -- after a Start over: the other team waits until 7 days after your last push, the same rule
  -- every other player's app applies (they'd ignore your pushes until then anyway)
  local prev = store.get("prevteam", "")
  local wait_min, wait = team_wait(prev)
  if wait_min > 0 then
    cv:text(12, 190, "You were " .. prev .. ": the other team opens in " .. wait .. ".", WARN, 12)
  else
    cv:text(12, 190, "Menu > How to play explains the rules.", C.sub, 12)
  end
  local function pick(t)
    if wait_min > 0 and t ~= prev then
      toast("Team " .. t .. " opens in " .. wait .. ": other players' apps would ignore you until then")
      return
    end
    team = t
    for k in pairs(stat) do stat[k] = 0 end
    store.set("born", tostring(sys.epoch() or 0))
    save_store()
    toast("Welcome to Team " .. t .. "!")
    if settle_channel() then build_map() else build_chan() end
    publish(true)
  end
  if ui.button then
    ui.button("Join RED", 20, 84, 130, 48, function() pick("RED") end)
    ui.button("Join BLUE", W - 150, 84, 130, 48, function() pick("BLUE") end)
  end
  cv:rect(20, 136, 130, 4, RED, true, 2)
  cv:rect(W - 150, 136, 130, 4, BLUE, true, 2)
end

-- Start over: what a fresh install would have done (WADAMESH keeps app data across reinstalls).
-- Clears team, stats and pin. Keeps the zone map, other players, the channel, and each zone's
-- once-an-hour timer, so starting over can't be used to push the same zone again straight away.
local function start_over()
  store.set("prevteam", team or "")
  team, pin, arrived = nil, nil, false
  for k in pairs(stat) do stat[k] = 0 end
  my_recent = {}
  gpsq.near_since = nil
  count_held()
  save_store()
  if caps.widget and wada.widget then
    wada.widget.set({ title = "Mesh Turf", value = "New game", line = "Pick a team to play" })
    widget_key = {}                                            -- so the next team's stats always show
  end
  menu_list = nil
  close_map()
  build_team()
  toast("Started over. Pick your team")
end

-- ---------- the menu (same place and style as Mesh Pet's) ----------
local function close_menu()
  menu_list = nil
  build_map()
end

local function chan_text() return "Channel: " .. (chan or "(pick one)") end

local function draw_menu_panel()
  cv:fill(0x0D121B)
  cv:text(8, 6, menu_page == "pin" and "Menu > New pin"
    or menu_page == "reset" and "Menu > Start over" or "Menu", C.text, 16)
  -- on the main page the panel stops short, leaving the bottom-left corner for Start over
  cv:rect(8, 30, 140, menu_page == "main" and H - 70 or H - 38, 0x060A18, true, 10)
  if menu_page == "reset" then                                  -- exactly what Start over does, before you confirm
    local other = team == "RED" and "BLUE" or "RED"
    local wm, wt = team_wait(team)
    local lines = {
      { "Start over clears:", C.sub },
      { "Team " .. team, TEAM_C[team] },
      { n_of(stat.score, "pt", "pts") .. ", " .. n_of(stat.flips, "flip", "flips"), C.text },
      { n_of(stat.visits, "visit", "visits") .. (pin and ", your pin" or ""), C.text },
      { "Kept: the map, your", C.sub },
      { "channel, zone timers.", C.sub },
    }
    if wm > 0 then
      lines[#lines + 1] = { other .. " opens in " .. wt, WARN }
      lines[#lines + 1] = { "(7 days after your", WARN }
      lines[#lines + 1] = { "last capture).", WARN }
    else
      lines[#lines + 1] = { "Then pick either", C.good }
      lines[#lines + 1] = { "team.", C.good }
    end
    local y = 38
    for i, l in ipairs(lines) do
      cv:text(16, y, l[1], l[2], i == 2 and 14 or 12)
      y = y + ((i == 1 or i == 4 or i == 6) and 21 or 15)       -- small gaps between the groups
    end
    return
  end
  cv:text(16, 38, "Team " .. team .. " (locked)", TEAM_C[team], 14)
  local y = 58
  for _, l in ipairs({ "Points  " .. stat.score, "Flips   " .. stat.flips, "Held    " .. held, "Visits  " .. stat.visits }) do
    cv:text(16, y, l, C.text, 12); y = y + 15
  end
  y = y + 6
  cv:text(16, y, "Recent", C.sub, 12); y = y + 15
  for i = 1, min(2, #events) do                                -- two fit above the Start over button
    local t = events[i].text                                   -- 12 is the firmware's smallest font
    if ui.text_w(t, 12) > 124 then
      local n = #t
      while n > 1 and ui.text_w(t:sub(1, n) .. "..", 12) > 124 do n = n - 1 end
      t = t:sub(1, n) .. ".."
    end
    cv:text(16, y, t, events[i].c, 12); y = y + 15
  end
end

-- ---------- how to play ----------
local HELP = {
  { "The idea", {
    "The map is cut into zones about 500 m across (Maidenhead squares like IO84nk55).",
    "RED and BLUE fight over them, one real visit at a time.",
    "Capturing takes a zone for your team, until the other team gets there.",
    "No claiming from the sofa: you have to go there." } },
  { "Playing", {
    "1. Menu > New pin: Walk, Cycle or Drive.",
    "2. Follow the gold line to the pin.",
    "3. Get within 40 m and hold still for 10 s.",
    "4. Press P (or Menu > Capture & send) to take the zone for your team.",
    "That sends one short line on your group's channel, so everyone's map updates." } },
  { "Points", {
    "+1 for every capture, even of a zone your team holds.",
    "+3 more for a capture (a zone that wasn't your team's).",
    "A new pin every 20 min, and pins last a day.",
    "Each zone once an hour. At most 8 captures an hour." } },
  { "Your group", {
    "For a small group in one area (about 10 km), 10-15 out at once at most: every line is repeated across the whole mesh.",
    "One of you makes a private channel in WADAMESH and shares it. Everyone picks it in the app. Public, #hashtag and test channels can't be used.",
    "To see others' captures, turn ON Read channel messages in Settings > App permissions > Mesh Turf. WADAMESH never asks for it.",
    "The app only hears the channel while it's open." } },
  { "Missed zones", {
    "Get missed zones " .. (TOUCH and "" or "(U) ") .. "asks your group what changed near you. A * means it's worth asking.",
    "If someone asks and you have zones they're missing, you'll see it. Send zones " .. (TOUCH and "" or "(S) ") .. "sends them.",
    "Nothing is sent unless you press something. What you send shows your group roughly where you are." } },
  { "Map and keys", {
    "Map tiles come from the SD card. Before you play, open the Map tab on Wi-Fi and look over your area at a few zoom levels.",
    TOUCH and "Keys: L menu, P capture & send, N new pin, U get missed zones, S send zones, C centre on me, + and - zoom."
          or "Keys: OK menu, Up/Down zoom, P capture & send, N new pin, U get missed zones, S send zones, C centre." } },
  { "Fair play", {
    "Teams are locked, even across a reinstall. Menu > Start over resets you, but the other team only opens 7 days after your last capture.",
    "Everyone's app ignores hand-typed captures, impossible travel between captures and GPS jumps.",
    "It's a friendly game. If you cheat, you're only cheating yourself. Get outside and enjoy the explore!" } },
}
local help_page = 1

local function draw_help()
  cv:fill(0x0D121B)
  local pg = HELP[help_page]
  cv:text(8, 6, "How to play", C.text, 16)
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
end

local function help_turn(d)
  help_page = clamp(help_page + d, 1, #HELP)
  draw_help()
end

local function open_help()
  clear()
  view, help_page = "help", 1
  cv = ui.canvas(W, H); cv:pos(0, 0)
  draw_help()
  if ui.button then
    ui.button("Back", W - 46, 3, 42, 18, function() open_menu() end)
    ui.button("< Prev", 8, H - 28, 70, 24, function() help_turn(-1) end)
    ui.button("Next >", W - 78, H - 28, 70, 24, function() help_turn(1) end)
  end
end

-- the menu has three short pages: main, new pin, start over
open_menu = function(page)
  if not team then return end
  page = page or "main"
  close_map()
  clear()
  view, menu_page = "menu", page
  cv = ui.canvas(W, H); cv:pos(0, 0)
  draw_menu_panel()
  menu_list = ui.list(156, 30, W - 160, H - 34)
  if page == "pin" then
    menu_list:add("< Back", function() open_menu() end)
    for i, m in ipairs(MODES) do
      menu_list:add(m[1] .. " (" .. m[4] .. ")", function() close_menu(); new_pin(i) end)
    end
    return
  elseif page == "reset" then
    menu_list:add("< Back", function() open_menu() end)
    menu_list:add("Yes, start over", start_over)
    return
  end
  local can = pin and arrived
  menu_list:add(can and ("Capture & send " .. pin.zone:sub(5)) or "Capture (go to pin)", function() close_menu(); push() end)
  menu_list:add("New pin >", function() open_menu("pin") end)
  menu_list:add(sync.more and "Get missed zones *" or "Get missed zones", function() close_menu(); catch_up() end)
  menu_list:add(offer_open() and ("Send " .. sync.offer_from:sub(1, 10) .. " zones") or "Send zones (no asks)",
    function() close_menu(); share_now() end)
  menu_list:add("How to play", open_help)
  local chan_row = 6                                         -- rows count from 1 in the order added
  menu_list:add(chan_text(), function()
    local list = playable_channels()                          -- private channels only
    if #list < 2 then toast("Only one private channel to play on. Add another in WADAMESH to switch"); return end
    local i = 0
    for k, c in ipairs(list) do if c == chan then i = k end end
    chan = list[i % #list + 1]
    save_store()
    menu_list:set(chan_row, chan_text())
  end)
  menu_list:add("Back to map", close_menu)
  -- bottom-left corner, under the stats panel: it explains itself before anything is cleared
  if ui.button then ui.button("Start over", 8, H - 34, 140, 28, function() open_menu("reset") end) end
  sync_input()                                             -- no touch: let the d-pad walk the menu
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  MAP_H = H - MAP_Y - 30
  load()
  -- a random game ID made on first run, nothing to do with the node's keys or name
  local pid = store.get("pid", "")
  if type(pid) == "string" then pid = pid:match("^p?(%x%x%x%x)$") else pid = nil end   -- "4821" came back as 4821.0
  if not pid then pid = string.format("%04x", sys.random(0, 0xFFFF)) end
  me.id = pid
  store.set("pid", "p" .. pid)
  if chan and not heard then                                  -- reading is a switch WADAMESH never asks about
    add_event("Not seeing others? Settings > App permissions > Mesh Turf: Read channel messages ON", WARN)
  end
  local s = mesh.self and mesh.self()                         -- only the node's set position, for the map
  if s and s.lat_e6 and s.lat_e6 ~= 0 then home = { lat = s.lat_e6 / 1e6, lon = s.lon_e6 / 1e6 } end
  local g = sys.gps and sys.gps()
  if g then fix = { lat = g.lat_e6 / 1e6, lon = g.lon_e6 / 1e6 } end
  if not team then build_team()
  elseif settle_channel() then build_map()                    -- the private channel you picked
  else build_chan() end                                        -- none yet, or it's gone: set it up
  local e = sys.epoch()                                        -- been away a while: suggest a catch-up
  if team and chan and e and e - num("syncq", 0) > 1800 then
    sync.more = true
    add_event((TOUCH and "Menu > Get missed zones" or "Press U to get missed zones"), C.sub)
  end
  if gpsq.old_zones then                                       -- upgraded from the big zones: quietly start afresh
    zones_dirty, gpsq.old_zones = true, nil
    save_zones(true)
  end
  wada.timer.every(250)
  publish(true)
end

function app.on_tick()
  if gpsq.menu_next then gpsq.menu_next = nil; if view == "map" or view == "nomap" then open_menu() end end
  sync_input()
  local now = sys.millis()
  frame = frame + 1
  if frame % 4 == 0 then                                     -- GPS and arrival, once a second
    local g = sys.gps and sys.gps()
    if g then
      local nf = { lat = g.lat_e6 / 1e6, lon = g.lon_e6 / 1e6 }
      if not fix then map_dirty = true; if view == "map" then centre_map() end
      else
        -- a jump: moved faster than anything you could ride since the last fix
        local dt = (now - gpsq.ms) / 1000
        if dt > 0 and dist(fix.lat, fix.lon, nf.lat, nf.lon) > FAIR.jump_mps * dt + 50 then
          if now >= gpsq.jump_until then add_event("GPS jumped: pins paused for 2 min", WARN) end
          gpsq.jump_until = now + FAIR.jump_hold_ms
        end
      end
      fix, gpsq.ms = nf, now
    end
    if pin and fix then
      local was = arrived
      local near = dist(fix.lat, fix.lon, pin.lat, pin.lon) <= ARRIVE_M and now >= gpsq.jump_until
      if near then gpsq.near_since = gpsq.near_since or now else gpsq.near_since = nil end
      arrived = near and now - gpsq.near_since >= FAIR.dwell_ms
      if near and not arrived then
        news, news_until = { text = "At the pin: hold still " .. ((FAIR.dwell_ms - (now - gpsq.near_since)) // 1000 + 1) .. " s", c = GOLD }, now + 1200
      end
      if arrived and not was then
        toast("At the pin! Press P to capture & send " .. pin.zone)
        if sys.beep then sys.beep() end
        arrived_ms = now
      end
    end
    if sync.offer_from and not offer_open() then clear_offer() end   -- nobody shared in 15 min: drop it
    if frame % 240 == 0 and team and chan and not sync.more then     -- once a minute: 30 min since we
      local e = sys.epoch()                                          -- last asked? suggest it (never sent
      if e and e - num("syncq", 0) > 1800 then                       -- without a tap)
        sync.more = true
        add_event((TOUCH and "Menu > Get missed zones" or "Press U to get missed zones"), C.sub)
      end
    end
    pump_outbox(now)
    save_zones(false)
    publish(false)
  end
  if view == "map" and mapv then
    -- move your dot only when you've moved a few pixels
    local p = fix or home
    if p then
      local x, y = mapv:to_screen(p.lat, p.lon)
      if x and (not drawn_x or abs(x - drawn_x) > 3 or abs(y - drawn_y) > 3) then map_dirty = true end
      if x and (x < 0 or x > W or y < 0 or y > MAP_H) then centre_map() end
      if map_dirty then rebuild_map(); drawn_x, drawn_y = x, y end
    end
    -- the map draws what's cached on the SD card; say so if this area has nothing
    if now > gpsq.tiles_ms then gpsq.no_tiles = mapv:tiles() == 0; gpsq.tiles_ms = now + 3000 end
    local st, sc = status_line(now)
    if gpsq.no_tiles and not (news and now < news_until) and (now // 3000) % 2 == 0 then
      st, sc = "No map tiles here: open the Map tab on Wi-Fi", WARN
    end
    header(st, sc)
    footer()
  elseif view == "menu" and frame % 8 == 0 then
    draw_menu_panel()
  elseif view == "nomap" then
    cv:fill(0x0D121B)
    hud_top = cv
    header(status_line(now))
    cv:text(12, 60, "This firmware has no map view for apps.", C.sub, 12)
    cv:text(12, 80, "You can still play: pins, captures and news", C.sub, 12)
    cv:text(12, 96, "work, but you won't see the zones.", C.sub, 12)
    hud_bot = cv
  end
end

local function handle_input(ev)
  if view == "team" or view == "chan" then return end
  if not TOUCH and (view == "map" or view == "nomap") then  -- d-pad: OK menu, Up/Down zoom
    local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
    -- OK arrives as down, up and "enter". Open the menu on the next tick: opened now, the rest of
    -- the press would reach the firmware's cursor and pick the menu's first row (Capture & send)
    if ev.type == "up" or d == "enter" then gpsq.menu_next = true; return end
    if d == "up" and mapv then zoom = clamp(zoom + 1, ZOOM_MIN, ZOOM_MAX); centre_map(); return end
    if d == "down" and mapv then zoom = clamp(zoom - 1, ZOOM_MIN, ZOOM_MAX); centre_map(); return end
  end
  if view == "help" then                                      -- swipe or trackball left/right, or , and .
    local d = ev.dir or ev.key or ""
    if d == "left" or d == "," then help_turn(-1)
    elseif d == "right" or d == "." or d == "enter" then help_turn(1)
    elseif d == "l" or d == "q" or d == "backspace" then open_menu() end
    return
  end
  if ev.type ~= "key" then return end
  local k = ev.key or ""
  if #k == 1 then k = k:lower() end
  if view == "menu" then
    if k == "l" or k == "q" or k == "backspace" then
      if menu_page ~= "main" then open_menu() else close_menu() end
    end
    return
  end
  if k == "l" then open_menu()
  elseif k == "p" then push()
  elseif k == "n" then new_pin(pin_mode)
  elseif k == "u" then catch_up()
  elseif k == "s" then share_now()
  elseif k == "c" then centre_map()
  elseif (k == "+" or k == "=") and mapv then zoom = clamp(zoom + 1, ZOOM_MIN, ZOOM_MAX); centre_map()
  elseif k == "-" and mapv then zoom = clamp(zoom - 1, ZOOM_MIN, ZOOM_MAX); centre_map() end
end
app.on_input = handle_input

-- With no touch screen the firmware walks the cursor over lists and buttons only while the app
-- has no on_input: hand the keys back on the team, channel, menu and help screens.
sync_input = function()
  if TOUCH then return end
  local want = (view == "map" or view == "nomap") and handle_input or nil
  if app.on_input ~= want then app.on_input = want end
end

function app.on_close()
  if team then save_store() end
  save_zones(true)
  close_map()
end

return app
