-- HomeBase v1.1 -- Wadamesh Lua app, API v1, Lua 5.4
-- One app, three real jobs:
--   1. Check-In (front screen): I'm OK / Heading Home / Need Help
--   2. Reach Home: can I reach home from here? ping + discover + distance
--   3. Storm Board: simple community bulletin, offline-first
--
-- This is NOT a replacement for 911. Mesh delivery is best-effort.
-- Use 911 / NWS first for anything life-threatening.
-- Mesh is the fallback when cell / internet are down.
--
-- Install: copy to /meshcomod/apps/homebase.lua on the T-Deck SD card
--   (or /apps/homebase.lua on boards that store internally),
--   plus homebase.json next to it. Open the app drawer.
--   No firmware rebuild needed.
--
-- Setup inside the app (Setup tab):
--   family channel, board channel, home REPEATER name.
--   Home repeater MUST be a repeater, not a person.
--   "Set Home Here" saves your current GPS as home.
-- First send / discover / ping will ask for permission by name.
-- A refusal is remembered in Settings > App permissions.
-- v1.1: first-run Permissions pop-up, plus the same pop-up
--   whenever a send / ping / scan comes back "denied".
--   The pop-up tells you exactly where to go and what
--   to turn on. No native dialog exists in the SDK, so
--   the pop-up is a full screen built from wada.ui widgets.

local app = {}

-- ---------- small helpers ----------

local function num(v, d)
  local n = tonumber(v)
  if n == nil then return d end
  return n
end

local function fmt_e6(e6)
  -- e6 is micro-degrees, e.g. 43574440 -> "43.574440"
  if e6 == nil or e6 == 0 then return "no fix" end
  local neg = false
  if e6 < 0 then neg = true e6 = -e6 end
  local whole = math.floor(e6 / 1000000)
  local frac = e6 - whole * 1000000
  local s = whole .. "." .. string.format("%06d", frac)
  if neg then s = "-" .. s end
  return s
end

local function now_str()
  local dt = nil
  if wada.sys.datetime then
    local ok, v = pcall(wada.sys.datetime)
    if ok then dt = v end
  end
  if dt and dt.hour ~= nil then
    return string.format("%02d:%02d", dt.hour, dt.min or 0)
  end
  local ep = nil
  if wada.sys.epoch then
    local ok, v = pcall(wada.sys.epoch)
    if ok then ep = v end
  end
  if ep then return tostring(ep) end
  return "?"
end

local function gps_now()
  -- returns lat_e6, lon_e6, sats, or nil
  if wada.sys.gps then
    local ok, g = pcall(wada.sys.gps)
    if ok and g and g.lat_e6 and g.lat_e6 ~= 0 then
      return g.lat_e6, g.lon_e6, g.sats or 0
    end
  end
  -- fall back to our own advert position
  if wada.mesh.self then
    local ok, s = pcall(wada.mesh.self)
    if ok and s and s.lat_e6 and s.lat_e6 ~= 0 then
      return s.lat_e6, s.lon_e6, 0
    end
  end
  return nil, nil, 0
end

-- ---------- state ----------

local S = {
  screen = "checkin", -- checkin | reach | board | setup
  w = 320, h = 240,
  family_channel = "family",
  board_channel = "local",
  home_name = "Home",
  home_lat_e6 = 0,
  home_lon_e6 = 0,
  last_checkin = "none yet",
  last_fp = nil,
  last_repeats = 0,
  last_ping = "not tested yet",
  ping_ok = false,
  packets = 0,
  scan_note = "Tap Scan to find repeaters near you.",
  board = {}, -- {time, sender, text}
  tick_n = 0,
  discover_busy_until = 0,
  seen_perm_help = 0,
  perm_needed = nil,
  return_screen = "checkin",
}

local lbl_status = nil
local lbl_gps = nil
local lbl_last = nil
local lbl_reach = nil
local lbl_home = nil
local list_reach = nil
local list_board = nil

