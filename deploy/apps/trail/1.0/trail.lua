-- Packet Trail (Lua): where your packets went, as a CoreScope server saw them.
--
-- A CoreScope server collects what the observers in a region hear: fixed nodes
-- that upload every packet with its path and signal. This app asks the server you
-- choose about one packet, by its MeshCore hash, and draws every observer that
-- heard it with the route the packet took to reach it. It also asks which nodes
-- hear this radio and which it hears (Who hears me).
--
-- Sent: the last messages this radio flooded, from any screen. Heard: the last
-- frames it received. Look up: type a packet hash (16 hex digits) yourself.
--
-- The server is yours to choose: there is none built in. Set it under Server, or in
-- the app's settings on the web console. It must answer over https with a
-- certificate the device trusts (Let's Encrypt, Google Trust Services, DigiCert,
-- Sectigo or Amazon); http works too. The app only reads; nothing is sent on the
-- mesh, and the only things sent to the server are the packet hash and, for Who
-- hears me, this radio's public key.
--
-- Hop codes on a path are the first one to three bytes of a repeater's key, so a
-- short code can fit several repeaters. The server says which codes are certain.
-- An uncertain hop is drawn see-through at the candidate nearest the previous
-- point; a code the server cannot place is left out of the drawing.
local ui, sys, mesh, net, json, store, timer, geo =
  wada.ui, wada.sys, wada.mesh, wada.net, wada.json, wada.store, wada.timer, wada.geo
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local DIM = 0x56606B
local app = {}

local TYPES = { [0]="Request", "Response", "Message", "Ack", "Advert", "Channel", "Data",
  "Anon", "Path", "Trace", "Multi", "Control" }

local W, H, LH, G = 0, 0, 14, 4
local server = ""
local mode = "sent"           -- sent, heard, me, trail
local busy = false
local observers               -- id (upper) -> { n = name, lat, lon }
local status, list, map, info, ttl
local MX, MY = 0, 0           -- the map view's place on the page, for taps
local closed = false

local function trim_server(s)
  s = tostring(s or ""):gsub("%s", ""):gsub("/+$", "")
  -- typed over the "https://" the field starts with: keep the scheme typed last
  while s:match("^https?://https?://") do s = s:gsub("^https?://", "", 1) end
  if s == "https:" or s == "https://" or s == "http://" then return "" end
  if s ~= "" and not s:match("^https?://") then s = "https://" .. s end
  return s
end

local function say(s, c)
  if status then status:set(s); status:color(c or C.sub) end
end

local function grade(snr)
  if not snr then return DIM end
  if snr >= 0 then return C.good end
  if snr >= -5 then return WARN end
  return C.bad
end

