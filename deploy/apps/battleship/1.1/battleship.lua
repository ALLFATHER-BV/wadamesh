-- Battleship v1.1 — WADAMESH Lua app (API v1, Lua 5.4, GPL-3.0)
-- 10x10 naval strategy for T-Deck Plus and other WADAMESH boards.
--
-- Modes:
--   * Mesh DM     : Async 2-player over MeshCore direct messages with
--                   SHA-256 commit-reveal fair-play check (wada.crypto).
--   * vs AI       : Offline Hunt & Target AI admiral (works on every board).
--   * Pass & Play : 2-player local with a privacy hand-off screen.
--
-- Controls:
--   * Touch       : Tap cell to aim, tap again (or tap Fire!) to shoot.
--                   Tap the mini-radar to flip Target <-> My Fleet.
--   * Trackball   : Swipe/arrows move crosshair, Enter aims/fires/places.
--   * Keyboard    : Type coordinates directly (e.g. b4, j10) + Enter.
--                   During setup, press R to rotate ship.
--
-- 1.1: playable with a D-pad alone (ThinkNode M9, T-LoRa Pager): menus take the
--   firmware's own cursor, the grid takes the D-pad, and past the grid's edge it
--   reaches the buttons. A trackball's press acts on the square under the cursor.
--
-- Install: copy battleship.lua + battleship.json to /meshcomod/apps/ on SD card.

local ui, sys, store, mesh, timer = wada.ui, wada.sys, wada.store, wada.mesh, wada.timer
local fs, crypto = wada.fs, wada.crypto
local C = ui.colors
local floor, min, max = math.floor, math.min, math.max

local PANEL  = C.panel  or 0x15181B
local BORDER = C.border or 0x2F3844
local WARN   = C.warn   or 0xE8A33D
local BG     = C.bg     or 0x0B0E11
local TEXT   = C.text   or 0xF1F5F9
local SUB    = C.sub    or 0x94A3B8
local ACCENT = C.accent or 0x4F9DF7
local GOOD   = C.good   or 0x53C06B
local BAD    = C.bad    or 0xE55353

-- Naval sonar palette
local SEA_A  = 0x0D2238
local SEA_B  = 0x112B45
local SEA_T1 = 0x0B262B
local SEA_T2 = 0x0F3137
local GRID_L = 0x1E425E
local SHIP_F = 0x6D7E91
local SHIP_E = 0xBCC8D6
local SHIP_D = 0x3F4E5E
local SUNK_F = 0x5A2328
local SUNK_E = 0xE55353
local HIT_C  = 0xEF4444
local HIT_IN = 0xFBBF24
local MISS_C = 0xCBE0F5

local SHIPS = {
  { code = "C", name = "Carrier",    sname = "Carrier", len = 5 },
  { code = "B", name = "Battleship", sname = "Bship",   len = 4 },
  { code = "R", name = "Cruiser",    sname = "Cruiser", len = 3 },
  { code = "S", name = "Submarine",  sname = "Sub",     len = 3 },
  { code = "D", name = "Destroyer",  sname = "Destroy", len = 2 },
}
local SHIP_BY_CODE = {}
for idx, sp in ipairs(SHIPS) do SHIP_BY_CODE[sp.code] = sp end

local COLS = { "A", "B", "C", "D", "E", "F", "G", "H", "I", "J" }
local PFX = "MBS:"
local MAX_GAMES = 8

local app = {}
local W, H = 320, 204
local caps = {}
local screen = "lobby" -- lobby | new | setup | handoff | play | permhelp
local games = {}
local active_idx = nil

-- Interactive view state
local view_mode = "target" -- target | fleet
local cur_r, cur_c = 5, 5
local aimed_sq = nil       -- require 2nd tap on touch to prevent mis-taps
local key_buf = ""
local setup_idx = 1        -- ship index 1..5 being placed
local setup_horiz = true
local setup_player = 1     -- 1 or 2 (for pass-and-play)
local handoff_msg = ""
local handoff_next = nil
local confirm_resign = false
local perm_reason = ""
local main_cv, mini_cv = nil, nil
local main_box, mini_box = nil, nil
local buf_lbl = nil
local setup_pos_lbl = nil
local swiped = false
local save_dirty = false
local last_save_ms = -5000
local save_timer = nil

-- Small helpers -------------------------------------------------------------

