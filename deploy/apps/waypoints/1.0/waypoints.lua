-- Waypoints (Lua): mark places on the map and share them over a channel.
--
-- Hold the map to drop a waypoint where your finger is, or press Here for your
-- own position. Pick one in the list to centre the map on it and see how far it
-- is and in which direction. Share sends the chosen one to everyone on the
-- channel shown who runs Waypoints too: it arrives in their list, marked with
-- who sent it. Nothing shows in the chat; the waypoint travels as a small
-- datagram (wada.mesh.send_data), about 40 bytes.
--
-- THIS APP TRANSMITS, and only when Share is pressed. It needs the "Post to
-- channels as me" permission for sharing and "Read channel messages" to receive.
-- Waypoints are kept in the app's own file, up to 60.
local ui, sys, mesh, geo, timer, json = wada.ui, wada.sys, wada.mesh, wada.geo, wada.timer, wada.json
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local app = {}

local MAX = 60
local FILE = "wp.json"
local W, H, LH, G = 0, 0, 14, 4
local MX, MY, MW, MH = 0, 0, 0, 0
local map, list, info, chan_btn
local wps = {}            -- { name, lat, lon, from, at }
local sel = 0
local chans, ch_i = {}, 1
local me_name = ""
local closed = false

local function here()
  local fix = sys.gps and sys.gps()
  if fix and (fix.lat ~= 0 or fix.lon ~= 0) then return fix.lat, fix.lon end
  local me = mesh.self()
  if me.lat ~= 0 or me.lon ~= 0 then return me.lat, me.lon end
  return nil
end

local function save()
  if wada.fs and json then pcall(wada.fs.write, FILE, json.encode(wps)) end
end

local function load()
  if not (wada.fs and json) then return end
  local ok, data = pcall(wada.fs.read, FILE)
  if ok and data then
    local okj, t = pcall(json.decode, data)
    if okj and type(t) == "table" then wps = t end
  end
end

local function dist_text(m)
  if m < 1000 then return string.format("%.0f m", m) end
  return string.format("%.1f km", m / 1000)
end

local function say(s, c) if info then info:set(s); info:color(c or C.sub) end end

local function draw()
  if not map or closed then return end
  map:clear()
  local lat, lon = here()
  for i, w in ipairs(wps) do
    map:marker(w.lat, w.lon, i == sel and C.good or (w.from and WARN or C.accent), i == sel and 12 or 9, i)
    if map.label then map:label(w.lat, w.lon, w.name, C.text) end
  end
  if lat then map:marker(lat, lon, 0xE8A33D, 10) end
end

local function rebuild()
  list:clear()
  local lat, lon = here()
  for i, w in ipairs(wps) do
    local d = lat and geo.distance(lat, lon, w.lat, w.lon) or nil
    local row = w.name
    if d then row = row .. "  " .. dist_text(d) .. " " .. geo.cardinal(geo.bearing(lat, lon, w.lat, w.lon)) end
    if w.from then row = row .. "  (" .. w.from .. ")" end
    list:add(row, function() app.pick(i) end)
  end
  if #wps == 0 then list:add(tr("No waypoints yet. Hold the map, or press Here.")) end
  draw()
end

function app.pick(i)
  sel = i
  local w = wps[i]
  if not w then return end
  if list.select then list:select(i) end
  if map then map:center(w.lat, w.lon) end
  local lat, lon = here()
  if lat then
    local b = geo.bearing(lat, lon, w.lat, w.lon)
    say(string.format("%s  %s  %.0f° %s", w.name, dist_text(geo.distance(lat, lon, w.lat, w.lon)), b, geo.cardinal(b)), C.text)
  else
    say(w.name, C.text)
  end
  draw()
end