local function store_load()
  S.family_channel = wada.store.get("family_channel", "family") or "family"
  S.board_channel = wada.store.get("board_channel", "local") or "local"
  S.home_name = wada.store.get("home_name", "Home") or "Home"
  S.home_lat_e6 = num(wada.store.get("home_lat_e6", 0), 0)
  S.home_lon_e6 = num(wada.store.get("home_lon_e6", 0), 0)
  S.last_checkin = wada.store.get("last_checkin", "none yet") or "none yet"
  S.seen_perm_help = num(wada.store.get("seen_perm_help", 0), 0)
end

local function store_save()
  wada.store.set("family_channel", S.family_channel)
  wada.store.set("board_channel", S.board_channel)
  wada.store.set("home_name", S.home_name)
  wada.store.set("home_lat_e6", tostring(S.home_lat_e6))
  wada.store.set("home_lon_e6", tostring(S.home_lon_e6))
  wada.store.set("last_checkin", S.last_checkin)
  wada.store.set("seen_perm_help", tostring(S.seen_perm_help))
end

local function board_save()
  -- keep it small: last 20 posts, JSON in wada.fs if available
  if not wada.fs then return end
  local ok, err = pcall(function()
    local data = wada.json.encode(S.board)
    if data then wada.fs.write("board.json", data) end
  end)
  if not ok then
    -- never crash the app for a save failure
  end
end

local function board_load()
  if not wada.fs then return end
  local ok, data = pcall(function() return wada.fs.read("board.json") end)
  if ok and data and data ~= "" then
    local ok2, t = pcall(wada.json.decode, data)
    if ok2 and type(t) == "table" then S.board = t end
  end
  -- trim to 20
  while #S.board > 20 do table.remove(S.board, 1) end
end

local function board_add(sender, text)
  if text == nil or text == "" then return end
  table.insert(S.board, { time = now_str(), sender = sender or "you", text = text })
  while #S.board > 20 do table.remove(S.board, 1) end
  board_save()
  if S.screen == "board" and list_board then
    list_board:add(now_str() .. " " .. (sender or "you") .. ": " .. text)
  end
end

local function clear_ui()
  local clear = wada.ui.clear or function() end
  clear()
  lbl_status = nil
  lbl_gps = nil
  lbl_last = nil
  lbl_reach = nil
  lbl_home = nil
  list_reach = nil
  list_board = nil
end

-- ---------- Permissions pop-up ----------
-- Wadamesh has no native pop-up / confirm dialog in the SDK.
-- The only modal is wada.ui.input, so the help pop-up is a
-- full screen built from labels + a list + a Got it button.
-- It shows on first open, on demand from Setup, and whenever
-- a send / ping / scan comes back "denied".
-- SDK: a refusal is remembered and the call simply returns
-- false, "denied", which a well-written app should handle.

local function is_denied(err)
  if err == nil then return false end
  local s = string.lower(tostring(err))
  return string.find(s, "denied") ~= nil or string.find(s, "permission") ~= nil
end

local function show_perm_help(needed, return_to)
  S.perm_needed = needed
  if return_to ~= nil and return_to ~= "" and return_to ~= "permhelp" then
    S.return_screen = return_to
  elseif S.screen ~= nil and S.screen ~= "" and S.screen ~= "permhelp" then
    S.return_screen = S.screen
  else
    S.return_screen = "checkin"
  end
  app.show("permhelp")
end

