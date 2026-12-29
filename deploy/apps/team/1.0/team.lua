-- Team (Lua): a small team on one channel. Everyone who runs Team on that channel
-- shows up on the map and in the list with a status (OK, Busy, Returning, Need
-- help), where they are, and how long ago they were heard.
--
--   Status    tap to cycle your own status; it is sent to the team at once and
--             again every 10 minutes while the app is open.
--   Roll call everyone running Team answers within a few seconds (each waits a
--             random 1 to 7 s, so the answers do not collide).
--   HELP      tap twice within 3 s: an urgent alert on every member's device, sent
--             again every 2 minutes until you cancel it (tap HELP again).
--   Listen    "Keep listening" keeps Team running when you close it, so a call
--             for help or a roll call still reaches you (wada.sys.background).
--             Opening another app ends it.
--
-- Everything travels as small datagrams on the channel shown (wada.mesh.send_data,
-- 20 to 60 bytes), never as chat lines. Use a private channel for the team: anyone
-- on the channel can read the positions, and a name in a datagram is only a name.
--
-- THIS APP TRANSMITS: your status, answers to roll calls, and help calls. It needs
-- "Post to channels as me" and "Read channel messages".
local ui, sys, mesh, geo, timer, store = wada.ui, wada.sys, wada.mesh, wada.geo, wada.timer, wada.store
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local ST = { "ok", "busy", "ret", "help" }
local ST_TEXT = { ok = "OK", busy = "Busy", ret = "Returning", help = "Need help" }
local STATUS_EVERY = 600        -- s, own status while open
local HELP_EVERY = 120          -- s, a help call is repeated this often
local STALE = 3600              -- s, a member not heard this long is greyed

local W, H, LH, G = 0, 0, 14, 4
local MX, MY, MW, MH = 0, 0, 0, 0
local map, list, info, st_btn, help_btn, ch_btn, bg_btn
local members = {}              -- name -> { st, lat, lon, at, snr, hops }
local chans, ch_i = {}, 1
local me = ""
local my_st = "ok"
local helping, help_next = false, 0
local help_armed = nil          -- millis of the first HELP tap
local status_next = 0
local listen = false
local pending_rc = nil          -- a roll call we still have to answer: { id, at }

-- Seconds since start: ages and repeats only need relative time, and the wall clock
-- may not be set (sys.epoch() is 0 then).
local function now() return sys.millis() // 1000 end
local function here()
  local fix = sys.gps and sys.gps()
  if fix and (fix.lat ~= 0 or fix.lon ~= 0) then return fix.lat, fix.lon end
  local s = mesh.self()
  if s.lat ~= 0 or s.lon ~= 0 then return s.lat, s.lon end
  return nil
