-- GPS Tracker 1.0: a local GPS logger. Contributed by ViVSoft.
-- The firmware sandbox does not provide require/dofile, so all app logic is in this file.
local ui, sys, store, timer, fs = wada.ui, wada.sys, wada.store, wada.timer, wada.fs
local C = ui.colors
local WARN = C.warn or C.sub
local app = {}
local render
local refresh_dashboard
local caps = sys.caps and sys.caps() or {}
-- Button:set is safe on beta_95+; older firmware can still use the fixed labels.
local can_relabel = caps.panel == true
local MAX_POINTS, FILE_NAME = 500, "track.csv"
local interval_s = 5
local intervals = { 2, 5, 10, 15, 20, 30, 45, 60 }
local recording, last_sample_ms = false, nil
local points, fix, map_view = {}, nil, nil

-- Keep the display and app ticks awake only while collecting in the open app.
-- This is not background execution; the host clears the request when the app closes.
local function set_recording(on)
  recording = not not on
  if type(sys.keep_awake) == "function" then sys.keep_awake(recording) end
end
local map_open = false
local W, H = 0, 0
local status_label, lat_label, lon_label, motion_label, track_label, map_status_label
local speed_value_label, speed_unit_label
local start_button, interval_button
local draw_map
local MAP_ZOOM_MIN, MAP_ZOOM_MAX = 1, 19