local function build_permhelp()
  local y = 34
  local title = wada.ui.label("Permissions needed", 6, y, 16, wada.ui.colors.text, true)
  y = y + 22
  if S.perm_needed ~= nil and S.perm_needed ~= "" then
    local d = wada.ui.label("Denied: " .. S.perm_needed, 6, y, 12, wada.ui.colors.bad)
    d:width(S.w - 12)
    y = y + 18
  end
  local note = wada.ui.label("Wadamesh asks once, by name. Tap Allow. If you tap Deny, it will not ask again.", 6, y, 12, wada.ui.colors.sub)
  note:width(S.w - 12)
  -- that text wraps to 2 lines on a 320px screen
  y = y + 30
  local list = wada.ui.list(6, y, S.w - 12, 92)
  list:add("1. Close HomeBase")
  list:add("2. Settings > App permissions")
  list:add("3. Tap HomeBase")
  list:add("4. Turn ON: Post to channels")
  list:add("5. Turn ON: Send private msgs")
  list:add("6. Turn ON: Read channel msgs")
  list:add("7. Turn ON: Send discovery probes")
  list:add("8. Open HomeBase, try again")
  y = y + 98
  local b = wada.ui.button("Got it", 6, y, S.w - 12, 32, function()
    S.seen_perm_help = 1
    store_save()
    app.show(S.return_screen or "checkin")
  end)
  if b.bg then b:bg(wada.ui.colors.accent) end
end

-- ---------- tabs ----------

local function build_tabs()
  local bw = math.floor(S.w / 4)
  local bh = 28
  local function tab(label, name, x)
    local b = wada.ui.button(label, x, 0, bw - 2, bh, function()
      app.show(name)
    end)
    if S.screen == name and b.bg then
      b:bg(wada.ui.colors.accent)
    end
    return b
  end
  tab("Check-In", "checkin", 0)
  tab("Reach", "reach", bw)
  tab("Board", "board", bw * 2)
  tab("Setup", "setup", bw * 3)
end

-- ---------- Check-In ----------

local function send_checkin(kind, label_text)
  local lat_e6, lon_e6, sats = gps_now()
  local lat_s = fmt_e6(lat_e6)
  local lon_s = fmt_e6(lon_e6)
  local me = "?"
  if wada.mesh.self then
    local ok, s = pcall(wada.mesh.self)
    if ok and s and s.name then me = s.name end
  end
  local text = kind .. " - " .. me .. " at " .. lat_s .. "," .. lon_s .. " " .. now_str()
  if kind == "NEED HELP" then
    text = "NEED HELP - " .. me .. " at " .. lat_s .. "," .. lon_s .. " " .. now_str() .. " - please reply"
  end

  -- Try DM to home contact first for NEED HELP, otherwise channel.
  -- mesh.send_dm needs the private-send permission, send needs channel-send.
  local ok = false
  local err = ""
  if kind == "NEED HELP" and S.home_name ~= nil and S.home_name ~= "" and S.home_name ~= "Home" then
    if wada.mesh.send_dm then
      ok, err = wada.mesh.send_dm(S.home_name, text)
    end
    if not ok then
      -- fall through to channel, do not fail silently
      ok = false
    end
  end
  if not ok then
    if wada.mesh.send then
      ok, err = wada.mesh.send(S.family_channel, text)
    end
  end

  if ok then
    S.last_checkin = label_text .. " " .. now_str() .. " @ " .. lat_s .. "," .. lon_s
    store_save()
    if lbl_last then lbl_last:set("Last: " .. S.last_checkin) end
    if lbl_status then lbl_status:set(label_text .. " sent") end
    if wada.widget and wada.widget.set then
      wada.widget.set({ title = "HomeBase", value = label_text, line = S.last_checkin })
    end
    if wada.sys.toast then wada.sys.toast(label_text .. " sent") end
    if kind == "NEED HELP" and wada.sys.beep then wada.sys.beep() end
    -- log it locally, one write only (fs is 1/sec)
    if wada.fs then
      local line = now_str() .. "," .. kind .. "," .. lat_s .. "," .. lon_s .. "\n"
      pcall(wada.fs.append, "checkins.csv", line)
    end
  else
    local msg = "Send failed"
    if err and err ~= "" then msg = "Send failed: " .. tostring(err) end
    if is_denied(err) then
      show_perm_help("Post to channels as me", "checkin")
      return
    end
    if lbl_status then lbl_status:set(msg) end
    if wada.sys.toast then wada.sys.toast(msg) end
  end
