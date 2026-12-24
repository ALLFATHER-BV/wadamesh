-- Link Calc v1.1 — WADAMESH Lua app (API v1, Lua 5.4, GPL-3.0)
-- Offline repeater siting & RF calculator for T-Deck Plus and other WADAMESH boards.
--
-- Five tabs:
--   Link   : Great-circle distance, bearing, radio horizon, Earth bulge,
--            1st Fresnel zone (F1 & 60% clearance) + smooth-Earth profile chart.
--   Budget : LoRa RF link budget (FSPL, EIRP, SX1262 sensitivity, fade margin,
--            max LOS range, AN1200.13 packet airtime) + regional presets.
--   Map    : Visual A->B LOS line over offline OSM/PMTiles cache; tap anywhere
--            on the map to relocate Point A or Point B.
--   Ant    : Wavelength & element cut lengths (1/4 GP, 1/2 dipole, 5/8 wave)
--            with diagram + coax feedline loss calculator (applies to Budget).
--   Solar  : Off-grid repeater battery autonomy & solar panel sizing.
--
-- 1.1: on boards without touch (ThinkNode M9, T-LoRa Pager) the cursor walks the buttons
--   and lists; on the Map tab the D-pad pans, Enter puts point A or B in the middle of
--   the map, and 1 to 5 open the other tabs.
--
-- Zero TX permissions required (read-only radio/GPS/contact access).
-- Install: copy linkcalc.lua + linkcalc.json to /meshcomod/apps/ on the SD card
-- (or /apps/ on internal-storage boards).

local ui, sys, store, mesh = wada.ui, wada.sys, wada.store, wada.mesh
local geo = wada.geo
local tr = (sys and sys.tr) or function(s) return s end
local C = ui.colors

local PANEL  = C.panel  or 0x15181B
local BORDER = C.border or 0x2F3844
local WARN   = C.warn   or 0xE8A33D
local BG     = C.bg     or 0x0B0E11
local TEXT   = C.text   or 0xF1F5F9
local SUB    = C.sub    or 0x94A3B8
local ACCENT = C.accent or 0x4F9DF7
local GOOD   = C.good   or 0x53C06B
local BAD    = C.bad    or 0xE55353

local app = {}

-- Constants
local C_LIGHT = 299.792458   -- m * MHz (speed of light / 1e6)
local R_EARTH = 6371000.0    -- mean Earth radius in metres
local RAD     = math.pi / 180.0
local NF_DB   = 6.0          -- typical SX1262 receiver noise figure (dB)

-- Semtech SX126x demodulation SNR thresholds (dB)
local SF_SNR = {
  [5] = -2.5, [6] = -5.0, [7] = -7.5, [8] = -10.0,
  [9] = -12.5, [10] = -15.0, [11] = -17.5, [12] = -20.0,
}

local BW_LIST = { 7.8, 10.4, 15.6, 20.8, 31.25, 41.7, 62.5, 125, 250, 500 }
local CR_LIST = { 1, 2, 3, 4 } -- 4/5 .. 4/8

-- Coax attenuation models: dB per 100 m = k1 * sqrt(f_MHz) + k2 * f_MHz
-- Fitted to standard manufacturer specs across 100-1000 MHz
local COAX = {
  { name = "RG174",  k1 = 2.15,  k2 = 0.032  }, -- ~92 dB/100m @ 868 MHz
  { name = "RG316",  k1 = 2.00,  k2 = 0.025  }, -- ~80 dB/100m @ 868 MHz
  { name = "RG58",   k1 = 1.25,  k2 = 0.014  }, -- ~49 dB/100m @ 868 MHz
  { name = "LMR195", k1 = 0.96,  k2 = 0.0085 }, -- ~35.7 dB/100m @ 868 MHz
  { name = "LMR240", k1 = 0.69,  k2 = 0.0052 }, -- ~24.8 dB/100m @ 868 MHz
  { name = "LMR400", k1 = 0.34,  k2 = 0.0029 }, -- ~12.5 dB/100m @ 868 MHz
}

local RF_PRESETS = {
  { id = "UK/EU", freq = 869.618, bw = 62.5, sf = 8,  tx = 22, cr = 1 },
  { id = "EU868", freq = 869.525, bw = 250,  sf = 11, tx = 22, cr = 1 },
  { id = "US915", freq = 910.525, bw = 62.5, sf = 7,  tx = 22, cr = 1 },
  { id = "433",   freq = 433.875, bw = 62.5, sf = 9,  tx = 10, cr = 1 },
}

local NODE_PRESETS = {
  { id = "nRF52",  rx = 11,  tx = 110, duty = 3 },
  { id = "T114",   rx = 14,  tx = 115, duty = 3 },
  { id = "ESP32",  rx = 52,  tx = 145, duty = 3 },
  { id = "T-Deck", rx = 110, tx = 180, duty = 3 },
}

-- Application state
local S = {
  tab = "link", -- link | budget | map | ant | solar | pick
  pick_slot = "A",
  pick_return = "link",
  tap_slot = "B",
  -- Endpoints (micro-degrees kept exact for 32-bit Lua)
  a_name = "Site A",
  a_lat6 = 0,
  a_lon6 = 0,
  a_has  = false,
  b_name = "Site B",
  b_lat6 = 0,
  b_lon6 = 0,
  b_has  = false,
  manual_km = 10.0,
  use_manual = true,
  h1 = 5.0,    -- mast height A (m)
  h2 = 12.0,   -- mast height B (m)
  e1 = 15.0,   -- ground elevation A (m)
  e2 = 85.0,   -- ground elevation B (m)
  k_factor = 4.0 / 3.0, -- 1.3333 RF standard, 1.0 optical
  -- Radio / Link budget
  freq = 869.618,
  bw = 62.5,
  sf = 8,
  cr = 1,
  tx_dbm = 22.0,
  gt_dbi = 3.0,
  gr_dbi = 3.0,
  loss_db = 1.5,
  fade_db = 10.0,
  payload_b = 32,
  -- Antenna & coax
  vf = 0.95,
  coax_idx = 5, -- LMR240
  coax_m = 3.0,
  conn_db = 0.4,
  ant_style = 1, -- 1 = 1/4 GP, 2 = 1/2 Dipole
  -- Solar sizing
  bat_mah = 3200,
  bat_v = 3.7,
  bat_dod = 0.85,
  panel_w = 5.0,
  sun_h = 1.5,
  rx_ma = 11.0,
  tx_ma = 110.0,
  duty_pct = 3.0,
  eff_pct = 65.0,
  -- Map view state
  map_zoom = 11,
  map_lat = 50.7200,
  map_lon = -1.8800,
  map_inited = false,
}

local W, H = 320, 204
local caps = {}
local map_view = nil
local map_box = nil      -- {x, y, w, h}
local fresnel_box = nil  -- {x, y, w, h}
local ant_box = nil      -- {x, y, w, h}
local swiped = false
local touch_down = nil
local dirty = false

-- Helpers -------------------------------------------------------------------

local function num(v, d)
  local n = tonumber(v)
  if n == nil or n ~= n then return d end
  return n
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function log10(x)
  if x <= 0 then return -999 end
  return math.log(x, 10)
end

local function mix(a, b, t)
  local function ch(sh)
    local x = (a >> sh) & 0xFF
    local y = (b >> sh) & 0xFF
    return math.floor(y + (x - y) * t + 0.5) << sh
  end
  return ch(16) | ch(8) | ch(0)
end

