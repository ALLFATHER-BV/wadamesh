-- Weather for Wadamesh. Open-Meteo forecast for GPS (or custom) coordinates.
-- Screens: Home (drawn icon), Today (hourly), Tomorrow, Week.
-- Weather data by Open-Meteo.com (CC BY 4.0). Coordinates are sent rounded to 2 decimals (~1 km).
-- On boards without HTTPS the request goes over plain http:// (unencrypted).
local app = {}
local colors = wada.ui.colors
local clear = wada.ui.clear or function() end

local W, H = 320, 240
local TOP = 78                       -- where the content area starts
local tab, unit = 1, "F"            -- 1 Home, 2 Today, 3 Tomorrow, 4 Week
local wx, busy, waiting, pending = nil, false, false, false
local lastattempt, busy_since, reqid, failcount = 0, 0, 0, 0
local lastbody = nil
local lst, status = nil, nil
local status_text = ""
local here = ""

local SUN, MOON, CLOUD, STORMC = 0xF5B301, 0x9FB4D8, 0x9AA5B1, 0x6B7785
local RAIN, BOLT, SNOW = 0x3D8BFD, 0xFFC107, 0x8EC9F0

local DOW = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}

---------------------------------------------------------------- helpers
local function day_name(date)
  local y, m, d = date:match("(%d+)-(%d+)-(%d+)")
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  local t = {0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4}
  local yy = y
  if m < 3 then yy = yy - 1 end
  local w = (yy + yy // 4 - yy // 100 + yy // 400 + t[m] + d) % 7
  return DOW[w + 1], d
end

local function desc(c)
  c = c or 0
  if c == 0 then return "Clear"
  elseif c == 1 then return "Mostly clear"
  elseif c == 2 then return "Partly cloudy"
  elseif c == 3 then return "Overcast"
  elseif c <= 48 then return "Fog"
  elseif c <= 57 then return "Drizzle"
  elseif c <= 67 then return "Rain"
  elseif c <= 77 then return "Snow"
  elseif c <= 82 then return "Showers"
  elseif c <= 86 then return "Snow showers"
  else return "Thunderstorm" end
end

local function kind_of(c, day)
  c = c or 0
  if c <= 1 then return day and "sun" or "moon"
  elseif c == 2 then return day and "pcday" or "pcnight"
  elseif c == 3 then return "cloud"
  elseif c <= 48 then return "fog"
  elseif c <= 67 then return "rain"
  elseif c <= 77 then return "snow"
  elseif c <= 82 then return "rain"
  elseif c <= 86 then return "snow"
  else return "storm" end
end

local function temp(c)
  if c == nil then return "--" end
  if unit == "F" then c = c * 9 / 5 + 32 end
  return string.format("%d%s", math.floor(c + 0.5), unit)
end

local function set_status(s)
  status_text = s
  if status then status:set(s) end
end

---------------------------------------------------------------- icons
local function R(v) return math.floor(v + 0.5) end
local function circ(cv, x, y, r, c) cv:circle(R(x), R(y), math.max(1, R(r)), c) end
local function ln(cv, x1, y1, x2, y2, c, wd)
  cv:line(R(x1), R(y1), R(x2), R(y2), c, math.max(1, R(wd or 2)))
end

local function cloud(cv, cx, cy, u, c)
  circ(cv, cx - 2.5 * u, cy + 0.6 * u, 1.8 * u, c)
  circ(cv, cx + 0.2 * u, cy - 1.0 * u, 2.6 * u, c)
  circ(cv, cx + 2.8 * u, cy + 0.5 * u, 1.9 * u, c)
  cv:rect(R(cx - 2.5 * u), R(cy + 0.6 * u), R(5.3 * u), R(1.8 * u), c, true)
end

local RAYS = {{1, 0}, {0.707, 0.707}, {0, 1}, {-0.707, 0.707},
              {-1, 0}, {-0.707, -0.707}, {0, -1}, {0.707, -0.707}}

local function sun(cv, cx, cy, u)
  circ(cv, cx, cy, 2.6 * u, SUN)
  for _, d in ipairs(RAYS) do
    ln(cv, cx + d[1] * 3.6 * u, cy + d[2] * 3.6 * u,
           cx + d[1] * 4.8 * u, cy + d[2] * 4.8 * u, SUN, 0.5 * u)
  end
end

local function moon(cv, cx, cy, u)
  circ(cv, cx, cy, 3.2 * u, MOON)
  circ(cv, cx + 1.7 * u, cy - 1.1 * u, 2.9 * u, colors.bg)   -- bite out of it
  circ(cv, cx + 3.2 * u, cy - 2.8 * u, 0.4 * u, MOON)        -- stars
  circ(cv, cx + 2.8 * u, cy + 2.0 * u, 0.3 * u, MOON)
end

local function draw_icon(cv, kind, x, y, sz)
  local u = sz / 10
  local cx, cy = x + 5 * u, y + 5 * u
  if kind == "sun" then
    sun(cv, cx, cy, u)
  elseif kind == "moon" then
    moon(cv, cx, cy, u)
  elseif kind == "pcday" then
    sun(cv, cx - 1.6 * u, cy - 1.6 * u, u * 0.7)
    cloud(cv, cx + 0.6 * u, cy + 1.4 * u, u * 0.95, CLOUD)
  elseif kind == "pcnight" then
    moon(cv, cx - 1.2 * u, cy - 1.4 * u, u * 0.75)
    cloud(cv, cx + 0.6 * u, cy + 1.4 * u, u * 0.95, CLOUD)
  elseif kind == "cloud" then
    cloud(cv, cx, cy, u * 1.05, CLOUD)
  elseif kind == "rain" then
    cloud(cv, cx, cy - 1.8 * u, u * 0.95, CLOUD)
    for i = -2, 1 do
      local x0 = cx + (i + 0.5) * 2.2 * u
      ln(cv, x0 + 0.5 * u, cy + 1.2 * u, x0 - 0.5 * u, cy + 3.2 * u, RAIN, 0.4 * u)
    end
  elseif kind == "storm" then
    cloud(cv, cx, cy - 1.8 * u, u * 0.95, STORMC)
    local w = 0.5 * u
    ln(cv, cx + 0.9 * u, cy + 0.4 * u, cx - 0.9 * u, cy + 2.6 * u, BOLT, w)
    ln(cv, cx - 0.9 * u, cy + 2.6 * u, cx + 0.3 * u, cy + 2.6 * u, BOLT, w)
    ln(cv, cx + 0.3 * u, cy + 2.6 * u, cx - 1.3 * u, cy + 4.8 * u, BOLT, w)
  elseif kind == "snow" then
    cloud(cv, cx, cy - 1.8 * u, u * 0.95, CLOUD)
    local pts = {{-3, 1.5}, {-1, 2.8}, {1, 1.5}, {3, 2.8}}
    for _, p in ipairs(pts) do circ(cv, cx + p[1] * u, cy + p[2] * u, 0.45 * u, SNOW) end
  elseif kind == "fog" then
    cloud(cv, cx, cy - 2.2 * u, u * 0.85, CLOUD)
    ln(cv, cx - 4 * u, cy + 0.8 * u, cx + 4 * u, cy + 0.8 * u, CLOUD, 0.4 * u)
    ln(cv, cx - 3 * u, cy + 2.2 * u, cx + 4.5 * u, cy + 2.2 * u, CLOUD, 0.4 * u)
    ln(cv, cx - 4.5 * u, cy + 3.6 * u, cx + 3 * u, cy + 3.6 * u, CLOUD, 0.4 * u)
  end
end

local function now_vals()
  local h, c, i = wx.hourly, wx.current, wx.si or 1
  local t = (c and c.temperature_2m) or h.temperature_2m[i]
  local code = (c and c.weather_code) or h.weather_code[i]
  local isd = c and c.is_day
  if isd == nil then isd = h.is_day and h.is_day[i] end
  if isd == nil then isd = 1 end
  return t, code, isd ~= 0
end

local function has(t, k) return type(t) == "table" and type(t[k]) == "table" end

local function valid(j)
  if type(j) ~= "table" or type(j.hourly) ~= "table" or type(j.daily) ~= "table" then return false end
  for _, k in ipairs({"time", "temperature_2m", "precipitation_probability", "weather_code"}) do
    if not has(j.hourly, k) then return false end
  end
  for _, k in ipairs({"time", "weather_code", "temperature_2m_max", "temperature_2m_min",
                      "precipitation_probability_max"}) do
    if not has(j.daily, k) then return false end
  end
  return #j.hourly.time > 0 and #j.daily.time >= 2
end

-- first hourly slot that is not already in the past
local function start_index(j)
  local ct = j.current and j.current.time
  if type(ct) ~= "string" then return 1 end
  local key = ct:sub(1, 13)
  for i = 1, #j.hourly.time do
    if j.hourly.time[i]:sub(1, 13) >= key then return i end
  end
  return 1
end

---------------------------------------------------------------- screens
local function draw_home(cw, chh)
  local cv = wada.ui.canvas(cw, chh)
  cv:pos(0, TOP)
  cv:fill(colors.bg)
  if not wx then
    cv:text(8, 8, "No forecast yet.", colors.text, 16)
    cv:text(8, 30, "Tap Reload or Location.", colors.sub, 14)
    return
  end
  local d = wx.daily
  local tnow, code, day = now_vals()
  local sz = math.max(40, math.min(chh - 8, cw * 2 // 5))
  draw_icon(cv, kind_of(code, day), 6, (chh - sz) // 2, sz)

  local x = sz + 16
  local t24, t16, t14, t12 = wada.ui.text_h(24), wada.ui.text_h(16), wada.ui.text_h(14), wada.ui.text_h(12)
  local y = math.max(0, (chh - (t24 + t16 + 2 * t14 + t12 + 10)) // 2)
  cv:text(x, y, temp(tnow), colors.text, 24)
  y = y + t24 + 2
  cv:text(x, y, desc(code), colors.text, 16)
  y = y + t16 + 4
  cv:text(x, y, string.format("High %s  Low %s", temp(d.temperature_2m_max[1]),
    temp(d.temperature_2m_min[1])), colors.text, 14)
  y = y + t14
  cv:text(x, y, string.format("Rain chance %d%%", d.precipitation_probability_max[1] or 0),
    colors.sub, 14)
  y = y + t14 + 4
  cv:text(x, y, "Data: Open-Meteo.com", colors.sub, 12)
end

local function hour_row(h, i)
  return string.format("%s  %s  %d%%  %s",
    h.time[i]:sub(12, 16), temp(h.temperature_2m[i]),
    h.precipitation_probability[i] or 0, desc(h.weather_code[i]))
end

local function fill_list()
  if not wx then lst:add("No forecast yet. Tap Reload."); return end
  local h, d = wx.hourly, wx.daily
  if tab == 2 then
    local si = wx.si or 1
    local day = h.time[si]:sub(1, 10)
    local n, dn = day_name(day)
    lst:add(string.format("Today, %s %d (hourly)", n, dn))
    for i = si, #h.time do
      if h.time[i]:sub(1, 10) ~= day then break end
      lst:add(hour_row(h, i))
    end
  elseif tab == 3 then
    local day = d.time[2]
    if not day then return end
    local n, dn = day_name(day)
    lst:add(string.format("Tomorrow, %s %d", n, dn))
    lst:add(string.format("High %s  Low %s", temp(d.temperature_2m_max[2]), temp(d.temperature_2m_min[2])))
    lst:add(string.format("%s, rain %d%%", desc(d.weather_code[2]), d.precipitation_probability_max[2] or 0))
    for i = 1, #h.time do
      if h.time[i]:sub(1, 10) == day and tonumber(h.time[i]:sub(12, 13)) % 3 == 0 then
        lst:add(hour_row(h, i))
      end
    end
  else
    lst:add("Next 7 days")
    for i = 1, #d.time do
      local n, dn = day_name(d.time[i])
      lst:add(string.format("%s %d  %s/%s  %d%%  %s", n, dn,
        temp(d.temperature_2m_max[i]), temp(d.temperature_2m_min[i]),
        d.precipitation_probability_max[i] or 0, desc(d.weather_code[i])))
    end
  end
  lst:add("Data: Open-Meteo.com (CC BY 4.0)")
end

---------------------------------------------------------------- forward decls
local build, refresh, ask_loc, toggle_unit

local function set_tab(t) tab = t; build() end

function build()
  clear()
  lst = nil
  local bw4 = (W - 8) // 4
  local names = {"Home", "Today", "Tomorrow", "Week"}
  for i = 1, 4 do
    wada.ui.button(names[i], 2 + (i - 1) * (bw4 + 1), 2, bw4, 26, function() set_tab(i) end)
  end
  local bw3 = (W - 8) // 3
  wada.ui.button("Reload", 2, 30, bw3, 26, function() refresh(true) end)
  wada.ui.button("Location", 2 + bw3 + 1, 30, bw3, 26, function() ask_loc() end)
  wada.ui.button(unit == "F" and "Show in C" or "Show in F",
    2 + 2 * (bw3 + 1), 30, bw3, 26, function() toggle_unit() end)

  status = wada.ui.label(status_text, 4, 60, 12, colors.sub)
  status:width(W - 8)

  local chh = H - TOP - 2
  if tab == 1 then
    draw_home(W, chh)
  else
    lst = wada.ui.list(0, TOP, W, chh)
    fill_list()
  end
end

---------------------------------------------------------------- widget
local function publish()
  if not (wada.widget and wada.widget.set and wx) then return end
  local h, d = wx.hourly, wx.daily
  local tnow, code = now_vals()
  local si = wx.si or 1
  local sp = {}
  for i = si, math.min(si + 23, #h.time) do
    local t = h.temperature_2m[i]
    if t then
      if unit == "F" then t = t * 9 / 5 + 32 end
      sp[#sp + 1] = math.floor(t + 0.5)
    end
  end
  pcall(wada.widget.set, {
    title = "Weather",
    value = temp(tnow),
    line = string.format("%s  H %s L %s  Rain %d%%", desc(code),
      temp(d.temperature_2m_max[1]), temp(d.temperature_2m_min[1]),
      d.precipitation_probability_max[1] or 0),
    spark = sp,
  })
end

---------------------------------------------------------------- data
-- custom coords win, then GPS fix, then the node's own stored position
local function locate()
  local la, lo = tonumber(wada.store.get("lat", "")), tonumber(wada.store.get("lon", ""))
  if la and lo then return la, lo, "custom" end
  if wada.sys.gps then
    local g = wada.sys.gps()
    if g and g.lat_e6 then return g.lat_e6 / 1e6, g.lon_e6 / 1e6, "GPS" end
  end
  local s = wada.mesh.self()
  if s and s.lat_e6 and (s.lat_e6 ~= 0 or s.lon_e6 ~= 0) then
    return s.lat_e6 / 1e6, s.lon_e6 / 1e6, "node"
  end
  return nil
end

function refresh(manual)
  local t = wada.sys.millis()
  if busy then
    if t - busy_since > 60000 then
      busy = false                              -- old request never answered: give up on it
    else
      pending = true
      return
    end
  end
  lastattempt = t
  local la, lo, src = locate()
  if not la then
    waiting = true
    set_status("Waiting for GPS. Or tap Location")
    return
  end
  waiting = false
  here = string.format("%.3f, %.3f (%s)", la, lo, src)
  busy, busy_since = true, t
  reqid = reqid + 1
  local my = reqid
  set_status("Loading " .. here)

  local path = string.format(
    "api.open-meteo.com/v1/forecast?latitude=%.2f&longitude=%.2f" ..
    "&current=temperature_2m,weather_code,is_day" ..
    "&hourly=temperature_2m,precipitation_probability,weather_code,is_day" ..
    "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max" ..
    "&forecast_hours=48&forecast_days=7&timezone=auto", la, lo)

  local function done(code, body)
    if my ~= reqid then return end              -- a newer request replaced this one
    busy = false
    if pending then pending = false; refresh(manual); return end
    if code ~= 200 or not body then
      failcount = failcount + 1
      set_status("Fetch failed. Tap Reload")
      if manual or failcount == 1 then wada.sys.toast("Fetch failed, check Wi-Fi") end
      return
    end
    local j = wada.json.decode(body)
    if not valid(j) then
      failcount = failcount + 1
      set_status("Bad data. Tap Reload")
      return
    end
    failcount = 0
    set_status(here)
    if body == lastbody and wx then return end  -- nothing new: leave the screen alone
    lastbody = body
    j.si = start_index(j)
    wx = j
    publish()
    if tab == 1 or not lst then
      build()
    else
      local sel = lst:selected()
      lst:clear()
      fill_list()
      if type(sel) == "number" and sel > 0 and sel <= lst:count() then lst:select(sel) end
    end
  end

  local caps = wada.sys.caps()
  if caps.request and caps.https then
    wada.net.request({url = "https://" .. path, max = 16000}, done)
  else
    wada.net.http_get("http://" .. path, done, 16000)
  end
end

function toggle_unit()
  unit = (unit == "F") and "C" or "F"
  wada.store.set("unit", unit)
  publish()
  build()
end

function ask_loc()
  local la, lo = tonumber(wada.store.get("lat", "")), tonumber(wada.store.get("lon", ""))
  local cur = (la and lo) and string.format("%.4f, %.4f", la, lo) or ""
  wada.ui.input("Lat, Lon (blank = use GPS)", cur, function(txt)
    if not txt then return end
    txt = txt:gsub("^%s+", ""):gsub("%s+$", "")
    if txt == "" then
      wada.store.set("lat", "")
      wada.store.set("lon", "")
    else
      local a, b = txt:match("^([+-]?%d*%.?%d+)[,%s]+([+-]?%d*%.?%d+)$")
      local nla, nlo = tonumber(a), tonumber(b)
      if not nla or not nlo or math.abs(nla) > 90 or math.abs(nlo) > 180 then
        wada.sys.toast("Use: 35.12, -85.34")
        return
      end
      wada.store.set("lat", string.format("%.4f", nla))
      wada.store.set("lon", string.format("%.4f", nlo))
    end
    wx = nil
    build()
    refresh()
  end, 40)
end

---------------------------------------------------------------- lifecycle
function app.on_open(w, h)
  W, H = w, h
  -- No touch: without on_input the firmware's own cursor walks the buttons and the list.
  if wada.sys.caps().touch == false then app.on_input = nil end
  unit = (wada.store.get("unit", "F") == "C") and "C" or "F"
  build()
  wada.timer.every(5000)
  refresh()
end

function app.on_tick()
  local t = wada.sys.millis()
  if busy then
    if t - busy_since <= 60000 then return end
    busy = false                                -- request never answered
  end
  if waiting then
    refresh()                                   -- keep looking for a GPS fix
  elseif not wx and t - lastattempt > 120000 then
    refresh()                                   -- first fetch failed: retry every 2 min
  elseif wx and t - lastattempt > 1800000 then
    refresh()                                   -- auto-update every 30 min
  end
end

function app.on_input(ev)
  if ev.type ~= "key" then return end
  local k = ev.key
  if k == "1" then set_tab(1)
  elseif k == "2" then set_tab(2)
  elseif k == "3" then set_tab(3)
  elseif k == "4" then set_tab(4)
  elseif k == "l" then ask_loc()
  elseif k == "r" then refresh(true)
  elseif k == "u" then toggle_unit() end
end

return app
