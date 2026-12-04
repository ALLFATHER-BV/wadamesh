-- GPS Status (Lua): what the GPS receiver itself reports.
--
-- The firmware's GPS page shows a position and a satellite count. This app reads
-- the receiver's own NMEA sentences and shows the rest, on five screens:
--   Fix     one tile per reading: fix type, satellites used and seen, position
--           (as decimal degrees, degrees and minutes, or degrees, minutes and
--           seconds: the button picks), grid locator, altitude, speed, course,
--           signal strength in short, the precision figures (DOP), time and date
--   SH    one bar per satellite, as long as its signal is strong and coloured
--           by strength; solid when the fix uses it, an outline when it does not.
--           Listed by system or strongest first: the button picks.
--           Only a satellite with a signal gets a bar; once it has one it
--           keeps it, empty, when its signal or the satellite itself goes
--   SV    the same bars upright, all the satellites at once, side by side.
--           The bars have no names: a cursor marks one satellite, whose name
--           and figures are spelled out above them. < and > move the cursor.
--           As on SH, a bar is kept once given, so the bars do not shift.
--           Under each bar a line has the colour of its system
--   Sky     where each satellite is, north at the top, the horizon at the edge
--   Raw     the latest sentence of each kind, as the receiver sent it
-- A satellite is named by a letter for its system and its number: G GPS,
-- R GLONASS, E Galileo, C BeiDou, J QZSS, I NavIC. SH and Sky spell out
-- the letters of the systems in view.
-- It is for telling apart a receiver that is silent, one that is talking but
-- sees no satellite (usually the antenna), and one that sees satellites too
-- weakly to use them.
--
-- It needs the "Use the I2C bus and raw GPS data" permission, which the device
-- asks for when the app first opens. Without it, or on a board that does not
-- hand raw GPS data to apps, only the Fix screen is shown, from the firmware's
-- own fix. Receive-only: nothing is transmitted or sent anywhere. The two
-- choices (position format, order of the satellites) are saved when changed.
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
-- Input: every control is a firmware button, so every board drives it the way
-- it drives the rest of the interface. On a board with a touch screen the app
-- also takes swipes: up or down turns the page, left or right changes screen
-- (the trackball and the arrow keys do the same there). On SV up and down
-- move the cursor, and a tap on a bar puts the cursor on it. A board without touch
-- gets no on_input, because the firmware would then hand its keys to the app
-- and they could no longer reach the buttons. The buttons stay
-- at the top: the page itself does not scroll, because the firmware would
-- scroll the buttons away with it. What does not fit is paged with < and >.
-- Where the width allows, each screen has its own button; elsewhere one button
-- steps through the screens.
local ui, sys, timer = wada.ui, wada.sys, wada.timer
local store = wada.store
local gps = wada.gps
local tr = sys.tr or function(x) return x end
local C = ui.colors
local WARN = C.warn or 0xE8A33D
local GOOD = C.good or C.accent
local BAD = C.bad or WARN
local BORDER = C.border or C.sub
local app = {}

local POLL_MS = 50                     -- how often the firmware's 8 sentences are read
local STALE_MS = 5000                  -- a sentence kind not seen this long is dropped
local QUIET_MS = 5000                  -- nothing new for this long is reported
local TOUCH_MS = 600                   -- a swipe this soon after a touch is the finger's
local SWIPE_GAP_MS = 250               -- one swipe can be reported twice: act on it once
local MAXE = 48                        -- sentence kinds kept
local SNR_FULL = 50                    -- dB-Hz that fills a signal bar
local SNR_WEAK, SNR_FAIR = 20, 30      -- below these a signal is weak, then fair
local CANVAS_MAX = 480                 -- largest canvas side the host allows (a limit, not a coordinate)
local VIEWS = { "fix", "signal", "sigv", "sky", "raw" }
local VIEW_NAME = { fix = tr("Fix"), signal = tr("SH"), sigv = tr("SV"), sky = tr("Sky"), raw = tr("Raw") }
-- one letter per satellite system: GPS, GLONASS, Galileo, BeiDou, QZSS, NavIC
local SYS_OF = { GP = "G", GL = "R", GA = "E", GB = "C", BD = "C", GQ = "J", GI = "I" }
local SYS_ID = { ["1"] = "G", ["2"] = "R", ["3"] = "E", ["4"] = "C", ["5"] = "J", ["6"] = "I" }
local SYS_RANK = { G = 1, R = 2, E = 3, C = 4, J = 5, I = 6, ["?"] = 7 }
-- SV draws a line under each bar in the colour of its system. Fixed colours:
-- the theme's own (good, warn, bad) already mean signal strength there. They
-- are far apart on purpose: blue, magenta, the text colour, yellow for the
-- four systems most seen, then cyan and orange.
local SYS_COLOR = { G = 0x2D7DFF, R = 0xFF2FD0, E = C.text, C = 0xFFE000, J = 0x00D5E0, I = 0xFF7A00 }
local SYS_NAME = { G = "GPS", R = "GLONASS", E = "Galileo", C = "BeiDou", J = "QZSS", I = "NavIC" }
local FIX_CAPS = { tr("Fix"), tr("Sats used / seen"), tr("Latitude"), tr("Longitude"), tr("Grid locator"),
                   tr("Altitude"), tr("Speed"), tr("Course"), tr("dB avg / top 4"), tr("DOP P / H / V"),
                   tr("Time (UTC)"), tr("Date") }
local FIX_BASIC = 8                    -- the tiles the firmware's own fix can fill
-- position formats: decimal degrees; degrees and minutes; degrees, minutes and seconds
local FMT_NAMES = { tr("Pos: DD"), tr("Pos: DM"), tr("Pos: DMS") }
local SORT_NAMES = { tr("Sort: sys"), tr("Sort: dB") }
local COMPASS = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }

