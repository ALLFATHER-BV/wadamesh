-- GPS Status (Lua): what the GPS receiver itself reports.
--
-- The firmware's GPS page shows a position and a satellite count. This app reads
-- the receiver's own NMEA sentences and shows the rest, on four screens:
--   Fix     fix type, satellites used and in view, position, altitude, speed,
--           course, satellite time and the precision figures (DOP)
--   Signal  one bar per satellite: signal strength, and whether the fix uses it
--   Sky     where each satellite is, north at the top, the horizon at the edge
--   Raw     the latest sentence of each kind, as the receiver sent it
-- It is for telling apart a receiver that is silent, one that is talking but
-- sees no satellite (usually the antenna), and one that sees satellites too
-- weakly to use them.
--
-- It needs the "Use the I2C bus and raw GPS data" permission, which the device
-- asks for when the app first opens. Without it, or on a board that does not
-- hand raw GPS data to apps, only the Fix screen is shown, from the firmware's
-- own fix. Receive-only: nothing is transmitted, saved or sent anywhere.
--
-- The firmware keeps the last 8 sentences only, and a receiver sends more than
-- that every second, so the app reads them many times a second and keeps the
-- latest of each kind itself. A kind the receiver stops sending is dropped after
-- a few seconds.
--
-- The firmware rests the receiver between fixes when its GPS saver or battery
-- saver is on, and only its own map, GPS page and Discover keep it awake. While
-- it rests no sentence arrives and the first line says so; the app cannot wake
-- it. Turn the GPS saver off to watch the receiver for longer.
--
-- Input: the app has no on_input. Every control is a firmware button, so every
-- board drives it the way it drives the rest of the interface. Where the
-- firmware can scroll an app's page, the lists are laid out whole and scroll
-- with a finger (or the keys on a board without touch); elsewhere they are
-- paged with < and >.
local ui, sys, timer = wada.ui, wada.sys, wada.timer
local gps = wada.gps
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local GOOD = C.good or C.accent
local BORDER = C.border or C.sub
local app = {}

local POLL_MS = 50                     -- how often the firmware's 8 sentences are read
local STALE_MS = 5000                  -- a sentence kind not seen this long is dropped
local QUIET_MS = 5000                  -- nothing new for this long is reported
local MAXE = 48                        -- sentence kinds kept
local MAXSAT = 48                      -- satellite rows when the page scrolls
local MAXRAW = 160                     -- raw lines when the page scrolls
local SNR_FULL = 50                    -- dB-Hz that fills a signal bar
local CANVAS_MAX = 480                 -- largest canvas side the host allows (a limit, not a coordinate)
local VIEWS = { "fix", "signal", "sky", "raw" }
local VIEW_NAME = { fix = tr("Fix"), signal = tr("Signal"), sky = tr("Sky"), raw = tr("Raw") }
-- one letter per satellite system: GPS, GLONASS, Galileo, BeiDou, QZSS, NavIC
local SYS_OF = { GP = "G", GL = "R", GA = "E", GB = "C", BD = "C", GQ = "J", GI = "I" }
local SYS_ID = { ["1"] = "G", ["2"] = "R", ["3"] = "E", ["4"] = "C", ["5"] = "J", ["6"] = "I" }
local SYS_RANK = { G = 1, R = 2, E = 3, C = 4, J = 5, I = 6, ["?"] = 7 }
local FIX_NAMES = { tr("Fix"), tr("Sats"), tr("Lat"), tr("Lon"), tr("Alt"), tr("Speed"),
                    tr("Course"), tr("Time"), tr("DOP"), tr("Data") }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, STROKE
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local paint_ms, last_paint = 1000, 0
local view_i, page = 1, 0
local full = false                     -- raw sentences are being read
local src_err                          -- why they are not, when they are not
local ent, ent_n, bytext = {}, 0, {}   -- latest sentence of each kind; sentence text -> its entry
local prev = {}                        -- the firmware's sentences at the last read
local got, t_change = false, 0         -- a sentence was ever read; when they last changed
local dirty, ver = true, 0
local model = { sats = {}, used = {}, used_n = 0 }
local ekeys = {}
local shown, colr = {}, {}             -- label -> its text / its colour, to skip needless redraws
local sum_l, sum_w
local rows, rows_n = {}, 1
local make_row                         -- makes row i of the current screen when it is first needed
local scrolls = false                  -- the page scrolls, so lists are laid out whole
local val_w, raw_w = 0, 0
local bar_w, bar_h = 0, 0
local sky_cv, sky_s, sky_ver, leg, leg_w = nil, 0, -1, {}, 0
local build