local function short(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  return s:sub(1, n - 1) .. "."
end

local function panel(x, y, w, h, col, r)
  if ui.panel then
    return ui.panel(x, y, w, h, col or PANEL, r or 4)
  end
  return nil
end

local function style_btn(b, fill, border, fg)
  if not b then return end
  if b.bg then
    if border then b:bg(fill, border) else b:bg(fill) end
  end
  if fg then b:color(fg) end
end

local function modal_num(title, cur, lo, hi, fn)
  if not ui.input then
    sys.toast("Input unavailable")
    return
  end
  local init = string.format("%g", cur)
  ui.input(title, init, function(txt)
    if txt == nil or txt == "" then return end
    local v = tonumber(txt)
    if not v or v ~= v then
      sys.toast("Enter a valid number")
      return
    end
    fn(clamp(v, lo, hi))
    dirty = true
    app.render()
  end)
end

local function split_csv(s)
  local out = {}
  if type(s) ~= "string" then return out end
  for part in (s .. ","):gmatch("([^,]*),") do
    out[#out + 1] = part
  end
  return out
end

local function store_save()
  if not store or not store.set then return end
  -- Keep every key=value line strictly < 120 bytes (limit is 192 bytes).
  store.set("p1", string.format("%.3f,%.2f,%d,%d,%.1f,%.1f,%.1f,%.2f,%.1f",
    S.freq, S.bw, S.sf, S.cr, S.tx_dbm, S.gt_dbi, S.gr_dbi, S.loss_db, S.fade_db))
  store.set("p2", string.format("%.1f,%.1f,%.0f,%.0f,%.2f,%.2f,%d",
    S.h1, S.h2, S.e1, S.e2, S.k_factor, S.manual_km, S.use_manual and 1 or 0))
  store.set("p3", string.format("%.3f,%d,%.1f,%.2f,%d",
    S.vf, S.coax_idx, S.coax_m, S.conn_db, S.ant_style))
  store.set("p4", string.format("%.0f,%.1f,%.1f,%.2f,%.1f,%.1f,%.1f,%.0f",
    S.bat_mah, S.bat_v, S.panel_w, S.sun_h, S.rx_ma, S.tx_ma, S.duty_pct, S.eff_pct))
  if S.a_has then
    local nm = S.a_name:gsub("[,=\r\n]", " "):sub(1, 20)
    store.set("pa", string.format("%d,%d,%s", math.floor(S.a_lat6), math.floor(S.a_lon6), nm))
  end
  if S.b_has then
    local nm = S.b_name:gsub("[,=\r\n]", " "):sub(1, 20)
    store.set("pb", string.format("%d,%d,%s", math.floor(S.b_lat6), math.floor(S.b_lon6), nm))
  end
  dirty = false
end

local function store_load()
  if not store or not store.get then return end
  local s1 = tostring(store.get("p1", "") or "")
  if s1 ~= "" then
    local t = split_csv(s1)
    if #t >= 9 then
      S.freq    = clamp(num(t[1], S.freq), 100, 2600)
      S.bw      = clamp(num(t[2], S.bw), 7.8, 500)
      S.sf      = clamp(math.floor(num(t[3], S.sf)), 5, 12)
      S.cr      = clamp(math.floor(num(t[4], S.cr)), 1, 4)
      S.tx_dbm  = clamp(num(t[5], S.tx_dbm), -10, 40)
      S.gt_dbi  = clamp(num(t[6], S.gt_dbi), -10, 30)
      S.gr_dbi  = clamp(num(t[7], S.gr_dbi), -10, 30)
      S.loss_db = clamp(num(t[8], S.loss_db), 0, 40)
      S.fade_db = clamp(num(t[9], S.fade_db), 0, 40)
    end
  end
  local s2 = tostring(store.get("p2", "") or "")
  if s2 ~= "" then
    local t = split_csv(s2)
    if #t >= 7 then
      S.h1         = clamp(num(t[1], S.h1), 0.5, 500)
      S.h2         = clamp(num(t[2], S.h2), 0.5, 500)
      S.e1         = clamp(num(t[3], S.e1), -100, 6000)
      S.e2         = clamp(num(t[4], S.e2), -100, 6000)
      S.k_factor   = num(t[5], 1.33) < 1.15 and 1.0 or (4.0 / 3.0)
      S.manual_km  = clamp(num(t[6], S.manual_km), 0.05, 500)
      S.use_manual = tonumber(t[7]) ~= 0
    end
  end
  local s3 = tostring(store.get("p3", "") or "")
  if s3 ~= "" then
    local t = split_csv(s3)
    if #t >= 5 then
      S.vf        = clamp(num(t[1], S.vf), 0.5, 1.0)
      S.coax_idx  = clamp(math.floor(num(t[2], S.coax_idx)), 1, #COAX)
      S.coax_m    = clamp(num(t[3], S.coax_m), 0, 100)
      S.conn_db   = clamp(num(t[4], S.conn_db), 0, 10)
      S.ant_style = tonumber(t[5]) == 2 and 2 or 1
    end
  end
  local s4 = tostring(store.get("p4", "") or "")
  if s4 ~= "" then
    local t = split_csv(s4)
    if #t >= 8 then
      S.bat_mah  = clamp(num(t[1], S.bat_mah), 100, 100000)
      S.bat_v    = clamp(num(t[2], S.bat_v), 1.2, 24)
      S.panel_w  = clamp(num(t[3], S.panel_w), 0, 200)
      S.sun_h    = clamp(num(t[4], S.sun_h), 0.1, 14)
      S.rx_ma    = clamp(num(t[5], S.rx_ma), 0.5, 1000)
      S.tx_ma    = clamp(num(t[6], S.tx_ma), 1, 2000)
      S.duty_pct = clamp(num(t[7], S.duty_pct), 0, 50)
      S.eff_pct  = clamp(num(t[8], S.eff_pct), 20, 95)
    end
  end
  local sa = tostring(store.get("pa", "") or "")
  if sa ~= "" then
    local la, lo, nm = sa:match("^(-?%d+),(-?%d+),(.*)$")
    if la and lo and (tonumber(la) ~= 0 or tonumber(lo) ~= 0) then
      S.a_lat6, S.a_lon6 = tonumber(la), tonumber(lo)
      S.a_name = (nm and nm ~= "") and nm or "Site A"
      S.a_has = true
    end
  end
  local sb = tostring(store.get("pb", "") or "")
  if sb ~= "" then
    local la, lo, nm = sb:match("^(-?%d+),(-?%d+),(.*)$")
    if la and lo and (tonumber(la) ~= 0 or tonumber(lo) ~= 0) then
      S.b_lat6, S.b_lon6 = tonumber(la), tonumber(lo)
      S.b_name = (nm and nm ~= "") and nm or "Site B"
      S.b_has = true
    end
  end
  if not (S.a_has and S.b_has) then S.use_manual = true end
end

-- Geo & Physics -------------------------------------------------------------

local function dist_m(la1, lo1, la2, lo2)
  if geo and geo.distance then
    return geo.distance(la1, lo1, la2, lo2)
  end
  local dlat = (la2 - la1) * RAD
  local dlon = (lo2 - lo1) * RAD
  local a = math.sin(dlat * 0.5)^2 + math.cos(la1 * RAD) * math.cos(la2 * RAD) * math.sin(dlon * 0.5)^2
  return 2 * R_EARTH * math.atan(math.sqrt(a), math.sqrt(math.max(0, 1 - a)))
end

local function brg_deg(la1, lo1, la2, lo2)
  if geo and geo.bearing then
    return geo.bearing(la1, lo1, la2, lo2)
  end
  local dlon = (lo2 - lo1) * RAD
  local y = math.sin(dlon) * math.cos(la2 * RAD)
  local x = math.cos(la1 * RAD) * math.sin(la2 * RAD) - math.sin(la1 * RAD) * math.cos(la2 * RAD) * math.cos(dlon)
  return (math.atan(y, x) / RAD + 360) % 360
end

local function cardinal(deg)
  if geo and geo.cardinal then return geo.cardinal(deg) end
  local pts = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }
  return pts[(math.floor((deg + 22.5) / 45) % 8) + 1]
end

local function active_path()
  if not S.use_manual and S.a_has and S.b_has then
    local la1, lo1 = S.a_lat6 / 1e6, S.a_lon6 / 1e6
    local la2, lo2 = S.b_lat6 / 1e6, S.b_lon6 / 1e6
    local dm = math.max(10.0, dist_m(la1, lo1, la2, lo2))
    local b1 = brg_deg(la1, lo1, la2, lo2)
    local b2 = brg_deg(la2, lo2, la1, lo1)
    return dm / 1000.0, b1, b2, true
  end
  return math.max(0.05, S.manual_km), nil, nil, false
end

local function compute_link()
  local d_km, brg_ab, brg_ba, has_geo = active_path()
  local d_m = d_km * 1000.0
  local reff = S.k_factor * R_EARTH
  local lam = C_LIGHT / S.freq

  -- Smooth-Earth datum at lower station's ground elevation
  local e_base = math.min(S.e1, S.e2)
  local H1 = (S.e1 - e_base) + S.h1
  local H2 = (S.e2 - e_base) + S.h2

  local bulge_mid = (d_m * d_m) / (8.0 * reff)
  local f1_mid = math.sqrt(lam * d_m * 0.25)
  local f60_mid = 0.6 * f1_mid
  local hor_km = (math.sqrt(2.0 * reff * math.max(0, H1)) + math.sqrt(2.0 * reff * math.max(0, H2))) / 1000.0

  -- Find tightest smooth-Earth clearance vs 60% Fresnel zone across the span
  local min_clr_los = 1e9
  local min_clr_60  = 1e9
  local worst_t = 0.5
  for i = 1, 29 do
    local t = i / 30.0
    local d1 = t * d_m
    local d2 = (1.0 - t) * d_m
    local b = (d1 * d2) / (2.0 * reff)
    local ray = H1 * (1.0 - t) + H2 * t
    local f1 = math.sqrt(lam * d1 * d2 / d_m)
    local clr_los = ray - b
    local clr_60 = clr_los - 0.6 * f1
    if clr_los < min_clr_los then min_clr_los = clr_los end
    if clr_60 < min_clr_60 then
      min_clr_60 = clr_60
      worst_t = t
    end
  end

  local status, col
  if min_clr_60 >= 0 then
    status, col = "CLEAR", GOOD
  elseif min_clr_los >= 0 then
    status, col = "TIGHT", WARN
  else
    status, col = "BLOCK", BAD
  end

  return {
    d_km = d_km, d_m = d_m, d_mi = d_km * 0.621371,
    brg_ab = brg_ab, brg_ba = brg_ba, has_geo = has_geo,
    e_base = e_base, H1 = H1, H2 = H2,
    reff = reff, lam = lam,
    bulge_mid = bulge_mid, f1_mid = f1_mid, f60_mid = f60_mid,
    hor_km = hor_km,
    min_clr_los = min_clr_los, min_clr_60 = min_clr_60, worst_t = worst_t,
    status = status, col = col,
  }
end

local function compute_budget(d_km)
  local fspl = 32.4478 + 20.0 * log10(math.max(0.001, d_km)) + 20.0 * log10(S.freq)
  local snr_min = SF_SNR[S.sf] or -10.0
  local bw_hz = S.bw * 1000.0
  local sens = -174.0 + 10.0 * log10(bw_hz) + NF_DB + snr_min
  -- Assume coax loss split evenly for TX EIRP display if user entered combined loss
  local eirp = S.tx_dbm + S.gt_dbi - (S.loss_db * 0.5)
  local rx_dbm = S.tx_dbm + S.gt_dbi + S.gr_dbi - S.loss_db - fspl
  local margin = rx_dbm - sens
  local net_margin = margin - S.fade_db

  -- Max LOS range with current fade margin
  local max_fspl = S.tx_dbm + S.gt_dbi + S.gr_dbi - S.loss_db - sens - S.fade_db
  local max_km = 10.0 ^ ((max_fspl - 32.4478 - 20.0 * log10(S.freq)) / 20.0)
  if max_km > 9999 then max_km = 9999 end

  -- LoRa time-on-air (Semtech AN1200.13, explicit header, CRC on, 16-sym preamble)
  local ts = (1 << S.sf) / S.bw -- ms per symbol
  local de = ts > 16.0 and 1 or 0
  local num_sym = math.ceil((8 * S.payload_b - 4 * S.sf + 44) / (4 * (S.sf - 2 * de))) * (S.cr + 4)
  if num_sym < 0 then num_sym = 0 end
  local toa_ms = (16 + 4.25 + 8 + num_sym) * ts

  -- Live radio noise floor if available
  local live_noise = nil
  if mesh and mesh.stats then
    local ok, st = pcall(mesh.stats)
    if ok and st and st.noise and st.noise < -40 and st.noise > -160 then
      live_noise = st.noise
    end
  end

  local grade, col
  if net_margin >= 10 then
    grade, col = "STRONG", GOOD
  elseif net_margin >= 0 then
    grade, col = "GOOD", GOOD
  elseif margin >= 0 then
    grade, col = "MARGINAL", WARN
  else
    grade, col = "NO LINK", BAD
  end

  -- Soft regional EIRP hint (EU/UK 869.4-869.65 allows 27 dBm ERP / ~29 dBm EIRP; 868 general 14 dBm)
  local eirp_warn = false
  if S.freq >= 869.4 and S.freq <= 869.65 then
    eirp_warn = eirp > 29.2
  elseif S.freq >= 863 and S.freq <= 870 then
    eirp_warn = eirp > 16.2
  elseif S.freq >= 433 and S.freq <= 435 then
    eirp_warn = eirp > 12.2
  elseif S.freq >= 902 and S.freq <= 928 then
    eirp_warn = eirp > 36.0
  end

  return {
    fspl = fspl, snr_min = snr_min, sens = sens,
    eirp = eirp, eirp_warn = eirp_warn,
    rx_dbm = rx_dbm, margin = margin, net_margin = net_margin,
    max_km = max_km, toa_ms = toa_ms, live_noise = live_noise,
    grade = grade, col = col,
  }
end

local function coax_loss_db()
  local c = COAX[S.coax_idx] or COAX[5]
  local db_per_100 = c.k1 * math.sqrt(S.freq) + c.k2 * S.freq
  return (db_per_100 * S.coax_m / 100.0) + S.conn_db, db_per_100
end

local function compute_solar()
  local duty = S.duty_pct / 100.0
  local avg_ma = S.rx_ma * (1.0 - duty) + S.tx_ma * duty
  local load_wh = (avg_ma / 1000.0) * S.bat_v * 24.0
  local bat_wh = (S.bat_mah / 1000.0) * S.bat_v
  local usable_wh = bat_wh * S.bat_dod
  local autonomy_d = load_wh > 0 and (usable_wh / load_wh) or 0
  local harvest_wh = S.panel_w * S.sun_h * (S.eff_pct / 100.0)
  local net_wh = harvest_wh - load_wh
  local recharge_d = net_wh > 0.05 and (usable_wh / net_wh) or nil

  local status, col
  if net_wh >= load_wh * 0.25 then
    status, col = "OK", GOOD
  elseif net_wh >= 0 then
    status, col = "TIGHT", WARN
  else
    status, col = "DEFICIT", BAD
  end

  return {
    avg_ma = avg_ma, load_wh = load_wh, bat_wh = bat_wh,
    usable_wh = usable_wh, autonomy_d = autonomy_d,
    harvest_wh = harvest_wh, net_wh = net_wh, recharge_d = recharge_d,
    status = status, col = col,
  }
end

local function sync_from_radio(quiet)
  if not mesh or not mesh.stats then
    if not quiet then sys.toast("Radio stats unavailable") end
    return
  end
  local ok, st = pcall(mesh.stats)
  if not ok or not st then return end
  local changed = false
  if st.freq and st.freq > 0 then
    local f = st.freq
    if f > 10000 then f = f / 1000000.0 end
    if f >= 100 and f <= 2600 then S.freq = f; changed = true end
  end
  if st.bw and st.bw > 0 then
    local b = st.bw
    if b > 2000 then b = b / 1000.0 end
    if b >= 7 and b <= 500 then S.bw = b; changed = true end
  end
  if st.sf and st.sf >= 5 and st.sf <= 12 then
    S.sf = math.floor(st.sf); changed = true
  end
  if changed and not quiet then
    dirty = true
    sys.toast(string.format("Synced %.3fMHz SF%d BW%g", S.freq, S.sf, S.bw))
    app.render()
  end
end

local function snap_gps(slot, quiet)
  local lat6, lon6, alt, label
  if sys.gps then
    local ok, g = pcall(sys.gps)
    if ok and g and ((g.lat_e6 and g.lat_e6 ~= 0) or (g.lon_e6 and g.lon_e6 ~= 0)) then
      lat6, lon6 = g.lat_e6, g.lon_e6
      alt = g.alt_m
      label = "GPS"
    end
  end
  if not lat6 and mesh and mesh.self then
    local ok, me = pcall(mesh.self)
    if ok and me and ((me.lat_e6 and me.lat_e6 ~= 0) or (me.lon_e6 and me.lon_e6 ~= 0)) then
      lat6, lon6 = me.lat_e6, me.lon_e6
      label = me.name and short(me.name, 10) or "Self"
    end
  end
  if not lat6 then
    if not quiet then sys.toast("No GPS fix or node pos") end
    return false
  end
  if slot == "A" then
    S.a_lat6, S.a_lon6, S.a_name, S.a_has = lat6, lon6, label, true
    if alt and alt > -100 and alt < 6000 then S.e1 = math.floor(alt + 0.5) end
  else
    S.b_lat6, S.b_lon6, S.b_name, S.b_has = lat6, lon6, label, true
    if alt and alt > -100 and alt < 6000 then S.e2 = math.floor(alt + 0.5) end
  end
  if S.a_has and S.b_has then S.use_manual = false end
  dirty = true
  if not quiet then sys.toast(slot .. " set to " .. label) end
  return true
end

local function load_contacts_placed()
  local out = {}
  if not mesh or not mesh.contacts then return out end
  local total = (mesh.contact_count and mesh.contact_count()) or 100
  if total > 500 then total = 500 end
  local off = 0
  while off < total do
    local ok, batch = pcall(mesh.contacts, off, 100)
    if not ok or type(batch) ~= "table" or #batch == 0 then break end
    for _, c in ipairs(batch) do
      local la6 = c.lat_e6 or math.floor((c.lat or 0) * 1e6)
      local lo6 = c.lon_e6 or math.floor((c.lon or 0) * 1e6)
      if la6 ~= 0 or lo6 ~= 0 then
        out[#out + 1] = {
          name = tostring(c.name or c.pubkey or "?"),
          type = c.type or 0,
          lat6 = la6, lon6 = lo6,
          lat = la6 / 1e6, lon = lo6 / 1e6,
        }
      end
    end
    if #batch < 100 then break end
    off = off + 100
  end
  if S.a_has then
    local la1, lo1 = S.a_lat6 / 1e6, S.a_lon6 / 1e6
    for _, c in ipairs(out) do
      c.dist = dist_m(la1, lo1, c.lat, c.lon)
      c.brg  = brg_deg(la1, lo1, c.lat, c.lon)
    end
    table.sort(out, function(a, b) return a.dist < b.dist end)
  else
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
  end
  return out
end

-- UI Building ---------------------------------------------------------------

local function close_map()
  if map_view then
    pcall(function() map_view:close() end)
    map_view = nil
  end
  map_box = nil
end

local function clear_screen()
  close_map()
  fresnel_box = nil
  ant_box = nil
  if ui.clear then ui.clear() end
end

local TABS = {
  { id = "link",   label = "Link"   },
  { id = "budget", label = "Budget" },
  { id = "map",    label = "Map"    },
  { id = "ant",    label = "Ant"    },
  { id = "solar",  label = "Solar"  },
}

local function build_tabs()
  local pad = 3
  local gap = 2
  local bw = math.floor((W - pad * 2 - gap * (#TABS - 1)) / #TABS)
  local bh = 22
  for i, t in ipairs(TABS) do
    local x = pad + (i - 1) * (bw + gap)
    local active = (S.tab == t.id)
    local id = t.id
    local b = ui.button(tr(t.label), x, 2, bw, bh, function()
      if S.tab ~= id then
        S.tab = id
        app.render()
      end
    end)
    if active then
      style_btn(b, ACCENT, ACCENT, BG)
    else
      style_btn(b, PANEL, BORDER, SUB)
    end
  end
end

-- Tab 1: Link (Path & Fresnel Profile) --------------------------------------

local function draw_fresnel_canvas(x, y, cw, ch, L)
  cw = clamp(cw, 1, 480); ch = clamp(ch, 1, 480)
  local cv = ui.canvas(cw, ch)
  cv:pos(x, y)
  cv:fill(PANEL)
  cv:rect(0, 0, cw, ch, BORDER, false)

  local mx0, mx1 = 10, cw - 10
  local top_pad, bot_pad = 15, 11
  local ph = ch - top_pad - bot_pad
  local pw = mx1 - mx0

  -- Compute vertical bounds across endpoints, bulge and 1st Fresnel envelope
  local y_min = 0
  local y_max = math.max(L.H1, L.H2, L.bulge_mid + L.f1_mid)
  for i = 0, 24 do
    local t = i / 24.0
    local d1, d2 = t * L.d_m, (1.0 - t) * L.d_m
    local b = (d1 * d2) / (2.0 * L.reff)
    local ray = L.H1 * (1.0 - t) + L.H2 * t
    local f1 = math.sqrt(L.lam * d1 * d2 / L.d_m)
    if ray + f1 > y_max then y_max = ray + f1 end
    if b > y_max then y_max = b end
    if ray - f1 < y_min then y_min = ray - f1 end
  end
  if y_min < -y_max * 0.35 then y_min = -y_max * 0.35 end
  local span = math.max(10.0, (y_max - y_min) * 1.12)

  local function py(alt)
    local frac = (alt - y_min) / span
    return math.floor(top_pad + ph - frac * ph + 0.5)
  end

  local earth_col = mix(WARN, PANEL, 0.25)
  local earth_top = mix(WARN, SUB, 0.45)
  local f1_col    = mix(ACCENT, PANEL, 0.55)
  local f60_col   = mix(L.col, PANEL, 0.78)
  local grid_col  = mix(SUB, PANEL, 0.22)

  -- Subtle datum baseline
  local y0 = clamp(py(0), top_pad, ch - bot_pad)
  cv:line(mx0, y0, mx1, y0, grid_col, 1)

  -- Curved Earth bulge fill & outline
  local steps = 32
  local prev_x, prev_eb, prev_f1u, prev_f1l, prev_f60l
  for i = 0, steps do
    local t = i / steps
    local sx = math.floor(mx0 + t * pw + 0.5)
    local d1, d2 = t * L.d_m, (1.0 - t) * L.d_m
    local b = (d1 * d2) / (2.0 * L.reff)
    local ray = L.H1 * (1.0 - t) + L.H2 * t
    local f1 = math.sqrt(L.lam * d1 * d2 / L.d_m)

    local sy_e = clamp(py(b), top_pad, ch - bot_pad)
    local next_x = math.floor(mx0 + ((i + 1) / steps) * pw + 0.5)
    local col_w = math.max(1, next_x - sx)
    if i < steps and sy_e < ch - bot_pad then
      cv:rect(sx, sy_e, col_w, (ch - bot_pad) - sy_e, earth_col, true)
    end

    local sy_f1u  = clamp(py(ray + f1), top_pad, ch - bot_pad)
    local sy_f1l  = clamp(py(ray - f1), top_pad, ch - bot_pad)
    local sy_f60l = clamp(py(ray - 0.6 * f1), top_pad, ch - bot_pad)

    if prev_x then
      cv:line(prev_x, prev_eb, sx, sy_e, earth_top, 1)
      cv:line(prev_x, prev_f1u, sx, sy_f1u, f1_col, 1)
      cv:line(prev_x, prev_f1l, sx, sy_f1l, f1_col, 1)
      if i % 2 == 1 then
        cv:line(prev_x, prev_f60l, sx, sy_f60l, f60_col, 1)
      end
    end
    prev_x, prev_eb, prev_f1u, prev_f1l, prev_f60l = sx, sy_e, sy_f1u, sy_f1l, sy_f60l
  end

  -- LOS straight ray
  local ya = clamp(py(L.H1), top_pad, ch - bot_pad)
  local yb = clamp(py(L.H2), top_pad, ch - bot_pad)
  cv:line(mx0, ya, mx1, yb, L.col, 2)

  -- Tightest clearance indicator line
  local wt = L.worst_t
  local wx = math.floor(mx0 + wt * pw + 0.5)
  local wd1, wd2 = wt * L.d_m, (1.0 - wt) * L.d_m
  local wb = clamp(py((wd1 * wd2) / (2.0 * L.reff)), top_pad, ch - bot_pad)
  local wray = clamp(py(L.H1 * (1.0 - wt) + L.H2 * wt), top_pad, ch - bot_pad)
  cv:line(wx, wray, wx, wb, L.col, 1)

  -- Mast A (left) and Mast B (right)
  local ga = clamp(py(S.e1 - L.e_base), top_pad, ch - bot_pad)
  local gb = clamp(py(S.e2 - L.e_base), top_pad, ch - bot_pad)
  cv:line(mx0, ga, mx0, ya, WARN, 2)
  cv:circle(mx0, ya, 3, WARN)
  cv:line(mx1, gb, mx1, yb, GOOD, 2)
  cv:circle(mx1, yb, 3, GOOD)

  -- Top overlays
  local tw_fn = ui.text_w or function(s) return #s * 6 end
  local sign = L.min_clr_60 >= 0 and "+" or ""
  local badge = string.format("%s %s%.1fm (60%% F1)", L.status, sign, L.min_clr_60)
  cv:text(5, 2, badge, L.col, 12)
  local k_txt = S.k_factor > 1.15 and "k=4/3" or "k=1.0"
  cv:text(cw - tw_fn(k_txt, 12) - 5, 2, k_txt, SUB, 12)

  -- Bottom endpoint summary
  cv:text(4, ch - 11, string.format("A %.0f+%.0fm", S.e1, S.h1), WARN, 12)
  local note = "smooth Earth"
  cv:text(math.floor((cw - tw_fn(note, 12)) * 0.5), ch - 11, note, mix(SUB, PANEL, 0.7), 12)
  local rtxt = string.format("B %.0f+%.0fm", S.e2, S.h2)
  cv:text(cw - tw_fn(rtxt, 12) - 4, ch - 11, rtxt, GOOD, 12)
end

local function build_link()
  local L = compute_link()
  local pad = 4
  local inner = W - pad * 2
  local y = 27

  -- Row 1: Endpoint pickers + swap + manual distance
  local swap_w = 22
  local dist_w = W >= 300 and 54 or 44
  local ab_w = math.floor((inner - swap_w - dist_w - 6) / 2)

  local ba = ui.button("A:" .. short(S.a_name, W >= 300 and 11 or 6), pad, y, ab_w, 20, function()
    S.pick_slot = "A"; S.pick_return = "link"; S.tab = "pick"; app.render()
  end)
  style_btn(ba, PANEL, WARN, TEXT)

  local bsw = ui.button("<>", pad + ab_w + 2, y, swap_w, 20, function()
    S.a_name, S.b_name = S.b_name, S.a_name
    S.a_lat6, S.b_lat6 = S.b_lat6, S.a_lat6
    S.a_lon6, S.b_lon6 = S.b_lon6, S.a_lon6
    S.a_has,  S.b_has  = S.b_has,  S.a_has
    S.h1, S.h2 = S.h2, S.h1
    S.e1, S.e2 = S.e2, S.e1
    dirty = true; app.render()
  end)
  style_btn(bsw, PANEL, BORDER, SUB)

  local bb = ui.button("B:" .. short(S.b_name, W >= 300 and 11 or 6), pad + ab_w + swap_w + 4, y, ab_w, 20, function()
    S.pick_slot = "B"; S.pick_return = "link"; S.tab = "pick"; app.render()
  end)
  style_btn(bb, PANEL, GOOD, TEXT)

  local dlabel = S.use_manual and string.format("%.1fk", L.d_km) or "GPS"
  local bd = ui.button(dlabel, pad + ab_w * 2 + swap_w + 6, y, dist_w, 20, function()
    modal_num("Manual distance (km)", L.d_km, 0.05, 500, function(v)
      S.manual_km = v; S.use_manual = true
    end)
  end)
  style_btn(bd, S.use_manual and mix(ACCENT, PANEL, 0.25) or PANEL, S.use_manual and ACCENT or BORDER, TEXT)
  y = y + 23

  -- Fresnel cross-section canvas
  local ch = clamp(H - 134, 58, 120)
  draw_fresnel_canvas(pad, y, inner, ch, L)
  fresnel_box = { x = pad, y = y, w = inner, h = ch }
  y = y + ch + 4

  -- 4 Stat tiles (4-across on wide screens, 2x2 on narrow portrait)
  local tiles = {
    { k = "DIST",  v = string.format("%.1f km", L.d_km), s = string.format("%.1f mi", L.d_mi), c = ACCENT },
    { k = "BRG",   v = L.brg_ab and string.format("%.0f° %s", L.brg_ab, cardinal(L.brg_ab)) or "Manual",
                   s = L.brg_ba and string.format("rev %.0f°", L.brg_ba) or "pick A & B", c = TEXT },
    { k = "F1 / 60%", v = string.format("%.1fm", L.f1_mid), s = string.format("60%%: %.1fm", L.f60_mid), c = L.col },
    { k = "BULGE", v = string.format("%.1fm", L.bulge_mid), s = string.format("hor %.1fk", L.hor_km), c = WARN },
  }

  local cols = W >= 290 and 4 or 2
  local rows = cols == 4 and 1 or 2
  local tw = math.floor((inner - (cols - 1) * 3) / cols)
  local th = 46
  for i, t in ipairs(tiles) do
    local ci = (i - 1) % cols
    local ri = (i - 1) // cols
    local tx = pad + ci * (tw + 3)
    local ty = y + ri * (th + 3)
    panel(tx, ty, tw, th, PANEL, 4)
    local lk = ui.label(t.k, tx + 4, ty + 2, 12, SUB); lk:width(tw - 8)
    local lv = ui.label(t.v, tx + 4, ty + 15, 14, t.c, true); lv:width(tw - 8)
    local ls = ui.label(t.s, tx + 4, ty + 31, 12, SUB); ls:width(tw - 8)
  end
  y = y + rows * (th + 3) + 2

  -- Bottom height/elevation control row
  local bh = clamp(H - y - 3, 21, 28)
  local nbtn = 5
  local bw = math.floor((inner - (nbtn - 1) * 2) / nbtn)
  local ctrls = {
    { string.format("hA:%.0f", S.h1), WARN, function()
      modal_num("Site A mast height (m)", S.h1, 0.5, 500, function(v) S.h1 = v end)
    end },
    { string.format("eA:%.0f", S.e1), SUB, function()
      modal_num("Site A ground elev (m)", S.e1, -100, 6000, function(v) S.e1 = v end)
    end },
    { string.format("hB:%.0f", S.h2), GOOD, function()
      modal_num("Site B mast height (m)", S.h2, 0.5, 500, function(v) S.h2 = v end)
    end },
    { string.format("eB:%.0f", S.e2), SUB, function()
      modal_num("Site B ground elev (m)", S.e2, -100, 6000, function(v) S.e2 = v end)
    end },
    { "GPS", ACCENT, function()
      if snap_gps("A", false) then app.render() end
    end },
  }
  for i, c in ipairs(ctrls) do
    local bx = pad + (i - 1) * (bw + 2)
    local b = ui.button(c[1], bx, y, bw, bh, c[3])
    style_btn(b, PANEL, c[2], TEXT)
  end
end

-- Tab 2: Budget (LoRa Link Budget) ------------------------------------------

local function draw_budget_bar(x, y, cw, ch, B)
  cw = clamp(cw, 1, 480); ch = clamp(ch, 1, 480)
  local cv = ui.canvas(cw, ch)
  cv:pos(x, y)
  cv:fill(PANEL)
  cv:rect(0, 0, cw, ch, BORDER, false)

  -- Top summary line
  local tw_fn = ui.text_w or function(s) return #s * 6 end
  local rx_s = string.format("RX %.1f dBm", B.rx_dbm)
  cv:text(6, 3, rx_s, TEXT, 14)
  local sign = B.margin >= 0 and "+" or ""
  local mg_s = string.format("%s%.1f dB %s", sign, B.margin, B.grade)
  cv:text(cw - tw_fn(mg_s, 12) - 6, 4, mg_s, B.col, 12)

  -- Horizontal scale: -145 dBm .. -55 dBm
  local lo, hi = -145.0, -55.0
  local bx, by, bw, bh = 8, 21, cw - 16, 10
  local function sx(dbm)
    local f = clamp((dbm - lo) / (hi - lo), 0, 1)
    return bx + math.floor(f * bw + 0.5)
  end

  cv:rect(bx, by, bw, bh, mix(SUB, PANEL, 0.2), true, 2)
  local x_sens = sx(B.sens)
  local x_fade = sx(B.sens + S.fade_db)
  local x_rx   = sx(B.rx_dbm)

  -- Coloured signal bar from left edge up to RX
  if x_rx > bx then
    cv:rect(bx, by, x_rx - bx, bh, mix(B.col, PANEL, 0.65), true, 2)
  end
  -- Sensitivity threshold tick (red/white)
  cv:line(x_sens, by - 2, x_sens, by + bh + 2, BAD, 2)
  -- Fade-margin target tick (amber)
  cv:line(x_fade, by - 1, x_fade, by + bh + 1, WARN, 1)
  -- Live noise floor marker if available
  if B.live_noise then
    local x_nz = sx(B.live_noise)
    cv:line(x_nz, by, x_nz, by + bh, SUB, 1)
  end
  -- RX diamond/pin
  cv:circle(x_rx, by + bh // 2, 4, B.col)
end

local function build_budget()
  local d_km = active_path()
  local B = compute_budget(d_km)
  local pad = 4
  local inner = W - pad * 2
  local y = 27

  -- Row 1: Quick radio/region presets
  local npre = #RF_PRESETS + 1
  local pw = math.floor((inner - (npre - 1) * 2) / npre)
  local br = ui.button("Radio", pad, y, pw, 20, function() sync_from_radio(false) end)
  style_btn(br, mix(ACCENT, PANEL, 0.25), ACCENT, TEXT)
  for i, p in ipairs(RF_PRESETS) do
    local pr = p
    local bx = pad + i * (pw + 2)
    local b = ui.button(pr.id, bx, y, pw, 20, function()
      S.freq, S.bw, S.sf, S.tx_dbm, S.cr = pr.freq, pr.bw, pr.sf, pr.tx, pr.cr
      dirty = true; app.render()
    end)
    local is_cur = math.abs(S.freq - pr.freq) < 0.01 and S.sf == pr.sf and math.abs(S.bw - pr.bw) < 0.5
    style_btn(b, is_cur and mix(GOOD, PANEL, 0.25) or PANEL, is_cur and GOOD or BORDER, TEXT)
  end
  y = y + 23

  -- Visual signal-margin meter
  draw_budget_bar(pad, y, inner, 37, B)
  y = y + 40

  -- Calculated outputs card
  local card_h = 48
  panel(pad, y, inner, card_h, PANEL, 4)
  local mid = pad + math.floor(inner * 0.5)
  ui.label(string.format("Dist: %.1f km", d_km), pad + 6, y + 3, 12, SUB)
  ui.label(string.format("FSPL: %.1f dB", B.fspl), pad + 6, y + 18, 12, TEXT)
  ui.label(string.format("Sens: %.1f dBm", B.sens), pad + 6, y + 33, 12, SUB)

  local eirp_col = B.eirp_warn and WARN or TEXT
  ui.label(string.format("EIRP: %.1f dBm%s", B.eirp, B.eirp_warn and "!" or ""), mid + 2, y + 3, 12, eirp_col)
  ui.label(string.format("MaxLOS: %.1f km", B.max_km), mid + 2, y + 18, 12, GOOD)
  ui.label(string.format("ToA %dB: %.0fms", S.payload_b, B.toa_ms), mid + 2, y + 33, 12, SUB)
  y = y + card_h + 4

  -- Editable RF parameter buttons (2 rows)
  local bh = clamp(math.floor((H - y - 6) / 2), 23, 30)
  local r1 = {
    { string.format("%.2fM", S.freq), function()
      modal_num("Frequency (MHz)", S.freq, 100, 2600, function(v) S.freq = v end)
    end },
    { "SF" .. S.sf, function()
      S.sf = S.sf >= 12 and 5 or (S.sf + 1); dirty = true; app.render()
    end },
    { string.format("BW%g", S.bw), function()
      local idx = 1
      for i, v in ipairs(BW_LIST) do
        if math.abs(v - S.bw) < 0.3 then idx = i; break end
      end
      S.bw = BW_LIST[(idx % #BW_LIST) + 1]; dirty = true; app.render()
    end },
    { "CR4/" .. (S.cr + 4), function()
      S.cr = (S.cr % #CR_LIST) + 1; dirty = true; app.render()
    end },
  }
  local w1 = math.floor((inner - (#r1 - 1) * 2) / #r1)
  for i, it in ipairs(r1) do
    local b = ui.button(it[1], pad + (i - 1) * (w1 + 2), y, w1, bh, it[2])
    style_btn(b, PANEL, BORDER, TEXT)
  end
  y = y + bh + 3

  local r2 = {
    { string.format("Tx:%.0f", S.tx_dbm), function()
      modal_num("TX power (dBm)", S.tx_dbm, -10, 40, function(v) S.tx_dbm = v end)
    end },
    { string.format("Gt:%g", S.gt_dbi), function()
      modal_num("TX ant gain (dBi)", S.gt_dbi, -10, 30, function(v) S.gt_dbi = v end)
    end },
    { string.format("Gr:%g", S.gr_dbi), function()
      modal_num("RX ant gain (dBi)", S.gr_dbi, -10, 30, function(v) S.gr_dbi = v end)
    end },
    { string.format("L:%.1f", S.loss_db), function()
      modal_num("Total cable loss (dB)", S.loss_db, 0, 40, function(v) S.loss_db = v end)
    end },
    { string.format("Fd:%.0f", S.fade_db), function()
      modal_num("Fade margin (dB)", S.fade_db, 0, 40, function(v) S.fade_db = v end)
    end },
  }
  local w2 = math.floor((inner - (#r2 - 1) * 2) / #r2)
  for i, it in ipairs(r2) do
    local b = ui.button(it[1], pad + (i - 1) * (w2 + 2), y, w2, bh, it[2])
    style_btn(b, PANEL, BORDER, TEXT)
  end
end

-- Tab 3: Map (Visual LOS & Tap-to-Site) -------------------------------------

local function fit_map()
  if S.a_has and S.b_has then
    local la1, lo1 = S.a_lat6 / 1e6, S.a_lon6 / 1e6
    local la2, lo2 = S.b_lat6 / 1e6, S.b_lon6 / 1e6
    S.map_lat = (la1 + la2) * 0.5
    S.map_lon = (lo1 + lo2) * 0.5
    local dm = dist_m(la1, lo1, la2, lo2)
    if dm < 800 then S.map_zoom = 15
    elseif dm < 2000 then S.map_zoom = 14
    elseif dm < 5000 then S.map_zoom = 13
    elseif dm < 12000 then S.map_zoom = 11
    elseif dm < 30000 then S.map_zoom = 10
    elseif dm < 70000 then S.map_zoom = 9
    elseif dm < 150000 then S.map_zoom = 8
    else S.map_zoom = 7 end
  elseif S.a_has then
    S.map_lat, S.map_lon = S.a_lat6 / 1e6, S.a_lon6 / 1e6
    S.map_zoom = 12
  elseif S.b_has then
    S.map_lat, S.map_lon = S.b_lat6 / 1e6, S.b_lon6 / 1e6
    S.map_zoom = 12
  end
  S.map_inited = true
end

local map_footer = nil

local function redraw_map_overlay()
  if not map_view then return end
  local L = compute_link()
  local B = compute_budget(L.d_km)
  map_view:center(S.map_lat, S.map_lon, S.map_zoom)
  map_view:clear()

  -- Faint markers for other placed contacts
  local placed = load_contacts_placed()
  for _, c in ipairs(placed) do
    map_view:marker(c.lat, c.lon, ACCENT, 6)
  end

  if S.a_has and S.b_has then
    map_view:line(S.a_lat6 / 1e6, S.a_lon6 / 1e6, S.b_lat6 / 1e6, S.b_lon6 / 1e6, L.col, 2)
  end
  if S.a_has then
    map_view:marker(S.a_lat6 / 1e6, S.a_lon6 / 1e6, WARN, 11)
  end
  if S.b_has then
    map_view:marker(S.b_lat6 / 1e6, S.b_lon6 / 1e6, GOOD, 11)
  end

  if map_footer then
    local tiles = map_view:tiles()
    if tiles == 0 then
      map_footer:set(string.format("No tiles z%d | %.1fkm %s %+.0fdB",
        S.map_zoom, L.d_km, L.status, B.margin))
      map_footer:color(SUB)
    else
      local bs = L.brg_ab and string.format("%.0f°%s", L.brg_ab, cardinal(L.brg_ab)) or "--"
      map_footer:set(string.format("%.1fkm %s | %s | %+.1fdB | z%d",
        L.d_km, bs, L.status, B.margin, S.map_zoom))
      map_footer:color(L.col)
    end
  end
end

local function build_map()
  local pad = 4
  local inner = W - pad * 2
  local y = 27

  -- Toolbar: Tap mode | Fit | - | + | Pick
  local b_tap_w = math.floor(inner * 0.28)
  local b_fit_w = math.floor(inner * 0.17)
  local b_zm_w  = 26
  local b_pk_w  = inner - b_tap_w - b_fit_w - b_zm_w * 2 - 8

  local bt = ui.button("Tap: " .. S.tap_slot, pad, y, b_tap_w, 20, function()
    S.tap_slot = (S.tap_slot == "A") and "B" or "A"
    app.render()
  end)
  style_btn(bt, mix(S.tap_slot == "A" and WARN or GOOD, PANEL, 0.28),
    S.tap_slot == "A" and WARN or GOOD, TEXT)

  local bf = ui.button("Fit", pad + b_tap_w + 2, y, b_fit_w, 20, function()
    fit_map(); redraw_map_overlay()
  end)
  style_btn(bf, PANEL, BORDER, TEXT)

  local bzo = ui.button("-", pad + b_tap_w + b_fit_w + 4, y, b_zm_w, 20, function()
    S.map_zoom = clamp(S.map_zoom - 1, 1, 19); redraw_map_overlay()
  end)
  style_btn(bzo, PANEL, BORDER, TEXT)

  local bzi = ui.button("+", pad + b_tap_w + b_fit_w + b_zm_w + 6, y, b_zm_w, 20, function()
    S.map_zoom = clamp(S.map_zoom + 1, 1, 19); redraw_map_overlay()
  end)
  style_btn(bzi, PANEL, BORDER, TEXT)

  local bpk = ui.button("Pick " .. S.tap_slot, pad + b_tap_w + b_fit_w + b_zm_w * 2 + 8, y, b_pk_w, 20, function()
    S.pick_slot = S.tap_slot; S.pick_return = "map"; S.tab = "pick"; app.render()
  end)
  style_btn(bpk, PANEL, BORDER, ACCENT)
  y = y + 23

  local mh = math.max(80, H - y - 20)
  if caps.map and wada.map and wada.map.view then
    if not S.map_inited then fit_map() end
    map_view = wada.map.view(pad, y, inner, mh)
    map_box = { x = pad, y = y, w = inner, h = mh }
    map_footer = ui.label("", pad, y + mh + 3, 12, SUB)
    map_footer:width(inner)
    redraw_map_overlay()
  else
    -- Fallback schematic bearing radar for boards without wada.map
    local cw_m, ch_m = clamp(inner, 1, 480), clamp(mh, 1, 480)
    local cv = ui.canvas(cw_m, ch_m)
    cv:pos(pad, y)
    cv:fill(PANEL)
    cv:rect(0, 0, cw_m, ch_m, BORDER, false)
    local cx, cy = cw_m // 2, ch_m // 2
    local r = math.min(cx, cy) - 12
    cv:line(cx - r, cy, cx + r, cy, BORDER, 1)
    cv:line(cx, cy - r, cx, cy + r, BORDER, 1)
    cv:text(cx - 3, cy - r - 11, "N", SUB, 12)
    cv:circle(cx, cy, 4, WARN)
    local L = compute_link()
    if L.brg_ab then
      local a = (L.brg_ab - 90) * RAD
      local tx = math.floor(cx + math.cos(a) * (r - 6) + 0.5)
      local ty = math.floor(cy + math.sin(a) * (r - 6) + 0.5)
      cv:line(cx, cy, tx, ty, L.col, 2)
      cv:circle(tx, ty, 4, GOOD)
    end
    cv:text(6, ch_m - 14, "No map tiles on this board", SUB, 12)
    map_footer = ui.label(string.format("%.1f km | %s", L.d_km, L.status), pad, y + mh + 3, 12, L.col)
    map_footer:width(inner)
  end
end

-- Tab 4: Ant (Antenna Cut Lengths & Coax Loss) ------------------------------

local function draw_ant_sketch(x, y, cw, ch, q_mm, rad_mm, dip_leg)
  cw = clamp(cw, 1, 480); ch = clamp(ch, 1, 480)
  local cv = ui.canvas(cw, ch)
  cv:pos(x, y)
  cv:fill(PANEL)
  cv:rect(0, 0, cw, ch, BORDER, false)
  local cx = cw // 2
  if S.ant_style == 1 then
    -- 1/4-wave ground plane with 45 deg radials
    cv:text(4, 2, "1/4 GP", ACCENT, 12)
    local feed_y = math.floor(ch * 0.55)
    cv:line(cx, 16, cx, feed_y - 2, GOOD, 2)
    cv:circle(cx, feed_y, 3, WARN)
    local rlen = math.max(8, math.min(cx - 12, ch - feed_y - 18))
    cv:line(cx - 2, feed_y + 2, cx - rlen, feed_y + rlen, SUB, 2)
    cv:line(cx + 2, feed_y + 2, cx + rlen, feed_y + rlen, SUB, 2)
    cv:text(cx + 5, 20, string.format("%.1f", q_mm), GOOD, 12)
    cv:text(cx + 5, 32, "mm", SUB, 12)
    cv:text(4, ch - 13, string.format("rad %.1f", rad_mm), SUB, 12)
  else
    -- 1/2-wave centre-fed dipole
    cv:text(4, 2, "1/2 Dip", ACCENT, 12)
    local feed_y = math.floor(ch * 0.54)
    cv:line(cx, 16, cx, feed_y - 4, GOOD, 2)
    cv:line(cx, feed_y + 4, cx, ch - 10, ACCENT, 2)
    cv:rect(cx - 3, feed_y - 3, 6, 6, WARN, true)
    cv:line(cx + 3, feed_y, cw - 8, feed_y, SUB, 1)
    cv:text(cx + 6, 20, string.format("%.1f", dip_leg), GOOD, 12)
    cv:text(cx + 6, ch - 23, string.format("%.1f", dip_leg), ACCENT, 12)
  end
end

local function build_ant()
  local pad = 4
  local inner = W - pad * 2
  local y = 27

  -- Quick frequency buttons + vf
  local freqs = { 433.9, 868.0, 869.5, 869.6, 915.0 }
  local nbtn = #freqs + 1
  local bw = math.floor((inner - (nbtn - 1) * 2) / nbtn)
  for i, f in ipairs(freqs) do
    local fv = f
    local lbl = (f == 869.6) and "869.6" or string.format("%g", f)
    local b = ui.button(lbl, pad + (i - 1) * (bw + 2), y, bw, 20, function()
      S.freq = (fv == 869.6) and 869.618 or ((fv == 869.5) and 869.525 or fv)
      dirty = true; app.render()
    end)
    local active = math.abs(S.freq - fv) < 0.08
    style_btn(b, active and mix(ACCENT, PANEL, 0.28) or PANEL, active and ACCENT or BORDER, TEXT)
  end
  local bvf = ui.button(string.format("vf%.2f", S.vf), pad + #freqs * (bw + 2), y, bw, 20, function()
    modal_num("Velocity factor (0.5-1.0)", S.vf, 0.5, 1.0, function(v) S.vf = v end)
  end)
  style_btn(bvf, PANEL, WARN, TEXT)
  y = y + 23

  -- Wavelengths & cut dimensions (mm)
  local lam_mm  = (C_LIGHT / S.freq) * 1000.0
  local q_mm    = lam_mm * 0.25 * S.vf
  local rad_mm  = q_mm * 1.05
  local dip_mm  = lam_mm * 0.50 * S.vf
  local f58_mm  = lam_mm * 0.625 * S.vf

  local sketch_w = W >= 290 and 86 or 0
  local list_w = sketch_w > 0 and (inner - sketch_w - 4) or inner
  local top_h = 84

  panel(pad, y, list_w, top_h, PANEL, 4)
  ui.label(string.format("%.3f MHz  (vf=%.2f)", S.freq, S.vf), pad + 6, y + 3, 12, ACCENT, true)
  local rows = {
    { "1x Wav:",   string.format("%.1f mm (%.2f\")", lam_mm, lam_mm / 25.4), SUB },
    { "1/4 GP:",   string.format("%.1f mm (%.2f\")", q_mm, q_mm / 25.4), GOOD },
    { "Rad 45°:",  string.format("%.1f mm (x4)", rad_mm), TEXT },
    { "1/2 Dip:",  string.format("%.1f mm (%.1f/leg)", dip_mm, dip_mm * 0.5), TEXT },
    { "5/8 Wav:",  string.format("%.1f mm (%.2f\")", f58_mm, f58_mm / 25.4), SUB },
  }
  for i, r in ipairs(rows) do
    local ry = y + 18 + (i - 1) * 13
    ui.label(r[1], pad + 6, ry, 12, SUB)
    ui.label(r[2], pad + 60, ry, 12, r[3])
  end

  if sketch_w > 0 then
    local sx = pad + list_w + 4
    draw_ant_sketch(sx, y, sketch_w, top_h, q_mm, rad_mm, dip_mm * 0.5)
    ant_box = { x = sx, y = y, w = sketch_w, h = top_h }
  end
  y = y + top_h + 4

  -- Coax feedline loss calculator
  local c = COAX[S.coax_idx] or COAX[5]
  local loss, db100 = coax_loss_db()
  local pwr_pct = 100.0 * (10.0 ^ (-loss / 10.0))
  local loss_col = loss <= 1.5 and GOOD or (loss <= 3.5 and WARN or BAD)

  local ch = H - y - 3
  panel(pad, y, inner, ch, PANEL, 4)
  ui.label(string.format("Coax: %.2f dB  (%.0f%% pwr out)", loss, pwr_pct), pad + 6, y + 4, 12, loss_col, true)
  ui.label(string.format("%.1f dB/100m + %.1fdB conn", db100, S.conn_db), pad + 6, y + 18, 12, SUB)

  local by = y + math.max(33, ch - 27)
  local cw1 = math.floor(inner * 0.25)
  local cw_pm = 24
  local cw_len = math.floor(inner * 0.18)
  local cw_use = inner - cw1 - cw_pm * 2 - cw_len - 16

  local bc = ui.button(c.name, pad + 4, by, cw1, 22, function()
    S.coax_idx = (S.coax_idx % #COAX) + 1; dirty = true; app.render()
  end)
  style_btn(bc, BG, BORDER, TEXT)

  local bm = ui.button("-", pad + 4 + cw1 + 2, by, cw_pm, 22, function()
    S.coax_m = math.max(0, S.coax_m - (S.coax_m > 10 and 2 or 0.5)); dirty = true; app.render()
  end)
  style_btn(bm, BG, BORDER, TEXT)

  local bl = ui.button(string.format("%.1fm", S.coax_m), pad + 4 + cw1 + cw_pm + 4, by, cw_len, 22, function()
    modal_num("Coax length (m)", S.coax_m, 0, 100, function(v) S.coax_m = v end)
  end)
  style_btn(bl, BG, BORDER, TEXT)

  local bp = ui.button("+", pad + 4 + cw1 + cw_pm + cw_len + 6, by, cw_pm, 22, function()
    S.coax_m = math.min(100, S.coax_m + (S.coax_m >= 10 and 2 or 0.5)); dirty = true; app.render()
  end)
  style_btn(bp, BG, BORDER, TEXT)

  local bu = ui.button("->Budget", pad + 4 + cw1 + cw_pm * 2 + cw_len + 8, by, cw_use, 22, function()
    S.loss_db = math.floor(loss * 100 + 0.5) / 100.0
    dirty = true
    sys.toast(string.format("Budget loss set to %.2f dB", S.loss_db))
  end)
  style_btn(bu, mix(ACCENT, PANEL, 0.3), ACCENT, TEXT)
end

-- Tab 5: Solar (Repeater Power & Runtime) -----------------------------------

local function draw_solar_bars(x, y, cw, ch, P)
  cw = clamp(cw, 1, 480); ch = clamp(ch, 1, 480)
  local cv = ui.canvas(cw, ch)
  cv:pos(x, y)
  cv:fill(PANEL)
  cv:rect(0, 0, cw, ch, BORDER, false)

  local tw_fn = ui.text_w or function(s) return #s * 6 end
  local sign = P.net_wh >= 0 and "+" or ""
  cv:text(6, 3, "Daily Energy Balance", SUB, 12)
  local vtxt = string.format("%s %s%.1f Wh/d", P.status, sign, P.net_wh)
  cv:text(cw - tw_fn(vtxt, 12) - 6, 3, vtxt, P.col, 12)

  local max_wh = math.max(0.5, P.load_wh, P.harvest_wh) * 1.15
  local lx = 52
  local bw = cw - lx - 54

  -- Load bar
  cv:text(6, 19, "Load", SUB, 12)
  cv:rect(lx, 20, bw, 9, mix(SUB, PANEL, 0.2), true, 2)
  local lw = math.max(2, math.floor((P.load_wh / max_wh) * bw + 0.5))
  cv:rect(lx, 20, lw, 9, WARN, true, 2)
  cv:text(lx + bw + 4, 19, string.format("%.1fWh", P.load_wh), TEXT, 12)

  -- Solar harvest bar
  cv:text(6, 34, "Solar", SUB, 12)
  cv:rect(lx, 35, bw, 9, mix(SUB, PANEL, 0.2), true, 2)
  local hw = math.max(2, math.floor((P.harvest_wh / max_wh) * bw + 0.5))
  cv:rect(lx, 35, hw, 9, P.col, true, 2)
  cv:text(lx + bw + 4, 34, string.format("%.1fWh", P.harvest_wh), P.col, 12)
end

local function build_solar()
  local P = compute_solar()
  local pad = 4
  local inner = W - pad * 2
  local y = 27

  -- Node presets
  local pw = math.floor((inner - (#NODE_PRESETS - 1) * 2) / #NODE_PRESETS)
  for i, np in ipairs(NODE_PRESETS) do
    local p = np
    local b = ui.button(p.id, pad + (i - 1) * (pw + 2), y, pw, 20, function()
      S.rx_ma, S.tx_ma, S.duty_pct = p.rx, p.tx, p.duty
      dirty = true; app.render()
    end)
    local active = math.abs(S.rx_ma - p.rx) < 0.5 and math.abs(S.tx_ma - p.tx) < 1
    style_btn(b, active and mix(ACCENT, PANEL, 0.28) or PANEL, active and ACCENT or BORDER, TEXT)
  end
  y = y + 23

  draw_solar_bars(pad, y, inner, 49, P)
  y = y + 52

  -- 4 Stat tiles
  local aut_s = P.autonomy_d >= 2
    and string.format("%.1f d", P.autonomy_d)
    or string.format("%.0f h", P.autonomy_d * 24)
  local rch_s = P.recharge_d
    and (P.recharge_d <= 99 and string.format("%.1f d", P.recharge_d) or ">99d")
    or "never"
  local tiles = {
    { "AVG",    string.format("%.1fmA", P.avg_ma), ACCENT },
    { "BATT",   string.format("%.1fWh", P.usable_wh), TEXT },
    { "NO-SUN", aut_s, P.autonomy_d >= 5 and GOOD or (P.autonomy_d >= 2 and WARN or BAD) },
    { "RECHG",  rch_s, P.recharge_d and GOOD or BAD },
  }
  local tw = math.floor((inner - 9) / 4)
  local th = 35
  for i, t in ipairs(tiles) do
    local tx = pad + (i - 1) * (tw + 3)
    panel(tx, y, tw, th, PANEL, 4)
    local lk = ui.label(t[1], tx + 4, y + 2, 12, SUB); lk:width(tw - 8)
    local lv = ui.label(t[2], tx + 4, y + 16, 14, t[3], true); lv:width(tw - 8)
  end
  y = y + th + 4

  -- 2 rows of editable parameters
  local bh = clamp(math.floor((H - y - 6) / 2), 23, 30)
  local r1 = {
    { string.format("Bat:%g", S.bat_mah), function()
      modal_num("Battery (mAh)", S.bat_mah, 100, 100000, function(v) S.bat_mah = v end)
    end },
    { string.format("%.1fV", S.bat_v), function()
      -- Toggle common chemistries: 3.7V Li-ion, 3.2V LiFePO4, 7.4V 2S, 12.8V LiFePO4
      local vs = { 3.7, 3.2, 7.4, 12.8 }
      local idx = 1
      for i, v in ipairs(vs) do if math.abs(v - S.bat_v) < 0.15 then idx = i; break end end
      S.bat_v = vs[(idx % #vs) + 1]; dirty = true; app.render()
    end },
    { string.format("Sol:%gW", S.panel_w), function()
      modal_num("Solar panel (W)", S.panel_w, 0, 200, function(v) S.panel_w = v end)
    end },
    { string.format("Sun:%.1fh", S.sun_h), function()
      modal_num("Peak sun hrs/day", S.sun_h, 0.1, 14, function(v) S.sun_h = v end)
    end },
  }
  local w4 = math.floor((inner - 6) / 4)
  for i, it in ipairs(r1) do
    local b = ui.button(it[1], pad + (i - 1) * (w4 + 2), y, w4, bh, it[2])
    style_btn(b, PANEL, BORDER, TEXT)
  end
  y = y + bh + 3

  local r2 = {
    { string.format("RX:%.0f", S.rx_ma), function()
      modal_num("Idle/RX current (mA)", S.rx_ma, 0.5, 1000, function(v) S.rx_ma = v end)
    end },
    { string.format("TX:%.0f", S.tx_ma), function()
      modal_num("TX current (mA)", S.tx_ma, 1, 2000, function(v) S.tx_ma = v end)
    end },
    { string.format("Dty:%g%%", S.duty_pct), function()
      modal_num("TX duty cycle (%)", S.duty_pct, 0, 50, function(v) S.duty_pct = v end)
    end },
    { string.format("Eff:%.0f%%", S.eff_pct), function()
      modal_num("Solar/chg efficiency (%)", S.eff_pct, 20, 95, function(v) S.eff_pct = v end)
    end },
  }
  for i, it in ipairs(r2) do
    local b = ui.button(it[1], pad + (i - 1) * (w4 + 2), y, w4, bh, it[2])
    style_btn(b, PANEL, BORDER, TEXT)
  end
end

-- Sub-screen: Point A / B Picker --------------------------------------------

local TYPE_TAG = { [1] = "C", [2] = "R", [3] = "M", [4] = "S" }

local function build_picker()
  local pad = 4
  local inner = W - pad * 2
  local slot = S.pick_slot
  local col = slot == "A" and WARN or GOOD

  ui.label("Pick Site " .. slot, pad, 5, 14, col, true)
  local bb = ui.button("Back", W - 56, 2, 52, 22, function()
    S.tab = S.pick_return or "link"; app.render()
  end)
  style_btn(bb, PANEL, BORDER, TEXT)

  local y = 28
  local bw = math.floor((inner - 4) / 3)
  local bg = ui.button("Live GPS", pad, y, bw, 22, function()
    if snap_gps(slot, false) then
      S.map_inited = false
      S.tab = S.pick_return or "link"
      app.render()
    end
  end)
  style_btn(bg, mix(ACCENT, PANEL, 0.25), ACCENT, TEXT)

  local bm = ui.button("My Node", pad + bw + 2, y, bw, 22, function()
    if mesh and mesh.self then
      local ok, me = pcall(mesh.self)
      if ok and me and ((me.lat_e6 and me.lat_e6 ~= 0) or (me.lon_e6 and me.lon_e6 ~= 0)) then
        local nm = me.name and short(me.name, 14) or "Self"
        if slot == "A" then
          S.a_lat6, S.a_lon6, S.a_name, S.a_has = me.lat_e6, me.lon_e6, nm, true
        else
          S.b_lat6, S.b_lon6, S.b_name, S.b_has = me.lat_e6, me.lon_e6, nm, true
        end
        if S.a_has and S.b_has then S.use_manual = false end
        S.map_inited = false; dirty = true
        S.tab = S.pick_return or "link"; app.render()
        return
      end
    end
    sys.toast("Node position not set")
  end)
  style_btn(bm, PANEL, BORDER, TEXT)

  local bt = ui.button("Lat,Lon", pad + bw * 2 + 4, y, bw, 22, function()
    if not ui.input then return end
    local cur = ""
    if slot == "A" and S.a_has then
      cur = string.format("%.5f,%.5f", S.a_lat6 / 1e6, S.a_lon6 / 1e6)
    elseif slot == "B" and S.b_has then
      cur = string.format("%.5f,%.5f", S.b_lat6 / 1e6, S.b_lon6 / 1e6)
    end
    ui.input("Site " .. slot .. " lat,lon", cur, function(txt)
      if not txt or txt == "" then return end
      local la_s, lo_s = txt:match("^%s*(-?%d+%.?%d*)%s*[, ]%s*(-?%d+%.?%d*)%s*$")
      local la, lo = tonumber(la_s), tonumber(lo_s)
      if not la or not lo or math.abs(la) > 90 or math.abs(lo) > 180 then
        sys.toast("Use e.g. 50.72,-1.88")
        return
      end
      local la6, lo6 = math.floor(la * 1e6 + 0.5), math.floor(lo * 1e6 + 0.5)
      if slot == "A" then
        S.a_lat6, S.a_lon6, S.a_name, S.a_has = la6, lo6, "Pin A", true
      else
        S.b_lat6, S.b_lon6, S.b_name, S.b_has = la6, lo6, "Pin B", true
      end
      if S.a_has and S.b_has then S.use_manual = false end
      S.map_inited = false; dirty = true
      S.tab = S.pick_return or "link"; app.render()
    end)
  end)
  style_btn(bt, PANEL, BORDER, TEXT)
  y = y + 26

  local placed = load_contacts_placed()
  if ui.list then
    local lst = ui.list(pad, y, inner, H - y - 4)
    if #placed == 0 then
      lst:add("No contacts have a GPS position")
    else
      for _, c in ipairs(placed) do
        local ct = c
        local tag = TYPE_TAG[ct.type] or "?"
        local ds = ct.dist and (ct.dist < 1000
          and string.format("%dm", math.floor(ct.dist + 0.5))
          or string.format("%.1fkm", ct.dist / 1000.0)) or ""
        local row = string.format("[%s] %-14s %s", tag, short(ct.name, 14), ds)
        lst:add(row, function()
          if slot == "A" then
            S.a_lat6, S.a_lon6, S.a_name, S.a_has = ct.lat6, ct.lon6, ct.name, true
          else
            S.b_lat6, S.b_lon6, S.b_name, S.b_has = ct.lat6, ct.lon6, ct.name, true
          end
          if S.a_has and S.b_has then S.use_manual = false end
          S.map_inited = false; dirty = true
          S.tab = S.pick_return or "link"; app.render()
        end)
      end
    end
  else
    ui.label("List widget unavailable", pad, y + 6, 12, SUB)
  end
end

-- Master render -------------------------------------------------------------

function app.render()
  -- No touch: the firmware's own cursor walks the buttons and lists as long as the app does
  -- not take the keys. Only the map needs them, to pan.
  if caps.touch == false then
    local map = S.tab == "map"
    if map and app.on_input == nil then
      sys.toast("Arrows pan, Enter sets point " .. tostring(S.tap_slot) .. ", 1-5 other tabs", 3500)
    end
    app.on_input = map and app.input or nil
  end
  clear_screen()
  if ui.scroll then ui.scroll(false) end
  if S.tab == "pick" then
    build_picker()
    return
  end
  build_tabs()
  if S.tab == "link" then build_link()
  elseif S.tab == "budget" then build_budget()
  elseif S.tab == "map" then build_map()
  elseif S.tab == "ant" then build_ant()
  elseif S.tab == "solar" then build_solar()
  end
end

-- Lifecycle & Input ---------------------------------------------------------

app.on_input = app.input

function app.on_open(w, h)
  W, H = w or 320, h or 204
  caps = (sys.caps and sys.caps()) or {}
  store_load()
  -- Auto-seed from radio/GPS on very first run
  if tostring(store.get("p1", "") or "") == "" then
    sync_from_radio(true)
  end
  if not S.a_has then
    snap_gps("A", true)
  end
  app.render()
end

local function in_box(x, y, b)
  return b and x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h
end

local function switch_tab_delta(delta)
  if S.tab == "pick" then return end
  local cur = 1
  for i, t in ipairs(TABS) do
    if t.id == S.tab then cur = i; break end
  end
  local nxt = ((cur - 1 + delta) % #TABS) + 1
  S.tab = TABS[nxt].id
  app.render()
end

function app.input(ev)
  if not ev then return end
  if ev.type == "down" then
    swiped = false
    touch_down = { x = ev.x or 0, y = ev.y or 0 }
    return
  end
  if ev.type == "swipe" then
    swiped = true
    -- Pan map with swipe/trackball on Map tab; switch tabs elsewhere
    if S.tab == "map" and map_view then
      local step = 120.0 / (2 ^ S.map_zoom)
      if ev.dir == "left"  then S.map_lon = S.map_lon + step
      elseif ev.dir == "right" then S.map_lon = S.map_lon - step
      elseif ev.dir == "up"    then S.map_lat = clamp(S.map_lat - step * 0.6, -85, 85)
      elseif ev.dir == "down"  then S.map_lat = clamp(S.map_lat + step * 0.6, -85, 85)
      end
      redraw_map_overlay()
    elseif ev.dir == "left" then
      switch_tab_delta(1)
    elseif ev.dir == "right" then
      switch_tab_delta(-1)
    end
    return
  end
  if ev.type == "up" then
    if swiped then swiped = false; touch_down = nil; return end
    if caps.touch == false then return end   -- the select key: its "enter" follows
    local x, y = ev.x or 0, ev.y or 0
    touch_down = nil
    if S.tab == "link" and in_box(x, y, fresnel_box) then
      S.k_factor = S.k_factor > 1.15 and 1.0 or (4.0 / 3.0)
      dirty = true
      sys.toast(S.k_factor > 1.15 and "k = 4/3 (RF standard)" or "k = 1.0 (optical LOS)")
      app.render()
    elseif S.tab == "ant" and in_box(x, y, ant_box) then
      S.ant_style = S.ant_style == 1 and 2 or 1
      dirty = true
      app.render()
    elseif S.tab == "map" and map_view and in_box(x, y, map_box) then
      local lx, ly = x - map_box.x, y - map_box.y
      local ok, la, lo = pcall(function() return map_view:to_latlon(lx, ly) end)
      if ok and la and lo and math.abs(la) <= 90 and math.abs(lo) <= 180 then
        local la6, lo6 = math.floor(la * 1e6 + 0.5), math.floor(lo * 1e6 + 0.5)
        if S.tap_slot == "A" then
          S.a_lat6, S.a_lon6, S.a_name, S.a_has = la6, lo6, "Map A", true
        else
          S.b_lat6, S.b_lon6, S.b_name, S.b_has = la6, lo6, "Map B", true
        end
        if S.a_has and S.b_has then S.use_manual = false end
        dirty = true
        redraw_map_overlay()
      end
    end
    return
  end
  if ev.type == "key" then
    local k = ev.key
    if k == "1" then S.tab = "link"; app.render()
    elseif k == "2" then S.tab = "budget"; app.render()
    elseif k == "3" then S.tab = "map"; app.render()
    elseif k == "4" then S.tab = "ant"; app.render()
    elseif k == "5" then S.tab = "solar"; app.render()
    elseif k == "[" then switch_tab_delta(-1)
    elseif k == "]" then switch_tab_delta(1)
    elseif k == "esc" and S.tab == "pick" then
      S.tab = S.pick_return or "link"; app.render()
    elseif k == "enter" and S.tab == "map" and map_view then
      local la6, lo6 = math.floor(S.map_lat * 1e6 + 0.5), math.floor(S.map_lon * 1e6 + 0.5)
      if S.tap_slot == "A" then
        S.a_lat6, S.a_lon6, S.a_name, S.a_has = la6, lo6, "Map A", true
        S.tap_slot = "B"
      else
        S.b_lat6, S.b_lon6, S.b_name, S.b_has = la6, lo6, "Map B", true
        S.tap_slot = "A"
      end
      if S.a_has and S.b_has then S.use_manual = false end
      dirty = true
      app.render()
    elseif S.tab == "map" and map_view then
      if k == "+" or k == "=" or k == "o" then
        S.map_zoom = clamp(S.map_zoom + 1, 1, 19); redraw_map_overlay()
      elseif k == "-" or k == "i" then
        S.map_zoom = clamp(S.map_zoom - 1, 1, 19); redraw_map_overlay()
      elseif k == "f" then
        fit_map(); redraw_map_overlay()
      end
    end
  end
end

function app.on_close()
  close_map()
  if dirty then store_save() end
end

return app