local function short(s, n)
  s = tostring(s or "")
  return (#s <= n) and s or (s:sub(1, n - 1) .. ".")
end

local function panel(x, y, w, h, col, r)
  if ui.panel then return ui.panel(x, y, w, h, col or PANEL, r or 4) end
end

local function mix(a, b, t)
  local function ch(sh)
    local x, y = (a >> sh) & 0xFF, (b >> sh) & 0xFF
    return floor(y + (x - y) * t + 0.5) << sh
  end
  return ch(16) | ch(8) | ch(0)
end

-- The D-pad beyond the board -------------------------------------------------
-- On a board with no touch the D-pad moves the board's cursor, and past the edge next
-- to the buttons it goes on to those: the one it is on is drawn in amber, Enter presses
-- it, and walking back the other way returns to the board.
local side = {}            -- the buttons of this screen: {b, x, y, w, h, fn}
local side_at = nil        -- the one the cursor is on, or nil for the board
local side_screen = nil    -- the screen side_at belongs to
local side_style = {}      -- what sbtn() gave each button, to put back

local function side_button(label, x, y, w, h, fn)
  local b = ui.button(label, x, y, w, h, fn)
  side[#side + 1] = { b = b, x = x, y = y, w = w, h = h, fn = fn }
  return b
end

local function side_draw(i, on)
  local s = i and side[i]
  if not s or not s.b then return end
  local st = side_style[s.b] or { PANEL, BORDER, TEXT }
  if s.b.bg then
    if on then s.b:bg(mix(WARN, PANEL, 0.45), WARN) else s.b:bg(st[1], st[2]) end
  end
  s.b:color(on and TEXT or st[3])
end

local function side_go(i)
  side_draw(side_at, false)
  side_at = i
  side_draw(side_at, true)
end

-- The board cursor is against the edge the buttons are behind.
local function side_enter(y)
  local best, bd
  for i, s in ipairs(side) do
    local d = math.abs(s.y + s.h // 2 - y)
    if not bd or d < bd then best, bd = i, d end
  end
  if best then side_go(best) end
  return best ~= nil
end

-- One step between the buttons; off them on the board's side goes back to it.
local function side_move(dir)
  local c = side[side_at]
  if not c then side_at = nil; return end
  local best, bd
  for i, s in ipairs(side) do
    local dx, dy = s.x - c.x, s.y - c.y
    local d
    if dir == "left" and dy == 0 and dx < 0 then d = -dx
    elseif dir == "right" and dy == 0 and dx > 0 then d = dx
    elseif dir == "up" and dy < 0 then d = -dy * 4 + math.abs(dx)
    elseif dir == "down" and dy > 0 then d = dy * 4 + math.abs(dx) end
    if d and (not bd or d < bd) then best, bd = i, d end
  end
  if best then side_go(best)
  elseif dir == (W >= 280 and "left" or "up") then side_go(nil) end
end

-- The select press of a trackball or D-pad comes as a tap on the exact middle of the page.
local function is_select(ev) return ev.x == W // 2 and ev.y == H // 2 end

local function sbtn(b, fill, border, fg)
  if not b then return end
  if b.bg then if border then b:bg(fill, border) else b:bg(fill) end end
  if fg then b:color(fg) end
  if side_style and side_style[b] == nil then side_style[b] = { fill, border or BORDER, fg or TEXT } end
end


local function rand_int(lo, hi)
  if sys.random then return sys.random(lo, hi) end
  local v = ((sys.millis and sys.millis() or 997) * 1103515245 + 12345) & 0x7FFFFFFF
  return lo + (v % (hi - lo + 1))
end

local function new_hex(n)
  local t = {}
  for i = 1, n do t[i] = string.format("%x", rand_int(0, 15)) end
  return table.concat(t)
end

local function beep() if sys.beep then pcall(sys.beep) end end

local function is_denied(err)
  if not err then return false end
  local s = tostring(err):lower()
  return s:find("denied") ~= nil or s:find("permission") ~= nil
end

local function ci(r, c) return (r - 1) * 10 + c end
local function rc_of(idx) return ((idx - 1) // 10) + 1, ((idx - 1) % 10) + 1 end
local function coord_str(r, c) return COLS[c] .. tostring(r) end

local function parse_coord(s)
  if type(s) ~= "string" then return nil end
  s = s:upper():gsub("%s+", "")
  local ch, rk = s:match("^([A-J])(%d+)$")
  if not ch or not rk then return nil end
  local c = ch:byte(1) - 64
  local r = tonumber(rk)
  if not r or r < 1 or r > 10 or c < 1 or c > 10 then return nil end
  return r, c
end

-- Fleet / Board model -------------------------------------------------------
-- ship entry: { code="C", len=5, r=1, c=1, h=true }
-- shots string: 100 chars: '.' unknown, 'm' miss, 'h' hit, 's' sunk

local EMPTY_SHOTS = string.rep(".", 100)

local function get_cell(s, r, c)
  local i = ci(r, c)
  return s:sub(i, i)
end

local function set_cell(s, r, c, ch)
  local i = ci(r, c)
  return s:sub(1, i - 1) .. ch .. s:sub(i + 1)
end

local function ship_cells(sh)
  local out = {}
  for k = 0, sh.len - 1 do
    out[k + 1] = { sh.h and sh.r or (sh.r + k), sh.h and (sh.c + k) or sh.c }
  end
  return out
end

local function can_place(fleet, code, len, r, c, horiz)
  if r < 1 or c < 1 then return false end
  if horiz and (c + len - 1 > 10) then return false end
  if (not horiz) and (r + len - 1 > 10) then return false end
  local occ = {}
  for _, sh in ipairs(fleet) do
    if sh.code ~= code then
      for k = 0, sh.len - 1 do
        local sr = sh.h and sh.r or (sh.r + k)
        local sc = sh.h and (sh.c + k) or sh.c
        occ[ci(sr, sc)] = true
      end
    end
  end
  for k = 0, len - 1 do
    local tr = horiz and r or (r + k)
    local tc = horiz and (c + k) or c
    if occ[ci(tr, tc)] then return false end
  end
  return true
end

local function random_fleet()
  local f = {}
  for _, sp in ipairs(SHIPS) do
    local placed = false
    for _ = 1, 200 do
      local h = rand_int(0, 1) == 1
      local r = rand_int(1, h and 10 or (11 - sp.len))
      local c = rand_int(1, h and (11 - sp.len) or 10)
      if can_place(f, sp.code, sp.len, r, c, h) then
        f[#f + 1] = { code = sp.code, len = sp.len, r = r, c = c, h = h }
        placed = true; break
      end
    end
    if not placed then
      -- Deterministic fallback rows
      local row = #f * 2 + 1
      f[#f + 1] = { code = sp.code, len = sp.len, r = row, c = 1, h = true }
    end
  end
  return f
end

local function encode_fleet(fleet)
  local t = {}
  for _, sh in ipairs(fleet or {}) do
    t[#t + 1] = string.format("%s%d,%d,%s", sh.code, sh.r, sh.c, sh.h and "H" or "V")
  end
  return table.concat(t, ";")
end

local function decode_fleet(s)
  local f = {}
  if type(s) ~= "string" or s == "" then return f end
  for tok in s:gmatch("[^;]+") do
    local code, rs, cs, ds = tok:match("^([CBRSD])(%d+),(%d+),([HV])$")
    local sp = code and SHIP_BY_CODE[code]
    local r, c = tonumber(rs), tonumber(cs)
    if sp and r and c and r >= 1 and r <= 10 and c >= 1 and c <= 10 then
      f[#f + 1] = { code = code, len = sp.len, r = r, c = c, h = (ds == "H") }
    end
  end
  return f
end

local function is_valid_full_fleet(fleet)
  if #fleet ~= 5 then return false end
  local seen, occ = {}, {}
  for _, sh in ipairs(fleet) do
    if seen[sh.code] then return false end
    seen[sh.code] = true
    if not can_place({}, sh.code, sh.len, sh.r, sh.c, sh.h) then return false end
    for k = 0, sh.len - 1 do
      local id = ci(sh.h and sh.r or (sh.r + k), sh.h and (sh.c + k) or sh.c)
      if occ[id] then return false end
      occ[id] = true
    end
  end
  return true
end

local function find_ship_at(fleet, r, c)
  for _, sh in ipairs(fleet) do
    for k = 0, sh.len - 1 do
      local sr = sh.h and sh.r or (sh.r + k)
      local sc = sh.h and (sh.c + k) or sh.c
      if sr == r and sc == c then return sh end
    end
  end
  return nil
end

local function is_ship_sunk(sh, shots)
  for k = 0, sh.len - 1 do
    local sr = sh.h and sh.r or (sh.r + k)
    local sc = sh.h and (sh.c + k) or sh.c
    local v = get_cell(shots, sr, sc)
    if v ~= "h" and v ~= "s" then return false end
  end
  return true
end

local function mark_ship_sunk(sh, shots)
  for k = 0, sh.len - 1 do
    local sr = sh.h and sh.r or (sh.r + k)
    local sc = sh.h and (sh.c + k) or sh.c
    shots = set_cell(shots, sr, sc, "s")
  end
  return shots
end

local function fleet_sunk_count(fleet, shots)
  local n = 0
  for _, sh in ipairs(fleet) do
    if is_ship_sunk(sh, shots) then n = n + 1 end
  end
  return n
end

local function resolve_shot(def_fleet, def_in_shots, r, c)
  local sh = find_ship_at(def_fleet, r, c)
  if not sh then
    return set_cell(def_in_shots, r, c, "m"), "M", nil
  end
  def_in_shots = set_cell(def_in_shots, r, c, "h")
  if is_ship_sunk(sh, def_in_shots) then
    def_in_shots = mark_ship_sunk(sh, def_in_shots)
    if fleet_sunk_count(def_fleet, def_in_shots) >= 5 then
      return def_in_shots, "W", sh
    end
    return def_in_shots, "S", sh
  end
  return def_in_shots, "H", sh
end

local function fnv_commit(payload)
  -- 32-bit-safe FNV-1a fallback when wada.crypto is absent
  local h = 216613626
  for i = 1, #payload do
    h = ((h ~ payload:byte(i)) * 16777619) & 0x7FFFFFFF
  end
  return string.format("%08x", h)
end

local function compute_commit(fleet, salt, force_fnv)
  local payload = encode_fleet(fleet) .. ":" .. tostring(salt or "")
  if not force_fnv and crypto and crypto.sha256 then
    local ok, d = pcall(crypto.sha256, payload)
    if ok and type(d) == "string" then
      if #d == 64 and d:match("^%x+$") then return d:lower():sub(1, 12) end
      if crypto.hex then return crypto.hex(d):lower():sub(1, 12) end
      local hx = d:gsub(".", function(c) return string.format("%02x", c:byte()) end)
      return hx:sub(1, 12)
    end
  end
  return fnv_commit(payload)
end

-- Smart Hunt & Target AI (checkerboard parity + axis lock) ------------------

local function ai_pick_shot(in_shots)
  -- Collect unsunk hits ('h')
  local hits = {}
  for r = 1, 10 do
    for c = 1, 10 do
      if get_cell(in_shots, r, c) == "h" then
        hits[#hits + 1] = { r, c }
      end
    end
  end
  local cands = {}
  local function add_if_open(r, c, dst)
    if r >= 1 and r <= 10 and c >= 1 and c <= 10 and get_cell(in_shots, r, c) == "." then
      dst[#dst + 1] = { r, c }
    end
  end
  if #hits >= 2 then
    -- Prefer continuing along aligned line of unsunk hits
    local aligned = {}
    for i = 1, #hits do
      for j = i + 1, #hits do
        local a, b = hits[i], hits[j]
        if a[1] == b[1] and math.abs(a[2] - b[2]) == 1 then
          add_if_open(a[1], min(a[2], b[2]) - 1, aligned)
          add_if_open(a[1], max(a[2], b[2]) + 1, aligned)
        elseif a[2] == b[2] and math.abs(a[1] - b[1]) == 1 then
          add_if_open(min(a[1], b[1]) - 1, a[2], aligned)
          add_if_open(max(a[1], b[1]) + 1, a[2], aligned)
        end
      end
    end
    if #aligned > 0 then
      local p = aligned[rand_int(1, #aligned)]; return p[1], p[2]
    end
  end
  if #hits >= 1 then
    for _, h in ipairs(hits) do
      add_if_open(h[1] - 1, h[2], cands)
      add_if_open(h[1] + 1, h[2], cands)
      add_if_open(h[1], h[2] - 1, cands)
      add_if_open(h[1], h[2] + 1, cands)
    end
    if #cands > 0 then
      local p = cands[rand_int(1, #cands)]; return p[1], p[2]
    end
  end
  -- Hunt mode: checkerboard parity cells first (catches every ship len >= 2)
  local even, odd = {}, {}
  for r = 1, 10 do
    for c = 1, 10 do
      if get_cell(in_shots, r, c) == "." then
        if ((r + c) & 1) == 0 then even[#even + 1] = { r, c }
        else odd[#odd + 1] = { r, c } end
      end
    end
  end
  local pool = #even > 0 and even or odd
  if #pool == 0 then return 1, 1 end
  local p = pool[rand_int(1, #pool)]
  return p[1], p[2]
end

-- Persistence (wada.fs debounced + wada.store compact fallback) -------------

local function san(s) return tostring(s or ""):gsub("[|\r\n]", " ") end

local function encode_games()
  local lines = {}
  for _, g in ipairs(games) do
    lines[#lines + 1] = table.concat({
      san(g.id), san(g.mode), san(g.opp):sub(1, 20), san(g.phase),
      san(g.turn), san(g.salt), san(g.opp_commit), san(g.fair),
      g.my_ready and "1" or "0", g.opp_ready and "1" or "0",
      g.await_res and "1" or "0", g.unread and "1" or "0",
      encode_fleet(g.my_fleet), encode_fleet(g.opp_fleet),
      encode_fleet(g.sunk_enemy),
      g.my_shots, g.opp_shots,
      san(g.last_msg):sub(1, 28), san(g.pending_msg or ""),
      san(g.last_wire or ""), g.first_player and "1" or "0",
    }, "|")
  end
  return table.concat(lines, "\n")
end

local function decode_games(raw)
  local out = {}
  if type(raw) ~= "string" or raw == "" then return out end
  for line in raw:gmatch("[^\r\n]+") do
    local f = {}
    for p in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = p end
    if #f >= 18 and #f[16] == 100 and #f[17] == 100 then
      out[#out + 1] = {
        id = f[1], mode = f[2], opp = f[3], phase = f[4],
        turn = f[5], salt = f[6], opp_commit = f[7], fair = f[8],
        my_ready = f[9] == "1", opp_ready = f[10] == "1",
        await_res = f[11] == "1", unread = f[12] == "1",
        my_fleet = decode_fleet(f[13]),
        opp_fleet = decode_fleet(f[14]),
        sunk_enemy = decode_fleet(f[15]),
        my_shots = f[16], opp_shots = f[17],
        last_msg = f[18] or "",
        pending_msg = (f[19] and f[19] ~= "") and f[19] or nil,
        last_wire = (f[20] and f[20] ~= "") and f[20] or nil,
        first_player = f[21] == "1",
      }
      if #out >= MAX_GAMES then break end
    end
  end
  return out
end

local function flush_save(force)
  if not save_dirty and not force then return end
  local now = (sys.millis and sys.millis()) or 0
  if fs and fs.write and caps.sdk_ext then
    if not force and (now - last_save_ms) < 1100 then
      if timer and timer.after and not save_timer then
        save_timer = timer.after(1150, function()
          save_timer = nil; flush_save(false)
        end)
      end
      return
    end
    local ok, res = pcall(fs.write, "ships.txt", encode_games())
    if ok and res ~= false then
      save_dirty = false; last_save_ms = now; return
    end
  end
  -- Fallback: store active game across short <150B wada.store lines
  if store and store.set then
    local g = (active_idx and games[active_idx]) or games[1]
    if g then
      store.set("b0", table.concat({ g.id, g.mode, san(g.opp):sub(1, 14), g.phase, g.turn }, "|"):sub(1, 120))
      store.set("b1", encode_fleet(g.my_fleet):sub(1, 120))
      store.set("b2", encode_fleet(g.opp_fleet):sub(1, 120))
      store.set("b3", g.my_shots)
      store.set("b4", g.opp_shots)
    else
      store.set("b0", "")
    end
    save_dirty = false; last_save_ms = now
  end
end

local function mark_dirty() save_dirty = true; flush_save(false) end

local function load_games()
  if fs and fs.read and caps.sdk_ext then
    local ok, data = pcall(fs.read, "ships.txt")
    if ok and type(data) == "string" and data ~= "" then
      games = decode_games(data)
      if #games > 0 then return end
    end
  end
  if store and store.get then
    local m = tostring(store.get("b0", "") or "")
    local s1 = tostring(store.get("b3", "") or "")
    local s2 = tostring(store.get("b4", "") or "")
    if m ~= "" and #s1 == 100 and #s2 == 100 then
      local f = {}
      for p in (m .. "|"):gmatch("([^|]*)|") do f[#f + 1] = p end
      if #f >= 5 then
        local of = decode_fleet(tostring(store.get("b2", "") or ""))
        local sunk = {}
        for _, sh in ipairs(of) do if is_ship_sunk(sh, s1) then sunk[#sunk + 1] = sh end end
        games = {{
          id = f[1], mode = f[2], opp = f[3], phase = f[4], turn = f[5],
          salt = new_hex(6), opp_commit = "", fair = "",
          my_ready = true, opp_ready = true, await_res = false, unread = false,
          my_fleet = decode_fleet(tostring(store.get("b1", "") or "")),
          opp_fleet = of, sunk_enemy = sunk, my_shots = s1, opp_shots = s2,
          last_msg = "Resumed", first_player = true,
        }}
      end
    end
  end
end

-- Game state & DM wire protocol ---------------------------------------------

local function cur_game() return active_idx and games[active_idx] or nil end

local function find_game(gid, opp)
  for i, g in ipairs(games) do
    if g.id == gid and (not opp or g.mode ~= "dm" or g.opp == opp) then
      return g, i
    end
  end
  return nil, nil
end

local function make_game(mode, opp, gid, first)
  return {
    id = gid or new_hex(4),
    mode = mode, -- ai | local | dm
    opp = opp,
    phase = "setup", -- setup | play | win | lose | rsg_me | rsg_opp
    turn = first and "me" or "opp",
    first_player = first and true or false,
    salt = new_hex(6),
    opp_commit = "",
    fair = "", -- "" | "ok" | "bad"
    my_revealed = false,
    my_ready = false,
    opp_ready = (mode == "ai"),
    await_res = false,
    unread = false,
    my_fleet = {},
    opp_fleet = (mode == "ai") and random_fleet() or {},
    sunk_enemy = {},
    my_shots = EMPTY_SHOTS,   -- shots P1 fired at P2/AI/DM enemy
    opp_shots = EMPTY_SHOTS,  -- shots P2/AI/DM enemy fired at P1
    last_msg = "Place your fleet",
    pending_msg = nil,
    last_wire = nil,
  }
end

local function send_wire(g, wire, silent)
  if not g or g.mode ~= "dm" then return true end
  if not (caps.sdk_ext and mesh and mesh.send_dm) then
    if not silent then sys.toast("DM needs extended SDK") end
    return false
  end
  g.last_wire = wire
  local ok, err, wait_s = mesh.send_dm(g.opp, wire)
  if ok then
    if g.pending_msg == wire then g.pending_msg = nil end
    return true
  end
  g.pending_msg = wire
  mark_dirty()
  if is_denied(err) then
    perm_reason = tostring(err)
    screen = "permhelp"
    app.render()
    return false
  end
  if not silent then
    if err == "rate limited" and wait_s then
      sys.toast("Rate limit: wait " .. tostring(wait_s) .. "s")
    elseif err == "too fast" then
      sys.toast("Wait 5s, tap Resend")
    else
      sys.toast("Send err: " .. tostring(err))
    end
  end
  return false
end

local function ship_spec(sh)
  return string.format("%s%d,%d,%s", sh.code, sh.r, sh.c, sh.h and "H" or "V")
end

local function process_wire(sender, text, from_manual)
  if type(text) ~= "string" then return false end
  text = text:match("^%s*(.-)%s*$")
  if text:sub(1, #PFX) ~= PFX then return false end
  local gid, cmd, arg = text:sub(#PFX + 1):match("^([%w]+):([A-Z]+):?(.*)$")
  if not gid or not cmd then return false end
  gid = gid:lower()

  if cmd == "NEW" then
    if find_game(gid, sender) then
      sys.toast("Game " .. gid .. " already listed"); return true
    end
    if #games >= MAX_GAMES then table.remove(games) end
    local ng = make_game("dm", sender or "Opponent", gid, false)
    ng.unread = true
    ng.last_msg = "Invite: place fleet"
    table.insert(games, 1, ng)
    if active_idx then active_idx = active_idx + 1 end
    mark_dirty(); beep()
    sys.toast("Battleship invite: " .. ng.opp)
    if screen == "lobby" then app.render() end
    return true
  end

  local fopp = nil
  if not from_manual then fopp = sender end
  local g, idx = find_game(gid, fopp)
  if not g then
    if from_manual and cur_game() then g, idx = cur_game(), active_idx
    else return false end
  end

  if cmd == "RDY" then
    g.opp_commit = arg:sub(1, 16)
    g.opp_ready = true
    if g.my_ready and g.phase == "setup" then
      g.phase = "play"
      g.turn = g.first_player and "me" or "opp"
      g.last_msg = g.first_player and "Battle! Fire first" or "Battle! Enemy 1st"
    else
      g.last_msg = g.opp .. " is ready!"
    end
    if idx ~= active_idx then g.unread = true end
    mark_dirty(); beep()
    if idx == active_idx or screen == "lobby" then
      if idx == active_idx and g.phase == "play" then screen = "play" end
      app.render()
    end
    return true
  elseif cmd == "FIR" then
    if not g.my_ready then
      sys.toast("Place fleet first!"); return true
    end
    local r, c = parse_coord(arg)
    if not r then return false end
    local prev = get_cell(g.opp_shots, r, c)
    local res, hit_sh
    if prev == "." then
      g.opp_shots, res, hit_sh = resolve_shot(g.my_fleet, g.opp_shots, r, c)
    else
      hit_sh = find_ship_at(g.my_fleet, r, c)
      if not hit_sh then res = "M"
      elseif is_ship_sunk(hit_sh, g.opp_shots) then
        res = (fleet_sunk_count(g.my_fleet, g.opp_shots) >= 5) and "W" or "S"
      else res = "H" end
    end
    local cs = coord_str(r, c)
    local reply = PFX .. g.id .. ":RES:" .. cs .. ":" .. res
    if (res == "S" or res == "W") and hit_sh then
      reply = reply .. ":" .. ship_spec(hit_sh)
    end
    g.phase = (res == "W") and "lose" or "play"
    g.turn = "me"
    if res == "M" then g.last_msg = "They missed " .. cs
    elseif res == "H" then g.last_msg = "HIT on " .. cs .. "!"
    elseif res == "S" then g.last_msg = "Lost " .. SHIP_BY_CODE[hit_sh.code].name .. "!"
    else g.last_msg = "Fleet lost at " .. cs end
    if idx ~= active_idx or screen ~= "play" then g.unread = true end
    if not from_manual then send_wire(g, reply, true) end
    mark_dirty(); beep()
    sys.toast(g.opp .. ": " .. g.last_msg)
    if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    return true
  elseif cmd == "RES" then
    local cs, code, spec = arg:match("^([A-Za-z]%d+):([MHSW]):?(.*)$")
    local r, c = parse_coord(cs)
    if not r then return false end
    g.await_res = false
    if code == "M" then
      g.my_shots = set_cell(g.my_shots, r, c, "m")
      g.last_msg = "MISS at " .. coord_str(r, c)
    else
      g.my_shots = set_cell(g.my_shots, r, c, "h")
      if (code == "S" or code == "W") and spec ~= "" then
        local arr = decode_fleet(spec)
        if arr[1] then
          g.my_shots = mark_ship_sunk(arr[1], g.my_shots)
          local dup = false
          for _, e in ipairs(g.sunk_enemy) do if e.code == arr[1].code then dup = true end end
          if not dup then g.sunk_enemy[#g.sunk_enemy + 1] = arr[1] end
          g.last_msg = "SUNK " .. SHIP_BY_CODE[arr[1].code].name .. "!"
        else
          g.last_msg = "SUNK at " .. coord_str(r, c) .. "!"
        end
      else
        g.last_msg = "HIT at " .. coord_str(r, c) .. "!"
      end
    end
    if code == "W" then
      g.phase = "win"
      g.last_msg = "All 5 ships sunk!"
      if not from_manual then
        if send_wire(g, PFX .. g.id .. ":REV:" .. encode_fleet(g.my_fleet) .. ":" .. g.salt, true) then
          g.my_revealed = true
        end
      end
    else
      g.turn = "opp"
    end
    if idx ~= active_idx or screen ~= "play" then g.unread = true end
    mark_dirty(); beep()
    sys.toast(g.last_msg)
    if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    return true
  elseif cmd == "REV" then
    local fl_s, slt = arg:match("^([^:]+):(.+)$")
    if not fl_s or not slt then return false end
    local fl = decode_fleet(fl_s)
    if is_valid_full_fleet(fl) and g.opp_commit ~= "" then
      local chk = compute_commit(fl, slt, #g.opp_commit == 8)
      local honest = (chk == g.opp_commit:lower())
      -- Also verify every recorded RES hit/miss matches the revealed fleet
      if honest then
        local occ = {}
        for _, sh in ipairs(fl) do
          for _, p in ipairs(ship_cells(sh)) do occ[ci(p[1], p[2])] = true end
        end
        for r = 1, 10 do
          for c = 1, 10 do
            local v = get_cell(g.my_shots, r, c)
            local has = occ[ci(r, c)] == true
            if (v == "m" and has) or ((v == "h" or v == "s") and not has) then
              honest = false; break
            end
          end
          if not honest then break end
        end
      end
      g.fair = honest and "ok" or "bad"
      g.opp_fleet = fl
      sys.toast(g.fair == "ok" and "Fair-play verified OK!" or "WARNING: reveal mismatch!")
    else
      g.fair = "bad"
    end
    if not from_manual and not g.my_revealed and #g.my_fleet == 5 and g.phase ~= "play" and g.phase ~= "setup" then
      if send_wire(g, PFX .. g.id .. ":REV:" .. encode_fleet(g.my_fleet) .. ":" .. g.salt, true) then
        g.my_revealed = true
      end
    end
    mark_dirty()
    if screen == "play" and idx == active_idx then app.render() end
    return true
  elseif cmd == "RSG" then
    g.phase = "rsg_opp"; g.last_msg = g.opp .. " resigned"
    mark_dirty(); beep()
    sys.toast(g.opp .. " resigned!")
    if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    return true
  elseif cmd == "REQ" then
    if not from_manual and g.last_wire then
      send_wire(g, g.last_wire, true)
    end
    return true
  end
  return false
end

-- Firing logic across all 3 modes -------------------------------------------

local function fire_at(r, c)
  local g = cur_game()
  if not g or g.phase ~= "play" then return false end
  aimed_sq = nil; key_buf = ""; confirm_resign = false

  if g.mode == "local" then
    local is_p1 = (g.turn == "me")
    local atk_shots = is_p1 and g.my_shots or g.opp_shots
    local def_fleet = is_p1 and g.opp_fleet or g.my_fleet
    if get_cell(atk_shots, r, c) ~= "." then
      sys.toast("Already fired " .. coord_str(r, c)); return false
    end
    local ns, res, sh = resolve_shot(def_fleet, atk_shots, r, c)
    if is_p1 then g.my_shots = ns else g.opp_shots = ns end
    local cs = coord_str(r, c)
    local who = is_p1 and "P1" or "P2"
    if res == "W" then
      g.phase = is_p1 and "win" or "lose"
      g.last_msg = who .. " wins at " .. cs .. "!"
      mark_dirty(); beep(); app.render(); return true
    end
    local note = (res == "M") and (who .. " missed " .. cs)
      or (res == "H" and (who .. " HIT " .. cs .. "!") or (who .. " SUNK " .. SHIP_BY_CODE[sh.code].name .. "!"))
    g.last_msg = note
    g.turn = is_p1 and "opp" or "me"
    mark_dirty()
    local nxt = is_p1 and "Player 2" or "Player 1"
    handoff_msg = note .. "\nHand device to " .. nxt
    handoff_next = function() view_mode = "target"; screen = "play"; app.render() end
    screen = "handoff"
    app.render()
    return true
  end

  if g.turn ~= "me" or g.await_res then
    sys.toast(g.await_res and "Waiting for hit reply" or ("Wait for " .. g.opp))
    return false
  end
  if get_cell(g.my_shots, r, c) ~= "." then
    sys.toast("Already fired " .. coord_str(r, c)); return false
  end

  local cs = coord_str(r, c)
  if g.mode == "ai" then
    local ns, res, sh = resolve_shot(g.opp_fleet, g.my_shots, r, c)
    g.my_shots = ns
    if res == "S" or res == "W" then g.sunk_enemy[#g.sunk_enemy + 1] = sh end
    if res == "W" then
      g.phase = "win"; g.last_msg = "VICTORY at " .. cs .. "!"
      mark_dirty(); beep(); app.render(); return true
    end
    -- AI fires back immediately
    local ar, ac = ai_pick_shot(g.opp_shots)
    local ans, ares, ash = resolve_shot(g.my_fleet, g.opp_shots, ar, ac)
    g.opp_shots = ans
    local acs = coord_str(ar, ac)
    if ares == "W" then
      g.phase = "lose"; g.last_msg = "AI sunk all at " .. acs
      mark_dirty(); beep(); app.render(); return true
    end
    local p1s = cs .. (res == "M" and ":m" or (res == "H" and ":H!" or ":S!"))
    local ais = acs .. (ares == "M" and ":m" or (ares == "H" and ":H!" or ":S!"))
    g.last_msg = p1s .. " | AI " .. ais
    if res ~= "M" then beep() end
    mark_dirty(); app.render(); return true
  end

  -- DM mode
  g.await_res = true
  g.last_msg = "Fired at " .. cs .. "..."
  mark_dirty()
  local wire = PFX .. g.id .. ":FIR:" .. cs
  if send_wire(g, wire, false) then sys.toast("Fired " .. cs) end
  if screen == "play" then app.render() end
  return true
end

-- Naval Graphics Renderer (ships, waves, hit flares, miss rings, minimap) ---

local function draw_ship_hull(cv, sh, gx, s, fill, edge, detail)
  local x = gx + (sh.c - 1) * s + 2
  local y = (sh.r - 1) * s + 2
  local w = (sh.h and sh.len * s or s) - 4
  local h = (sh.h and s or sh.len * s) - 4
  local rad = max(2, s // 3)
  cv:rect(x, y, w, h, fill, true, rad)
  cv:rect(x, y, w, h, edge, false, rad)
  -- Deck superstructure / turrets for visual charm
  for k = 0, sh.len - 1 do
    local cx = gx + ((sh.h and (sh.c + k) or sh.c) - 1) * s + (s >> 1)
    local cy = ((sh.h and sh.r or (sh.r + k)) - 1) * s + (s >> 1)
    if k == 1 or (sh.len >= 4 and k == sh.len - 2) then
      cv:rect(cx - 2, cy - 2, 5, 5, detail, true)
      cv:rect(cx - 1, cy - 1, 3, 3, edge, true)
    elseif k == (sh.len >> 1) then
      cv:circle(cx, cy, max(2, s // 6), detail)
    end
  end
end

local function draw_peg(cv, cx, cy, s, kind, ep)
  local r = max(3, floor(s * 0.28))
  if kind == "m" then
    local col = ep and 0x000000 or MISS_C
    cv:circle(cx, cy, r, col)
    cv:circle(cx, cy, max(1, r - 2), ep and 0xFFFFFF or SEA_T1)
  elseif kind == "h" or kind == "s" then
    local outer = ep and 0x000000 or HIT_C
    local inner = ep and 0xFFFFFF or HIT_IN
    cv:circle(cx, cy, r + 1, outer)
    cv:line(cx - r, cy - r, cx + r, cy + r, outer, 2)
    cv:line(cx - r, cy + r, cx + r, cy - r, outer, 2)
    cv:circle(cx, cy, max(1, r - 2), inner)
  end
end

local function draw_grid(cv, gx, s, is_target, fleet_to_show, shots, ghost)
  local bsz = s * 10
  local ep = caps.epaper
  cv:fill(BG)

  -- Sea grid squares
  for r = 1, 10 do
    local oy = (r - 1) * s
    local rlbl = tostring(r)
    cv:text(r == 10 and 0 or 5, oy + max(0, (s - 10) // 2), rlbl, SUB, 12)
    for c = 1, 10 do
      local ox = gx + (c - 1) * s
      local alt = ((r + c) & 1) == 0
      local col
      if ep then
        col = alt and 0xFFFFFF or 0xD0D0D0
      elseif is_target then
        col = alt and SEA_T1 or SEA_T2
      else
        col = alt and SEA_A or SEA_B
      end
      cv:rect(ox, oy, s, s, col, true)
      cv:rect(ox, oy, s, s, ep and 0x808080 or GRID_L, false)
    end
  end

  -- Ships
  for _, sh in ipairs(fleet_to_show or {}) do
    local sunk = shots and is_ship_sunk(sh, shots)
    if ep then
      draw_ship_hull(cv, sh, gx, s, sunk and 0x000000 or 0x555555, 0x000000, 0xFFFFFF)
    elseif sunk then
      draw_ship_hull(cv, sh, gx, s, SUNK_F, SUNK_E, 0x381316)
    else
      draw_ship_hull(cv, sh, gx, s, SHIP_F, SHIP_E, SHIP_D)
    end
  end

  -- Ghost ship during placement
  if ghost then
    local gcol = ghost.ok and GOOD or BAD
    local x = gx + (ghost.c - 1) * s + 1
    local y = (ghost.r - 1) * s + 1
    local w = (ghost.h and ghost.len * s or s) - 2
    local h = (ghost.h and s or ghost.len * s) - 2
    if x < gx + bsz and y < bsz then
      w = min(w, gx + bsz - x); h = min(h, bsz - y)
      cv:rect(x, y, w, h, mix(gcol, SEA_A, 0.45), true, 3)
      cv:rect(x, y, w, h, gcol, false, 3)
    end
  end

  -- Shots (hits / misses / sunk flares)
  if shots then
    for r = 1, 10 do
      for c = 1, 10 do
        local v = get_cell(shots, r, c)
        if v ~= "." then
          draw_peg(cv, gx + (c - 1) * s + (s >> 1), (r - 1) * s + (s >> 1), s, v, ep)
        end
      end
    end
  end

  -- Aimed cell + crosshair cursor (only on setup or target board)
  if ghost or is_target then
    local cx = gx + (cur_c - 1) * s
    local cy = (cur_r - 1) * s
    local cur_col = (aimed_sq == ci(cur_r, cur_c)) and BAD or WARN
    cv:rect(cx + 1, cy + 1, s - 2, s - 2, cur_col, false)
    if is_target then
      local mx, my = cx + (s >> 1), cy + (s >> 1)
      cv:line(mx - 4, my, mx + 4, my, cur_col, 1)
      cv:line(mx, my - 4, mx, my + 4, cur_col, 1)
    end
  end

  -- Bottom file letters A..J
  for c = 1, 10 do
    cv:text(gx + (c - 1) * s + max(1, (s - 6) // 2), bsz + 1, COLS[c], SUB, 12)
  end
  cv:rect(gx, 0, bsz, bsz, BORDER, false)
end

-- Compact live minimap + enemy ship integrity silhouettes in right sidebar
local function draw_mini_panel(cv, mw, mh, g, p1_view)
  cv:fill(PANEL)
  cv:rect(0, 0, mw, mh, BORDER, false)

  local show_my = (view_mode == "target")
  local label = show_my and "MY FLEET" or "TARGET"
  cv:text(4, 2, label, show_my and ACCENT or GOOD, 12)

  -- 50x50 10x10 live mini radar on the left
  local cs = 5
  local ox, oy = 4, 15
  local fleet, shots
  if g.mode == "local" and not p1_view then
    fleet = show_my and g.opp_fleet or {}
    shots = show_my and g.my_shots or g.opp_shots
  else
    fleet = show_my and g.my_fleet or g.sunk_enemy
    shots = show_my and g.opp_shots or g.my_shots
  end
  cv:rect(ox, oy, 50, 50, show_my and SEA_A or SEA_T1, true)
  for _, sh in ipairs(fleet or {}) do
    for k = 0, sh.len - 1 do
      local sr = sh.h and sh.r or (sh.r + k)
      local sc = sh.h and (sh.c + k) or sh.c
      cv:rect(ox + (sc - 1) * cs, oy + (sr - 1) * cs, cs, cs, SHIP_F, true)
    end
  end
  for r = 1, 10 do
    for c = 1, 10 do
      local v = get_cell(shots, r, c)
      if v == "m" then
        cv:rect(ox + (c - 1) * cs + 2, oy + (r - 1) * cs + 2, 2, 2, MISS_C, true)
      elseif v == "h" or v == "s" then
        cv:rect(ox + (c - 1) * cs + 1, oy + (r - 1) * cs + 1, 3, 3, HIT_C, true)
      end
    end
  end
  cv:rect(ox, oy, 50, 50, BORDER, false)

  -- Right half: 5 enemy ship status pips (green/slate alive, red sunk)
  local sx = ox + 55
  cv:text(sx, 2, "FOE", SUB, 12)
  local sunk_map = {}
  if g.mode == "local" then
    local df = p1_view and g.opp_fleet or g.my_fleet
    local as = p1_view and g.my_shots or g.opp_shots
    for _, sh in ipairs(df) do if is_ship_sunk(sh, as) then sunk_map[sh.code] = true end end
  else
    for _, sh in ipairs(g.sunk_enemy) do sunk_map[sh.code] = true end
  end
  for i, sp in ipairs(SHIPS) do
    local ry = 17 + (i - 1) * 10
    local is_s = sunk_map[sp.code]
    local col = is_s and BAD or GOOD
    cv:text(sx, ry - 2, sp.code, is_s and BAD or TEXT, 12)
    for k = 0, sp.len - 1 do
      cv:rect(sx + 10 + k * 8, ry + 1, 6, 5, col, true)
    end
  end
end

-- UI Screens ----------------------------------------------------------------

local function clear_screen()
  side, side_style = {}, {}
  main_cv, mini_cv, main_box, mini_box, buf_lbl, setup_pos_lbl = nil, nil, nil, nil, nil, nil
  if ui.clear then ui.clear() end
end

local function redraw_play_canvases()
  local g = cur_game()
  if not g or not main_cv or not main_box then return end
  local p1_view = (g.mode ~= "local") or (g.turn == "me")
  local is_t = (view_mode == "target")
  local fleet, shots
  if g.mode == "local" and not p1_view then
    if is_t then
      fleet = (g.phase ~= "play") and g.my_fleet or {}
      if g.phase == "play" then
        for _, sh in ipairs(g.my_fleet) do
          if is_ship_sunk(sh, g.opp_shots) then fleet[#fleet + 1] = sh end
        end
      end
      shots = g.opp_shots
    else
      fleet = g.opp_fleet; shots = g.my_shots
    end
  else
    if is_t then
      fleet = (g.phase ~= "play" and #g.opp_fleet == 5) and g.opp_fleet or g.sunk_enemy
      shots = g.my_shots
    else
      fleet = g.my_fleet; shots = g.opp_shots
    end
  end
  draw_grid(main_cv, main_box.gx, main_box.sq, is_t, fleet, shots, nil)
  if mini_cv and mini_box then
    draw_mini_panel(mini_cv, mini_box.w, mini_box.h, g, p1_view)
  end
end

local function redraw_setup_canvas()
  local g = cur_game()
  if not g or not main_cv or not main_box then return end
  local fl = (setup_player == 2) and g.opp_fleet or g.my_fleet
  local ghost = nil
  local sp = SHIPS[setup_idx]
  if sp then
    ghost = {
      code = sp.code, len = sp.len, r = cur_r, c = cur_c, h = setup_horiz,
      ok = can_place(fl, sp.code, sp.len, cur_r, cur_c, setup_horiz),
    }
  end
  draw_grid(main_cv, main_box.gx, main_box.sq, false, fl, nil, ghost)
end

local function open_game(idx)
  local g = games[idx]
  if not g then return end
  active_idx = idx
  g.unread = false
  aimed_sq = nil; key_buf = ""; confirm_resign = false
  if g.phase == "setup" then
    if g.mode == "local" and #g.my_fleet == 5 and #g.opp_fleet < 5 then
      setup_player = 2
    else
      setup_player = 1
    end
    local fl = (setup_player == 2) and g.opp_fleet or g.my_fleet
    setup_idx = min(5, #fl + 1)
    if #fl == 5 then setup_idx = 6 end
    setup_horiz = true; cur_r, cur_c = 1, 1
    screen = "setup"
  else
    view_mode = "target"; cur_r, cur_c = 5, 5
    screen = "play"
  end
  app.render()
end

local function create_and_open(mode, opp)
  if #games >= MAX_GAMES then table.remove(games) end
  local ng = make_game(mode, opp, new_hex(4), true)
  table.insert(games, 1, ng)
  active_idx = 1
  if mode == "dm" then
    if send_wire(ng, PFX .. ng.id .. ":NEW", false) then
      sys.toast("Invited " .. opp)
    end
  end
  mark_dirty()
  if screen ~= "permhelp" then open_game(1) end
end

local function build_lobby()
  local pad = 4
  local inner = W - pad * 2
  ui.label("Battleship", pad + 2, 4, 16, TEXT, true)

  local w_ai, w_lo, w_dm = 52, 56, 62
  local x = W - pad - w_dm
  local bdm = ui.button("+ DM", x, 2, w_dm, 22, function()
    if not (caps.sdk_ext and mesh and mesh.send_dm) then
      sys.toast("DM needs extended SDK"); return
    end
    screen = "new"; app.render()
  end)
  sbtn(bdm, mix(ACCENT, PANEL, 0.30), ACCENT, TEXT)

  x = x - w_lo - 3
  local blo = ui.button("+ Local", x, 2, w_lo, 22, function() create_and_open("local", "Pass & Play") end)
  sbtn(blo, PANEL, BORDER, TEXT)

  x = x - w_ai - 3
  local bai = ui.button("+ AI", x, 2, w_ai, 22, function() create_and_open("ai", "AI Admiral") end)
  sbtn(bai, mix(GOOD, PANEL, 0.25), GOOD, TEXT)

  local y = 28
  if #games == 0 then
    panel(pad, y, inner, H - y - 30, PANEL, 6)
    local l1 = ui.label("No active battles.", pad + 10, y + 18, 14, TEXT, true); l1:width(inner - 20)
    local l2 = ui.label(
      "Tap + AI for solo play, + Local for pass-and-play, or + DM to challenge a MeshCore contact with SHA-256 fair-play verification.",
      pad + 10, y + 40, 12, SUB)
    l2:width(inner - 20)
  else
    local lst = ui.list(pad, y, inner, H - y - 30)
    for i, g in ipairs(games) do
      local gi = i
      local tag
      if g.phase == "setup" then tag = g.my_ready and "WAIT" or "PLACE"
      elseif g.phase == "win" or g.phase == "rsg_opp" then tag = "WIN"
      elseif g.phase == "lose" or g.phase == "rsg_me" then tag = "LOSE"
      elseif g.mode == "local" then tag = g.turn == "me" and "P1>" or "P2>"
      elseif g.await_res then tag = "SHOT?"
      elseif g.turn == "me" then tag = "FIRE!"
      else tag = "WAIT" end
      local mt = g.mode == "dm" and "D" or (g.mode == "ai" and "A" or "L")
      local dot = g.unread and "*" or " "
      lst:add(string.format("%s[%s] %-11s %-5s %s", dot, mt, short(g.opp, 11), tag, g.id),
        function() open_game(gi) end)
      if tag == "FIRE!" or tag == "WIN" then lst:color(i, GOOD)
      elseif tag == "PLACE" then lst:color(i, WARN)
      elseif tag == "LOSE" then lst:color(i, BAD)
      else lst:color(i, SUB) end
    end
  end

  local fy = H - 25
  local bp = ui.button("Paste MBS:", pad, fy, 86, 22, function()
    if not ui.input then return end
    ui.input("Paste MBS:... message", "", function(txt)
      if txt and txt ~= "" and not process_wire("Manual", txt, true) then
        sys.toast("Invalid MBS message")
      end
    end, 180)
  end)
  sbtn(bp, PANEL, BORDER, ACCENT)

  if #games > 0 then
    local bdel = ui.button("Del Oldest", pad + 90, fy, 80, 22, function()
      table.remove(games)
      if active_idx and active_idx > #games then active_idx = nil end
      mark_dirty(); app.render()
    end)
    sbtn(bdel, PANEL, BORDER, SUB)
  end
  local bh = ui.button("Perms", W - pad - 54, fy, 54, 22, function()
    perm_reason = ""; screen = "permhelp"; app.render()
  end)
  sbtn(bh, PANEL, BORDER, SUB)
end

local function build_new_dm()
  local pad = 4; local inner = W - pad * 2
  ui.label("Challenge Contact", pad + 2, 5, 14, TEXT, true)
  local bb = ui.button("Back", W - pad - 52, 2, 52, 22, function() screen = "lobby"; app.render() end)
  sbtn(bb, PANEL, BORDER, TEXT)

  local names = {}
  if mesh and mesh.contacts then
    local tot = min(250, (mesh.contact_count and mesh.contact_count()) or 100)
    local ok, batch = pcall(mesh.contacts, 0, tot)
    if ok and type(batch) == "table" then
      for _, c in ipairs(batch) do
        if c.name and (c.type == 1 or c.type == nil) then names[#names + 1] = c.name end
      end
    end
  end
  table.sort(names, function(a, b) return a:lower() < b:lower() end)
  local lst = ui.list(pad, 28, inner, H - 32)
  if #names == 0 then
    lst:add("No chat contacts found")
  else
    for _, nm in ipairs(names) do
      local cap = nm
      lst:add(cap, function() create_and_open("dm", cap) end)
    end
  end
end

local function finish_setup()
  local g = cur_game()
  if not g then return end
  if g.mode == "local" then
    if setup_player == 1 then
      if #g.my_fleet < 5 then sys.toast("Place all 5 ships"); return end
      setup_player = 2; setup_idx = 1; setup_horiz = true; cur_r, cur_c = 1, 1
      handoff_msg = "Player 1 fleet hidden!\nHand to Player 2 to place ships."
      handoff_next = function() screen = "setup"; app.render() end
      mark_dirty(); screen = "handoff"; app.render()
    else
      if #g.opp_fleet < 5 then sys.toast("Place all 5 ships"); return end
      g.my_ready = true; g.opp_ready = true; g.phase = "play"; g.turn = "me"
      g.last_msg = "Player 1 fire first!"
      handoff_msg = "Both fleets locked!\nHand back to Player 1."
      handoff_next = function() view_mode = "target"; screen = "play"; app.render() end
      mark_dirty(); screen = "handoff"; app.render()
    end
    return
  end
  if #g.my_fleet < 5 then sys.toast("Place all 5 ships"); return end
  g.my_ready = true
  if g.mode == "ai" then
    g.phase = "play"; g.turn = "me"; g.last_msg = "Tap enemy waters!"
    mark_dirty(); view_mode = "target"; screen = "play"; app.render()
    return
  end
  -- DM: send SHA-256 commit!
  local hash = compute_commit(g.my_fleet, g.salt)
  if g.opp_ready then
    g.phase = "play"
    g.turn = g.first_player and "me" or "opp"
    g.last_msg = g.first_player and "Battle! Fire first" or "Battle! Enemy 1st"
  else
    g.last_msg = "Waiting for " .. short(g.opp, 10)
  end
  mark_dirty()
  local wire = PFX .. g.id .. ":RDY:" .. hash
  if send_wire(g, wire, false) then
    sys.toast("Fleet locked (SHA-256)")
  end
  if screen ~= "permhelp" then
    screen = (g.phase == "play") and "play" or "setup"
    app.render()
  end
end

local function place_current_ship(r, c)
  local g = cur_game()
  if not g or g.my_ready and setup_player == 1 and g.mode == "dm" then return end
  local fl = (setup_player == 2) and g.opp_fleet or g.my_fleet
  local sp = SHIPS[setup_idx]
  if not sp then return end
  if not can_place(fl, sp.code, sp.len, r, c, setup_horiz) then
    sys.toast("Blocked / out of bounds"); return
  end
  -- Replace if same code already placed
  local replaced = false
  for i, sh in ipairs(fl) do
    if sh.code == sp.code then
      fl[i] = { code = sp.code, len = sp.len, r = r, c = c, h = setup_horiz }
      replaced = true; break
    end
  end
  if not replaced then
    fl[#fl + 1] = { code = sp.code, len = sp.len, r = r, c = c, h = setup_horiz }
  end
  -- Advance to next unplaced ship
  local nxt = 6
  for i, s2 in ipairs(SHIPS) do
    local has = false
    for _, sh in ipairs(fl) do if sh.code == s2.code then has = true end end
    if not has then nxt = i; break end
  end
  setup_idx = nxt
  mark_dirty()
  app.render()
end

local function grid_geom()
  local gx, gy = 14, 12
  local land = W >= 280
  local sq, cx0, cy0
  if land then
    sq = floor(min(H - 4 - gy, W - 122 - gx) / 10)
    sq = max(14, min(sq, 45))
    cx0 = 2; cy0 = max(2, (H - (sq * 10 + gy)) // 2)
  else
    sq = floor(min(W - 6 - gx, H - 86 - gy) / 10)
    sq = max(14, min(sq, 42))
    cx0 = max(2, (W - (sq * 10 + gx)) // 2); cy0 = 2
  end
  local cw = min(480, sq * 10 + gx)
  local ch = min(480, sq * 10 + gy)
  return land, gx, gy, sq, cx0, cy0, cw, ch
end

local function build_setup()
  local g = cur_game()
  if not g then screen = "lobby"; build_lobby(); return end
  local land, gx, gy, sq, cx0, cy0, cw, ch = grid_geom()
  main_cv = ui.canvas(cw, ch)
  main_cv:pos(cx0, cy0)
  main_box = { x = cx0 + gx, y = cy0, size = sq * 10, sq = sq, gx = gx }
  redraw_setup_canvas()

  local fl = (setup_player == 2) and g.opp_fleet or g.my_fleet
  local sp = SHIPS[setup_idx]
  local all_done = (#fl == 5)
  local locked = (g.mode == "dm" and g.my_ready)

  if land then
    local sx = cx0 + gx + sq * 10 + 5
    local sw = W - sx - 3
    panel(sx, 3, sw, 42, PANEL, 4)
    local who = g.mode == "local" and ("P" .. setup_player .. " Setup") or "Place Fleet"
    ui.label(who .. " (" .. #fl .. "/5)", sx + 5, 5, 12, TEXT, true)
    if locked then
      ui.label("Locked! Wait opp", sx + 5, 19, 12, WARN, true)
      ui.label("#" .. g.id .. " SHA ok", sx + 5, 31, 12, SUB)
    elseif sp then
      ui.label(sp.name .. " (" .. sp.len .. ")", sx + 5, 19, 12, ACCENT, true)
      setup_pos_lbl = ui.label((setup_horiz and "Horiz" or "Vert") .. " - " .. coord_str(cur_r, cur_c), sx + 5, 31, 12, SUB)
    else
      ui.label("Fleet ready!", sx + 5, 19, 12, GOOD, true)
      ui.label("Tap Ready below", sx + 5, 31, 12, SUB)
    end

    -- Ship checklist rows
    local y = 49
    panel(sx, y, sw, 68, PANEL, 4)
    for i, s2 in ipairs(SHIPS) do
      local placed = false
      for _, sh in ipairs(fl) do if sh.code == s2.code then placed = true end end
      local ry = y + 3 + (i - 1) * 13
      local col = placed and GOOD or (i == setup_idx and ACCENT or SUB)
      local tag = placed and "[x] " or (i == setup_idx and "> " or "[ ] ")
      ui.label(tag .. s2.code .. " " .. s2.sname .. " " .. s2.len, sx + 5, ry, 12, col)
    end
    y = y + 72

    local bw = floor((sw - 2) / 2)
    local bh = 23
    if not locked then
      local br = side_button(setup_horiz and "Rot:H" or "Rot:V", sx, y, bw, bh, function()
        setup_horiz = not setup_horiz; app.render()
      end)
      sbtn(br, PANEL, ACCENT, TEXT)
      local ba = side_button("Random", sx + bw + 2, y, bw, bh, function()
        local rf = random_fleet()
        if setup_player == 2 then g.opp_fleet = rf else g.my_fleet = rf end
        setup_idx = 6; mark_dirty(); app.render()
      end)
      sbtn(ba, PANEL, WARN, TEXT)
      y = y + bh + 3

      local bc = side_button("Clear", sx, y, bw, bh, function()
        if setup_player == 2 then g.opp_fleet = {} else g.my_fleet = {} end
        setup_idx = 1; mark_dirty(); app.render()
      end)
      sbtn(bc, PANEL, BORDER, SUB)
      local bl = side_button("Lobby", sx + bw + 2, y, bw, bh, function() screen = "lobby"; app.render() end)
      sbtn(bl, PANEL, BORDER, TEXT)
      y = y + bh + 3

      local bok = side_button(all_done and "Ready!" or "Place All", sx, y, sw, 26, finish_setup)
      sbtn(bok, all_done and GOOD or PANEL, all_done and GOOD or BORDER, all_done and BG or SUB)
    else
      if g.pending_msg then
        local brs = side_button("Resend RDY", sx, y, sw, bh, function()
          if send_wire(g, g.pending_msg, false) then sys.toast("Resent!"); app.render() end
        end)
        sbtn(brs, PANEL, WARN, WARN)
        y = y + bh + 3
      end
      local bp = side_button("Paste MBS:", sx, y, sw, bh, function()
        if not ui.input then return end
        ui.input("Paste MBS:... message", "", function(txt)
          if txt and txt ~= "" and not process_wire(g.opp, txt, true) then
            sys.toast("Invalid MBS message")
          end
        end, 180)
      end)
      sbtn(bp, PANEL, ACCENT, TEXT)
      y = y + bh + 3
      local bl = side_button("Lobby", sx, y, sw, bh, function() screen = "lobby"; app.render() end)
      sbtn(bl, PANEL, BORDER, TEXT)
    end
  else
    -- Portrait setup controls below grid
    local sy = cy0 + ch + 3; local sw = W - 8
    ui.label((sp and (sp.name .. " (" .. sp.len .. ")") or "Ready!") .. " " .. #fl .. "/5", 4, sy, 12, TEXT, true)
    local bw = floor((sw - 6) / 4)
    local b1 = side_button("Rot", 4, sy + 18, bw, 24, function() setup_horiz = not setup_horiz; app.render() end)
    local b2 = side_button("Rand", 4 + bw + 2, sy + 18, bw, 24, function()
      local rf = random_fleet()
      if setup_player == 2 then g.opp_fleet = rf else g.my_fleet = rf end
      setup_idx = 6; mark_dirty(); app.render()
    end)
    local b3 = side_button("Clear", 4 + (bw + 2) * 2, sy + 18, bw, 24, function()
      if setup_player == 2 then g.opp_fleet = {} else g.my_fleet = {} end
      setup_idx = 1; mark_dirty(); app.render()
    end)
    local b4 = side_button("Ready", 4 + (bw + 2) * 3, sy + 18, bw, 24, finish_setup)
    sbtn(b1, PANEL, BORDER, TEXT); sbtn(b2, PANEL, WARN, TEXT)
    sbtn(b3, PANEL, BORDER, SUB); sbtn(b4, all_done and GOOD or PANEL, GOOD, all_done and BG or SUB)
  end
end

local function build_handoff()
  local pad = 12
  panel(pad, 24, W - pad * 2, H - 56, PANEL, 8)
  ui.label("PRIVACY SCREEN", pad + 12, 38, 16, WARN, true)
  local l = ui.label(handoff_msg, pad + 12, 66, 14, TEXT)
  l:width(W - pad * 2 - 24)
  local b = ui.button("Tap to Reveal", pad + 12, H - 68, W - pad * 2 - 24, 30, function()
    if handoff_next then handoff_next() end
  end)
  sbtn(b, ACCENT, ACCENT, BG)
end

local function open_type_modal()
  local g = cur_game()
  if not g or not ui.input then return end
  ui.input("Coord (B4) or MBS:...", key_buf, function(txt)
    if not txt or txt == "" then return end
    txt = txt:match("^%s*(.-)%s*$")
    if txt:sub(1, #PFX) == PFX then
      if not process_wire(g.opp, txt, true) then sys.toast("Bad MBS message") end
      return
    end
    local r, c = parse_coord(txt)
    if not r then sys.toast("Use e.g. B4 or J10"); return end
    cur_r, cur_c = r, c; view_mode = "target"
    fire_at(r, c)
  end, 180)
end

local function build_play()
  local g = cur_game()
  if not g then screen = "lobby"; build_lobby(); return end
  local land, gx, gy, sq, cx0, cy0, cw, ch = grid_geom()
  main_cv = ui.canvas(cw, ch)
  main_cv:pos(cx0, cy0)
  main_box = { x = cx0 + gx, y = cy0, size = sq * 10, sq = sq, gx = gx }

  local st_txt, st_col
  if g.phase == "win" then st_txt, st_col = "VICTORY!", GOOD
  elseif g.phase == "lose" then st_txt, st_col = "DEFEAT", BAD
  elseif g.phase == "rsg_opp" then st_txt, st_col = "OPP RESIGNED", GOOD
  elseif g.phase == "rsg_me" then st_txt, st_col = "YOU RESIGNED", WARN
  elseif g.mode == "local" then
    st_txt = (g.turn == "me") and "P1 SALVO" or "P2 SALVO"; st_col = ACCENT
  elseif g.await_res then st_txt, st_col = "WAITING HIT", WARN
  elseif g.turn == "me" then st_txt, st_col = "YOUR SALVO", GOOD
  else st_txt, st_col = "ENEMY TURN", SUB end

  if g.fair == "ok" then st_txt = st_txt .. " [OK]"
  elseif g.fair == "bad" then st_txt = "HASH BAD!"; st_col = BAD end

  if land then
    local sx = cx0 + gx + sq * 10 + 5
    local sw = W - sx - 3

    panel(sx, 3, sw, 40, PANEL, 4)
    local lopp = ui.label(short(g.opp, 12), sx + 4, 5, 12, TEXT, true); lopp:width(sw - 8)
    local lst = ui.label(st_txt, sx + 4, 18, 12, st_col, true); lst:width(sw - 8)
    local lmsg = ui.label(short(g.last_msg, 17), sx + 4, 30, 12, SUB); lmsg:width(sw - 8)

    local mh = 69
    local mcw = min(480, sw)
    mini_cv = ui.canvas(mcw, mh)
    mini_cv:pos(sx, 46)
    mini_box = { x = sx, y = 46, w = mcw, h = mh }
    redraw_play_canvases()

    local y = 118
    local bt = key_buf ~= "" and ("Key: " .. key_buf .. "_")
      or (g.pending_msg and "Pending send!" or ("Aim: " .. coord_str(cur_r, cur_c)))
    buf_lbl = ui.label(bt, sx + 2, y, 12, key_buf ~= "" and ACCENT or (g.pending_msg and WARN or SUB))
    buf_lbl:width(sw - 4)
    y = y + 14

    local bw = floor((sw - 2) / 2); local bh = 21
    local function pair(y0, l1, f1col, b1col, fn1, l2, f2col, b2col, fn2)
      local b1 = side_button(l1, sx, y0, bw, bh, fn1)
      sbtn(b1, f1col, b1col, (f1col == BAD or f1col == GOOD or f1col == ACCENT) and BG or TEXT)
      local b2 = side_button(l2, sx + bw + 2, y0, bw, bh, fn2)
      sbtn(b2, f2col, b2col, TEXT)
    end

    if g.phase == "play" then
      local can_fire = (view_mode == "target") and (g.mode == "local" or (g.turn == "me" and not g.await_res))
      pair(y,
        "Fire!", can_fire and BAD or PANEL, can_fire and BAD or BORDER, function()
          if view_mode ~= "target" then view_mode = "target"; app.render(); return end
          fire_at(cur_r, cur_c)
        end,
        view_mode == "target" and "Fleet" or "Target", PANEL, ACCENT, function()
          view_mode = (view_mode == "target") and "fleet" or "target"; app.render()
        end)
      y = y + bh + 2
      pair(y,
        "Lobby", PANEL, BORDER, function() screen = "lobby"; app.render() end,
        "Type",  PANEL, BORDER, open_type_modal)
      y = y + bh + 2
      if g.pending_msg then
        pair(y,
          "Resend", PANEL, WARN, function()
            if send_wire(g, g.pending_msg, false) then sys.toast("Resent!"); mark_dirty(); app.render() end
          end,
          confirm_resign and "Sure?" or "Resign", PANEL, confirm_resign and BAD or BORDER, function()
            if not confirm_resign then confirm_resign = true; app.render(); return end
            g.phase = "rsg_me"; confirm_resign = false; mark_dirty()
            send_wire(g, PFX .. g.id .. ":RSG", false); app.render()
          end)
      elseif g.mode == "dm" then
        pair(y,
          "Sync", PANEL, BORDER, function()
            if send_wire(g, PFX .. g.id .. ":REQ", false) then sys.toast("Requested resend")
            elseif screen == "play" then app.render() end
          end,
          confirm_resign and "Sure?" or "Resign", PANEL, confirm_resign and BAD or BORDER, function()
            if not confirm_resign then confirm_resign = true; app.render(); return end
            g.phase = "rsg_me"; confirm_resign = false; mark_dirty()
            send_wire(g, PFX .. g.id .. ":RSG", false); app.render()
          end)
      else
        pair(y,
          "New", PANEL, GOOD, function() create_and_open(g.mode, g.opp) end,
          "Del", PANEL, BAD, function()
            table.remove(games, active_idx); active_idx = nil
            mark_dirty(); screen = "lobby"; app.render()
          end)
      end
    else
      pair(y,
        "Lobby", PANEL, BORDER, function() screen = "lobby"; app.render() end,
        view_mode == "target" and "Fleet" or "Target", PANEL, ACCENT, function()
          view_mode = (view_mode == "target") and "fleet" or "target"; app.render()
        end)
      y = y + bh + 2
      if g.mode == "dm" and not g.my_revealed then
        local brv = side_button("Reveal Fleet", sx, y, sw, bh, function()
          local w = PFX .. g.id .. ":REV:" .. encode_fleet(g.my_fleet) .. ":" .. g.salt
          if send_wire(g, w, false) then
            g.my_revealed = true; mark_dirty()
            sys.toast("Sent SHA-256 reveal"); app.render()
          end
        end)
        sbtn(brv, PANEL, GOOD, GOOD)
      else
        local bn = side_button("Rematch", sx, y, sw, bh, function() create_and_open(g.mode, g.opp) end)
        sbtn(bn, PANEL, GOOD, GOOD)
      end
      y = y + bh + 2
      local bd = side_button("Delete Game", sx, y, sw, bh, function()
        table.remove(games, active_idx); active_idx = nil
        mark_dirty(); screen = "lobby"; app.render()
      end)
      sbtn(bd, PANEL, BAD, BAD)
    end
  else
    redraw_play_canvases()
    local sy = cy0 + ch + 3; local sw = W - 8
    ui.label(st_txt .. " | " .. short(g.last_msg, 18), 4, sy, 12, st_col, true)
    local bw = floor((sw - 6) / 4)
    local b1 = side_button("Fire", 4, sy + 18, bw, 24, function() fire_at(cur_r, cur_c) end)
    local b2 = side_button(view_mode == "target" and "Fleet" or "Tgt", 4 + bw + 2, sy + 18, bw, 24, function()
      view_mode = view_mode == "target" and "fleet" or "target"; app.render()
    end)
    local b3 = side_button("Type", 4 + (bw + 2) * 2, sy + 18, bw, 24, open_type_modal)
    local b4 = side_button("Lobby", 4 + (bw + 2) * 3, sy + 18, bw, 24, function() screen = "lobby"; app.render() end)
    sbtn(b1, BAD, BAD, BG); sbtn(b2, PANEL, ACCENT, TEXT)
    sbtn(b3, PANEL, BORDER, TEXT); sbtn(b4, PANEL, BORDER, TEXT)
  end
end

local function build_permhelp()
  local pad = 6; local inner = W - pad * 2
  ui.label("DM Permissions", pad, 4, 16, TEXT, true)
  local y = 25
  if perm_reason ~= "" then
    local ld = ui.label("Last error: " .. perm_reason, pad, y, 12, BAD); ld:width(inner)
    y = y + 16
  end
  local ln = ui.label("Enable both switches for live DM play:", pad, y, 12, SUB); ln:width(inner)
  y = y + 18
  local lst = ui.list(pad, y, inner, H - y - 34)
  lst:add("1. Close Battleship")
  lst:add("2. Settings > App permissions")
  lst:add("3. Open Battleship")
  lst:add("4. ON: Send private messages")
  lst:add("5. ON: Read private messages")
  lst:add("6. Reopen app & tap Resend")
  local bg = ui.button("Got it", pad, H - 28, inner, 24, function()
    screen = active_idx and (cur_game().phase == "setup" and "setup" or "play") or "lobby"
    app.render()
  end)
  sbtn(bg, ACCENT, ACCENT, BG)
end

-- Master render & lifecycle -------------------------------------------------

function app.render()
  clear_screen()
  if ui.scroll then ui.scroll(false) end
  if screen == "lobby" then build_lobby()
  elseif screen == "new" then build_new_dm()
  elseif screen == "setup" then build_setup()
  elseif screen == "handoff" then build_handoff()
  elseif screen == "play" then build_play()
  elseif screen == "permhelp" then build_permhelp()
  end
  -- No touch: menus are all buttons and lists, which the firmware's cursor walks by itself
  -- as long as the app does not take the keys; only the grid needs them.
  local grid = screen == "setup" or screen == "play"
  if caps.touch == false then app.on_input = grid and app.input or nil end
  if screen ~= side_screen then side_at = nil end
  if side_at and not side[side_at] then side_at = #side > 0 and #side or nil end
  side_screen = screen
  side_draw(side_at, true)
end

function app.on_open(w, h)
  W, H = w or 320, h or 204
  caps = (sys.caps and sys.caps()) or {}
  load_games()
  app.render()
end

function app.on_message(m)
  if not m or m.kind ~= "dm" then return end
  process_wire(m.sender, tostring(m.text or ""), false)
end

local function move_cursor(dr, dc)
  local dir = dr < 0 and "up" or (dr > 0 and "down" or (dc < 0 and "left" or "right"))
  if side_at then side_move(dir); return end
  local r, c = max(1, min(10, cur_r + dr)), max(1, min(10, cur_c + dc))
  if r == cur_r and c == cur_c then
    if caps.touch == false and main_box and dir == (W >= 280 and "right" or "down") then
      side_enter(main_box.y + (cur_r - 1) * main_box.sq + main_box.sq // 2)
    end
    return
  end
  cur_r, cur_c = r, c
  aimed_sq = nil
  if screen == "setup" then
    redraw_setup_canvas()
    if setup_pos_lbl then setup_pos_lbl:set((setup_horiz and "Horiz" or "Vert") .. " - " .. coord_str(cur_r, cur_c)) end
  elseif screen == "play" then
    redraw_play_canvases()
    if buf_lbl and key_buf == "" then buf_lbl:set("Aim: " .. coord_str(cur_r, cur_c)) end
  end
end

function app.input(ev)
  if not ev then return end
  if ev.type == "down" then swiped = false; return end
  if ev.type == "swipe" then
    swiped = true
    if screen == "setup" or screen == "play" then
      if ev.dir == "up" then move_cursor(-1, 0)
      elseif ev.dir == "down" then move_cursor(1, 0)
      elseif ev.dir == "left" then move_cursor(0, -1)
      elseif ev.dir == "right" then move_cursor(0, 1) end
    end
    return
  end
  if ev.type == "up" then
    if swiped then swiped = false; return end
    if caps.touch == false then return end        -- the select key: its "enter" follows
    if is_select(ev) and (screen == "setup" or screen == "play") then
      if screen == "setup" then place_current_ship(cur_r, cur_c)
      elseif view_mode == "target" then fire_at(cur_r, cur_c) end
      return
    end
    local x, y = ev.x or 0, ev.y or 0
    if screen == "play" and mini_box
        and x >= mini_box.x and x < mini_box.x + mini_box.w
        and y >= mini_box.y and y < mini_box.y + mini_box.h then
      view_mode = (view_mode == "target") and "fleet" or "target"
      app.render(); return
    end
    if (screen == "setup" or screen == "play") and main_box then
      local bx, by, bsz, s = main_box.x, main_box.y, main_box.size, main_box.sq
      if x >= bx and x < bx + bsz and y >= by and y < by + bsz then
        local c = ((x - bx) // s) + 1
        local r = ((y - by) // s) + 1
        if r >= 1 and r <= 10 and c >= 1 and c <= 10 then
          cur_r, cur_c = r, c
          if screen == "setup" then
            place_current_ship(r, c)
          elseif view_mode == "target" then
            local id = ci(r, c)
            if aimed_sq == id then
              fire_at(r, c)
            else
              aimed_sq = id
              redraw_play_canvases()
              if buf_lbl then buf_lbl:set("Tap again: " .. coord_str(r, c)); buf_lbl:color(BAD) end
            end
          else
            redraw_play_canvases()
          end
        end
      end
    end
    return
  end
  if ev.type == "key" then
    local k = tostring(ev.key or ""):lower()
    if k == "up" then move_cursor(-1, 0); return
    elseif k == "down" then move_cursor(1, 0); return
    elseif k == "left" then move_cursor(0, -1); return
    elseif k == "right" then move_cursor(0, 1); return end

    if k == "enter" and side_at and side[side_at] then side[side_at].fn(); return end

    if screen == "setup" then
      if k == "r" or k == " " then setup_horiz = not setup_horiz; app.render()
      elseif k == "enter" then place_current_ship(cur_r, cur_c)
      elseif k == "esc" then screen = "lobby"; app.render() end
    elseif screen == "play" then
      if k == "v" then
        view_mode = view_mode == "target" and "fleet" or "target"; app.render()
      elseif k == "enter" then
        if #key_buf >= 2 then
          local r, c = parse_coord(key_buf)
          if r then cur_r, cur_c = r, c; view_mode = "target"; fire_at(r, c)
          else sys.toast("Use A1..J10"); key_buf = ""; app.render() end
        elseif view_mode == "target" then
          fire_at(cur_r, cur_c)
        end
      elseif k == "backspace" and #key_buf > 0 then
        key_buf = key_buf:sub(1, -2)
        if buf_lbl then
          buf_lbl:set(key_buf ~= "" and ("Key: " .. key_buf .. "_") or ("Aim: " .. coord_str(cur_r, cur_c)))
          buf_lbl:color(key_buf ~= "" and ACCENT or SUB)
        end
      elseif k == "esc" then
        if #key_buf > 0 then key_buf = ""; app.render()
        else screen = "lobby"; app.render() end
      elseif #k == 1 then
        if #key_buf == 0 and k:match("^[a-j]$") then
          key_buf = k:upper()
          if buf_lbl then buf_lbl:set("Key: " .. key_buf .. "_"); buf_lbl:color(ACCENT) end
        elseif (#key_buf == 1 and k:match("^[1-9]$")) or (#key_buf == 2 and key_buf:sub(2, 2) == "1" and k == "0") then
          key_buf = key_buf .. k
          if buf_lbl then buf_lbl:set("Key: " .. key_buf .. "_"); buf_lbl:color(ACCENT) end
        end
      end
    elseif screen == "handoff" and (k == "enter" or k == " ") then
      if handoff_next then handoff_next() end
    elseif k == "esc" and screen ~= "lobby" then
      screen = "lobby"; app.render()
    end
  end
end

app.on_input = app.input

function app.on_close()
  if save_dirty then flush_save(true) end
end

return app