end

local function build_checkin()
  local y = 34
  lbl_status = wada.ui.label("Ready. Tap a button below.", 6, y, 14, wada.ui.colors.text)
  y = y + 20
  lbl_gps = wada.ui.label("GPS: waiting for fix...", 6, y, 12, wada.ui.colors.sub)
  y = y + 18
  lbl_last = wada.ui.label("Last: " .. S.last_checkin, 6, y, 12, wada.ui.colors.sub)
  lbl_last:width(S.w - 12)
  y = y + 24

  local bw = S.w - 12
  local bh = 38
  local b1 = wada.ui.button("I'm OK", 6, y, bw, bh, function() send_checkin("OK", "I'm OK") end)
  if b1.bg then b1:bg(wada.ui.colors.good) end
  y = y + bh + 6
  local b2 = wada.ui.button("Heading Home", 6, y, bw, bh, function() send_checkin("HEADING HOME", "Heading Home") end)
  if b2.bg then b2:bg(wada.ui.colors.accent) end
  y = y + bh + 6
  local b3 = wada.ui.button("NEED HELP", 6, y, bw, bh, function() send_checkin("NEED HELP", "NEED HELP") end)
  if b3.bg then b3:bg(wada.ui.colors.bad) end
end

-- ---------- Reach Home ----------

local function refresh_reach_list()
  if not list_reach then return end
  list_reach:clear()
  local lat_e6, lon_e6 = gps_now()
  if not lat_e6 then
    list_reach:add("No GPS fix yet - go outside.")
    return
  end
  if not wada.mesh.contacts then
    list_reach:add("Contacts not available on this firmware.")
    return
  end
  local ok, contacts = pcall(wada.mesh.contacts, 0, 100)
  if not ok or not contacts then
    list_reach:add("Could not read contacts.")
    return
  end
  local shown = 0
  for _, c in ipairs(contacts) do
    if c.type == 2 and c.lat_e6 and c.lat_e6 ~= 0 then
      -- repeater with a position
      local dist = 0
      local bear = 0
      if wada.geo and wada.geo.distance then
        local ok2, d = pcall(wada.geo.distance, lat_e6 / 1000000, lon_e6 / 1000000, c.lat_e6 / 1000000, c.lon_e6 / 1000000)
        if ok2 then dist = d or 0 end
      end
      if wada.geo and wada.geo.bearing then
        local ok2, b = pcall(wada.geo.bearing, lat_e6 / 1000000, lon_e6 / 1000000, c.lat_e6 / 1000000, c.lon_e6 / 1000000)
        if ok2 then bear = b or 0 end
      end
      local km = string.format("%.1f", dist / 1000)
      list_reach:add((c.name or c.pubkey or "?") .. " - " .. km .. " km, " .. math.floor(bear) .. " deg")
      shown = shown + 1
      if shown >= 12 then break end
    end
  end
  if shown == 0 then
    list_reach:add("No repeaters with a position yet.")
    list_reach:add("Tap Scan, then wait 15 sec.")
  end
end