end
local function e6(v) return v and tostring(math.floor(v * 1e6 + 0.5)) or "" end
local function clean(s) return (tostring(s or ""):gsub("|", "/")):sub(1, 20) end
local function ago(t)
  local d = now() - (t or 0)
  if d < 60 then return string.format(tr("%ds ago"), d) end
  if d < 3600 then return string.format(tr("%d min ago"), d // 60) end
  return string.format(tr("%d h ago"), d // 3600)
end
local function chan() return chans[ch_i] end
local function say(s, c) if info and not sys.in_background() then info:set(s); info:color(c or C.sub) end end

local function send(kind, ...)
  if not chan() then say(tr("No channel: add one for the team first."), C.bad) return false end
  if not mesh.send_data then say(tr("This firmware is too old for Team."), C.bad) return false end
  local parts = { "T1", kind, ... }
  local ok, err, wait = mesh.send_data(chan(), table.concat(parts, "|"))
  if not ok then
    if err == "rate limited" then say(string.format(tr("Wait %d s, the radio is busy."), wait or 15), WARN)
    else say(tostring(err), C.bad) end
  end
  return ok
end
local function send_status()
  local lat, lon = here()
  status_next = now() + STATUS_EVERY
  return send("S", my_st, e6(lat), e6(lon), clean(me))
end
local function send_help()
  local lat, lon = here()
  help_next = now() + HELP_EVERY
  return send("H", e6(lat), e6(lon), clean(me))
end

-- ---- view -------------------------------------------------------------------
local function st_color(st, stale)
  if stale then return C.sub end
  return st == "help" and C.bad or st == "busy" and WARN or st == "ret" and C.accent or C.good
end
local function draw()
  if sys.in_background() then return end
  if map then
    map:clear()
    for name, m in pairs(members) do
      if m.lat then
        map:marker(m.lat, m.lon, st_color(m.st, now() - m.at > STALE), m.st == "help" and 13 or 9)
        if map.label then map:label(m.lat, m.lon, name, C.text) end
      end
    end
    local lat, lon = here()
    if lat then map:marker(lat, lon, 0xFFFFFF, 8) end
  end
  if list then
    list:clear()
    local names = {}
    for n in pairs(members) do names[#names + 1] = n end
    table.sort(names, function(a, b)
      local ma, mb = members[a], members[b]
      if (ma.st == "help") ~= (mb.st == "help") then return ma.st == "help" end
      return ma.at > mb.at
    end)
    local lat, lon = here()
    for _, n in ipairs(names) do
      local m = members[n]
      local row = n .. "  " .. tr(ST_TEXT[m.st] or m.st) .. "  " .. ago(m.at)
      if lat and m.lat then
        row = row .. "  " .. string.format("%.1f km %s", geo.distance(lat, lon, m.lat, m.lon) / 1000,
                                            geo.cardinal(geo.bearing(lat, lon, m.lat, m.lon)))
      end
      if m.snr then row = row .. string.format("  %.0f dB", m.snr) end
      list:add(row, function() if map and m.lat then map:center(m.lat, m.lon) end end)
    end
    if #names == 0 then list:add(tr("Nobody heard yet. Roll call asks everyone on the channel.")) end
  end
end
local function labels()
  if sys.in_background() then return end
  if st_btn then st_btn:set(tr(ST_TEXT[my_st])) end
  if help_btn then help_btn:set(helping and tr("Cancel help") or tr("HELP")) end
  if ch_btn then ch_btn:set(chan() and ("#" .. chan():gsub("^#", "")) or tr("No channel")) end
  if bg_btn then bg_btn:set(listen and tr("Listening") or tr("Keep listening")) end
end

-- ---- receive ------------------------------------------------------------------
local function heard(name, st, la, lo, d)
  if name == "" or name == clean(me) then return end
  local m = members[name] or {}
  members[name] = m
  if st then m.st = st end
  m.st = m.st or "ok"
  local lat, lon = tonumber(la or ""), tonumber(lo or "")
  if lat and lon then m.lat, m.lon = lat / 1e6, lon / 1e6 end
  m.at = now(); m.snr = d.snr; m.hops = d.hops
end

function app.on_channel_data(d)
  if type(d.data) ~= "string" or d.channel ~= chan() then return end
  local f = {}
  for part in (d.data .. "|"):gmatch("([^|]*)|") do f[#f + 1] = part end
  if f[1] ~= "T1" then return end
  local k = f[2]
  if k == "S" then heard(f[6] or "", f[3], f[4], f[5], d)
  elseif k == "A" then heard(f[7] or "", f[4], f[5], f[6], d)
  elseif k == "R" then
    heard(f[4] or "", nil, nil, nil, d)
    pending_rc = { id = f[3], at = now() + sys.random(1, 7) }
    if sys.notify then pcall(sys.notify, { title = tr("Team"), text = string.format(tr("Roll call from %s"), f[4] or "?") }) end
  elseif k == "H" then
    heard(f[5] or "", "help", f[3], f[4], d)
    if sys.notify then pcall(sys.notify, { title = tr("Team: help needed"), text = string.format(tr("%s needs help"), f[5] or "?"), urgent = true }) end
  elseif k == "C" then
    local m = members[f[3] or ""]
    if m then m.st = "ok"; m.at = now() end
  end
  draw()
end

-- ---- open / close -------------------------------------------------------------
function app.on_background() map, list, info, st_btn, help_btn, ch_btn, bg_btn = nil, nil, nil, nil, nil, nil, nil end

function app.on_open(w, h)
  W, H = w, h
  LH = ui.text_h(12)
  me = mesh.self().name or ""
  chans = mesh.channels and mesh.channels() or {}
  local saved = store.get("chan", "")
  for i, c in ipairs(chans) do if c == saved then ch_i = i end end
  my_st = store.get("st", "ok")
  listen = store.get("listen", 0) == 1
  if sys.background then sys.background(listen) end

  local bh = LH + 14
  local bw = (w - 8 - G * 3) // 4
  st_btn = ui.button("", 4, 4, bw, bh, function()
    local i = 1
    for k, s in ipairs(ST) do if s == my_st then i = k end end
    my_st = ST[i % (#ST - 1) + 1]   -- OK, Busy, Returning (help has its own button)
    store.set("st", my_st)
    if send_status() then say(string.format(tr("Status sent: %s"), tr(ST_TEXT[my_st])), C.good) end
    labels()
  end)
  ui.button(tr("Roll call"), 4 + (bw + G), 4, bw, bh, function()
    if send("R", tostring(sys.random(1000, 9999)), clean(me)) then say(tr("Roll call sent. Answers arrive within seconds."), C.good) end
  end)
  help_btn = ui.button("", 4 + 2 * (bw + G), 4, bw, bh, function()
    if helping then
      helping = false
      if my_st == "help" then my_st = "ok" end
      send("C", clean(me))
      say(tr("Help call cancelled."), C.good)
    elseif help_armed and sys.millis() - help_armed < 3000 then
      help_armed = nil
      helping = true; my_st = "help"
      if send_help() then say(tr("Help called. It repeats every 2 minutes until you cancel."), C.bad) end
    else
      help_armed = sys.millis()
      say(tr("Tap HELP again within 3 seconds to call for help."), WARN)
      if help_btn then help_btn:set(tr("Tap again")) end
      return
    end
    labels()
  end)
  ch_btn = ui.button("", 4 + 3 * (bw + G), 4, bw, bh, function()
    if #chans > 0 then ch_i = ch_i % #chans + 1; store.set("chan", chans[ch_i]); members = {}; labels(); draw() end
  end)
  local y = 4 + bh + G
  if sys.caps().map and wada.map then
    MH = math.floor((h - y) * (h < 300 and 0.42 or 0.5))
    MX, MY, MW = 4, y, w - 8
    map = wada.map.view(MX, MY, MW, MH)
    local lat, lon = here()
    if lat then map:center(lat, lon, 12) end
    y = y + MH + G
  end
  local half = (w - 8 - G) // 2
  bg_btn = ui.button("", 4, y, half, bh, function()
    listen = not listen
    store.set("listen", listen and 1 or 0)
    if sys.background then sys.background(listen) end
    say(listen and tr("Team keeps listening when you close it, until you open another app.")
                or tr("Team stops when you close it."), C.sub)
    labels()
  end)
  info = ui.label(tr("Tap your status to send it; tap HELP twice to call for help."), 4 + half + G, y + (bh - LH) // 2, 12, C.sub)
  info:width(half)
  y = y + bh + G
  list = ui.list(4, y, w - 8, h - y - 4)
  labels()
  draw()
  if status_next == 0 then send_status() end
  timer.every(1000)
end

function app.on_tick()
  local t = now()
  if pending_rc and t >= pending_rc.at then
    local lat, lon = here()
    send("A", pending_rc.id, my_st, e6(lat), e6(lon), clean(me))
    pending_rc = nil
  end
  if helping and t >= help_next then send_help() end
  if not sys.in_background() and t >= status_next then send_status() end
  if help_armed and sys.millis() - help_armed >= 3000 then help_armed = nil; labels() end
  if not sys.in_background() and t % 10 == 0 then draw() end
end

function app.on_close()
  if map then map:close() end
end

return app