local function fmt_ago(ms)
  local s = ms // 1000
  if s < 0 then s = 0 end
  if s < 60 then return s .. "s" end
  if s < 3600 then return (s // 60) .. "m" end
  return (s // 3600) .. "h"
end

-- Shorten s to fit w pixels, cutting on a UTF-8 character boundary.
local function fit(s, w, size)
  if text_w(s, size) <= w then return s end
  local n = #s
  while n > 1 do
    n = n - 1
    while n > 1 and ((s:byte(n + 1) or 0) & 0xC0) == 0x80 do n = n - 1 end
    local t = s:sub(1, n) .. ".."
    if text_w(t, size) <= w then return t end
  end
  return s:sub(1, 1)
end

local function put(l, s)
  if shown[l] ~= s then shown[l] = s; l:set(s) end
end

local function tint(l, c)
  if colr[l] ~= c then colr[l] = c; l:color(c) end
end

-- ---- the sentences ---------------------------------------------------------
local function split(body)
  local f, n = {}, 0
  for v in (body .. ","):gmatch("([^,]*),") do n = n + 1; f[n] = v end
  return f, n
end

-- One sentence from the firmware, read at time now. f[1] is the sentence name,
-- so NMEA field k is f[k + 1].
local function take(s, now)
  local e = bytext[s]
  if e then e.seen = now; return end
  local body = s:match("^%$([^*]*)")
  if not body or #body < 3 then return end
  local f, n = split(body)
  local head = f[1]
  local talker, typ = "", head
  if #head == 5 then talker, typ = head:sub(1, 2), head:sub(3) end
  local key, sys_l, sig = head, nil, false
  if typ == "GSV" then
    -- a trailing signal number (NMEA 4.1) makes the field count one more than 3 + 4 per satellite
    sig = n > 4 and (n - 4) % 4 == 1
    key = head .. (sig and f[n] or "") .. "." .. (f[3] or "")
  elseif typ == "GSA" then
    -- one GSA per satellite system: told apart by the system number (NMEA 4.1),
    -- else by the talker, else by the range the first satellite number is in
    sys_l = (n >= 19 and SYS_ID[f[19]]) or SYS_OF[talker]
    if not sys_l then
      sys_l = "?"
      for i = 4, 15 do
        local id = tonumber(f[i])
        if id then
          if id <= 64 then sys_l = "G" elseif id <= 96 then sys_l = "R" end
          break
        end
      end
    end
    key = head .. sys_l
  end
  local old = ent[key]
  if old then
    bytext[old.text] = nil
  else
    if ent_n >= MAXE then return end
    ent_n = ent_n + 1
  end
  e = { key = key, text = s, seen = now, f = f, n = n, talker = talker, typ = typ, sys = sys_l, sig = sig }
  ent[key] = e
  bytext[s] = e
  dirty = true
end

-- Read the firmware's sentences. They are compared with the last read first, so
-- a read that brings nothing new costs a few comparisons.
local function poll(now)
  if not gps or not gps.nmea then src_err = "none"; return end
  local ok, list, err = pcall(gps.nmea)
  if not ok then src_err = "none"; return end
  if type(list) ~= "table" then src_err = err or "permission denied"; return end
  src_err = nil
  local n = #list
  local same = n == #prev
  if same then
    for i = 1, n do
      if list[i] ~= prev[i] then same = false; break end
    end
  end
  if same then return end
  -- after a silence everything kept is equally old: do not drop it all at once
  if now - t_change > 2000 then
    for _, e in pairs(ent) do e.seen = now end
  end
  prev, t_change = list, now
  if n > 0 then got = true end
  for i = 1, n do take(list[i], now) end
  for k, e in pairs(ent) do
    if now - e.seen > STALE_MS then
      bytext[e.text] = nil
      ent[k] = nil
      ent_n = ent_n - 1
      dirty = true
    end
  end
end

-- ---- what the sentences say ------------------------------------------------
-- "4530.53040", "N" -> "45.508840 N". Integer arithmetic: floats here are single
-- precision, too coarse for a position.
local function coord(v, hemi)
  if not v or v == "" then return nil end
  local d, m, fr = v:match("^(%d-)(%d%d)%.(%d*)$")
  if not d then d, m = v:match("^(%d-)(%d%d)$"); fr = "" end
  if not d then return nil end
  fr = (fr .. "00000"):sub(1, 5)
  local e5 = (tonumber(m) or 0) * 100000 + (tonumber(fr) or 0)   -- minutes, in 1/100000
  local u = (e5 + 3) // 6                                        -- millionths of a degree
  if u > 999999 then u = 999999 end
  return string.format("%d.%06d %s", tonumber(d) or 0, u, hemi or "")
end

local function e6(v, pos, neg)
  if type(v) ~= "number" then return nil end
  v = math.floor(v)
  local h = pos
  if v < 0 then v, h = -v, neg end
  return string.format("%d.%06d %s", v // 1000000, v % 1000000, h)
end

local function clock(t, d)
  local hh, mm, ss = (t or ""):match("^(%d%d)(%d%d)(%d%d)")
  if not hh then return nil end
  local s = hh .. ":" .. mm .. ":" .. ss .. " UTC"
  local dd, mo, yy = (d or ""):match("^(%d%d)(%d%d)(%d%d)$")
  if dd then s = "20" .. yy .. "-" .. mo .. "-" .. dd .. " " .. s end
  return s
end

local function filled(v)
  if v and v ~= "" then return v end
  return nil
end

local function sat_before(a, b)
  if a.rank ~= b.rank then return a.rank < b.rank end
  return a.id < b.id
end

-- The picture drawn from the sentences kept.
local function rebuild()
  dirty = false
  ver = ver + 1
  local m = { used = {}, used_n = 0 }
  local sat, list, ln = {}, {}, 0
  local quality, gga_sats, status
  ekeys = {}
  local kn = 0
  for key, e in pairs(ent) do
    kn = kn + 1; ekeys[kn] = key
    local f, t = e.f, e.typ
    if t == "GSV" then
      local sys_l = SYS_OF[e.talker] or "?"
      local last = e.sig and e.n - 1 or e.n
      for i = 5, last - 3, 4 do
        local id = tonumber(f[i])
        if id then
          id = math.floor(id)
          local k = sys_l .. id
          local r = sat[k]
          if not r then
            r = { id = id, k = k, rank = SYS_RANK[sys_l] or 7, label = string.format("%s%02d", sys_l, id) }
            sat[k] = r
            ln = ln + 1; list[ln] = r
          end
          local el, az, sn = tonumber(f[i + 1]), tonumber(f[i + 2]), tonumber(f[i + 3])
          if el then r.el = math.floor(el) end
          if az then r.az = math.floor(az) end
          -- one satellite can be listed once per signal: keep the strongest
          if sn then
            sn = math.floor(sn)
            if not r.snr or sn > r.snr then r.snr = sn end
          end
        end
      end
    elseif t == "GSA" then
      local fx = tonumber(f[3])
      if fx and (not m.fix or fx > m.fix) then m.fix = math.floor(fx) end
      for i = 4, 15 do
        local id = tonumber(f[i])
        if id then
          local k = e.sys .. math.floor(id)
          if not m.used[k] then m.used[k] = true; m.used_n = m.used_n + 1 end
        end
      end
      if filled(f[16]) then m.pdop, m.hdop, m.vdop = f[16], filled(f[17]), filled(f[18]) end
    elseif t == "GGA" then
      quality = tonumber(f[7])
      gga_sats = tonumber(f[8])
      m.lat = coord(f[3], f[4]) or m.lat
      m.lon = coord(f[5], f[6]) or m.lon
      if not m.hdop then m.hdop = filled(f[9]) end
      if filled(f[10]) then m.alt = f[10] .. " m" end
      if not m.time then m.time = clock(f[2]) end
    elseif t == "RMC" then
      status = f[3]
      if not m.lat then m.lat = coord(f[4], f[5]) end
      if not m.lon then m.lon = coord(f[6], f[7]) end
      local kn_v = tonumber(f[8])
      if kn_v and not m.kmh then m.kmh = kn_v * 1.852 end
      m.course = tonumber(f[9]) or m.course
      m.time = clock(f[2], f[10]) or m.time
    elseif t == "VTG" then
      m.course = m.course or tonumber(f[2])
      m.kmh = tonumber(f[8]) or m.kmh
    end
  end
  table.sort(ekeys)
  for i = 1, ln do
    local r = list[i]
    r.used = (m.used[r.k] or m.used["?" .. r.id]) and true or false
  end
  table.sort(list, sat_before)
  m.sats = list
  if m.used_n == 0 and gga_sats then m.used_n = math.floor(gga_sats) end
  -- fix type: GSA says 2D or 3D; without it GGA or RMC only say whether there is one
  local q = quality and math.floor(quality) or nil
  if m.fix == 3 then m.fixtext = tr("3D fix")
  elseif m.fix == 2 then m.fixtext = tr("2D fix")
  elseif m.fix == 1 or q == 0 or status == "V" then m.fixtext = tr("No fix")
  elseif (q and q > 0) or status == "A" then m.fixtext = tr("Fix")
  end
  if m.fixtext and m.fix ~= 1 and q then
    if q == 2 then m.fixtext = m.fixtext .. ", DGPS"
    elseif q == 4 or q == 5 then m.fixtext = m.fixtext .. ", RTK"
    elseif q == 6 then m.fixtext = m.fixtext .. tr(", estimated") end
  end
  model = m
end

-- Without the raw sentences: the firmware's own fix, which has less in it.
local function basic_model()
  local m = { used = {}, used_n = 0, sats = {}, basic = true, fixtext = tr("No fix") }
  local g
  if sys.gps then
    local ok, r = pcall(sys.gps)
    if ok and type(r) == "table" then g = r end
  end
  if g then
    m.fixtext = tr("Fix")
    m.used_n = math.floor(tonumber(g.sats) or 0)
    m.lat = e6(g.lat_e6, "N", "S")
    m.lon = e6(g.lon_e6, "E", "W")
    if g.alt_m then m.alt = g.alt_m .. " m" end
    m.kmh = tonumber(g.speed_kmh)
    m.course = tonumber(g.course)
  end
  model = m
  ver = ver + 1
end

-- ---- the screen ------------------------------------------------------------
local function view()
  return full and VIEWS[view_i] or "fix"
end

-- What is wrong with the data, or nil when it is flowing.
local function trouble(now)
  if not full then
    if src_err == "permission requested" then return tr("Allow hardware access when asked") end
    if src_err == "permission denied" then return tr("Hardware permission denied: fix only") end
    return tr("No raw GPS data on this board: fix only")
  end
  -- A silent receiver is switched off, or resting: with the GPS saver or the
  -- battery saver on, the firmware rests it between fixes, and an app on screen
  -- does not keep it awake. The app has no way to tell which, or to wake it.
  if not got then return tr("No data: GPS off or resting") end
  if now - t_change > QUIET_MS then
    return string.format(tr("Quiet %s: GPS resting?"), fmt_ago(now - t_change))
  end
  return nil
end

local function head_line(now, pages, body)
  local bad = trouble(now)
  local s = VIEW_NAME[view()]
  if pages > 1 then s = string.format("%s %d/%d", s, page + 1, pages) end
  s = s .. ": " .. (bad or body)
  put(sum_l, fit(s, sum_w, 12))
  tint(sum_l, bad and WARN or C.text)
end

local function clamp_page(count)
  local pages = math.max(1, (count + rows_n - 1) // rows_n)
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  return pages
end

local function paint_fix(now)
  local m = model
  local v = {}
  v[1] = m.fixtext or "-"
  if m.basic then
    v[2] = string.format(tr("%d used"), m.used_n)
  else
    v[2] = string.format(tr("%d used, %d in view"), m.used_n, #m.sats)
  end
  v[3] = m.lat or "-"
  v[4] = m.lon or "-"
  v[5] = m.alt or "-"
  v[6] = m.kmh and string.format("%.1f km/h", m.kmh) or "-"
  v[7] = m.course and string.format(tr("%.0f deg"), m.course) or "-"
  v[8] = m.time or "-"
  local count = 8
  if not m.basic then
    if m.pdop then
      v[9] = "P " .. m.pdop .. "  H " .. (m.hdop or "-") .. "  V " .. (m.vdop or "-")
    else
      v[9] = m.hdop and ("H " .. m.hdop) or "-"
    end
    v[10] = got and string.format(tr("new %s ago"), fmt_ago(now - t_change)) or tr("none")
    count = 10
  end
  local pages = clamp_page(count)
  head_line(now, pages, v[1])
  for i = 1, rows_n do
    local k = page * rows_n + i
    local row = rows[i] or (k <= count and make_row(i))
    if row then
      if k <= count then
        put(row.name, FIX_NAMES[k])
        put(row.val, fit(v[k], val_w, 12))
      else
        put(row.name, ""); put(row.val, "")
      end
    end
  end
end

-- A signal bar: its track and its fill are two panels. A row with no satellite
-- shrinks both and gives them the background colour.
local function set_bar(row, w, used, there)
  if not row.fill then return end
  local st = there and (w * 2 + (used and 1 or 0)) or -1
  if row.st == st then return end
  row.st = st
  if not there then
    row.track:size(1, bar_h); row.track:color(C.bg, C.bg)
    row.fill:size(1, bar_h); row.fill:color(C.bg, C.bg)
    return
  end
  row.track:size(bar_w, bar_h); row.track:color(C.panel, C.panel)
  if w > 0 then
    local c = used and GOOD or C.sub
    row.fill:size(w, bar_h); row.fill:color(c, c)
  else
    row.fill:size(1, bar_h); row.fill:color(C.panel, C.panel)
  end
end

local function count_line(m)
  return string.format(tr("%d used, %d in view"), m.used_n, #m.sats)
end

local function paint_signal(now)
  local m = model
  local sats = m.sats
  local pages = clamp_page(#sats)
  head_line(now, pages, count_line(m))
  for i = 1, rows_n do
    local r = sats[page * rows_n + i]
    local row = rows[i] or (r and make_row(i))
    if not row then
      -- nothing to show and nothing made yet
    elseif r then
      put(row.name, r.label)
      tint(row.name, r.used and C.text or C.sub)
      put(row.snr, r.snr and tostring(r.snr) or "-")
      if row.el then
        put(row.el, r.el and tostring(r.el) or "-")
        put(row.az, r.az and tostring(r.az) or "-")
      end
      put(row.use, r.used and tr("yes") or "")
      local w = 0
      if r.snr and r.snr > 0 then
        w = bar_w * r.snr // SNR_FULL
        if w > bar_w then w = bar_w end
        if w < 1 then w = 1 end
      end
      set_bar(row, w, r.used, true)
    else
      put(row.name, ""); put(row.snr, ""); put(row.use, "")
      if row.el then put(row.el, ""); put(row.az, "") end
      set_bar(row, 0, false, false)
    end
  end
end

-- The sky: north at the top, the horizon at the outer circle, straight up at the
-- centre, with circles at 30 and 60 degrees. A satellite the fix uses is a
-- filled dot, any other a ring.
local function draw_sky()
  local cv, S = sky_cv, sky_s
  local c = S // 2
  local R = c - LH12                               -- the letters go in the band outside it
  if R < LH12 then R = c - 1 end
  cv:fill(C.bg)
  for el = 0, 60, 30 do
    local rr = R * (90 - el) // 90
    cv:circle(c, c, rr, BORDER)
    cv:circle(c, c, math.max(1, rr - STROKE), C.bg)
  end
  cv:line(c - R, c, c + R, c, BORDER, STROKE)
  cv:line(c, c - R, c, c + R, BORDER, STROKE)
  if R < c - 1 then
    cv:text(c - text_w("N", 12) // 2, 0, "N", C.sub, 12)
    cv:text(c - text_w("S", 12) // 2, S - LH12, "S", C.sub, 12)
    cv:text(0, c - LH12 // 2, "W", C.sub, 12)
    cv:text(S - text_w("E", 12), c - LH12 // 2, "E", C.sub, 12)
  end
  local dr = math.max(2, S // 50)
  local hole = math.max(1, dr - math.max(1, dr // 3))
  local names = S >= text_w("0", 12) * 40          -- room to name each satellite
  local sats = model.sats
  for i = 1, #sats do
    local r = sats[i]
    if r.el and r.az then
      local el = r.el
      if el < 0 then el = 0 elseif el > 90 then el = 90 end
      local rr = R * (90 - el) / 90
      local a = math.rad(r.az)
      local x = c + math.floor(rr * math.sin(a) + 0.5)
      local y = c - math.floor(rr * math.cos(a) + 0.5)
      if r.used then
        cv:circle(x, y, dr, GOOD)
      else
        cv:circle(x, y, dr, C.sub)
        cv:circle(x, y, hole, C.bg)
      end
      if names then cv:text(x + dr + STROKE, y - LH12 // 2, r.label, C.sub, 12) end
    end
  end
end

local function paint_sky(now)
  local m = model
  head_line(now, 1, count_line(m))
  if not sky_cv then return end
  if sky_ver ~= ver then
    sky_ver = ver
    draw_sky()
    -- beside or under the sky: per system, satellites used / in view
    local used, seen, order = {}, {}, {}
    for i = 1, #m.sats do
      local r = m.sats[i]
      local s = r.label:sub(1, 1)
      if not seen[s] then seen[s], used[s] = 0, 0; order[#order + 1] = s end
      seen[s] = seen[s] + 1
      if r.used then used[s] = used[s] + 1 end
    end
    local n = #leg
    if n == 1 then
      local t = ""
      for i = 1, #order do
        local s = order[i]
        t = t .. (i > 1 and "  " or "") .. string.format("%s %d/%d", s, used[s], seen[s])
      end
      put(leg[1], fit(t, leg_w, 12))
    else
      for i = 1, n do
        local s = order[i]
        put(leg[i], s and fit(string.format("%s %d/%d", s, used[s], seen[s]), leg_w, 12) or "")
      end
    end
  end
end

-- Cut a sentence into pieces that each fit w pixels. The first guess comes from
-- the width of the whole, so only a few widths are measured.
local function chop(s, w)
  local out, n = {}, 0
  while #s > 0 and n < 6 do
    local k = #s
    local tw = text_w(s, 12)
    if tw > w then
      k = #s * w // tw
      if k < 1 then k = 1 end
      while k > 1 and text_w(s:sub(1, k), 12) > w do k = k - 1 end
      while k < #s and text_w(s:sub(1, k + 1), 12) <= w do k = k + 1 end
    end
    n = n + 1
    out[n] = s:sub(1, k)
    s = s:sub(k + 1)
  end
  return out
end

local function paint_raw(now)
  local line, first, n = {}, {}, 0
  for i = 1, #ekeys do
    local e = ent[ekeys[i]]
    if e then
      if not e.lines then e.lines = chop(e.text, raw_w) end
      for j = 1, #e.lines do
        n = n + 1
        line[n], first[n] = e.lines[j], j == 1
      end
    end
  end
  local pages = clamp_page(n)
  head_line(now, pages, string.format(tr("%d sentences"), ent_n))
  for i = 1, rows_n do
    local k = page * rows_n + i
    local row = rows[i] or (k <= n and make_row(i))
    if row then
      local l = row.name
      if k <= n then
        put(l, line[k])
        tint(l, first[k] and C.text or C.sub)    -- the rest of a long sentence is dimmer
      else
        put(l, "")
      end
    end
  end
end

local function paint()
  if not sum_l then return end
  local now = sys.millis()
  if not full then
    basic_model()
  elseif dirty then
    rebuild()
  end
  local v = view()
  if v == "signal" then paint_signal(now)
  elseif v == "sky" then paint_sky(now)
  elseif v == "raw" then paint_raw(now)
  else paint_fix(now) end
end

local function next_view()
  view_i = view_i % #VIEWS + 1
  page = 0
  build()
end

local function turn(d)
  page = page + d
  paint()
end

local function build_fix(y)
  local nw = 0
  for i = 1, #FIX_NAMES do nw = math.max(nw, text_w(FIX_NAMES[i], 12)) end
  nw = math.min(nw, CW // 3) + PAD
  val_w = CW - 2 * PAD - nw
  local step = LH12 + G
  rows_n = scrolls and #FIX_NAMES or math.max(1, math.min(#FIX_NAMES, (H - y - M) // step))
  make_row = function(i)
    local ry = y + (i - 1) * step
    rows[i] = {
      name = ui.label("", X0 + PAD, ry, 12, C.sub),
      val = ui.label("", X0 + PAD + nw, ry, 12, C.text),
    }
    return rows[i]
  end
end

local function build_signal(y)
  -- columns, right to left: used, azimuth and elevation (when there is room), strength
  local wide = CW >= text_w("0", 12) * 40
  local w_use = math.max(text_w(tr("Used"), 12), text_w(tr("yes"), 12)) + PAD
  local w_az = math.max(text_w("359", 12), text_w(tr("Az"), 12)) + PAD
  local w_el = math.max(text_w("90", 12), text_w(tr("El"), 12)) + PAD
  local w_snr = math.max(text_w("99", 12), text_w("dB", 12)) + PAD
  local w_name = text_w("G000", 12) + G
  local x = X0 + CW - PAD
  x = x - w_use; local x_use = x
  local x_az, x_el
  if wide then
    x = x - w_az; x_az = x
    x = x - w_el; x_el = x
  end
  x = x - w_snr; local x_snr = x
  local x_name = X0 + PAD
  local x_bar = x_name + w_name
  bar_w = x_snr - x_bar - G
  bar_h = math.max(2, LH12 * 2 // 3)
  local bars = ui.panel and bar_w >= bar_h         -- no bars on firmware without panels

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(tr("Sat"), x_name, y, 12, C.sub)
  hd("dB", x_snr, w_snr)
  if wide then hd(tr("El"), x_el, w_el); hd(tr("Az"), x_az, w_az) end
  hd(tr("Used"), x_use, w_use)
  y = y + LH12 + G

  local step = LH12 + G
  rows_n = scrolls and MAXSAT or math.max(1, math.min(24, (H - y - M) // step))
  make_row = function(i)
    local ry = y + (i - 1) * step
    local row = {}
    row.name = ui.label("", x_name, ry, 12, C.text)
    if bars then
      local by = ry + (LH12 - bar_h) // 2
      row.track = ui.panel(x_bar, by, 1, bar_h, C.bg, 0)
      row.fill = ui.panel(x_bar, by, 1, bar_h, C.bg, 0)
    end
    row.snr = ui.label("", x_snr, ry, 12, C.text); row.snr:width(w_snr, "right")
    if wide then
      row.el = ui.label("", x_el, ry, 12, C.sub); row.el:width(w_el, "right")
      row.az = ui.label("", x_az, ry, 12, C.sub); row.az:width(w_az, "right")
    end
    row.use = ui.label("", x_use, ry, 12, GOOD); row.use:width(w_use, "right")
    rows[i] = row
    return row
  end
end

local function build_sky(y)
  rows_n = 1
  leg, sky_cv, sky_ver = {}, nil, -1
  if not ui.canvas then return end
  local room = H - y - M
  local S = math.min(CW, room, CANVAS_MAX)
  if S < 4 * LH12 then                             -- no room for a sky
    ui.label(fit(tr("No room for the sky on this screen"), CW - 2 * PAD, 12), X0 + PAD, y, 12, C.sub)
    return
  end
  leg_w = text_w("G 00/00", 12)
  local cx = X0 + (CW - S) // 2
  if CW - S >= leg_w + PAD then
    -- wide screen: the sky on the left, one line per satellite system beside it
    cx = X0
    local lx = X0 + S + PAD
    leg_w = CW - S - PAD
    local n = math.min(6, room // (LH12 + G))
    for i = 1, n do leg[i] = ui.label("", lx, y + (i - 1) * (LH12 + G), 12, C.sub) end
  elseif room - S >= LH12 + G then
    -- tall screen: all the systems on one line under it
    leg_w = CW - 2 * PAD
    leg[1] = ui.label("", X0 + PAD, y + S + G, 12, C.sub)
  end
  sky_s = S
  sky_cv = ui.canvas(S, S)
  if sky_cv then sky_cv:pos(cx, y) end
end

local function build_raw(y)
  raw_w = CW - 2 * PAD
  for _, e in pairs(ent) do e.lines = nil end      -- cut for this width
  local step = LH12 + 1
  rows_n = scrolls and MAXRAW or math.max(1, math.min(24, (H - y - M) // step))
  make_row = function(i)
    rows[i] = { name = ui.label("", X0 + PAD, y + (i - 1) * step, 12, C.text) }
    return rows[i]
  end
end

build = function()
  if ui.clear then ui.clear() end
  rows, shown, colr = {}, {}, {}
  local v = view()
  local y = M
  -- the lists scroll where the firmware can scroll the page; the sky stays put
  scrolls = ui.scroll and v ~= "sky" and true or false
  if ui.scroll then ui.scroll(scrolls) end
  page = 0

  -- first line: the screen's name and what it sums up to; second line: the buttons
  sum_w = CW - 2 * PAD
  sum_l = ui.label("", X0 + PAD, y, 12, C.text)
  y = y + LH12 + G
  local labels, acts = {}, {}
  if full and ui.clear then                        -- older firmware cannot swap screens
    labels[#labels + 1], acts[#acts + 1] = tr("View"), next_view
  end
  if v ~= "sky" and not scrolls then               -- paging, where the page cannot scroll
    labels[#labels + 1], acts[#acts + 1] = "<", function() turn(-1) end
    labels[#labels + 1], acts[#acts + 1] = ">", function() turn(1) end
  end
  local bx = X0
  for i, t in ipairs(labels) do
    local bw = math.max(BH, text_w(t, 16) + 2 * PAD)   -- at least square, for a finger
    if bx + bw > X0 + CW then bw = X0 + CW - bx end
    if bw > 0 then ui.button(t, bx, y, bw, BH, acts[i]) end
    bx = bx + bw + G
  end
  y = y + BH + G
  if v == "signal" then build_signal(y)
  elseif v == "sky" then build_sky(y)
  elseif v == "raw" then build_raw(y)
  else build_fix(y) end
  last_paint = sys.millis()
  paint()
end

-- ---- callbacks -------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  LH12 = ui.text_h(12)
  M = math.max(1, math.min(w, h) // 50)
  G = math.max(1, LH12 // 4)
  PAD = 2 * G
  BH = LH12 + 2 * PAD                              -- button height
  STROKE = math.max(1, math.min(w, h) // 240)
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: repaint less often there
  paint_ms = caps.epaper and 5000 or 1000
  t_change = sys.millis()
  poll(t_change)                                   -- the first read is what asks for the permission
  full = src_err == nil
  build()
  timer.every(full and POLL_MS or 1000)
end

function app.on_tick(dt)
  if closed then return end
  local now = sys.millis()
  poll(now)
  local f = src_err == nil
  if f ~= full then
    -- the permission was given or taken back: the other set of screens
    full = f
    page = 0
    if f then t_change = now end
    timer.every(full and POLL_MS or 1000)
    build()
    return
  end
  if now - last_paint >= paint_ms then
    last_paint = now
    paint()
  end
end

function app.on_close()
  closed = true
end

return app