local function build_reach()
  local y = 34
  local home_txt = "Home: not set - use Setup, Set Home Here"
  if S.home_lat_e6 ~= 0 then
    home_txt = "Home: " .. fmt_e6(S.home_lat_e6) .. "," .. fmt_e6(S.home_lon_e6)
    local lat_e6, lon_e6 = gps_now()
    if lat_e6 and wada.geo and wada.geo.distance then
      local ok, d = pcall(wada.geo.distance, lat_e6 / 1000000, lon_e6 / 1000000, S.home_lat_e6 / 1000000, S.home_lon_e6 / 1000000)
      if ok and d then
        local bear_txt = ""
        if wada.geo.bearing then
          local ok2, b = pcall(wada.geo.bearing, lat_e6 / 1000000, lon_e6 / 1000000, S.home_lat_e6 / 1000000, S.home_lon_e6 / 1000000)
          if ok2 and b then bear_txt = ", " .. math.floor(b) .. " deg" end
        end
        home_txt = home_txt .. " - " .. string.format("%.1f", d / 1000) .. " km away" .. bear_txt
      end
    end
  end
  lbl_home = wada.ui.label(home_txt, 6, y, 12, wada.ui.colors.text)
  lbl_home:width(S.w - 12)
  y = y + 20
  lbl_reach = wada.ui.label(S.last_ping, 6, y, 12, wada.ui.colors.sub)
  lbl_reach:width(S.w - 12)
  y = y + 20

  local bw = math.floor((S.w - 18) / 3)
  wada.ui.button("Test Home", 6, y, bw, 32, function()
    -- ping the home contact / repeater, result comes in on_ping
    if not wada.mesh.ping then
      S.last_ping = "Ping not available on this firmware."
      if lbl_reach then lbl_reach:set(S.last_ping) end
      return
    end
    local target = S.home_name
    if target == nil or target == "" or target == "Home" then
      S.last_ping = "Set your home REPEATER name in Setup first - it must be a repeater, not a person."
      if lbl_reach then lbl_reach:set(S.last_ping) end
      if wada.sys.toast then wada.sys.toast("Set home repeater first") end
      return
    end
    local tag, err = wada.mesh.ping(target)
    if tag then
      S.last_ping = "Pinging " .. target .. "... wait 20 sec."
    elseif is_denied(err) then
      show_perm_help("Send discovery probes", "reach")
      return
    else
      S.last_ping = "Ping failed: " .. tostring(err or "?")
    end
    if lbl_reach then lbl_reach:set(S.last_ping) end
  end)
  wada.ui.button("Scan", 6 + bw + 3, y, bw, 32, function()
    if not wada.mesh.discover then
      S.scan_note = "Discover not available."
      if lbl_reach then lbl_reach:set(S.scan_note) end
      return
    end
    local now = wada.sys.millis and wada.sys.millis() or 0
    if now < S.discover_busy_until then
      if wada.sys.toast then wada.sys.toast("Wait 15 sec between scans") end
      return
    end
    local ok, err = wada.mesh.discover()
    if ok then
      S.discover_busy_until = now + 15000
      S.scan_note = "Scanning... wait 10 sec, then Scan again to refresh."
      if lbl_reach then lbl_reach:set(S.scan_note) end
      -- give replies a few seconds, then refresh the list
      if wada.timer.after then
        wada.timer.after(8000, function() refresh_reach_list() end)
      end
    elseif is_denied(err) then
      show_perm_help("Send discovery probes", "reach")
      return
    else
      S.scan_note = "Scan failed: " .. tostring(err or "?")
      if lbl_reach then lbl_reach:set(S.scan_note) end
    end
  end)
  wada.ui.button("Set Home Here", 6 + (bw + 3) * 2, y, bw, 32, function()
    local lat_e6, lon_e6 = gps_now()
    if not lat_e6 then
      if wada.sys.toast then wada.sys.toast("No GPS fix yet") end
      return
    end
    S.home_lat_e6 = lat_e6
    S.home_lon_e6 = lon_e6
    store_save()
    if wada.sys.toast then wada.sys.toast("Home saved here") end
    app.show("reach")
  end)
  y = y + 40
  wada.ui.label("Repeaters near you:", 6, y, 12, wada.ui.colors.sub)
  y = y + 16
  list_reach = wada.ui.list(6, y, S.w - 12, S.h - y - 6)
  refresh_reach_list()
end

-- ---------- Storm Board ----------

local function post_board(text)
  if text == nil or text == "" then return end
  board_add("you", text)
  if wada.mesh.send then
    local ok, err = wada.mesh.send(S.board_channel, text)
    if not ok then
      if is_denied(err) then
        show_perm_help("Post to channels as me", "board")
        return
      end
      if wada.sys.toast then
        wada.sys.toast("Board post failed: " .. tostring(err or "?"))
      end
    end
  end