local function add(lat, lon, name, from)
  if #wps >= MAX then table.remove(wps, 1) end
  wps[#wps + 1] = { name = name, lat = lat, lon = lon, from = from, at = sys.epoch() or 0 }
  save()
  rebuild()
  app.pick(#wps)
end

local function ask_name(lat, lon)
  ui.input(tr("Waypoint name"), "", function(s)
    if s == nil or closed then return end
    s = s:gsub("|", "/")
    if s == "" then s = string.format("WP %d", #wps + 1) end
    add(lat, lon, s:sub(1, 24), nil)
  end, 24)
end

local function chan_label()
  if #chans == 0 then return tr("No channel") end
  return "#" .. (chans[ch_i] or ""):gsub("^#", "")
end

local function share()
  local w = wps[sel]
  if not w then say(tr("Pick a waypoint first."), WARN) return end
  if #chans == 0 then say(tr("No channel to share on."), C.bad) return end
  if not mesh.send_data then say(tr("This firmware is too old to share waypoints."), C.bad) return end
  local msg = string.format("W1|%d|%d|%s|%s", math.floor(w.lat * 1e6 + 0.5), math.floor(w.lon * 1e6 + 0.5),
                            w.name, me_name:gsub("|", "/"):sub(1, 20))
  local ok, err, wait = mesh.send_data(chans[ch_i], msg)
  if ok then say(string.format(tr("Shared on %s"), chan_label()), C.good)
  elseif err == "rate limited" then say(string.format(tr("Wait %d s before sharing again."), wait or 15), WARN)
  else say(tostring(err), C.bad) end
end

function app.on_channel_data(d)
  if closed or type(d.data) ~= "string" then return end
  local la, lo, name, from = d.data:match("^W1|(%-?%d+)|(%-?%d+)|([^|]*)|([^|]*)$")
  if not la then return end
  la, lo = tonumber(la) / 1e6, tonumber(lo) / 1e6
  if not la or la < -90 or la > 90 or lo < -180 or lo > 180 then return end
  for _, w in ipairs(wps) do   -- the same point again: no duplicate
    if math.abs(w.lat - la) < 1e-6 and math.abs(w.lon - lo) < 1e-6 and w.name == name then return end
  end
  add(la, lo, name ~= "" and name or tr("Waypoint"), from ~= "" and from or "?")
  if sys.notify then pcall(sys.notify, { title = tr("Waypoint"), text = (from ~= "" and from .. ": " or "") .. name }) end
end

function app.on_tap(ev)
  if not map or not ev then return end
  local x, y = ev.x - MX, ev.y - MY
  if x < 0 or y < 0 or x > MW or y > MH then return end
  if ev.type == "long" then
    local lat, lon = map:to_latlon(x, y)
    ask_name(lat, lon)
  elseif map.hit then
    local id = map:hit(x, y)
    if id then app.pick(id) end
  end
end

function app.on_open(w, h)
  W, H = w, h
  LH = ui.text_h(12)
  me_name = (mesh.self().name or "")
  chans = mesh.channels and mesh.channels() or {}
  load()
  if not (sys.caps().map and wada.map) then
    ui.label(tr("This board has no map support."), 4, 4, 12, C.bad):width(w - 8)
    return
  end
  local bh = LH + 14
  local bw = (w - 8 - G * 3) // 4
  ui.button(tr("Here"), 4, 4, bw, bh, function()
    local lat, lon = here()
    if not lat then say(tr("No position yet."), WARN) return end
    ask_name(lat, lon)
  end)
  ui.button(tr("Share"), 4 + (bw + G), 4, bw, bh, share)
  chan_btn = ui.button(chan_label(), 4 + 2 * (bw + G), 4, bw, bh, function()
    if #chans > 0 then ch_i = ch_i % #chans + 1; chan_btn:set(chan_label()) end
  end)
  ui.button(tr("Delete"), 4 + 3 * (bw + G), 4, bw, bh, function()
    if not wps[sel] then return end
    table.remove(wps, sel)
    sel = 0
    save()
    rebuild()
    say(tr("Deleted."))
  end)
  local y = 4 + bh + G
  MH = math.floor((h - y) * (h < 300 and 0.5 or 0.55))
  MX, MY, MW = 4, y, w - 8
  map = wada.map.view(MX, MY, MW, MH)
  local lat, lon = here()
  if #wps > 0 then map:center(wps[#wps].lat, wps[#wps].lon, 13)
  elseif lat then map:center(lat, lon, 13) end
  y = y + MH + G
  info = ui.label(tr("Hold the map to drop a waypoint."), 4, y, 12, C.sub); info:width(w - 8)
  y = y + LH + G
  list = ui.list(4, y, w - 8, h - y - 4)
  rebuild()
  timer.after(1500, function() if map and not closed then map:redraw() end end)
end

function app.on_close()
  closed = true
  if map then map:close() end
end

return app