local function finite(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function encode_point(p)
  return string.format("%d,%d,%d,%d,%d\n", p.la, p.lo, p.t or 0,
    p.alt and math.floor(p.alt * 10 + 0.5) or 0,
    p.spd and math.floor(p.spd * 10 + 0.5) or 0)
end

-- The track on storage: one line a point, appended. The file may hold more points than
-- are kept (read_cache takes the last ones) and is written out afresh once it holds twice
-- as many. New points wait up to FLUSH_MS, so a 2-second track does not write every time:
-- without a card this is the internal flash the mesh uses too.
local FLUSH_MS = 30000
local READ_MAX = 32000
local pending = {}          -- lines not written yet
local file_rows = 0         -- lines in the file
local last_flush_ms = 0

local function read_cache()
  points, file_rows = {}, 0
  local _, total = fs.read(FILE_NAME, 0, 1)
  if not total or total == 0 then return end
  local from = math.max(0, total - READ_MAX)
  local body = fs.read(FILE_NAME, from)
  if type(body) ~= "string" then return end
  if from > 0 then body = body:match("\n(.*)$") or "" end      -- it starts inside a line
  for line in body:gmatch("([^\n]+)") do
    file_rows = file_rows + 1
    local la, lo, epoch, alt10, spd10 = line:match("^(-?%d+),(-?%d+),(%d+),(-?%d+),(-?%d+)$")
    la, lo, epoch, alt10, spd10 = tonumber(la), tonumber(lo), tonumber(epoch), tonumber(alt10), tonumber(spd10)
    if la and lo and epoch and alt10 and spd10 and la >= -90000000 and la <= 90000000 and lo >= -180000000 and lo <= 180000000 then
      local p = { la = la, lo = lo }
      if epoch > 0 then p.t = epoch end
      if alt10 ~= 0 then p.alt = alt10 / 10 end
      if spd10 ~= 0 then p.spd = spd10 / 10 end
      points[#points + 1] = p
    end
  end
  local extra = #points - MAX_POINTS
  if extra > 0 then points = table.move(points, extra + 1, #points, 1, {}) end
end

-- Write what is waiting. False with a reason when that failed; the points stay waiting.
local function flush_track()
  if #pending == 0 then return true end
  local ok, err
  if file_rows + #pending > 2 * MAX_POINTS then
    local rows = {}
    for i, p in ipairs(points) do rows[i] = encode_point(p) end
    ok, err = fs.write(FILE_NAME, table.concat(rows))
    if ok then file_rows = #rows end
  else
    ok, err = fs.append(FILE_NAME, table.concat(pending))
    if ok then file_rows = file_rows + #pending end
  end
  if not ok then return false, err or "storage write failed" end
  pending = {}
  last_flush_ms = sys.millis()
  return true
end

local function get_fix()
  if not sys.gps then return nil end
  local ok, result = pcall(sys.gps)
  if ok and type(result) == "table" then return result end
  return nil
end

local function add_fix()
  if not recording then return false end
  local now = sys.millis()
  if last_sample_ms and now - last_sample_ms < interval_s * 1000 then return false end
  last_sample_ms = now
  fix = get_fix()
  if not fix or not finite(fix.lat_e6) or not finite(fix.lon_e6) then return false end
  local p = { la = math.floor(fix.lat_e6), lo = math.floor(fix.lon_e6) }
  -- Store UTC time as bounded seconds-of-day from the receiver's NMEA UTC field.
  -- Full Unix epoch seconds exceed signed 32-bit integer precision on this firmware.
  if type(fix.time) == "string" then
    local hh, mm, ss = fix.time:match("^(%d%d):?(%d%d):?(%d%d)")
    if hh then p.t = tonumber(hh) * 3600 + tonumber(mm) * 60 + tonumber(ss) end
  elseif finite(fix.time) and fix.time >= 0 and fix.time < 86400 then
    p.t = math.floor(fix.time)
  end
  local altitude = fix.alt or fix.alt_m
  if finite(altitude) then p.alt = math.floor(altitude * 10 + 0.5) / 10 end
  if finite(fix.speed_kmh) then p.spd = math.floor(fix.speed_kmh * 10 + 0.5) / 10 end
  points[#points + 1] = p
  if #points > MAX_POINTS then table.remove(points, 1) end
  pending[#pending + 1] = encode_point(p)
  if now - last_flush_ms >= FLUSH_MS then
    local ok, err = flush_track()
    if not ok and err ~= "too fast" then sys.toast("Save failed: " .. tostring(err)) end
  end
  return true
end

local GPX_FILE = "gps-track.gpx"
local GPX_MAX_BYTES = 32768

local function build_gpx(include_altitude)
  local rows = {
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<gpx version="1.1" creator="WadaMesh GPS Tracker" xmlns="http://www.topografix.com/GPX/1/1"><trk><name>GPS Track</name><trkseg>'
  }
  local function coord(e6)
    local value = math.abs(e6)
    local sign = e6 < 0 and "-" or ""
    return string.format("%s%d.%06d", sign, math.floor(value / 1000000), value % 1000000)
  end
  for _, p in ipairs(points) do
    local row = string.format('<trkpt lat="%s" lon="%s">', coord(p.la), coord(p.lo))
    if include_altitude and finite(p.alt) then
      row = row .. string.format('<ele>%.1f</ele>', p.alt)
    end
    rows[#rows + 1] = row .. '</trkpt>'
  end
  rows[#rows + 1] = '</trkseg></trk></gpx>'
  return table.concat(rows, "\n") .. "\n"
end

local function export_gpx()
  if #points == 0 then
    sys.toast("No track points to export")
    return
  end

  local content = build_gpx(true)
  local altitude_omitted = false
  if #content > GPX_MAX_BYTES then
    content = build_gpx(false)
    altitude_omitted = true
  end
  if #content > GPX_MAX_BYTES then
    sys.toast("Track is too large to export")
    return
  end

  local ok, err = fs.write(GPX_FILE, content)
  if not ok then
    sys.toast("GPX save failed: " .. tostring(err or "app storage unavailable"))
    return
  end
  local note = altitude_omitted and " (without altitude, to fit)" or ""
  if not caps.export then
    sys.toast("GPX saved in tracker app data" .. note)
    return
  end
  -- On to the transfer folder, a second later: the firmware takes one write a second.
  sys.toast("Saving the GPX..." .. note)
  last_flush_ms = sys.millis()          -- no track write in between
  timer.after(1200, function()
    local name, why = fs.export(GPX_FILE)
    if name then sys.toast("Saved as /transfer/" .. name, 4000)
    else sys.toast("GPX is in the app's data only: " .. tostring(why), 3000) end
  end)
end

local function fmt_coord(e6, positive, negative)
  if not finite(e6) then return "--" end
  local hemi = e6 < 0 and negative or positive
  local n = math.abs(e6) / 1000000
  return string.format("%.6f° %s", n, hemi)
end

local function map_position()
  if fix then
    local lat = finite(fix.lat) and fix.lat or (finite(fix.lat_e6) and fix.lat_e6 / 1000000)
    local lon = finite(fix.lon) and fix.lon or (finite(fix.lon_e6) and fix.lon_e6 / 1000000)
    if finite(lat) and finite(lon) and lat >= -90 and lat <= 90 and lon >= -180 and lon <= 180 then
      return lat, lon
    end
  end
  local last = points[#points]
  if last then return last.la / 1000000, last.lo / 1000000 end
  return nil, nil
end

local function get_map_zoom()
  if not map_view then return nil end
  local ok, zoom = pcall(function() return map_view:zoom() end)
  if not ok or not finite(zoom) then return nil end
  return math.max(MAP_ZOOM_MIN, math.min(MAP_ZOOM_MAX, math.floor(zoom)))
end

local function set_map_zoom(delta)
  if not map_view then return end
  local current = get_map_zoom()
  if not current then
    sys.toast("Map zoom is unavailable")
    return
  end
  local target = math.max(MAP_ZOOM_MIN, math.min(MAP_ZOOM_MAX, current + delta))
  if target == current then
    sys.toast(target == MAP_ZOOM_MAX and "Maximum zoom" or "Minimum zoom")
    return
  end
  local ok = pcall(function() map_view:zoom(target) end)
  if not ok then
    sys.toast("Could not change map zoom")
    return
  end
  draw_map()
end

draw_map = function()
  if not map_view then return end
  local lat, lon = map_position()
  local zoom = get_map_zoom()
  -- The map SDK redraws its tile canvas when centered. Center first, then clear
  -- and paint overlays so route lines and markers are in the final frame.
  if lat and lon then map_view:center(lat, lon, zoom or -1) end
  map_view:clear()
  local tile_count = map_view:tiles() or 0
  local previous
  for _, p in ipairs(points) do
    local point_lat, point_lon = p.la / 1000000, p.lo / 1000000
    if previous then map_view:line(previous[1], previous[2], point_lat, point_lon, C.accent, 2) end
    previous = { point_lat, point_lon }
  end
  if lat and lon then map_view:marker(lat, lon, C.good, 8) end
  if map_status_label then
    local zoom_text = zoom and string.format("Z%d • ", zoom) or ""
    local status
    if not lat then
      status = zoom_text .. "WAITING FOR GPS / TRACK"
    elseif #points == 0 then
      status = zoom_text .. "NO TRACK POINTS YET"
    elseif tile_count == 0 then
      status = string.format("%sTRACK: %d • NO TILES CACHED", zoom_text, #points)
    else
      status = string.format("%sTRACK: %d POINTS", zoom_text, #points)
    end
    map_status_label:set(status)
  end
  map_view:redraw()
end

local function leave_map()
  map_open = false
  if map_view then map_view:close(); map_view = nil end
  if render then render() end
end

local function enter_map()
  if not wada.map or not wada.map.view then
    sys.toast("Map is not available on this firmware")
    return
  end
  local map_top = 22
  local map_h = math.max(60, math.min(190, H - 60))
  -- Keep a clear right-hand strip for focusable zoom buttons. The native map
  -- view is clickable across its full rectangle, so buttons placed on top of it
  -- lose to that large focus target during the M9's spatial D-pad navigation.
  local zoom_strip_w = 40
  local map_w = math.max(80, W - zoom_strip_w - 8)
  -- Remove dashboard widgets before creating the map. Clearing after view()
  -- can detach the map's native drawing surface on touchless M9 firmware.
  ui.clear()
  map_status_label = ui.label("LOADING TRACK", 8, 3, 12, C.sub)
  local ok, view = pcall(wada.map.view, 0, map_top, map_w, map_h)
  if not ok or not view then
    map_status_label = nil
    sys.toast("Could not open map view")
    render()
    return
  end
  map_view, map_open = view, true
  -- Place zoom controls outside the map's clickable rectangle so the map
  -- cannot intercept spatial focus movement between the two controls.
  local zoom_x = math.max(8, W - 40)
  ui.button("+", zoom_x, map_top + 6, 32, 28, function() set_map_zoom(1) end)
  ui.button("-", zoom_x, map_top + 38, 32, 28, function() set_map_zoom(-1) end)
  -- Stack the initials in natural order so GPS reads top-to-bottom.
  local vertical_title = "GPS"
  for i = 1, #vertical_title do
    ui.label(vertical_title:sub(i, i), zoom_x + 10, map_top + 96 + (i - 1) * 16, 12, C.sub)
  end
  ui.button("BACK TO TRACKER", 8, math.max(map_top + map_h + 4, H - 34), math.max(96, W - 16), 30, leave_map)
  draw_map()
end

local function button(text, x, y, w, fn)
  ui.button(text, x, y, w, 26, fn)
end

refresh_dashboard = function()
  if map_open then
    draw_map()
    return
  end
  local gps = fix
  if status_label then
    status_label:set(gps and ("FIX  •  " .. tostring(gps.sats or 0) .. " SATS") or "WAITING FOR GPS FIX")
    status_label:color(gps and C.good or WARN)
    lat_label:set("LAT " .. (gps and fmt_coord(gps.lat_e6 or (gps.lat and gps.lat * 1000000), "N", "S") or "--"))
    lon_label:set("LON " .. (gps and fmt_coord(gps.lon_e6 or (gps.lon and gps.lon * 1000000), "E", "W") or "--"))
    local altitude = gps and (gps.alt or gps.alt_m)
    local alt = finite(altitude) and string.format("%.1f m", altitude) or "--"
    motion_label:set("ALT " .. alt)
    if speed_value_label then
      speed_value_label:set(gps and finite(gps.speed_kmh) and string.format("%.1f", gps.speed_kmh) or "--")
      speed_unit_label:set("km/h")
    end
    track_label:set(string.format("%s • %d/%d POINTS • %ds", recording and "REC" or "PAUSED", #points, MAX_POINTS, interval_s))
    track_label:color(recording and C.good or C.sub)
  end
end

render = function()
  if map_open then
    draw_map()
    return
  end
  -- Build controls only on open / return from map. Per-second GPS updates only
  -- mutate label values below, so LVGL focus stays on the selected control.
  ui.clear()
  ui.label("GPS TRACKER", 8, 5, 18, C.text, true)
  status_label = ui.label("", 8, 27, 13, WARN)
  lat_label = ui.label("", 8, 49, 13, C.text)
  lon_label = ui.label("", 8, 69, 13, C.text)
  motion_label = ui.label("", 8, 91, 12, C.sub)
  track_label = ui.label("", 8, 111, 12, C.sub)
  local speed_x = math.floor(W * 0.66)
  ui.label("SPEED", speed_x, 27, 12, C.sub)
  speed_value_label = ui.label("--", speed_x, 43, 28, C.accent, true)
  speed_unit_label = ui.label("km/h", speed_x, 76, 12, C.sub)

  local gap = 6
  local bw = math.max(44, math.floor((W - 16 - gap) / 2))
  start_button = ui.button(recording and "STOP" or "START", 8, 130, bw, 26, function()
    set_recording(not recording)
    last_sample_ms = nil
    if not recording then flush_track() end
    if can_relabel and start_button then start_button:set(recording and "STOP" or "START") end
    if recording then sys.toast("Track recording started") else sys.toast("Track recording stopped") end
    refresh_dashboard()
  end)
  interval_button = ui.button(string.format("%ds", interval_s), 8 + bw + gap, 130, bw, 26, function()
    local next_interval = intervals[1]
    for i, value in ipairs(intervals) do
      if value == interval_s then next_interval = intervals[i % #intervals + 1]; break end
    end
    interval_s = next_interval
    store.set("interval", interval_s)
    if can_relabel and interval_button then interval_button:set(string.format("%ds", interval_s)) end
    sys.toast("Interval " .. interval_s .. " seconds")
    refresh_dashboard()
  end)
  button("EXPORT GPX", 8, 160, W - 16, export_gpx)
  button("MAP", 8, 190, bw, enter_map)
  button("CLEAR", 8 + bw + gap, 190, bw, function()
    set_recording(false)
    local ok, err = fs.write(FILE_NAME, "")
    if not ok then sys.toast("Clear failed: " .. tostring(err)); return end
    points, pending, file_rows = {}, {}, 0
    if map_view then map_view:clear(); map_view:redraw() end
    sys.toast("Track cache cleared")
    refresh_dashboard()
  end)
  refresh_dashboard()
end

function app.on_open(w, h)
  set_recording(false)
  W, H = w, h
  read_cache()
  local saved = tonumber(store.get("interval", 5)) or 5
  interval_s = 5
  for _, supported in ipairs(intervals) do
    if saved == supported then interval_s = supported; break end
  end
  -- The standard fix API is available without the optional raw-NMEA/I2C permission.
  render()
  timer.every(1000)
end

function app.on_tick(dt)
  fix = get_fix()
  if recording then add_fix() end
  refresh_dashboard()
end

function app.on_close()
  set_recording(false)
  flush_track()
  if map_view then map_view:close(); map_view = nil end
end

return app
