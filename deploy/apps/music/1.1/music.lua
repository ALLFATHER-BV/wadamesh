-- Music (Lua): plays the MP3 and WAV files in the Music folder of the SD card.
-- Previous / play-pause / next, shuffle, repeat (all or one), the track list,
-- and it keeps going through the list with the screen off: the firmware tells
-- the app when a track ends (app.on_audio) even while the display is asleep.
--
-- Folders inside Music are searched three levels deep, so Music/Artist/Album/
-- works. Without a Music folder it plays the audio files in the card's top folder.
-- Boards without card access play the files in the app's own folder instead.
--
-- Radio (1.1, firmware with caps().audio_stream): Icecast / Shoutcast MP3
-- stations over Wi-Fi, with the song title the station sends. The station list
-- is kept in the app's store; it starts with a few presets and the user can add
-- and remove stations. A live stream cannot pause, so play/stop instead.
local ui, sys, timer, store = wada.ui, wada.sys, wada.timer, wada.store
local audio, sd, fs = wada.audio, wada.sd, wada.fs
local tr = sys.tr or function(x) return x end
local C = ui.colors
local PANEL = C.panel or 0x15181B
local app = {}

local SYM_PREV, SYM_PLAY, SYM_PAUSE = "\xEF\x81\x88", "\xEF\x81\x8B", "\xEF\x81\x8C"
local SYM_NEXT, SYM_SHUFFLE, SYM_LOOP = "\xEF\x81\x91", "\xEF\x81\xB4", "\xEF\x81\xB9"
local SYM_STOP, SYM_RADIO = "\xEF\x81\x8D", "\xEF\x87\xAB"
local MAX_TRACKS = 200        -- each list row is a real button; keep the page light
local MAX_DEPTH = 3
local MAX_STATIONS = 30
local MAX_URL = 140           -- a store line holds under 192 bytes: key, name and address
-- The whole app store is 2048 bytes and a line past it is dropped on save, so the
-- stations get a byte budget of their own and leave room for the other settings.
local STATION_BYTES = 1400
local PRESETS = {
  { name = "SomaFM Groove Salad", url = "http://ice1.somafm.com/groovesalad-128-mp3" },
  { name = "SomaFM Drone Zone", url = "http://ice1.somafm.com/dronezone-128-mp3" },
  { name = "SomaFM Secret Agent", url = "http://ice1.somafm.com/secretagent-128-mp3" },
  { name = "Radio Paradise", url = "http://stream.radioparadise.com/mp3-128" },
}

local caps = sys.caps and sys.caps() or {}
local W, H, LH12, LH16
local title_lbl, sub_lbl, state_lbl, pos_lbl
local b_prev, b_play, b_next, b_shuf, b_rep, b_view
local list
local tracks = {}             -- { path = "sd:/Music/a/b.mp3" or "b.mp3", name, folder }
local order = {}              -- play order: indexes into tracks
local cur = 0                 -- position in order (0 = nothing yet)
local playing, paused = false, false
local shuffle = store and store.get("shuffle") == "1"
local rep = tonumber(store and store.get("repeat") or "0") or 0   -- 0 off, 1 all, 2 one
local t_start, t_paused_at, t_paused = 0, 0, 0
local errors = 0
local last_err = nil          -- why the last play() failed, shown until something plays
local scan = nil              -- { queue = {{dir, depth}}, start = n } while scanning
local mode = "sd"             -- "sd", "app" or "none"
local lib_msg = nil           -- { title, sub } when the library came up empty

-- radio
local CAN_STREAM = caps.audio_stream == true and audio ~= nil
local view = (CAN_STREAM and store and store.get("view", "") == "radio") and "radio" or "library"
local stations = {}           -- { name, url }
local st_cur = 0
local r_playing = false
local r_title, r_buffering, r_err = "", false, nil
local removing = false        -- the next station tapped is removed

local function is_audio(name)
  local l = name:lower()
  return l:sub(-4) == ".mp3" or l:sub(-4) == ".wav"
end
local function strip_ext(name) return (name:gsub("%.[^%.]+$", "")) end