local text_w = ui.text_w or function(s, size) return #s * ui.text_h(size) // 2 end

local W, H, M, G, PAD, BH, LH12, STROKE, RAD
local X0, CW                           -- the content column, capped on wide screens
local closed = false
local paint_ms, last_paint = 1000, 0
local view_i, page = 1, 0
local pages_now = 1                    -- pages on the screen as last painted
local touching, touch_ms, swipe_ms = false, nil, nil
local fmt_i, by_snr = 1, false         -- the position format; satellites strongest first
local opt_b                            -- the button that changes the one on show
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
local dot, dot_c                       -- the status dot beside the first line, and its colour
local tabs = false                     -- one button per screen, instead of one that steps
local rows, rows_n = {}, 1
local make_row                         -- makes row i of the current screen when it is first needed
local val_w, raw_w = 0, 0
local bar_w, bar_h = 0, 0
local sky_cv, sky_s, sky_ver, leg, leg_w, leg_long = nil, 0, -1, {}, 0, false
local key_l, key_w, key_ver = nil, 0, -1   -- the line that spells out the system letters
-- SV: the satellite under the cursor (by name, so the cursor stays on it when
-- the order changes) and its place in the list; the line about it; the cursor;
-- where the columns are, for a tap
local sel_k, sel_i = nil, 1
local info_l, info_w = nil, 0
local cur_p, cur_at, cur_c = nil, -1, nil
local sv_x, sv_y, sv_cw, sv_h, sv_ch, sv_bw, sv_by = 0, 0, 0, 0, 0, 0, 0
local sv_cw_min, sv_cap, sv_made = 1, 1, 0   -- narrowest column; most columns; columns made
local sv_mk, sv_mw, sv_my = 0, 0, 0    -- the cursor's height and width, and where it sits
local sv_lh, sv_ly = 0, 0              -- the system lines: their height, and where they sit
local info_dot, info_dot_c             -- beside the line about the satellite: its system's colour
local down_x, down_y, down_ms
-- SH and SV keep a bar for every satellite heard since the app was opened, so that the
-- bars do not shift when one sets: its name -> a stand-in with no signal
local EVER_MAX = 96
local ever, ever_n = {}, 0
local sv_sats, sv_sats_ver, sv_sats_by = {}, -1, nil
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
  -- whole degrees, and minutes in 1/100000
  return { d = tonumber(d) or 0, m5 = (tonumber(m) or 0) * 100000 + (tonumber(fr) or 0), h = hemi or "" }
end