local function ago(at)
  local now = sys.epoch()
  if not now or not at or at == 0 then return "" end
  local d = now - at
  if d < 0 then d = 0 end
  if d < 60 then return string.format(tr("%ds ago"), d) end
  if d < 3600 then return string.format(tr("%d min ago"), d // 60) end
  return string.format(tr("%d h ago"), d // 3600)
end

local function here()
  local fix = sys.gps and sys.gps()
  if fix and (fix.lat ~= 0 or fix.lon ~= 0) then return fix.lat, fix.lon end
  local me = mesh.self()
  if me.lat ~= 0 or me.lon ~= 0 then return me.lat, me.lon end
  return nil
end

-- One request at a time; the answer is decoded JSON, or nil with the reason.
local function get(path, max, cb)
  if busy then return end
  if server == "" then say(tr("Set a CoreScope server first (Set server)."), WARN); return end
  busy = true
  local ok, e = pcall(net.request, {
    method = "GET", url = server .. path, headers = { Accept = "application/json" },
    max = max or 32768,
  }, function(st, raw)
    busy = false
    if closed then return end
    if st == 200 then
      local okj, d = pcall(json.decode, raw or "")
      if okj and type(d) == "table" then cb(d) return end
      cb(nil, tr("The server's answer was not understood."))
    elseif st == 404 then cb(nil, tr("The server has not seen it (yet)."))
    elseif st == 429 or st == 503 then cb(nil, tr("The server is busy. Try again in a few seconds."))
    elseif st == -2 then cb(nil, tr("The answer was too big for this device."))
    elseif st and st < 0 then cb(nil, tr("Could not reach the server: Wi-Fi off, or its certificate is not trusted."))
    else cb(nil, string.format(tr("The server answered with an error (%d)."), st or 0)) end
  end)
  if not ok then busy = false; say(tostring(e), C.bad) end
end

local function load_observers(cb)
  if observers then cb() return end
  get("/api/observers", 98304, function(d, err)
    if not d then say(err, C.bad) return end
    observers = {}
    for _, o in ipairs(d.observers or {}) do
      if type(o.id) == "string" then
        observers[o.id:upper()] = { n = o.name or o.id:sub(1, 8), lat = o.lat, lon = o.lon }
      end
    end
    cb()
  end)
end

-- ---- screens -----------------------------------------------------------------------
local show_list, show_trail, show_me

local function tabs(y)
  local wide = W >= 600
  local labels = { { "sent", tr("Sent") }, { "heard", tr("Heard") }, { "me", wide and tr("Who hears me") or tr("Me") },
                   { "find", wide and tr("Look up") or tr("Find") }, { "server", W < 360 and tr("Set") or tr("Set server") } }
  local n = #labels
  local bw = (W - 8 - G * (n - 1)) // n
  local bh = LH + 14
  for i, t in ipairs(labels) do
    local b = ui.button(t[2], 4 + (i - 1) * (bw + G), y, bw, bh, function()
      if busy then return end
      if t[1] == "server" then
        ui.input(tr("CoreScope server"), server ~= "" and server or "https://", function(s)
          if s == nil then return end
          server = trim_server(s)
          store.set("server", server)
          observers = nil
          show_list(mode == "trail" and "sent" or mode)
        end, 120)
      elseif t[1] == "find" then
        ui.input(tr("Packet hash or node key"), "", function(s)
          if not s then return end
          s = s:gsub("%s", ""):lower()
          if s:match("^%x+$") and #s == 16 then show_trail(s, tr("Looked up"))
          elseif s:match("^%x+$") and #s == 64 then show_me(s, s:sub(1, 8))
          else say(tr("Type a packet hash (16 hex digits) or a node key (64)."), WARN) end
        end, 70)
      elseif t[1] == "me" then show_me(nil)
      else show_list(t[1]) end
    end)
    if t[1] == mode and b.bg then b:bg(C.accent) end
  end
  return y + bh + G
end

show_list = function(which)
  mode = which
  ui.clear(); map = nil
  local y = tabs(4)
  status = ui.label("", 4, y, 12, C.sub); status:width(W - 8)
  y = y + LH * 2 + G
  list = ui.list(4, y, W - 8, H - y - 4)
  if server == "" then say(tr("Set a CoreScope server first (Set server)."), WARN) end
  if which == "sent" then
    local s = mesh.sent and mesh.sent() or {}
    for _, m in ipairs(s) do
      local reps = 0
      if m.fp and mesh.repeats then reps = mesh.repeats(m.fp) or 0 end
      local where = m.channel and ("#" .. m.channel:gsub("^#", "")) or tr("Direct")
      list:add(string.format("%s  %s  %s", where, ago(m.at), string.format(tr("%d repeats"), reps)),
               function() show_trail(m.hash, where .. " " .. ago(m.at)) end)
    end
    if #s == 0 then list:add(tr("Nothing sent since the radio started. Send a channel message first.")) end
    if server ~= "" then say(tr("Pick a message to see who heard it.")) end
  else
    local n = 0
    for _, p in ipairs(mesh.rx_log()) do
      if p.hash then
        n = n + 1
        local t = TYPES[p.type] or tostring(p.type)
        list:add(string.format("%s  %d hops  %.1f dB  %ds", t, p.hops or 0, p.snr or 0, (p.ago_ms or 0) // 1000),
                 function() show_trail(p.hash, t) end)
      end
    end
    if n == 0 then list:add(tr("Nothing heard yet.")) end
    if server ~= "" then say(tr("Pick a frame to see where else it was heard.")) end
  end
end

local MW, MH = 0, 0           -- the map view's size

-- Tiles arrive after the first draw: redraw a few times until they are in.
local function settle()
  local n = 0
  local function step()
    if closed or not map then return end
    map:redraw()
    n = n + 1
    if n < 6 then timer.after(1500, step) end   -- a few passes: tiles keep arriving
  end
  timer.after(1200, step)
end

-- Fit the view around the points that matter (p.keep): the observers and the hops
-- the server is sure of. An uncertain hop can sit far off and would zoom the view out.
local function fit(pts)
  local la1, la2, lo1, lo2 = 90, -90, 180, -180
  local n = 0
  for _, p in ipairs(pts) do
    if p.keep ~= false then
      n = n + 1
      if p[1] < la1 then la1 = p[1] end; if p[1] > la2 then la2 = p[1] end
      if p[2] < lo1 then lo1 = p[2] end; if p[2] > lo2 then lo2 = p[2] end
    end
  end
  if n == 0 then return end
  local mid = (la1 + la2) / 2
  local lon_span = math.max(lo2 - lo1, 0.005) * 1.25
  local lat_span = math.max(la2 - la1, 0.005) * 1.25 / math.cos(math.rad(mid))
  local z1 = math.log(MW * 360 / (256 * lon_span), 2)
  local z2 = math.log(MH * 360 / (256 * lat_span), 2)
  local z = math.floor(math.min(z1, z2))
  if z > 14 then z = 14 elseif z < 4 then z = 4 end
  map:center(mid, (lo1 + lo2) / 2, z)
  settle()
end

-- The page for one packet or one report: a Back button, a status line, the map, a list.
local function trail_page(title)
  mode = "trail"
  ui.clear(); map = nil
  local bh = LH + 14
  ui.button(tr("Back"), 4, 4, 80, bh, function() if not busy then show_list("sent") end end)
  ttl = ui.label(title, 92, 4 + (bh - LH) // 2, 14, C.text); ttl:width(W - 96)
  local y = 4 + bh + G
  status = ui.label("", 4, y, 12, C.sub); status:width(W - 8)
  y = y + LH * 2 + G
  local map_h = math.floor((H - y) * (H < 300 and 0.5 or 0.58))   -- a short screen keeps two list rows
  if sys.caps().map and wada.map then
    MX, MY, MW, MH = 4, y, W - 8, map_h
    map = wada.map.view(MX, y, W - 8, map_h)
    y = y + map_h + G
  end
  info = ui.label("", 4, y, 12, C.sub); info:width(W - 8)
  y = y + LH + G
  list = ui.list(4, y, W - 8, H - y - 4)
end

local hit = {}   -- marker id -> what a tap on it says

show_trail = function(hash, title)
  trail_page(title)
  say(tr("Asking the server") .. "...")
  load_observers(function()
    get("/api/traces/" .. hash, 49152, function(d, err)
      if not d then say(err, C.bad) return end
      local traces = d.traces or {}
      if #traces == 0 then say(tr("No observer has reported this packet."), WARN) return end
      -- every hop code on every path, looked up in one request
      local codes, seen = {}, {}
      for _, t in ipairs(traces) do
        local okp, p = pcall(json.decode, t.path_json or "[]")
        t.p = (okp and type(p) == "table") and p or {}
        for _, c in ipairs(t.p) do
          c = tostring(c):upper()
          if not seen[c] and #codes < 60 then seen[c] = true; codes[#codes + 1] = c end
        end
      end
      local function draw(resolved)
        resolved = resolved or {}
        local mlat, mlon = here()
        local pts, best, n_rep, reps = {}, nil, 0, {}
        hit = {}
        if map then map:clear() end
        table.sort(traces, function(a, b) return (a.snr or -99) > (b.snr or -99) end)
        list:clear()
        for i, t in ipairs(traces) do
          local o = observers[(t.observer or ""):upper()] or {}
          local name = t.observer_name or o.n or "?"
          if t.snr and (not best or t.snr > best) then best = t.snr end
          list:add(string.format("%s  %s  %d hops", name, t.snr and string.format("%.1f dB", t.snr) or "-", #t.p))
          list:color(i, grade(t.snr))
          -- the route: us, each hop we can place, the observer
          local prev = mlat and { mlat, mlon } or nil
          local route = {}
          if prev then route[1] = { prev[1], prev[2], true } end
          for _, c in ipairs(t.p) do
            c = tostring(c):upper()
            local r = resolved[c]
            local cand, sure = nil, false
            if type(r) == "table" and type(r.candidates) == "table" then
              local best_d
              for _, k in ipairs(r.candidates) do
                if k.lat and k.lon and (k.lat ~= 0 or k.lon ~= 0) then
                  local dd = prev and geo.distance(prev[1], prev[2], k.lat, k.lon) or 0
                  if not best_d or dd < best_d then best_d, cand = dd, k end
                end
              end
              sure = r.confidence == "unique_prefix"
            end
            if cand then
              route[#route + 1] = { cand.lat, cand.lon, sure, cand.name, keep = sure }
              prev = { cand.lat, cand.lon }
              if not reps[c] then reps[c] = true; n_rep = n_rep + 1 end
            end
          end
          if o.lat and o.lon then route[#route + 1] = { o.lat, o.lon, true, name, obs = true, snr = t.snr } end
          if map then
            for k = 2, #route do
              local a, b = route[k - 1], route[k]
              local last = k == #route and b.obs
              local col = last and grade(b.snr) or C.accent
              map:line(a[1], a[2], b[1], b[2], col, last and 3 or 2, (a[3] and b[3]) and 255 or 110)
            end
          end
          for _, p in ipairs(route) do pts[#pts + 1] = p end
          t.route = route
        end
        if map then
          if #pts > 0 then fit(pts) end
          local id = 0
          for _, t in ipairs(traces) do
            for k, p in ipairs(t.route) do
              if p.obs then
                id = id + 1
                hit[id] = string.format("%s  %s", p[4], p.snr and string.format("%.1f dB", p.snr) or "")
                map:marker(p[1], p[2], grade(p.snr), 10, id)
              elseif k > 1 or not mlat then
                id = id + 1
                hit[id] = p[4] or "?"
                map:marker(p[1], p[2], p[3] and C.accent or DIM, 7, id)
                if map.label and p[3] and p[4] then map:label(p[1], p[2], p[4]:sub(1, 14), C.sub) end
              end
            end
          end
          if mlat then map:marker(mlat, mlon, WARN, 11) end
        end
        say(string.format(tr("Heard by %d observers, best %s, through %d repeaters on the map"),
            #traces, best and string.format("%.1f dB", best) or "-", n_rep), C.text)
        if map and info then info:set(W < 400 and tr("Tap a dot for its name.") or tr("Tap a dot for its name. Faint: an uncertain hop.")) end
      end
      if #codes == 0 then draw({}) return end
      get("/api/resolve-hops?hops=" .. table.concat(codes, ","), 65536, function(r)
        draw(r and r.resolved or {})
      end)
    end)
  end)
end

-- Who hears a node: this radio, or (key) any node typed in Look up.
show_me = function(key, title)
  local own = key == nil
  if own then
    key = mesh.self().key
    if not key then say(tr("This firmware is too old for Who hears me."), C.bad) return end
  end
  trail_page(title or tr("Who hears me"))
  say(tr("Asking the server") .. "...")
  get("/api/nodes/" .. key .. "/reach?days=3", 65536, function(d, err)
    if not d then
      if err == tr("The server has not seen it (yet).") then
        err = tr("The server does not know this radio yet: send an advert where an observer can hear it.")
      end
      say(err, C.bad) return
    end
    local links = d.links or {}
    local mlat, mlon
    if own then mlat, mlon = here() end
    if not mlat and d.node and d.node.lat then mlat, mlon = d.node.lat, d.node.lon end
    if not own and d.node and d.node.name and ttl then
      local nm = tostring(d.node.name)
      if #nm > 26 then   -- one line: cut on a UTF-8 character boundary
        local n = 26
        while n > 1 and ((nm:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
        nm = nm:sub(1, n) .. ".."
      end
      ttl:set(nm)
    end
    table.sort(links, function(a, b) return (a.bottleneck or 0) > (b.bottleneck or 0) end)
    list:clear()
    hit = {}
    local pts, two, oneway = {}, 0, 0
    if mlat then pts[1] = { mlat, mlon } end
    if map then map:clear() end
    for i, l in ipairs(links) do
      local we, they = l.we_hear or 0, l.they_hear or 0
      local kind, col
      if l.bidir then kind, col = tr("both ways"), C.good; two = two + 1
      elseif they > 0 then kind, col = tr("hears you"), WARN; oneway = oneway + 1
      else kind, col = tr("you hear it"), DIM; oneway = oneway + 1 end
      list:add(string.format("%s  %s  %s", l.name or (l.pubkey or "?"):sub(1, 8), kind,
               l.distance_km and string.format("%.1f km", l.distance_km) or ""))
      list:color(i, col)
      if map and mlat and l.lat and l.lon then
        map:line(mlat, mlon, l.lat, l.lon, col, l.bidir and 3 or 2, l.bidir and 255 or 150)
        pts[#pts + 1] = { l.lat, l.lon }
      end
    end
    if map then
      if #pts > 0 then fit(pts) end
      for i, l in ipairs(links) do
        if l.lat and l.lon then
          hit[i] = l.name or "?"
          map:marker(l.lat, l.lon, l.bidir and C.good or WARN, 8, i)
        end
      end
      for _, o in ipairs(d.direct_observers or {}) do
        if o.lat and o.lon then map:marker(o.lat, o.lon, C.accent, 6) end
      end
      if mlat then map:marker(mlat, mlon, WARN, 11) end
    end
    local n_obs = #(d.direct_observers or {})
    if #links == 0 and n_obs == 0 then
      say(tr("No links in the last 3 days. Observers have not heard this radio, or its key is not unique on the server."), WARN)
    else
      say(string.format(tr("%d both ways, %d one way, heard directly by %d observers (3 days)"), two, oneway, n_obs), C.text)
    end
    if info then info:set(W < 400 and tr("Green: both ways. Amber: hears you.") or tr("Green: both ways. Amber: hears you. Grey: you hear it.")) end
  end)
end

function app.on_tap(ev)
  if not map or not ev or ev.type ~= "tap" then return end
  local id = map.hit and map:hit(ev.x - MX, ev.y - MY)
  if id and hit[id] and info then info:set(hit[id]); info:color(C.text) end
end

function app.on_open(w, h)
  W, H = w, h
  LH = ui.text_h(12)
  server = trim_server(store.get("server", ""))
  if not net or not net.request or not json then
    ui.label(tr("This app needs newer firmware (wada.net.request and wada.json)."), 4, 4, 12, C.bad):width(w - 8)
    return
  end
  show_list("sent")
end

function app.on_close()
  closed = true
  if map then map:close() end
end

return app