end

local function build_board()
  local y = 34
  wada.ui.label("Board: " .. S.board_channel .. " - newest at bottom", 6, y, 12, wada.ui.colors.sub)
  y = y + 18
  list_board = wada.ui.list(6, y, S.w - 12, 96)
  for _, p in ipairs(S.board) do
    list_board:add((p.time or "?") .. " " .. (p.sender or "?") .. ": " .. (p.text or ""))
  end
  if #S.board == 0 then
    list_board:add("No posts yet. Tap a preset below,")
    list_board:add("or Post Update to write your own.")
  end
  y = y + 102
  local bw = math.floor((S.w - 18) / 2)
  wada.ui.button("Post Update", 6, y, bw, 32, function()
    if not wada.ui.input then return end
    wada.ui.input("Board update", "", function(t)
      if t then post_board(t) app.show("board") end
    end, 120)
  end)
  wada.ui.button("All Clear", 6 + bw + 6, y, bw, 32, function() post_board("All clear - " .. now_str()) app.show("board") end)
  y = y + 38
  wada.ui.button("Road Closed", 6, y, bw, 32, function() post_board("Road closed - " .. now_str()) app.show("board") end)
  wada.ui.button("Power Out", 6 + bw + 6, y, bw, 32, function() post_board("Power out - " .. now_str()) app.show("board") end)
end

-- ---------- Setup ----------

local function build_setup()
  if wada.ui.scroll then wada.ui.scroll(true) end
  local y = 34
  wada.ui.label("Family channel: " .. S.family_channel, 6, y, 12, wada.ui.colors.text)
  y = y + 16
  wada.ui.label("Board channel: " .. S.board_channel, 6, y, 12, wada.ui.colors.text)
  y = y + 16
  wada.ui.label("Home repeater: " .. S.home_name, 6, y, 12, wada.ui.colors.text)
  y = y + 16
  local warn = wada.ui.label("Must be a REPEATER, not a person.", 6, y, 12, wada.ui.colors.bad, true)
  y = y + 16
  local expl = wada.ui.label("Use your home repeater's exact name. Test Home pings it. NEED HELP messages it first.", 6, y, 12, wada.ui.colors.sub)
  expl:width(S.w - 12)
  y = y + 30
  wada.ui.label("Home: " .. fmt_e6(S.home_lat_e6) .. "," .. fmt_e6(S.home_lon_e6), 6, y, 12, wada.ui.colors.sub)
  y = y + 20
  local bw = S.w - 12
  wada.ui.button("Set Family Channel", 6, y, bw, 30, function()
    if wada.ui.input then
      wada.ui.input("Family channel", S.family_channel, function(t)
        if t and t ~= "" then S.family_channel = t store_save() end
        app.show("setup")
      end)
    end
  end)
  y = y + 34
  wada.ui.button("Set Board Channel", 6, y, bw, 30, function()
    if wada.ui.input then
      wada.ui.input("Board channel", S.board_channel, function(t)
        if t and t ~= "" then S.board_channel = t store_save() end
        app.show("setup")
      end)
    end
  end)
  y = y + 34
  wada.ui.button("Set Home Repeater Name", 6, y, bw, 30, function()
    if wada.ui.input then
      wada.ui.input("Home repeater name", S.home_name, function(t)
        if t and t ~= "" then S.home_name = t store_save() end
        app.show("setup")
      end)
    end
  end)
  y = y + 34
  wada.ui.button("Permissions - How To Fix", 6, y, bw, 30, function()
    show_perm_help(nil, "setup")
  end)
end

-- ---------- show / lifecycle ----------

function app.show(name)
  S.screen = name
  clear_ui()
  if wada.ui.scroll then wada.ui.scroll(false) end
  build_tabs()
  if name == "checkin" then
    build_checkin()
  elseif name == "reach" then
    build_reach()
  elseif name == "board" then
    build_board()
  elseif name == "setup" then
    build_setup()
  elseif name == "permhelp" then
    build_permhelp()
  else
    build_checkin()
  end