local function fmt_time(ms)
  local s = ms // 1000
  if s >= 3600 then return string.format("%d:%02d:%02d", s // 3600, (s // 60) % 60, s % 60) end
  return string.format("%d:%02d", s // 60, s % 60)
end

-- E-paper (T-Deck Pro and Max): every redraw is a panel refresh and every tenth
-- one flashes the whole screen, so no running clock there; the screen changes
-- only when the track or the state does.
local EPAPER = caps.epaper == true

local function elapsed()
  if not playing then return 0 end
  local now = paused and t_paused_at or sys.millis()
  return now - t_start - t_paused
end

local function save_prefs()
  if not store then return end
  store.set("shuffle", shuffle and "1" or "0")
  store.set("repeat", tostring(rep))
end

local function build_order(keep)
  order = {}
  for i = 1, #tracks do order[i] = i end
  if shuffle then
    for i = #order, 2, -1 do
      local j = math.random(i)
      order[i], order[j] = order[j], order[i]
    end
    -- keep the current track where we are, so shuffling does not jump
    if keep then
      for i = 1, #order do
        if order[i] == keep then order[1], order[i] = order[i], order[1]; break end
      end
      cur = 1
    end
  elseif keep then
    cur = keep
  end
end

-- Relabelling a button corrupted memory on firmware before beta_95 (button:set
-- wrote into the button object, not its label). caps().panel arrived with the
-- fix, so older firmware keeps fixed glyphs and shows state by colour alone.
local can_relabel = caps.panel == true
local function btn_set(b, txt) if can_relabel then b:set(txt) end end

local function paint_buttons()
  if b_view then b_view:color(view == "radio" and C.accent or C.sub) end
  if view == "radio" then
    btn_set(b_play, r_playing and SYM_STOP or SYM_PLAY)
    b_play:color(r_playing and C.accent or C.text)
    b_shuf:color(C.sub)
    b_rep:color(C.sub)
    return
  end
  btn_set(b_play, playing and not paused and SYM_PAUSE or SYM_PLAY)
  b_play:color(playing and not paused and C.accent or C.text)
  b_shuf:color(shuffle and C.accent or C.sub)
  btn_set(b_rep, rep == 2 and (SYM_LOOP .. " 1") or SYM_LOOP)
  b_rep:color(rep > 0 and C.accent or C.sub)
end

local function host_of(url) return url:match("^%a+://([^/:?]+)") or url end

local function paint_radio()
  local s = st_cur > 0 and stations[st_cur] or nil
  title_lbl:set(s and s.name or tr("Internet radio"))
  sub_lbl:set(r_playing and r_title ~= "" and r_title or (s and host_of(s.url) or tr("Add station")))
  pos_lbl:set(s and string.format("%d / %d", st_cur, #stations) or "")
  if not r_playing and r_err == "muted" then
    state_lbl:set(tr("Sound is off: Settings > Sound"))
    state_lbl:color(C.warn or C.bad)
  elseif not r_playing and r_err == "no wi-fi" then
    state_lbl:set(tr("No Wi-Fi: connect in Settings"))
    state_lbl:color(C.warn or C.bad)
  elseif not r_playing and r_err then
    state_lbl:set(tr("Cannot play") .. ": " .. r_err)
    state_lbl:color(C.bad)
  elseif not r_playing then
    state_lbl:set(s and tr("Stopped") or "")
    state_lbl:color(C.sub)
  elseif r_buffering then
    state_lbl:set(tr("Buffering..."))
    state_lbl:color(C.sub)
  else
    state_lbl:set(tr("Playing"))
    state_lbl:color(C.accent)
  end
  paint_buttons()
end

local function paint_now()
  if view == "radio" then paint_radio(); return end
  local t = cur > 0 and tracks[order[cur]] or nil
  if t then
    title_lbl:set(t.name)
    sub_lbl:set(t.folder ~= "" and t.folder or tr("Music"))
    pos_lbl:set(string.format("%d / %d", order[cur], #tracks))
  elseif scan then
    title_lbl:set(string.format(tr("Looking for music... %d"), #tracks))
    sub_lbl:set(""); pos_lbl:set("")
  elseif lib_msg then
    title_lbl:set(lib_msg[1]); sub_lbl:set(lib_msg[2]); pos_lbl:set("")
  end
  if not playing and last_err == "muted" then
    state_lbl:set(tr("Sound is off: Settings > Sound"))   -- apps follow the device's sound switch
    state_lbl:color(C.warn or C.bad)
  elseif not playing and last_err then
    state_lbl:set(tr("Cannot play") .. ": " .. last_err)
    state_lbl:color(C.bad)
  elseif not playing then
    state_lbl:set(#tracks > 0 and tr("Stopped") or "")
    state_lbl:color(C.sub)
  elseif paused then
    state_lbl:set(EPAPER and tr("Paused") or (tr("Paused") .. "  " .. fmt_time(elapsed())))
    state_lbl:color(C.sub)
  else
    state_lbl:set(EPAPER and tr("Playing") or (tr("Playing") .. "  " .. fmt_time(elapsed())))
    state_lbl:color(C.accent)
  end
  paint_buttons()
end

local function play_at(k)
  if #tracks == 0 then return end
  cur = k
  local t = tracks[order[cur]]
  local ok, err = audio.play(t.path)
  last_err = not ok and tostring(err) or nil
  if ok then
    playing, paused = true, false
    t_start, t_paused, t_paused_at = sys.millis(), 0, 0
    if store then store.set("last", t.path) end
    if list and list.select then list:select(order[cur]) end
  else
    playing, paused = false, false
  end
  paint_now()
  return ok
end

local radio_step, radio_toggle

local function step(dir)              -- next (1) or previous (-1), wrapping
  if view == "radio" then radio_step(dir); return end
  if #tracks == 0 then return end
  local k = cur + dir
  if k > #order then k = 1 elseif k < 1 then k = #order end
  play_at(k)
end

local function toggle()
  if view == "radio" then radio_toggle(); return end
  if #tracks == 0 then return end
  if not playing then play_at(cur > 0 and cur or 1); return end
  if paused then
    if audio.resume() then
      paused = false
      t_paused = t_paused + (sys.millis() - t_paused_at)
    end
  else
    if audio.pause() then paused, t_paused_at = true, sys.millis() end
  end
  paint_now()
end

-- ---- the library ------------------------------------------------------------
local function add_track(path, name, folder)
  if #tracks >= MAX_TRACKS then return end
  tracks[#tracks + 1] = { path = path, name = strip_ext(name), folder = folder }
end

local function fill_library_list()
  list:clear()
  for i, t in ipairs(tracks) do
    list:add(t.folder ~= "" and (t.name .. "  \xC2\xB7  " .. t.folder) or t.name,
             function()
               for k = 1, #order do if order[k] == i then play_at(k); return end end
             end)
  end
  if cur > 0 and list.select then list:select(order[cur]) end
end

local function finish_scan()
  local no_card = scan and scan.no_card
  scan = nil
  table.sort(tracks, function(a, b) return a.path:lower() < b.path:lower() end)
  -- start where the last session left off
  local last = store and store.get("last")
  local keep = nil
  for i, t in ipairs(tracks) do if t.path == last then keep = i; break end end
  build_order(keep)
  if #tracks == 0 then
    lib_msg = { no_card and tr("No SD card") or tr("No music found"),
                mode == "sd" and tr("Put MP3 or WAV files in a Music folder on the SD card.")
                or tr("Add MP3 or WAV files to this app's folder.") }
  else
    if cur == 0 then cur = 1 end
    if #tracks >= MAX_TRACKS and view == "library" then
      sys.toast(string.format(tr("Showing the first %d tracks"), MAX_TRACKS), 2500)
    end
  end
  if view == "library" then fill_library_list(); paint_now() end
  timer.every(500)                    -- from here on the tick only updates the clock
end

-- One directory page per tick: a card folder can be large and a callback has an
-- instruction budget. Sub-folders join the queue up to MAX_DEPTH.
local function scan_step()
  local job = scan.queue[1]
  if not job or #tracks >= MAX_TRACKS then finish_scan(); return end
  local entries, err = sd.list(job.dir, scan.start, 48)
  if not entries then
    table.remove(scan.queue, 1); scan.start = 1
    if err == "busy" then table.insert(scan.queue, 1, job); return end   -- the card is busy: try again next tick
    if err == "no sd" then scan.no_card = true; scan.queue = {}; return end
    if job.dir == "/Music" then
      -- no Music folder: the audio files in the top folder of the card, not its sub-folders
      scan.queue[#scan.queue + 1] = { dir = "/", depth = MAX_DEPTH, root = true }
    end
    return
  end
  local folder = job.dir:gsub("^/Music/?", ""):gsub("^/", "")
  for _, e in ipairs(entries) do
    if e.type == "dir" then
      if job.depth < MAX_DEPTH and not job.root and e.name:sub(1, 1) ~= "." then
        scan.queue[#scan.queue + 1] = { dir = job.dir .. "/" .. e.name, depth = job.depth + 1 }
      end
    elseif is_audio(e.name) and e.name:sub(1, 2) ~= "._" then
      add_track("sd:" .. (job.dir == "/" and "" or job.dir) .. "/" .. e.name, e.name, folder)
    end
  end
  if entries.truncated then scan.start = entries.next
  else table.remove(scan.queue, 1); scan.start = 1 end
  if view == "library" then title_lbl:set(string.format(tr("Looking for music... %d"), #tracks)) end
end

local function start_library()
  if not audio then
    mode = "none"
    title_lbl:set(tr("No speaker"))
    sub_lbl:set(tr("This device cannot play music."))
    return
  end
  if caps.audio_sd and sd and sd.list then
    mode = "sd"
    scan = { queue = { { dir = "/Music", depth = 1 } }, start = 1 }
    if view == "library" then title_lbl:set(tr("Looking for music...")) end
    timer.every(60)
  elseif fs and fs.list then
    mode = "app"
    for _, name in ipairs(fs.list() or {}) do
      if type(name) == "table" then name = name.name end
      if name and is_audio(name) then add_track(name, name, "") end
    end
    finish_scan()
  else
    mode = "none"
    finish_scan()
  end
end

-- ---- radio ------------------------------------------------------------------
-- Stations live in the store as st_n plus st1..stN = "name|address".
local saved_n = 0   -- st keys written last time: the ones past the list are cleared
local function station_bytes(list_)
  local n = 0
  for i, s in ipairs(list_) do n = n + #("st" .. i) + #s.name + #s.url + 3 end
  return n
end
local function save_stations()
  if not store then return end
  store.set("st_n", tostring(#stations))
  for i, s in ipairs(stations) do store.set("st" .. i, s.name .. "|" .. s.url) end
  for i = #stations + 1, saved_n do store.set("st" .. i, nil) end
  saved_n = #stations
end

local function load_stations()
  stations = {}
  local n = store and tonumber(store.get("st_n", "")) or nil
  if not n and store and store.get("st1", "") ~= "" then
    -- st_n missing but stations saved: count them rather than overwrite the list
    n = 0
    while n < MAX_STATIONS and store.get("st" .. (n + 1), "") ~= "" do n = n + 1 end
  end
  if not n then
    for i, p in ipairs(PRESETS) do stations[i] = { name = p.name, url = p.url } end
    save_stations()
  else
    for i = 1, math.min(n, MAX_STATIONS) do
      local v = tostring(store.get("st" .. i, ""))
      local name, url = v:match("^(.-)|(.+)$")
      if name and url then stations[#stations + 1] = { name = name, url = url } end
    end
    saved_n = n
  end
  st_cur = math.min(tonumber(store and store.get("st_last", "") or "") or 1, #stations)
end

local function play_station(i)
  if i < 1 or i > #stations then return end
  st_cur = i
  local ok, err = audio.play(stations[i].url)
  r_err = not ok and tostring(err) or nil
  r_playing = ok and true or false
  r_title, r_buffering = "", r_playing
  if store then store.set("st_last", tostring(i)) end
  if list and list.select then list:select(i) end
  paint_now()
end

radio_step = function(dir)
  if #stations == 0 then return end
  local k = st_cur + dir
  if k > #stations then k = 1 elseif k < 1 then k = #stations end
  play_station(k)
end

radio_toggle = function()
  if r_playing then
    audio.stop()
    r_playing, r_buffering = false, false
    paint_now()
  elseif #stations > 0 then
    play_station(st_cur > 0 and st_cur or 1)
  end
end

local fill_radio_list

local function add_station()
  if not ui.input then return end
  if #stations >= MAX_STATIONS then
    sys.toast(string.format(tr("Up to %d stations"), MAX_STATIONS), 2000); return
  end
  pcall(ui.input, tr("Stream address (http://)"), "http://", function(url)
    if not url then return end
    url = url:match("^%s*(.-)%s*$")
    if not url:lower():match("^http://[^/]+") then
      sys.toast(tr("Only http:// streams can play"), 2500); return
    end
    if #url > MAX_URL then sys.toast(tr("Address too long"), 2000); return end
    -- one prompt at a time: the name asks once the address dialog has closed
    timer.after(150, function()
      pcall(ui.input, tr("Station name"), host_of(url), function(name)
        if not name then return end
        name = name:gsub("|", "/"):match("^%s*(.-)%s*$")
        if name == "" then name = host_of(url) end
        name = name:sub(1, 40)
        local probe = { table.unpack(stations) }
        probe[#probe + 1] = { name = name, url = url }
        if station_bytes(probe) > STATION_BYTES then
          sys.toast(string.format(tr("Up to %d stations"), #stations), 2500); return
        end
        stations[#stations + 1] = { name = name, url = url }
        save_stations()
        fill_radio_list()
        st_cur = #stations
        if list.select then list:select(st_cur) end
        paint_now()
      end, 40)
    end)
  end, MAX_URL)
end

local function tap_station(i)
  if not removing then play_station(i); return end
  removing = false
  if st_cur == i and r_playing then audio.stop(); r_playing = false end
  table.remove(stations, i)
  if st_cur >= i then st_cur = math.max(st_cur - 1, #stations > 0 and 1 or 0) end
  if store then store.set("st_last", tostring(st_cur)) end
  save_stations()
  fill_radio_list()
  sys.toast(tr("Removed"), 1200)
  paint_now()
end

fill_radio_list = function()
  list:clear()
  for i, s in ipairs(stations) do list:add(s.name, function() tap_station(i) end) end
  list:add("+  " .. tr("Add station"), add_station)
  if #stations > 0 then
    list:add("-  " .. tr("Remove a station"), function()
      removing = not removing
      if removing then sys.toast(tr("Tap a station to remove it"), 2000) end
    end)
  end
  if st_cur > 0 and list.select then list:select(st_cur) end
end

local function set_view(v)
  if v == view then return end
  audio.stop()
  playing, paused, r_playing, r_buffering, removing = false, false, false, false, false
  view = v
  if store then store.set("view", v) end
  if v == "radio" then fill_radio_list() else fill_library_list() end
  paint_now()
end

-- The live song title and the buffering flag come from status(); repaint only
-- when one of them changes (an e-paper redraw is a panel refresh).
local function radio_poll()
  if not r_playing or not audio.status then return end
  local st = audio.status()
  if not st or st.source ~= "net" then return end
  local title, buf = st.title or "", st.buffering == true
  if title ~= r_title or buf ~= r_buffering then
    r_title, r_buffering = title, buf
    paint_now()
  end
end

-- ---- screen -----------------------------------------------------------------
function app.on_open(w, h)
  W, H = w, h
  LH12, LH16 = ui.text_h(12), ui.text_h(16)
  local M, y = 4, 4

  -- now playing
  local ph = LH16 + 2 * LH12 + 14
  if ui.panel then ui.panel(M, y, W - 2 * M, ph, PANEL, 8) end
  title_lbl = ui.label("", M + 8, y + 5, 16, C.text, true); title_lbl:width(W - 2 * M - 16)
  sub_lbl = ui.label("", M + 8, y + 5 + LH16, 12, C.sub); sub_lbl:width(W - 2 * M - 16)
  state_lbl = ui.label("", M + 8, y + 7 + LH16 + LH12, 12, C.sub)
  local pw = ui.text_w and ui.text_w("200 / 200", 12) or 70
  pos_lbl = ui.label("", W - M - 8 - pw, y + 7 + LH16 + LH12, 12, C.sub); pos_lbl:width(pw, "right")
  y = y + ph + 6

  -- controls: previous, play/pause, next, shuffle, repeat
  local gap = 4
  local nb = CAN_STREAM and 6 or 5
  local bw = (W - 2 * M - (nb - 1) * gap) // nb
  local bh = math.max(32, LH16 + 12)
  local function btn(i, txt, fn) return ui.button(txt, M + (i - 1) * (bw + gap), y, bw, bh, fn) end
  b_prev = btn(1, SYM_PREV, function() step(-1) end)
  b_play = btn(2, SYM_PLAY, toggle)
  b_next = btn(3, SYM_NEXT, function() step(1) end)
  b_shuf = btn(4, SYM_SHUFFLE, function()
    if view == "radio" then return end
    shuffle = not shuffle
    build_order(cur > 0 and order[cur] or nil)
    save_prefs(); paint_buttons()
  end)
  b_rep = btn(5, SYM_LOOP, function()
    if view == "radio" then return end
    rep = (rep + 1) % 3
    save_prefs(); paint_buttons()
    sys.toast(rep == 0 and tr("Repeat off") or rep == 1 and tr("Repeat all") or tr("Repeat this track"), 1200)
  end)
  if CAN_STREAM then
    b_view = btn(6, SYM_RADIO, function()
      set_view(view == "radio" and "library" or "radio")
      sys.toast(view == "radio" and tr("Radio") or tr("Music"), 900)
    end)
  end
  y = y + bh + 6

  list = ui.list(M, y, W - 2 * M, H - y - M)
  paint_buttons()
  start_library()
  if CAN_STREAM then
    load_stations()
    if view == "radio" then fill_radio_list(); paint_now() end
  end
end

function app.on_tick(dt)
  if scan then scan_step() end
  if view == "radio" then radio_poll(); return end
  if scan then return end
  if playing and not paused and not EPAPER then paint_now() end
end

-- The firmware calls this when playback changes state, also with the screen off.
function app.on_audio(st)
  if view == "radio" then
    if st.state == "ended" or st.state == "error" then
      r_playing, r_buffering = false, false
      r_err = st.state == "error" and (st.error or "?") or nil
      paint_now()
    end
    return
  end
  if st.state == "ended" then
    errors = 0
    if rep == 2 then play_at(cur)
    elseif cur < #order or rep == 1 then step(1)
    else playing, paused = false, false; paint_now() end
  elseif st.state == "error" then
    errors = errors + 1
    playing = false
    last_err = st.error or "?"
    paint_now()
    if errors < 3 and #tracks > 1 then step(1) end   -- skip a bad file, but never loop on a bad card
  end
end

-- Keyboards: space plays or pauses, n and p (or the arrows) change track,
-- r switches between the music library and the radio.
-- Swiping left and right on the screen changes track too.
function app.on_input(ev)
  if ev.type == "key" then
    if ev.key == " " then toggle()
    elseif ev.key == "n" or ev.key == "right" then step(1)
    elseif ev.key == "p" or ev.key == "left" then step(-1)
    elseif ev.key == "r" and CAN_STREAM then set_view(view == "radio" and "library" or "radio") end
  elseif ev.type == "swipe" then
    if ev.dir == "left" then step(1) elseif ev.dir == "right" then step(-1) end
  end
end

-- Keys only (Pager, Tanmatsu, M9): give the keys back to the firmware's cursor, so
-- every button and station row can be reached. Touch boards keep the shortcuts.
if caps.touch == false then app.on_input = nil end

-- Older firmware has no on_audio: fall back to watching the status while the
-- screen is on, so a playlist still advances there.
if not caps.audio_events then
  local base_tick = app.on_tick
  app.on_tick = function(dt)
    base_tick(dt)
    if playing and audio and audio.status then
      local st = audio.status()
      if st and (st.state == "ended" or st.state == "error") then app.on_audio(st) end
    end
  end
end

return app