-- The same from the firmware's millionths of a degree.
local function e6(v, pos, neg)
  if type(v) ~= "number" then return nil end
  v = math.floor(v)
  local h = pos
  if v < 0 then v, h = -v, neg end
  return { d = v // 1000000, m5 = v % 1000000 * 6, h = h }
end

-- A position as text, in the format chosen.
local function fmt_pos(c)
  if not c then return "-" end
  if fmt_i == 2 then
    local m4 = (c.m5 + 5) // 10                      -- minutes, in 1/10000
    if m4 > 599999 then m4 = 599999 end
    return string.format("%d %02d.%04d %s", c.d, m4 // 10000, m4 % 10000, c.h)
  elseif fmt_i == 3 then
    local s10 = (c.m5 % 100000 * 6 + 500) // 1000    -- seconds, in tenths
    if s10 > 599 then s10 = 599 end
    return string.format("%d %02d %02d.%d %s", c.d, c.m5 // 100000, s10 // 10, s10 % 10, c.h)
  end
  local u = (c.m5 + 3) // 6                          -- millionths of a degree
  if u > 999999 then u = 999999 end
  return string.format("%d.%06d %s", c.d, u, c.h)
end

-- The Maidenhead grid locator, six characters ("FN35gm"). Minutes in 1/1000
-- keep the sums inside 32 bits.
local function grid(lat, lon)
  if not lat or not lon then return nil end
  local la = lat.d * 60000 + lat.m5 // 100
  local lo = lon.d * 60000 + lon.m5 // 100
  if lat.h == "S" then la = -la end
  if lon.h == "W" then lo = -lo end
  la, lo = la + 90 * 60000, lo + 180 * 60000
  if la < 0 then la = 0 elseif la > 180 * 60000 - 1 then la = 180 * 60000 - 1 end
  if lo < 0 then lo = 0 elseif lo > 360 * 60000 - 1 then lo = 360 * 60000 - 1 end
  return string.char(65 + lo // 1200000, 65 + la // 600000,
                     48 + lo % 1200000 // 120000, 48 + la % 600000 // 60000,
                     97 + lo % 120000 // 5000, 97 + la % 60000 // 2500)
end

-- "123456.00", "031226" -> "12:34:56", "2026-12-03"
local function clock(t, d)
  local hh, mm, ss = (t or ""):match("^(%d%d)(%d%d)(%d%d)")
  if not hh then return nil end
  local dd, mo, yy = (d or ""):match("^(%d%d)(%d%d)(%d%d)$")
  return hh .. ":" .. mm .. ":" .. ss, dd and ("20" .. yy .. "-" .. mo .. "-" .. dd) or nil
end

local function filled(v)
  if v and v ~= "" then return v end
  return nil
end

local function sat_before(a, b)
  if a.rank ~= b.rank then return a.rank < b.rank end
  return a.id < b.id
end

-- Strongest first; a satellite with no signal figure last.
local function snr_before(a, b)
  local sa, sb = a.snr or -1, b.snr or -1
  if sa ~= sb then return sa > sb end
  return sat_before(a, b)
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
      if not m.time then m.time = (clock(f[2])) end
    elseif t == "RMC" then
      status = f[3]
      if not m.lat then m.lat = coord(f[4], f[5]) end
      if not m.lon then m.lon = coord(f[6], f[7]) end
      local kn_v = tonumber(f[8])
      if kn_v and not m.kmh then m.kmh = kn_v * 1.852 end
      m.course = tonumber(f[9]) or m.course
      local tm, dt = clock(f[2], f[10])
      m.time = tm or m.time
      m.date = dt or m.date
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
  for i = 1, ln do
    local r = list[i]
    -- a satellite the receiver lists without a signal has not been heard
    if r.snr and r.snr > 0 and not ever[r.k] and ever_n < EVER_MAX then
      ever[r.k] = { k = r.k, id = r.id, rank = r.rank, label = r.label, gone = true }
      ever_n = ever_n + 1
    end
  end
  -- the same satellites strongest first, and the signal in short: the average
  -- over the satellites in the fix (over all of them when none is), and over
  -- the four strongest
  local by = {}
  for i = 1, ln do by[i] = list[i] end
  table.sort(by, snr_before)
  m.by_snr = by
  local su, nu, sa, na, st, nt = 0, 0, 0, 0, 0, 0
  for i = 1, ln do
    local r = by[i]
    local sn = r.snr
    if sn and sn > 0 then
      sa, na = sa + sn, na + 1
      if r.used then su, nu = su + sn, nu + 1 end
      if nt < 4 then st, nt = st + sn, nt + 1 end
    end
  end
  if nu > 0 then m.sig_avg = (su + nu // 2) // nu
  elseif na > 0 then m.sig_avg = (sa + na // 2) // na end
  if nt > 0 then m.sig_top = (st + nt // 2) // nt end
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
  if m.fix then m.ok = m.fix >= 2 else m.ok = ((q and q > 0) or status == "A") and true or false end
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
    m.ok = true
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

-- The colour of a signal strength, shared by the bars and the sky.
local function sig_color(snr)
  if not snr or snr <= 0 then return C.sub end
  if snr < SNR_WEAK then return BAD end
  if snr < SNR_FAIR then return WARN end
  return GOOD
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
  if not got then return tr("No data: GPS on? Savers off?") end
  if now - t_change > QUIET_MS then
    return string.format(tr("Quiet %s: turn the savers off"), fmt_ago(now - t_change))
  end
  return nil
end

-- The first line: a dot (green with a fix, amber without, red when the receiver
-- is silent) and what the screen sums up to, or what is wrong.
local function head_line(now, pages, body)
  local bad = trouble(now)
  local s = bad or body
  if pages > 1 then s = string.format("%d/%d  %s", page + 1, pages, s) end
  if not tabs and full then s = VIEW_NAME[view()] .. ": " .. s end
  put(sum_l, fit(s, sum_w, 12))
  tint(sum_l, bad and WARN or C.text)
  if dot then
    local c = (bad and full) and BAD or (model.ok and GOOD or WARN)
    if dot_c ~= c then dot_c = c; dot:color(c, c) end
  end
end

local function clamp_page(count)
  local pages = math.max(1, (count + rows_n - 1) // rows_n)
  pages_now = pages
  if page > pages - 1 then page = pages - 1 end
  if page < 0 then page = 0 end
  return pages
end

local function paint_fix(now)
  local m = model
  local v = {}
  v[1] = m.fixtext or "-"
  v[2] = m.basic and tostring(m.used_n) or string.format("%d / %d", m.used_n, #m.sats)
  v[3] = fmt_pos(m.lat)
  v[4] = fmt_pos(m.lon)
  v[5] = grid(m.lat, m.lon) or "-"
  v[6] = m.alt or "-"
  v[7] = m.kmh and string.format("%.1f km/h", m.kmh) or "-"
  if m.course then
    local deg = math.floor(m.course + 0.5) % 360
    v[8] = string.format("%d %s", deg, COMPASS[(deg * 2 + 45) // 90 % 8 + 1])
  else
    v[8] = "-"
  end
  local count = FIX_BASIC
  local body = v[1]
  if not m.basic then
    if m.sig_avg or m.sig_top then
      v[9] = (m.sig_avg or "-") .. " / " .. (m.sig_top or "-")
    else
      v[9] = "-"
    end
    if m.pdop then
      v[10] = m.pdop .. " / " .. (m.hdop or "-") .. " / " .. (m.vdop or "-")
    else
      v[10] = m.hdop and ("- / " .. m.hdop .. " / -") or "-"
    end
    v[11] = m.time or "-"
    v[12] = m.date or "-"
    count = #FIX_CAPS
    body = got and string.format(tr("Updated %s ago"), fmt_ago(now - t_change)) or tr("Waiting for the receiver")
  end
  local pages = clamp_page(count)
  head_line(now, pages, body)
  for i = 1, rows_n do
    local k = page * rows_n + i
    local row = rows[i] or (k <= count and make_row(i))
    if row then
      if k <= count then
        local cap = FIX_CAPS[k]
        if k == 2 and m.basic then cap = tr("Sats used") end
        put(row.name, fit(cap, val_w, 12))
        put(row.val, fit(v[k], val_w, row.size))
        tint(row.val, k == 1 and (m.ok and GOOD or WARN) or C.text)
      else
        put(row.name, ""); put(row.val, "")
      end
      -- a tile past the last reading, on the last page, goes the colour of the page
      local on = k <= count
      if row.tile and row.on ~= on then
        row.on = on
        if on then row.tile:color(C.panel, BORDER) else row.tile:color(C.bg, C.bg) end
      end
    end
  end
end

-- The satellites SH and SV show, in the order on show: those heard (the receiver also
-- lists satellites it expects and gets no signal from: those get no bar), and
-- a stand-in for each one heard earlier and not in view now. Made once per change.
local function sat_list()
  if sv_sats_ver == ver and sv_sats_by == by_snr then return sv_sats end
  local t, n, here = {}, 0, {}
  local sats = model.sats or {}
  for i = 1, #sats do
    local r = sats[i]
    if ever[r.k] or (r.snr and r.snr > 0) then
      n = n + 1; t[n] = r
      here[r.k] = true
    end
  end
  for k, g in pairs(ever) do
    if not here[k] then n = n + 1; t[n] = g end
  end
  table.sort(t, by_snr and snr_before or sat_before)
  sv_sats, sv_sats_ver, sv_sats_by = t, ver, by_snr
  return t
end

-- A signal bar is two panels: its track, and on it the bar. The bar is solid
-- when the fix uses the satellite and an outline when it is only seen, so the
-- two can be told apart without colour (on e-paper). A row with no satellite
-- shrinks both and gives them the background colour.
local function set_bar(row, r)
  if not row.fill then return end
  local w, c, st = 0, C.sub, -1
  if r then
    c = sig_color(r.snr)
    if r.snr and r.snr > 0 then
      w = bar_w * r.snr // SNR_FULL
      if w > bar_w then w = bar_w end
      if w < bar_h then w = bar_h end                -- at least a dot
    end
    st = w * 16 + (r.used and 8 or 0) + (c == GOOD and 1 or c == WARN and 2 or c == BAD and 3 or 0)
  end
  if row.st == st then return end
  row.st = st
  if not r then
    row.track:size(1, bar_h); row.track:color(C.bg, C.bg)
    row.fill:size(1, bar_h); row.fill:color(C.bg, C.bg)
    return
  end
  row.track:size(bar_w, bar_h); row.track:color(C.panel, BORDER)
  if w > 0 then
    row.fill:size(w, bar_h)
    if r.used then row.fill:color(c, c) else row.fill:color(C.panel, c) end
  else
    row.fill:size(1, bar_h); row.fill:color(BORDER, BORDER)
  end
end

-- What the first letter of a satellite's name stands for, for the systems in
-- view: "G=GPS  R=GLONASS". Before any satellite is seen, all of them.
local function prefix_key()
  local seen, t, n = {}, {}, 0
  local sats = model.sats
  for i = 1, #sats do
    local s = sats[i].label:sub(1, 1)
    if not seen[s] then
      seen[s] = true
      n = n + 1
      t[n] = s .. "=" .. (SYS_NAME[s] or tr("other"))
    end
  end
  if n == 0 then return "G=GPS  R=GLONASS  E=Galileo  C=BeiDou  J=QZSS  I=NavIC" end
  return table.concat(t, "  ")
end

local function paint_key()
  if key_l and key_ver ~= ver then
    key_ver = ver
    put(key_l, fit(prefix_key(), key_w, 12))
  end
end

local function count_line(m)
  return string.format(tr("%d used, %d in view"), m.used_n, #m.sats)
end

local function signal_line(m)
  if not m.sig_avg then return count_line(m) end
  return string.format(tr("%d used, %d in view, avg %d dB"), m.used_n, #m.sats, m.sig_avg)
end

local function paint_signal(now)
  local m = model
  local sats = sat_list()
  local pages = clamp_page(#sats)
  head_line(now, pages, signal_line(m))
  paint_key()
  for i = 1, rows_n do
    local r = sats[page * rows_n + i]
    local row = rows[i] or (r and make_row(i))
    if not row then
      -- nothing to show and nothing made yet
    elseif r then
      put(row.name, r.label)
      tint(row.name, r.used and C.text or C.sub)
      put(row.snr, r.snr and tostring(r.snr) or "-")
      tint(row.snr, r.used and C.text or C.sub)
      if row.el then
        put(row.el, r.el and tostring(r.el) or "-")
        put(row.az, r.az and tostring(r.az) or "-")
      end
      set_bar(row, r)
    else
      put(row.name, ""); put(row.snr, "")
      if row.el then put(row.el, ""); put(row.az, "") end
      set_bar(row, nil)
    end
  end
end

-- An upright bar, made like a lying one: a track and on it the bar, which
-- stands on the bottom of the track.
local function set_vbar(col, r)
  if not col.fill then return end
  local h, c, st = 0, C.sub, -1
  if r then
    c = sig_color(r.snr)
    if r.snr and r.snr > 0 then
      h = sv_ch * r.snr // SNR_FULL
      if h > sv_ch then h = sv_ch end
      if h < sv_bw then h = sv_bw end                -- at least a dot
    end
    st = h * 16 + (r.used and 8 or 0) + (c == GOOD and 1 or c == WARN and 2 or c == BAD and 3 or 0)
  end
  if col.st == st then return end
  col.st = st
  if not r then
    col.track:size(sv_bw, 1); col.track:color(C.bg, C.bg)
    col.fill:pos(col.x, sv_by); col.fill:size(sv_bw, 1); col.fill:color(C.bg, C.bg)
    return
  end
  col.track:size(sv_bw, sv_ch); col.track:color(C.panel, BORDER)
  if h > 0 then
    col.fill:pos(col.x, sv_by + sv_ch - h)
    col.fill:size(sv_bw, h)
    if r.used then col.fill:color(c, c) else col.fill:color(C.panel, c) end
  else
    col.fill:pos(col.x, sv_by + sv_ch - 1)
    col.fill:size(sv_bw, 1); col.fill:color(BORDER, BORDER)
  end
end

local function paint_sigv(now)
  local m = model
  local sats = sat_list()
  local n = #sats
  -- the cursor stays on its satellite; when that one is gone, on its place
  local idx
  if sel_k then
    for i = 1, n do
      if sats[i].k == sel_k then idx = i; break end
    end
  end
  if not idx then idx = math.max(1, math.min(sel_i, n)) end
  sel_i = idx
  local cur = sats[idx]
  sel_k = cur and cur.k or nil
  -- every satellite gets a column, and together the columns take the whole
  -- width: the more there are, the narrower. Only past the narrowest a column
  -- can be are they paged, and then the page follows the cursor.
  local cols = math.max(1, math.min(n, sv_cap))
  local cw = math.max(sv_cw_min, CW // cols)
  if cw ~= sv_cw or cols ~= rows_n then
    sv_cw, rows_n = cw, cols
    sv_bw = math.max(1, cw - math.max(1, cw // 4))
    sv_x = X0
    sv_mw = math.min(cw, math.max(sv_bw, sv_mk))
    for i = 1, sv_made do
      local col = rows[i]
      col.x = sv_x + (i - 1) * CW // cols + (cw - sv_bw) // 2
      col.st = nil
      if col.track then
        col.track:pos(col.x, sv_by)
        local lx = sv_x + (i - 1) * CW // cols
        col.line:pos(lx, sv_ly)
        col.line:size(math.max(1, sv_x + i * CW // cols - lx), sv_lh)
      end
    end
    cur_at = -1
  end
  local pages = math.max(1, (n + rows_n - 1) // rows_n)
  pages_now = pages
  page = (idx - 1) // rows_n
  head_line(now, pages, signal_line(m))
  if info_l then
    local s = tr("No satellite heard yet")
    -- the system by its name, "GLONASS 12": this screen has no line for the letters
    local sys_n = cur and SYS_NAME[cur.label:sub(1, 1)]
    local name = cur and (sys_n and string.format("%s %02d", sys_n, cur.id) or cur.label)
    if cur and cur.gone then
      s = name .. "  " .. tr("not in view now")
    elseif cur then
      s = string.format("%s  %s dB  %s %s  %s %s  %s", name, cur.snr or "-",
                        tr("El"), cur.el or "-", tr("Az"), cur.az or "-",
                        cur.used and tr("in the fix") or tr("seen only"))
    end
    put(info_l, fit(s, info_w, 12))
    if info_dot then
      local c = cur and (SYS_COLOR[cur.label:sub(1, 1)] or C.sub) or C.bg
      if info_dot_c ~= c then info_dot_c = c; info_dot:color(c, c) end
    end
  end
  -- the cursor has the colour of the system line above it
  local at = cur and (idx - 1) % rows_n or -1
  local cc = cur and (SYS_COLOR[cur.label:sub(1, 1)] or C.sub) or C.bg
  if cur_p and (cur_at ~= at or cur_c ~= cc) then
    cur_at, cur_c = at, cc
    if at >= 0 then
      cur_p:pos(sv_x + at * CW // rows_n + (sv_cw - sv_mw) // 2, sv_my)
      cur_p:size(sv_mw, sv_mk); cur_p:color(cc, cc)
    else
      cur_p:size(1, 1); cur_p:color(C.bg, C.bg)
    end
  end
  for i = 1, math.max(rows_n, sv_made) do
    local r = i <= rows_n and sats[page * rows_n + i] or nil
    local col = rows[i] or (r and make_row(i))
    if col then
      set_vbar(col, r)
      -- under the bar, its system's colour: side by side, the lines of one
      -- system run into one
      if col.line then
        local c = r and (SYS_COLOR[r.label:sub(1, 1)] or C.sub) or C.bg
        if col.lc ~= c then col.lc = c; col.line:color(c, c) end
      end
    end
  end
end

-- The sky: north at the top, the horizon at the outer circle, straight up at the
-- centre, with circles at 30 and 60 degrees. A satellite the fix uses is a disc,
-- any other a ring, both in the colour of its signal strength.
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
    cv:text(c - text_w("N", 12) // 2, 0, "N", C.accent, 12)
    cv:text(c - text_w("S", 12) // 2, S - LH12, "S", C.sub, 12)
    cv:text(0, c - LH12 // 2, "W", C.sub, 12)
    cv:text(S - text_w("E", 12), c - LH12 // 2, "E", C.sub, 12)
  end
  local dr = math.max(2, S // 40)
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
      cv:circle(x, y, dr, sig_color(r.snr))
      if not r.used then cv:circle(x, y, hole, C.bg) end
      if names then
        cv:text(x + dr + STROKE, y - LH12 // 2, r.label, r.used and C.text or C.sub, 12)
      end
    end
  end
end

local function paint_sky(now)
  local m = model
  head_line(now, 1, count_line(m))
  paint_key()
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
    elseif n > 1 then
      -- one line per system, then what a disc and a ring mean where there is room
      local line, dim, ln = {}, {}, 0
      for i = 1, #order do
        local s = order[i]
        ln = ln + 1
        line[ln] = string.format("%s %d/%d", leg_long and (s .. "=" .. (SYS_NAME[s] or tr("other"))) or s,
                                 used[s], seen[s])
      end
      if ln + 2 <= n then
        ln = ln + 1; line[ln], dim[ln] = tr("Disc: in the fix"), true
        ln = ln + 1; line[ln], dim[ln] = tr("Ring: seen only"), true
      end
      for i = 1, n do
        put(leg[i], line[i] and fit(line[i], leg_w, 12) or "")
        tint(leg[i], dim[i] and C.sub or C.text)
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
  elseif v == "sigv" then paint_sigv(now)
  elseif v == "sky" then paint_sky(now)
  elseif v == "raw" then paint_raw(now)
  else paint_fix(now) end
end

local function show(i)
  view_i = i
  page = 0
  build()
end

-- The button beside the first line. On Fix it steps through the position
-- formats, on SH and SV it switches between by system and strongest first. The
-- choice is saved, here on the press and nowhere else.
local function keep(key, n)
  if store and store.set then pcall(store.set, key, n) end
end

local function next_format()
  fmt_i = fmt_i % #FMT_NAMES + 1
  keep("fmt", fmt_i)
  if opt_b then opt_b:set(FMT_NAMES[fmt_i]) end
  paint()
end

local function next_order()
  by_snr = not by_snr
  keep("sort", by_snr and 1 or 0)
  if opt_b then opt_b:set(SORT_NAMES[by_snr and 2 or 1]) end
  page = 0
  paint()
end

-- < and >: the next or the previous page, going round at either end. On SV
-- they move the cursor to the next or the previous satellite instead, and the
-- page follows it.
local function turn(d)
  if view() == "sigv" then
    local sats = sat_list()
    local n = #sats
    if n > 0 then
      sel_i = (sel_i - 1 + d) % n + 1
      sel_k = sats[sel_i].k
    end
    paint()
    return
  end
  page = page + d
  if page < 0 then page = 1000 end                 -- clamped to the last page when painted
  if d > 0 and page >= pages_now then page = 0 end
  paint()
end

-- The fix as tiles: a small caption over a larger value. As many columns as
-- hold a longitude at the largest value size that leaves two.
local function build_fix(y)
  local count = #FIX_CAPS
  local sample = "000 00.0000 W"                   -- the widest a position gets
  local cols, size = 1, 16
  for _, sz in ipairs({ 24, 16, 14 }) do
    local n = (CW + G) // (text_w(sample, sz) + 2 * PAD + G)
    if n >= 2 then cols, size = math.min(n, 3), sz; break end
  end
  local tw = (CW - (cols - 1) * G) // cols
  local th = PAD + LH12 + ui.text_h(size) + PAD
  local step = th + G
  val_w = tw - 2 * PAD
  rows_n = math.max(1, (H - y - M) // step) * cols
  make_row = function(i)
    local x = X0 + (i - 1) % cols * (tw + G)
    local ty = y + (i - 1) // cols * step
    local tile = ui.panel and ui.panel(x, ty, tw, th, C.panel, RAD) or nil
    rows[i] = {
      tile = tile,
      name = ui.label("", x + PAD, ty + PAD, 12, C.sub),
      val = ui.label("", x + PAD, ty + PAD + LH12, size, C.text, true),
      size = size,
    }
    return rows[i]
  end
end

local function build_signal(y)
  -- columns, right to left: azimuth and elevation (when there is room), strength
  local wide = CW >= text_w("0", 12) * 34
  local w_az = math.max(text_w("359", 12), text_w(tr("Az"), 12)) + PAD
  local w_el = math.max(text_w("90", 12), text_w(tr("El"), 12)) + PAD
  local w_snr = math.max(text_w("99", 12), text_w("dB", 12)) + PAD
  local w_name = text_w("G000", 12) + G
  local x = X0 + CW - PAD
  local x_az, x_el
  if wide then
    x = x - w_az; x_az = x
    x = x - w_el; x_el = x
  end
  x = x - w_snr; local x_snr = x
  local x_name = X0 + PAD
  local x_bar = x_name + w_name
  bar_w = x_snr - x_bar - G
  bar_h = math.max(3, LH12 * 2 // 3)
  local bars = ui.panel and bar_w >= 2 * bar_h     -- no bars on firmware without panels
  local round = bar_h // 2

  local function hd(s, hx, w)
    local l = ui.label(s, hx, y, 12, C.sub)
    l:width(w, "right")
  end
  ui.label(tr("Sat"), x_name, y, 12, C.sub)
  hd("dB", x_snr, w_snr)
  if wide then hd(tr("El"), x_el, w_el); hd(tr("Az"), x_az, w_az) end
  y = y + LH12 + G

  -- the last line of the page spells out the system letters
  local step = LH12 + G
  local room = H - y - M
  if room >= 3 * step then
    room = room - step
    key_w = CW - 2 * PAD
    key_l = ui.label("", x_name, H - M - LH12, 12, C.sub)
  end
  rows_n = math.max(1, math.min(24, room // step))
  make_row = function(i)
    local ry = y + (i - 1) * step
    local row = {}
    row.name = ui.label("", x_name, ry, 12, C.text)
    if bars then
      local by = ry + (LH12 - bar_h) // 2
      row.track = ui.panel(x_bar, by, 1, bar_h, C.bg, round)
      row.fill = ui.panel(x_bar, by, 1, bar_h, C.bg, round)
    end
    row.snr = ui.label("", x_snr, ry, 12, C.text); row.snr:width(w_snr, "right")
    if wide then
      row.el = ui.label("", x_el, ry, 12, C.sub); row.el:width(w_el, "right")
      row.az = ui.label("", x_az, ry, 12, C.sub); row.az:width(w_az, "right")
    end
    rows[i] = row
    return row
  end
end

-- Upright bars, all the satellites at once: a line about the satellite under
-- the cursor (with a square in the colour of its system), the bars, under each
-- a line in the colour of its system, and the cursor under one of them. The bars carry no
-- names, so that all of them fit: the line about the satellite has the name,
-- with the system spelled out.
local function build_sigv(y)
  local room = H - y - M
  local ix = X0 + PAD
  info_dot, info_dot_c = nil, nil
  if ui.panel then
    local d = math.max(4, LH12 // 2)
    info_dot = ui.panel(ix, y + (LH12 - d) // 2, d, d, C.bg, 0)
    info_dot:color(C.bg, C.bg)
    ix = ix + d + G
  end
  info_w = X0 + CW - PAD - ix
  info_l = ui.label("", ix, y, 12, C.text, true)
  y = y + LH12 + G
  room = room - LH12 - G
  local cg = math.max(1, G // 2)
  sv_mk = math.max(3, G)
  sv_lh = math.max(3, G)
  sv_cw_min = 3 * STROKE
  sv_cap = math.max(1, math.min(64, CW // sv_cw_min))
  sv_cw, sv_made, rows_n = 0, 0, 1                 -- laid out when first painted
  sv_y = y
  sv_h = math.max(room, sv_lh + sv_mk + 3 * cg + 2)
  sv_ch = sv_h - sv_lh - sv_mk - 3 * cg
  sv_by = y
  sv_ly = y + sv_ch + cg
  sv_my = sv_ly + sv_lh + cg
  local bars = ui.panel and true or false          -- no bars on firmware without panels
  if not bars then
    ui.label(fit(tr("No bars on this firmware"), info_w, 12), X0 + PAD, y, 12, C.sub)
  else
    cur_p = ui.panel(X0, sv_my, 1, 1, C.bg, sv_mk // 2)
    cur_p:color(C.bg, C.bg)
  end
  make_row = function(i)
    local col = { x = sv_x + (i - 1) * CW // rows_n + (sv_cw - sv_bw) // 2 }
    if bars then
      col.track = ui.panel(col.x, sv_by, sv_bw, 1, C.bg, RAD)
      col.fill = ui.panel(col.x, sv_by, sv_bw, 1, C.bg, RAD)
      local lx = sv_x + (i - 1) * CW // rows_n
      col.line = ui.panel(lx, sv_ly, math.max(1, sv_x + i * CW // rows_n - lx), sv_lh, C.bg, 0)
      col.line:color(C.bg, C.bg)
    end
    rows[i] = col
    sv_made = i
    return col
  end
end

local function build_sky(y)
  rows_n = 1
  leg, sky_cv, sky_ver = {}, nil, -1
  if not ui.canvas then return end
  local room = H - y - M
  local S = math.min(CW, room, CANVAS_MAX)
  local box = S
  if S < 4 * LH12 then                             -- no room for a sky
    ui.label(fit(tr("No room for the sky on this screen"), CW - 2 * PAD, 12), X0 + PAD, y, 12, C.sub)
    return
  end
  local bx = X0 + (CW - box) // 2
  local side = CW - box - PAD
  if side >= text_w("G 00/00", 12) then
    -- wide screen: the sky on the left, one line per satellite system beside it
    bx = X0
    leg_w = side
    leg_long = text_w("R=GLONASS 00/00", 12) <= side
    local n = math.min(8, room // (LH12 + G))
    for i = 1, n do
      leg[i] = ui.label("", X0 + box + PAD, y + (i - 1) * (LH12 + G), 12, C.text)
    end
  elseif room - box >= LH12 + G then
    -- tall screen: all the systems on one line under it
    leg_w, leg_long = CW - 2 * PAD, false
    leg[1] = ui.label("", X0 + PAD, y + box + G, 12, C.sub)
    if room - box >= 2 * (LH12 + G) then           -- and the system letters under that
      key_w = leg_w
      key_l = ui.label("", X0 + PAD, y + box + G + LH12 + G, 12, C.sub)
    end
  end
  sky_s = S
  sky_cv = ui.canvas(S, S)
  if sky_cv then sky_cv:pos(bx, y) end
end

local function build_raw(y)
  raw_w = CW - 2 * PAD
  for _, e in pairs(ent) do e.lines = nil end      -- cut for this width
  local step = LH12 + 1
  rows_n = math.max(1, math.min(24, (H - y - M) // step))
  make_row = function(i)
    rows[i] = { name = ui.label("", X0 + PAD, y + (i - 1) * step, 12, C.text) }
    return rows[i]
  end
end

build = function()
  if ui.clear then ui.clear() end
  rows, shown, colr = {}, {}, {}
  dot, dot_c = nil, nil
  key_l, key_ver = nil, -1
  info_l, cur_p, cur_at, cur_c = nil, nil, -1, nil
  local v = view()
  local y = M
  if ui.scroll then ui.scroll(false) end           -- a scrolling page would take the buttons with it
  page = 0

  -- the buttons. Older firmware cannot swap screens, and then there is only Fix.
  local n = #VIEWS
  local paged = v ~= "sky"                         -- the sky is one picture
  local nav_w = 2 * BH + G                         -- < and >, each square, for a finger
  local tw = (CW - nav_w - n * G) // n
  tabs = full and ui.clear and true or false
  for i = 1, n do
    if text_w(VIEW_NAME[VIEWS[i]], 16) + PAD > tw then tabs = false end
  end
  if tabs then
    -- one button per screen, a line under the one on show, < and > at the right
    for i = 1, n do
      ui.button(VIEW_NAME[VIEWS[i]], X0 + (i - 1) * (tw + G), y, tw, BH, function() show(i) end)
    end
    if paged then
      ui.button("<", X0 + CW - nav_w, y, BH, BH, function() turn(-1) end)
      ui.button(">", X0 + CW - BH, y, BH, BH, function() turn(1) end)
    end
    y = y + BH
    if ui.panel then
      local lh = math.max(2, G // 2)
      y = y + math.max(1, G // 2)
      local line = ui.panel(X0 + (view_i - 1) * (tw + G) + PAD, y, tw - 2 * PAD, lh, C.accent, lh // 2)
      line:color(C.accent, C.accent)
      y = y + lh
    end
    y = y + G
  else
    local labels, acts = {}, {}
    if full and ui.clear then
      labels[1], acts[1] = tr("View"), function() show(view_i % n + 1) end
    end
    if paged then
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
    if #labels > 0 then y = y + BH + G end
  end

  -- the status line: a dot, then what the screen sums up to. Fix, SH and SV
  -- have a switch of their own, at the right of the line where both fit and on
  -- a line of its own where they do not.
  local names, now_i, act
  if v == "fix" then names, now_i, act = FMT_NAMES, fmt_i, next_format
  elseif v == "signal" or v == "sigv" then names, now_i, act = SORT_NAMES, by_snr and 2 or 1, next_order end
  local bw, beside = 0, false
  if names then
    for i = 1, #names do bw = math.max(bw, text_w(names[i], 16)) end
    bw = math.min(bw + 2 * PAD, CW)
    beside = CW - bw - G - 2 * PAD >= text_w("0", 12) * 16
  end
  local row_h = beside and BH or LH12
  local ty = y + (row_h - LH12) // 2
  local sx = X0 + PAD
  if ui.panel then
    local d = math.max(4, LH12 // 2)
    dot = ui.panel(sx, ty + (LH12 - d) // 2, d, d, C.sub, d // 2)
    sx = sx + d + G
  end
  sum_w = X0 + CW - PAD - sx - (beside and bw + G or 0)
  sum_l = ui.label("", sx, ty, 12, C.text)
  opt_b = nil
  if beside then opt_b = ui.button(names[now_i], X0 + CW - bw, y, bw, BH, act) end
  y = y + row_h + G
  if names and not beside then
    opt_b = ui.button(names[now_i], X0, y, bw, BH, act)
    y = y + BH + G
  end

  if v == "signal" then build_signal(y)
  elseif v == "sigv" then build_sigv(y)
  elseif v == "sky" then build_sky(y)
  elseif v == "raw" then build_raw(y)
  else build_fix(y) end
  last_paint = sys.millis()
  paint()
end

-- ---- input, on touch boards only --------------------------------------------
-- Up and down turn the page, left and right change screen. The firmware reports
-- a finger's swipe, the trackball and the arrow keys alike, but they mean
-- opposite things: a finger drags the content (swipe up for what is below),
-- the ball and the keys point at where to go (down for what is below). A swipe
-- during or just after a touch on the page is taken to be the finger's.
-- On SV up and down move the cursor, and a tap on a bar (a press and a
-- release at about the same place, with no swipe between) puts the cursor there.
local function tap(x, y)
  if view() ~= "sigv" or type(x) ~= "number" or type(y) ~= "number" then return end
  if sv_cw < 1 or y < sv_y or y >= sv_y + sv_h or x < sv_x then return end
  local i = (math.floor(x) - sv_x) * rows_n // CW + 1
  if i > rows_n then return end
  local sats = sat_list()
  local k = page * rows_n + i
  if not sats[k] then return end
  sel_i, sel_k = k, sats[k].k
  paint()
end

local function on_input(ev)
  if closed or type(ev) ~= "table" then return end
  local now = sys.millis()
  local t = ev.type
  if t == "down" or t == "up" then
    -- the select key arrives as a tap at the centre of the page: not a finger
    if ev.x == W // 2 and ev.y == H // 2 then return end
    touching, touch_ms = t == "down", now
    if t == "down" then
      down_x, down_y, down_ms = ev.x, ev.y, now
    elseif down_x and type(ev.x) == "number" and type(ev.y) == "number"
        and not (swipe_ms and swipe_ms >= down_ms)
        and math.abs(ev.x - down_x) < BH and math.abs(ev.y - down_y) < BH then
      down_x = nil
      tap(ev.x, ev.y)
    end
    return
  end
  local dir, finger
  if t == "swipe" then
    dir = ev.dir
    finger = touching or (touch_ms ~= nil and now - touch_ms < TOUCH_MS)
  elseif t == "key" then
    dir = ev.key
  end
  local d
  if dir == "up" or dir == "left" then d = -1
  elseif dir == "down" or dir == "right" then d = 1
  else return end
  if swipe_ms and now - swipe_ms < SWIPE_GAP_MS then return end
  swipe_ms = now
  if finger then d = -d end
  if dir == "up" or dir == "down" then
    local v = view()
    if v == "sigv" or (v ~= "sky" and pages_now > 1) then turn(d) end
  elseif full and ui.clear then
    show((view_i - 1 + d) % #VIEWS + 1)
  end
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
  RAD = math.max(2, LH12 // 3)                     -- corner radius of a tile
  CW = math.min(W - 2 * M, text_w("0", 12) * 60)   -- cap the column on wide screens
  X0 = (W - CW) // 2
  local caps = sys.caps and sys.caps() or {}
  -- e-paper redraws are slow and visible: repaint less often there
  paint_ms = caps.epaper and 5000 or 1000
  if caps.touch then app.on_input = on_input end
  -- the two choices saved on an earlier run
  if store and store.get then
    local ok, n = pcall(store.get, "fmt", 1)
    n = ok and math.tointeger(tonumber(n) or 1) or 1
    if n and n >= 1 and n <= #FMT_NAMES then fmt_i = n end
    ok, n = pcall(store.get, "sort", 0)
    by_snr = ok and tonumber(n) == 1
  end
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