end

function app.on_open(w, h)
  S.w = w or 320
  S.h = h or 240
  store_load()
  board_load()
  if wada.sys.keep_awake then
    -- keep the screen on while wardriving / waiting for a reply.
    -- Released automatically when the app closes.
    pcall(wada.sys.keep_awake, true)
  end
  if wada.timer.every then wada.timer.every(2000) end
  if S.seen_perm_help == 1 then
    app.show("checkin")
  else
    -- first run: show the Permissions pop-up before anything
    -- can fail with "denied". Got it marks it seen.
    show_perm_help(nil, "checkin")
  end
end

function app.on_tick()
  S.tick_n = S.tick_n + 1
  -- update GPS label on the front screen, cheaply
  if S.screen == "checkin" and lbl_gps then
    local lat_e6, lon_e6, sats = gps_now()
    if lat_e6 then
      lbl_gps:set("GPS: " .. fmt_e6(lat_e6) .. "," .. fmt_e6(lon_e6) .. " sats " .. tostring(sats))
    else
      lbl_gps:set("GPS: waiting for fix... go outside")
    end
  end
  -- poll repeats for the last check-in, if we have a fingerprint
  -- wada.mesh.repeats needs a fingerprint from a successful send.
  -- We do not store the fingerprint in v1 (send returns ok only in
  -- the simple path), so this is a no-op placeholder kept small.
  -- Keep tick short: no mesh calls every tick except GPS above.
end

function app.on_input(ev)
  if not ev then return end
  if ev.type == "swipe" then
    local order = { "checkin", "reach", "board", "setup" }
    local idx = 1
    for i, n in ipairs(order) do if n == S.screen then idx = i end end
    if ev.dir == "left" then
      idx = idx + 1
      if idx > #order then idx = 1 end
      app.show(order[idx])
    elseif ev.dir == "right" then
      idx = idx - 1
      if idx < 1 then idx = #order end
      app.show(order[idx])
    end
  elseif ev.type == "key" then
    if ev.key == "right" or ev.key == "l" then
      app.on_input({ type = "swipe", dir = "left" })
    elseif ev.key == "left" or ev.key == "h" then
      app.on_input({ type = "swipe", dir = "right" })
    end
  end
end

function app.on_message(m)
  if not m then return end
  -- Board posts arrive here when channel-read permission is granted.
  if m.kind == "channel" and m.channel == S.board_channel then
    board_add(m.sender or "?", m.text or "")
    if S.screen == "board" then
      -- list will be rebuilt next time the tab opens; toast for now
      if wada.sys.toast then wada.sys.toast("Board: " .. (m.sender or "?")) end
    end
  elseif m.kind == "dm" or m.kind == "room" then
    if wada.sys.toast then wada.sys.toast("DM from " .. (m.sender or "?")) end
  end
end

function app.on_packet(p)
  if not p then return end
  S.packets = S.packets + 1
  -- Keep this very short: counting only. No UI work here.
end

function app.on_ping(r)
  if not r then return end
  if r.ok then
    S.ping_ok = true
    S.last_ping = "Home reachable: " .. tostring(r.hops or "?") .. " hops, RTT " .. tostring(r.rtt_ms or "?") .. " ms, SNR " .. tostring(r.snr or "?")
  else
    S.ping_ok = false
    S.last_ping = "Home NOT reachable: " .. tostring(r.err or "no reply")
  end
  if S.screen == "reach" and lbl_reach then
    lbl_reach:set(S.last_ping)
  end
  if wada.sys.toast then wada.sys.toast(S.last_ping) end
end

function app.on_close()
  store_save()
  board_save()
  if wada.sys.keep_awake then pcall(wada.sys.keep_awake, false) end
end

return app
