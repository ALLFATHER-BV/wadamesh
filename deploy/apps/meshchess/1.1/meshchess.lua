-- Mesh Chess v1.1 — WADAMESH Lua app (API v1, Lua 5.4, GPL-3.0)
-- Turn-based chess played over MeshCore direct messages (or local pass-and-play).
--
-- Features:
--   * Full standard rules: castling, en passant, promotion (Q/R/B/N), pins,
--     check, checkmate, stalemate, insufficient material, 50-move rule.
--   * Multi-game lobby (up to 8 concurrent games, saved to SD/FS or store).
--   * Touch, trackball/swipe, AND direct QWERTY UCI typing (e.g. "e2e4" + Enter).
--   * Compact human-readable DM protocol (e.g. "MCH:a4f2:MV:e2e4", 16 bytes).
--   * Offline catch-up: paste any move or MCH:... message from Chats via "Type",
--     or tap "Sync" to exchange a full compact FEN (< 100 bytes).
--
-- 1.1: playable with a D-pad alone (ThinkNode M9, T-LoRa Pager): menus take the
--   firmware's own cursor, the board takes the D-pad, and past the board's edge it
--   reaches the buttons. A trackball's press plays the square under the cursor.
--
-- Install: copy meshchess.lua + meshchess.json to /meshcomod/apps/ on the SD card
-- (or /apps/ on internal-storage boards).

local ui, sys, store, mesh, timer = wada.ui, wada.sys, wada.store, wada.mesh, wada.timer
local fs = wada.fs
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

local START_FEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"
local MAX_GAMES = 8
local PFX = "MCH:"

local FILES = { "a", "b", "c", "d", "e", "f", "g", "h" }
local VALS  = { p = 1, n = 3, b = 3, r = 5, q = 9, k = 0 }

-- Palette for board squares & pieces (adapted for e-paper when caps.epaper is set)
local SQ_LIGHT = 0xC8B898
local SQ_DARK  = 0x6F8268
local SQ_LAST  = 0xD4B64A
local SQ_SEL   = 0x4F9DF7
local SQ_CHK   = 0xD94848
local PC_W_FILL = 0xF8FAFC
local PC_W_EDGE = 0x1A202C
local PC_B_FILL = 0x181E27
local PC_B_EDGE = 0xCBD5E1

-- App state
local W, H = 320, 204
local caps = {}
local screen = "lobby" -- lobby | new | play | permhelp
local games = {}
local active_idx = nil
local flipped = false

-- Interactive board state
local sel_sq = nil         -- selected square 1..64
local sel_moves = {}       -- list of legal move tables from sel_sq
local cur_r, cur_c = 7, 5  -- keyboard/trackball cursor (starts e2)
local key_buf = ""         -- inline typed UCI buffer (e.g. "e2e4")
local promo_mv = nil       -- pending promotion move {from, to}
local confirm_resign = false
local perm_reason = ""
local new_color = "w"      -- colour chosen when creating a DM game
local board_cv = nil
local board_box = nil      -- {x, y, size, sq}
local status_lbl = nil
local buf_lbl = nil
local swiped = false
local save_dirty = false
local last_save_ms = -5000
local save_timer = nil

-- Helpers -------------------------------------------------------------------

local function short(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  return s:sub(1, n - 1) .. "."
end

local function mix(a, b, t)
  local function ch(sh)
    local x = (a >> sh) & 0xFF
    local y = (b >> sh) & 0xFF
    return math.floor(y + (x - y) * t + 0.5) << sh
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
local side_style = {}      -- what style_btn() gave each button, to put back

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

local function style_btn(b, fill, border, fg)
  if not b then return end
  if b.bg then
    if border then b:bg(fill, border) else b:bg(fill) end
  end
  if fg then b:color(fg) end
  if side_style and side_style[b] == nil then side_style[b] = { fill, border or BORDER, fg or TEXT } end
end

local function panel(x, y, w, h, col, r)
  if ui.panel then return ui.panel(x, y, w, h, col or PANEL, r or 4) end
end


local function is_denied(err)
  if not err then return false end
  local s = string.lower(tostring(err))
  return s:find("denied") ~= nil or s:find("permission") ~= nil
end

local function new_gid()
  local v = 0
  if sys.random then
    v = sys.random(0, 65535)
  else
    v = ((sys.millis and sys.millis() or 1234) * 37) % 65536
  end
  return string.format("%04x", v)
end

local function beep()
  if sys.beep then pcall(sys.beep) end
end

-- Chess Engine (1-based 64-square board, 32-bit Lua safe) -------------------

local function sq_idx(r, c) return (r - 1) * 8 + c end

local function sq_rc(i)
  local r = ((i - 1) // 8) + 1
  local c = ((i - 1) % 8) + 1
  return r, c
end

local function sq_name(i)
  local r, c = sq_rc(i)
  return FILES[c] .. tostring(9 - r)
end

local function parse_sq(s)
  if not s or #s ~= 2 then return nil end
  local c = s:byte(1) - 96 -- 'a' = 97 -> 1
  local rk = s:byte(2) - 48 -- '1' = 49 -> 1
  if c < 1 or c > 8 or rk < 1 or rk > 8 then return nil end
  return sq_idx(9 - rk, c)
end

local function p_color(p)
  if not p then return nil end
  local b = p:byte(1)
  return (b >= 65 and b <= 90) and "w" or "b"
end

local function p_type(p)
  return p and p:lower() or nil
end

local function other_col(col) return col == "w" and "b" or "w" end

local function parse_fen(fen)
  if type(fen) ~= "string" then return nil end
  local placement, turn, castle, ep, hm, fm =
    fen:match("^%s*([%w/]+)%s+([wb])%s+([KQkq%-]+)%s+([a-h1-8%-]+)%s*(%d*)%s*(%d*)%s*$")
  if not placement then return nil end
  local b = {}
  local r, c = 1, 1
  for i = 1, #placement do
    local ch = placement:sub(i, i)
    if ch == "/" then
      if c ~= 9 then return nil end
      r = r + 1; c = 1
      if r > 8 then return nil end
    elseif ch >= "1" and ch <= "8" then
      c = c + tonumber(ch)
      if c > 9 then return nil end
    elseif ch:match("^[PNBRQKpnbrqk]$") then
      if c > 8 then return nil end
      b[sq_idx(r, c)] = ch
      c = c + 1
    else
      return nil
    end
  end
  if r ~= 8 or c ~= 9 then return nil end
  local ep_sq = (ep ~= "-") and parse_sq(ep) or nil
  return {
    b = b,
    turn = turn,
    castle = (castle == "-") and "" or castle,
    ep = ep_sq,
    hm = tonumber(hm) or 0,
    fm = tonumber(fm) or 1,
  }
end

local function to_fen(pos)
  local parts = {}
  for r = 1, 8 do
    local empty = 0
    local row = {}
    for c = 1, 8 do
      local p = pos.b[sq_idx(r, c)]
      if p then
        if empty > 0 then row[#row + 1] = tostring(empty); empty = 0 end
        row[#row + 1] = p
      else
        empty = empty + 1
      end
    end
    if empty > 0 then row[#row + 1] = tostring(empty) end
    parts[#parts + 1] = table.concat(row)
  end
  local cst = (pos.castle and pos.castle ~= "") and pos.castle or "-"
  local eps = pos.ep and sq_name(pos.ep) or "-"
  return string.format("%s %s %s %s %d %d",
    table.concat(parts, "/"), pos.turn, cst, eps, pos.hm or 0, pos.fm or 1)
end

local function find_king(b, col)
  local target = col == "w" and "K" or "k"
  for i = 1, 64 do
    if b[i] == target then return i end
  end
  return nil
end

local KNIGHT_D = { {-2,-1},{-2,1},{-1,-2},{-1,2},{1,-2},{1,2},{2,-1},{2,1} }
local DIAG_D   = { {-1,-1},{-1,1},{1,-1},{1,1} }
local ORTHO_D  = { {-1,0},{1,0},{0,-1},{0,1} }
local KING_D   = { {-1,-1},{-1,0},{-1,1},{0,-1},{0,1},{1,-1},{1,0},{1,1} }

local function is_attacked(b, sq, by_col)
  local r, c = sq_rc(sq)
  -- Pawn attacks
  local pawn = by_col == "w" and "P" or "p"
  local pr = by_col == "w" and (r + 1) or (r - 1)
  if pr >= 1 and pr <= 8 then
    if c > 1 and b[sq_idx(pr, c - 1)] == pawn then return true end
    if c < 8 and b[sq_idx(pr, c + 1)] == pawn then return true end
  end
  -- Knight attacks
  local kn = by_col == "w" and "N" or "n"
  for i = 1, 8 do
    local d = KNIGHT_D[i]
    local nr, nc = r + d[1], c + d[2]
    if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
      if b[sq_idx(nr, nc)] == kn then return true end
    end
  end
  -- Diagonal sliders (Bishop / Queen)
  local bi = by_col == "w" and "B" or "b"
  local qu = by_col == "w" and "Q" or "q"
  for i = 1, 4 do
    local d = DIAG_D[i]
    local nr, nc = r + d[1], c + d[2]
    while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
      local p = b[sq_idx(nr, nc)]
      if p then
        if p == bi or p == qu then return true end
        break
      end
      nr = nr + d[1]; nc = nc + d[2]
    end
  end
  -- Orthogonal sliders (Rook / Queen)
  local rk = by_col == "w" and "R" or "r"
  for i = 1, 4 do
    local d = ORTHO_D[i]
    local nr, nc = r + d[1], c + d[2]
    while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
      local p = b[sq_idx(nr, nc)]
      if p then
        if p == rk or p == qu then return true end
        break
      end
      nr = nr + d[1]; nc = nc + d[2]
    end
  end
  -- King attacks
  local kg = by_col == "w" and "K" or "k"
  for i = 1, 8 do
    local d = KING_D[i]
    local nr, nc = r + d[1], c + d[2]
    if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
      if b[sq_idx(nr, nc)] == kg then return true end
    end
  end
  return false
end

local function in_check(b, col)
  local k = find_king(b, col)
  if not k then return false end
  return is_attacked(b, k, other_col(col))
end

-- Apply move in-place on board for legality probe, then revert cleanly (zero table allocs!)
local function leaves_king_safe(pos, from, to, is_ep)
  local b = pos.b
  local mover = b[from]
  local cap = b[to]
  local ep_sq, ep_cap
  b[from] = nil
  b[to] = mover
  if is_ep then
    local fr, _ = sq_rc(from)
    local _, tc = sq_rc(to)
    ep_sq = sq_idx(fr, tc)
    ep_cap = b[ep_sq]
    b[ep_sq] = nil
  end
  local safe = not in_check(b, pos.turn)
  b[from] = mover
  b[to] = cap
  if ep_sq then b[ep_sq] = ep_cap end
  return safe
end

-- Generate legal moves from a single square `from` (or early-return true if `any_only`)
local function gen_sq_moves(pos, from, any_only)
  local b = pos.b
  local p = b[from]
  if not p or p_color(p) ~= pos.turn then
    if any_only then return false end
    return {}
  end
  local col = pos.turn
  local opp = other_col(col)
  local pt = p_type(p)
  local r, c = sq_rc(from)
  local out = nil
  if not any_only then out = {} end

  local function push(to, flag)
    if leaves_king_safe(pos, from, to, flag == "ep") then
      if any_only then return true end
      out[#out + 1] = { from = from, to = to, flag = flag }
    end
    return false
  end

  if pt == "p" then
    local dir = (col == "w") and -1 or 1
    local start_r = (col == "w") and 7 or 2
    local promo_r = (col == "w") and 1 or 8
    local nr = r + dir
    if nr >= 1 and nr <= 8 then
      local fwd = sq_idx(nr, c)
      if not b[fwd] then
        if push(fwd, nr == promo_r and "promo" or nil) then return true end
        if r == start_r then
          local fwd2 = sq_idx(r + dir * 2, c)
          if not b[fwd2] then
            if push(fwd2, "dp") then return true end
          end
        end
      end
      for _, dc in ipairs({ -1, 1 }) do
        local nc = c + dc
        if nc >= 1 and nc <= 8 then
          local t = sq_idx(nr, nc)
          if b[t] and p_color(b[t]) == opp then
            if push(t, nr == promo_r and "promo" or "cap") then return true end
          elseif pos.ep and t == pos.ep then
            if push(t, "ep") then return true end
          end
        end
      end
    end
  elseif pt == "n" then
    for i = 1, 8 do
      local d = KNIGHT_D[i]
      local nr, nc = r + d[1], c + d[2]
      if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
        local t = sq_idx(nr, nc)
        if not b[t] or p_color(b[t]) == opp then
          if push(t, b[t] and "cap" or nil) then return true end
        end
      end
    end
  elseif pt == "b" or pt == "r" or pt == "q" then
    local dirs
    if pt == "b" then dirs = DIAG_D
    elseif pt == "r" then dirs = ORTHO_D
    else dirs = KING_D end
    for i = 1, #dirs do
      local d = dirs[i]
      local nr, nc = r + d[1], c + d[2]
      while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
        local t = sq_idx(nr, nc)
        if not b[t] then
          if push(t, nil) then return true end
        else
          if p_color(b[t]) == opp then
            if push(t, "cap") then return true end
          end
          break
        end
        nr = nr + d[1]; nc = nc + d[2]
      end
    end
  elseif pt == "k" then
    for i = 1, 8 do
      local d = KING_D[i]
      local nr, nc = r + d[1], c + d[2]
      if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
        local t = sq_idx(nr, nc)
        if not b[t] or p_color(b[t]) == opp then
          if push(t, b[t] and "cap" or nil) then return true end
        end
      end
    end
    -- Castling
    if col == "w" and from == 61 and not is_attacked(b, 61, "b") then
      if pos.castle:find("K", 1, true) and b[64] == "R"
          and not b[62] and not b[63]
          and not is_attacked(b, 62, "b") and not is_attacked(b, 63, "b") then
        if any_only then return true end
        out[#out + 1] = { from = 61, to = 63, flag = "ck" }
      end
      if pos.castle:find("Q", 1, true) and b[57] == "R"
          and not b[60] and not b[59] and not b[58]
          and not is_attacked(b, 60, "b") and not is_attacked(b, 59, "b") then
        if any_only then return true end
        out[#out + 1] = { from = 61, to = 59, flag = "cq" }
      end
    elseif col == "b" and from == 5 and not is_attacked(b, 5, "w") then
      if pos.castle:find("k", 1, true) and b[8] == "r"
          and not b[6] and not b[7]
          and not is_attacked(b, 6, "w") and not is_attacked(b, 7, "w") then
        if any_only then return true end
        out[#out + 1] = { from = 5, to = 7, flag = "ck" }
      end
      if pos.castle:find("q", 1, true) and b[1] == "r"
          and not b[4] and not b[3] and not b[2]
          and not is_attacked(b, 4, "w") and not is_attacked(b, 3, "w") then
        if any_only then return true end
        out[#out + 1] = { from = 5, to = 3, flag = "cq" }
      end
    end
  end

  if any_only then return false end
  return out
end

local function has_any_legal(pos)
  local col = pos.turn
  for i = 1, 64 do
    local p = pos.b[i]
    if p and p_color(p) == col then
      if gen_sq_moves(pos, i, true) then return true end
    end
  end
  return false
end

local function is_insufficient(b)
  local minors = {}
  for i = 1, 64 do
    local p = b[i]
    if p then
      local pt = p_type(p)
      if pt == "p" or pt == "r" or pt == "q" then return false end
      if pt == "n" or pt == "b" then
        local r, c = sq_rc(i)
        minors[#minors + 1] = { t = pt, sqc = (r + c) % 2 }
      end
    end
  end
  if #minors <= 1 then return true end
  if #minors == 2 and minors[1].t == "b" and minors[2].t == "b"
      and minors[1].sqc == minors[2].sqc then
    return true
  end
  return false
end

local function strip_castle(cst, chars)
  for i = 1, #chars do
    cst = cst:gsub(chars:sub(i, i), "")
  end
  return cst
end

-- Execute a validated move on `pos`, return short SAN-like display string + new status
local function apply_move(pos, mv, promo)
  local b = pos.b
  local from, to, flag = mv.from, mv.to, mv.flag
  local mover = b[from]
  local col = pos.turn
  local pt = p_type(mover)
  local captured = b[to] ~= nil or flag == "ep"

  b[from] = nil
  if flag == "ep" then
    local fr, _ = sq_rc(from)
    local _, tc = sq_rc(to)
    b[sq_idx(fr, tc)] = nil
  elseif flag == "ck" then
    if col == "w" then b[64] = nil; b[62] = "R" else b[8] = nil; b[6] = "r" end
  elseif flag == "cq" then
    if col == "w" then b[57] = nil; b[60] = "R" else b[1] = nil; b[4] = "r" end
  end

  local pr = nil
  if flag == "promo" then
    pr = (promo and promo:lower():match("^[qrbn]$")) or "q"
    b[to] = (col == "w") and pr:upper() or pr
  else
    b[to] = mover
  end

  -- Update castling rights on king/rook move or corner capture
  local cst = pos.castle
  if from == 61 then cst = strip_castle(cst, "KQ")
  elseif from == 5 then cst = strip_castle(cst, "kq") end
  if from == 64 or to == 64 then cst = strip_castle(cst, "K") end
  if from == 57 or to == 57 then cst = strip_castle(cst, "Q") end
  if from == 8  or to == 8  then cst = strip_castle(cst, "k") end
  if from == 1  or to == 1  then cst = strip_castle(cst, "q") end
  pos.castle = cst

  -- En passant target square
  if flag == "dp" then
    local fr, fc = sq_rc(from)
    local tr_r, _ = sq_rc(to)
    pos.ep = sq_idx((fr + tr_r) // 2, fc)
  else
    pos.ep = nil
  end

  -- Clocks
  if pt == "p" or captured then pos.hm = 0 else pos.hm = (pos.hm or 0) + 1 end
  if col == "b" then pos.fm = (pos.fm or 1) + 1 end
  pos.turn = other_col(col)

  -- Detect check / mate / stalemate / draw
  local chk = in_check(b, pos.turn)
  local any = has_any_legal(pos)
  local status = "play"
  if not any then
    if chk then
      status = (col == "w") and "w_mate" or "b_mate"
    else
      status = "stale"
    end
  elseif is_insufficient(b) or pos.hm >= 100 then
    status = "draw"
  end

  -- Compact readable move label
  local note
  if flag == "ck" then note = "O-O"
  elseif flag == "cq" then note = "O-O-O"
  elseif pt == "p" then
    local ffile = sq_name(from):sub(1, 1)
    note = (captured and (ffile .. "x") or "") .. sq_name(to)
    if pr then note = note .. "=" .. pr:upper() end
  else
    note = pt:upper() .. (captured and "x" or "") .. sq_name(to)
  end
  if status == "w_mate" or status == "b_mate" then note = note .. "#"
  elseif chk then note = note .. "+" end

  local uci = sq_name(from) .. sq_name(to) .. (pr or "")
  return uci, note, status
end

local function find_legal_uci(pos, uci)
  if type(uci) ~= "string" then return nil end
  uci = uci:lower():gsub("%s+", "")
  if #uci ~= 4 and #uci ~= 5 then return nil end
  local from = parse_sq(uci:sub(1, 2))
  local to   = parse_sq(uci:sub(3, 4))
  local pr   = (#uci == 5) and uci:sub(5, 5) or nil
  if not from or not to then return nil end
  if pr and not pr:match("^[qrbn]$") then return nil end
  local mvs = gen_sq_moves(pos, from, false)
  for _, m in ipairs(mvs) do
    if m.to == to then return m, pr end
  end
  return nil
end

local function material_diff(b)
  local w, bl = 0, 0
  for i = 1, 64 do
    local p = b[i]
    if p then
      local v = VALS[p_type(p)] or 0
      if p_color(p) == "w" then w = w + v else bl = bl + v end
    end
  end
  return w - bl
end

-- Persistence (wada.fs debounced + wada.store fallback) ---------------------

local function sanitize(s)
  return tostring(s or ""):gsub("[|\r\n]", " ")
end

local function encode_games()
  local lines = {}
  for _, g in ipairs(games) do
    local hist_s = table.concat(g.hist or {}, ",")
    lines[#lines + 1] = table.concat({
      sanitize(g.id),
      sanitize(g.mode),
      sanitize(g.opp):sub(1, 24),
      sanitize(g.my),
      sanitize(g.status),
      sanitize(g.last),
      sanitize(g.draw_by),
      g.unread and "1" or "0",
      sanitize(g.fen),
      sanitize(hist_s):sub(1, 90),
      sanitize(g.pending_msg or ""),
    }, "|")
  end
  return table.concat(lines, "\n")
end

local function decode_games(raw)
  local out = {}
  if type(raw) ~= "string" or raw == "" then return out end
  for line in raw:gmatch("[^\r\n]+") do
    local f = {}
    for part in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = part end
    if #f >= 9 and parse_fen(f[9]) then
      local hist = {}
      if f[10] and f[10] ~= "" then
        for h in f[10]:gmatch("[^,]+") do hist[#hist + 1] = h end
      end
      out[#out + 1] = {
        id = f[1],
        mode = f[2] == "dm" and "dm" or "local",
        opp = f[3],
        my = (f[4] == "b") and "b" or ((f[4] == "both") and "both" or "w"),
        status = f[5] ~= "" and f[5] or "play",
        last = f[6] or "",
        draw_by = f[7] or "",
        unread = f[8] == "1",
        fen = f[9],
        hist = hist,
        prev_fen = {},
        pending_msg = (f[11] and f[11] ~= "") and f[11] or nil,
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
          save_timer = nil
          flush_save(false)
        end)
      end
      return
    end
    local ok, err = pcall(fs.write, "games.txt", encode_games())
    if ok and err ~= false then
      save_dirty = false
      last_save_ms = now
      return
    end
  end
  -- Fallback: save active game (or first game) in two short wada.store lines (< 120 bytes each)
  if store and store.set then
    local g = (active_idx and games[active_idx]) or games[1]
    if g then
      local meta = table.concat({
        sanitize(g.id), g.mode, sanitize(g.opp):sub(1, 18),
        g.my, g.status, g.last or "", g.draw_by or "",
      }, "|")
      store.set("g0", meta:sub(1, 120))
      store.set("g1", g.fen:sub(1, 120))
    else
      store.set("g0", "")
      store.set("g1", "")
    end
    save_dirty = false
    last_save_ms = now
  end
end

local function mark_dirty()
  save_dirty = true
  flush_save(false)
end

local function load_saved_games()
  if fs and fs.read and caps.sdk_ext then
    local ok, data = pcall(fs.read, "games.txt")
    if ok and type(data) == "string" and data ~= "" then
      games = decode_games(data)
      if #games > 0 then return end
    end
  end
  if store and store.get then
    local meta = tostring(store.get("g0", "") or "")
    local fen  = tostring(store.get("g1", "") or "")
    if meta ~= "" and parse_fen(fen) then
      local f = {}
      for part in (meta .. "|"):gmatch("([^|]*)|") do f[#f + 1] = part end
      if #f >= 5 then
        games = {{
          id = f[1], mode = f[2] == "dm" and "dm" or "local",
          opp = f[3], my = f[4], status = f[5], last = f[6] or "",
          draw_by = f[7] or "", unread = false, fen = fen, hist = {}, prev_fen = {},
        }}
      end
    end
  end
end

-- Game helpers & DM protocol ------------------------------------------------

local function find_game(gid, opp)
  for i, g in ipairs(games) do
    if g.id == gid and (not opp or g.mode == "local" or g.opp == opp) then
      return g, i
    end
  end
  return nil, nil
end

local function cur_game()
  return active_idx and games[active_idx] or nil
end

local function push_hist(g, note)
  g.hist = g.hist or {}
  g.hist[#g.hist + 1] = note
  -- Drop in pairs so index 1 stays aligned to White's move
  while #g.hist > 16 do
    table.remove(g.hist, 1)
    table.remove(g.hist, 1)
  end
end

local function is_my_turn(g, pos)
  if g.status ~= "play" then return false end
  if g.mode == "local" then return true end
  return pos.turn == g.my
end

local function send_wire(g, wire, silent)
  if not g or g.mode ~= "dm" then return true end
  if not (caps.sdk_ext and mesh and mesh.send_dm) then
    if not silent then sys.toast("DM unavailable on this board") end
    return false
  end
  local ok, err, wait_s = mesh.send_dm(g.opp, wire)
  if ok then
    if g.pending_msg == wire then g.pending_msg = nil end
    return true
  end
  if is_denied(err) then
    g.pending_msg = wire
    mark_dirty()
    perm_reason = tostring(err)
    screen = "permhelp"
    app.render()
    return false
  end
  g.pending_msg = wire
  mark_dirty()
  if not silent then
    if err == "rate limited" and wait_s then
      sys.toast("Rate limit: retry in " .. tostring(wait_s) .. "s")
    elseif err == "too fast" then
      sys.toast("Wait 5s, then tap Resend")
    else
      sys.toast("Send err: " .. tostring(err))
    end
  end
  return false
end

local function process_wire(sender, text, from_manual)
  if type(text) ~= "string" then return false end
  text = text:match("^%s*(.-)%s*$")
  if text:sub(1, #PFX) ~= PFX then return false end
  local body = text:sub(#PFX + 1)
  local gid, cmd, arg = body:match("^([%w]+):([A-Z]+):?(.*)$")
  if not gid or not cmd then return false end
  gid = gid:lower()

  if cmd == "NEW" then
    local sc = (arg == "b" or arg == "B") and "b" or "w"
    local existing, idx = find_game(gid, sender)
    if existing then
      sys.toast("Game " .. gid .. " already open")
      return true
    end
    if #games >= MAX_GAMES then table.remove(games) end
    local ng = {
      id = gid,
      mode = "dm",
      opp = sender or "Opponent",
      my = other_col(sc),
      fen = START_FEN,
      last = "",
      hist = {},
      prev_fen = {},
      status = "play",
      draw_by = "",
      unread = true,
    }
    table.insert(games, 1, ng)
    if active_idx then active_idx = active_idx + 1 end
    mark_dirty()
    beep()
    sys.toast("New chess vs " .. ng.opp)
    if screen == "lobby" then app.render() end
    return true
  end

  local filter_opp = nil
  if not from_manual then filter_opp = sender end
  local g, idx = find_game(gid, filter_opp)
  if not g then
    if from_manual and cur_game() then
      g, idx = cur_game(), active_idx
    else
      return false
    end
  end

  if cmd == "MV" then
    if g.status ~= "play" then return true end
    local pos = parse_fen(g.fen)
    if not pos then return false end
    if g.mode == "dm" and pos.turn == g.my then
      sys.toast("Out of sync (" .. gid .. ") - tap Sync")
      return true
    end
    local mv, pr = find_legal_uci(pos, arg)
    if not mv then
      sys.toast("Illegal/desync move " .. arg .. " - Sync")
      return true
    end
    local uci, note, st = apply_move(pos, mv, pr)
    g.fen = to_fen(pos)
    g.last = uci
    g.status = st
    g.draw_by = ""
    push_hist(g, note)
    if idx ~= active_idx or screen ~= "play" then g.unread = true end
    mark_dirty()
    beep()
    sys.toast(g.opp .. ": " .. note)
    if screen == "play" and idx == active_idx then
      sel_sq = nil; sel_moves = {}; promo_mv = nil
      app.render()
    elseif screen == "lobby" then
      app.render()
    end
    return true
  elseif cmd == "RES" then
    local loser = (g.mode == "dm") and other_col(g.my) or "b"
    g.status = loser .. "_res"
    g.draw_by = ""
    mark_dirty()
    beep()
    sys.toast(g.opp .. " resigned!")
    if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    return true
  elseif cmd == "DRW" then
    g.draw_by = (g.mode == "dm") and other_col(g.my) or "b"
    mark_dirty()
    beep()
    sys.toast(g.opp .. " offers a draw")
    if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    return true
  elseif cmd == "DAC" then
    if g.status == "play" then
      g.status = "draw"; g.draw_by = ""
      mark_dirty(); beep()
      sys.toast("Draw agreed!")
      if (screen == "play" and idx == active_idx) or screen == "lobby" then app.render() end
    end
    return true
  elseif cmd == "DNO" then
    g.draw_by = ""
    mark_dirty()
    sys.toast(g.opp .. " declined draw")
    if screen == "play" and idx == active_idx then app.render() end
    return true
  elseif cmd == "REQ" then
    if not from_manual and g.mode == "dm" then
      send_wire(g, PFX .. g.id .. ":FEN:" .. g.fen, true)
    end
    return true
  elseif cmd == "FEN" then
    local pos = parse_fen(arg)
    if not pos then
      sys.toast("Bad FEN from " .. tostring(sender))
      return true
    end
    g.fen = to_fen(pos)
    g.last = ""
    g.draw_by = ""
    -- Re-evaluate status cleanly from FEN
    local chk = in_check(pos.b, pos.turn)
    local any = has_any_legal(pos)
    if not any then
      g.status = chk and (other_col(pos.turn) .. "_mate") or "stale"
    elseif is_insufficient(pos.b) or pos.hm >= 100 then
      g.status = "draw"
    else
      g.status = "play"
    end
    mark_dirty()
    sys.toast("Synced game " .. g.id)
    if (screen == "play" and idx == active_idx) or screen == "lobby" then
      sel_sq = nil; sel_moves = {}; promo_mv = nil
      app.render()
    end
    return true
  end
  return false
end

local function execute_local_move(mv, promo)
  local g = cur_game()
  if not g or g.status ~= "play" then return false end
  local pos = parse_fen(g.fen)
  if not pos then return false end
  if not is_my_turn(g, pos) then
    sys.toast("Wait for " .. g.opp .. "'s move")
    return false
  end
  if g.mode == "local" then
    g.prev_fen = g.prev_fen or {}
    g.prev_fen[#g.prev_fen + 1] = { fen = g.fen, last = g.last, hist_n = #g.hist }
    if #g.prev_fen > 12 then table.remove(g.prev_fen, 1) end
  end
  local uci, note, st = apply_move(pos, mv, promo)
  g.fen = to_fen(pos)
  g.last = uci
  g.status = st
  g.draw_by = ""
  push_hist(g, note)
  sel_sq = nil; sel_moves = {}; promo_mv = nil; key_buf = ""; confirm_resign = false
  mark_dirty()

  if g.mode == "dm" then
    local wire = PFX .. g.id .. ":MV:" .. uci
    if send_wire(g, wire, false) then
      sys.toast("Sent " .. note)
    end
  end
  if screen == "play" then app.render() end
  return true
end

-- Piece Vector/Pixel Renderer (zero per-piece closures; crisp at 20..60px) ---

local floor = math.floor

local function pbox(cv, ox, oy, s, fill, edge, fx, fy, fw, fh)
  local x = ox + floor(fx * s + 0.5)
  local y = oy + floor(fy * s + 0.5)
  local w = floor(fw * s + 0.5); if w < 1 then w = 1 end
  local h = floor(fh * s + 0.5); if h < 1 then h = 1 end
  cv:rect(x - 1, y - 1, w + 2, h + 2, edge, true)
  cv:rect(x, y, w, h, fill, true)
end

local function draw_piece(cv, p, ox, oy, s, ep)
  local is_w = p:byte(1) <= 90
  local fill, edge
  if ep then
    fill = is_w and 0xFFFFFF or 0x000000
    edge = is_w and 0x000000 or 0xFFFFFF
  else
    fill = is_w and PC_W_FILL or PC_B_FILL
    edge = is_w and PC_W_EDGE or PC_B_EDGE
  end

  local pt = p:lower()
  local cx = ox + (s >> 1)

  if pt == "p" then
    pbox(cv, ox, oy, s, fill, edge, 0.22, 0.77, 0.56, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.37, 0.50, 0.26, 0.27)
    local r = floor(s * 0.17 + 0.5); if r < 3 then r = 3 end
    local cy = oy + floor(0.36 * s + 0.5)
    cv:circle(cx, cy, r + 1, edge)
    cv:circle(cx, cy, r, fill)
  elseif pt == "r" then
    pbox(cv, ox, oy, s, fill, edge, 0.16, 0.77, 0.68, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.28, 0.36, 0.44, 0.41)
    pbox(cv, ox, oy, s, fill, edge, 0.21, 0.24, 0.58, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.20, 0.14, 0.14, 0.12)
    pbox(cv, ox, oy, s, fill, edge, 0.43, 0.14, 0.14, 0.12)
    pbox(cv, ox, oy, s, fill, edge, 0.66, 0.14, 0.14, 0.12)
  elseif pt == "n" then
    pbox(cv, ox, oy, s, fill, edge, 0.17, 0.77, 0.66, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.40, 0.36, 0.29, 0.41)
    pbox(cv, ox, oy, s, fill, edge, 0.20, 0.27, 0.48, 0.20)
    pbox(cv, ox, oy, s, fill, edge, 0.18, 0.36, 0.20, 0.12)
    pbox(cv, ox, oy, s, fill, edge, 0.48, 0.14, 0.15, 0.14)
    local ew = floor(0.08 * s + 0.5); if ew < 2 then ew = 2 end
    cv:rect(ox + floor(0.34 * s + 0.5), oy + floor(0.32 * s + 0.5), ew, ew, edge, true)
  elseif pt == "b" then
    pbox(cv, ox, oy, s, fill, edge, 0.18, 0.77, 0.64, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.34, 0.54, 0.32, 0.23)
    local r = floor(s * 0.19 + 0.5); if r < 3 then r = 3 end
    local cy = oy + floor(0.38 * s + 0.5)
    cv:circle(cx, cy, r + 1, edge)
    cv:circle(cx, cy, r, fill)
    local rf = floor(s * 0.08); if rf < 2 then rf = 2 end
    local fy = oy + floor(0.16 * s + 0.5)
    cv:circle(cx, fy, rf + 1, edge)
    cv:circle(cx, fy, rf, fill)
    cv:line(ox + floor(0.42 * s + 0.5), oy + floor(0.30 * s + 0.5),
            ox + floor(0.58 * s + 0.5), oy + floor(0.46 * s + 0.5), edge, 1)
  elseif pt == "q" then
    pbox(cv, ox, oy, s, fill, edge, 0.14, 0.77, 0.72, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.27, 0.44, 0.46, 0.33)
    pbox(cv, ox, oy, s, fill, edge, 0.20, 0.34, 0.60, 0.12)
    local y0 = oy + floor(0.35 * s + 0.5)
    local y1 = oy + floor(0.19 * s + 0.5)
    local yp = oy + floor(0.16 * s + 0.5)
    local rp = floor(s * 0.08); if rp < 2 then rp = 2 end
    local tx1 = ox + floor(0.22 * s + 0.5)
    local tx3 = ox + floor(0.78 * s + 0.5)
    cv:line(tx1, y0, tx1, y1, edge, 3); cv:line(tx1, y0, tx1, y1, fill, 1)
    cv:line(cx,  y0, cx,  y1, edge, 3); cv:line(cx,  y0, cx,  y1, fill, 1)
    cv:line(tx3, y0, tx3, y1, edge, 3); cv:line(tx3, y0, tx3, y1, fill, 1)
    cv:circle(tx1, yp, rp + 1, edge); cv:circle(tx1, yp, rp, fill)
    cv:circle(cx,  yp, rp + 1, edge); cv:circle(cx,  yp, rp, fill)
    cv:circle(tx3, yp, rp + 1, edge); cv:circle(tx3, yp, rp, fill)
  elseif pt == "k" then
    pbox(cv, ox, oy, s, fill, edge, 0.14, 0.77, 0.72, 0.13)
    pbox(cv, ox, oy, s, fill, edge, 0.26, 0.42, 0.48, 0.35)
    pbox(cv, ox, oy, s, fill, edge, 0.21, 0.30, 0.58, 0.14)
    local cw = floor(0.10 * s + 0.5); if cw < 2 then cw = 2 end
    local ch = floor(0.22 * s + 0.5); if ch < 2 then ch = 2 end
    local bw = floor(0.26 * s + 0.5); if bw < 3 then bw = 3 end
    local bx = ox + floor(0.37 * s + 0.5)
    local vy = oy + floor(0.09 * s + 0.5)
    local hy = oy + floor(0.14 * s + 0.5)
    cv:rect(cx - (cw >> 1) - 1, vy - 1, cw + 2, ch + 2, edge, true)
    cv:rect(bx - 1, hy - 1, bw + 2, cw + 2, edge, true)
    cv:rect(cx - (cw >> 1), vy, cw, ch, fill, true)
    cv:rect(bx, hy, bw, cw, fill, true)
  end
end

local function draw_board()
  local g = cur_game()
  if not g or not board_cv or not board_box then return end
  local pos = parse_fen(g.fen)
  if not pos then return end
  local cv = board_cv
  local s = board_box.sq
  local bsz = s * 8
  local gx = board_box.gx or 0

  cv:fill(BG)

  local last_from = (#g.last >= 4) and parse_sq(g.last:sub(1, 2)) or nil
  local last_to   = (#g.last >= 4) and parse_sq(g.last:sub(3, 4)) or nil
  local chk_sq    = in_check(pos.b, pos.turn) and find_king(pos.b, pos.turn) or nil

  local dests = {}
  for _, m in ipairs(sel_moves) do dests[m.to] = m end

  local ep = caps.epaper
  local c_light = ep and 0xFFFFFF or SQ_LIGHT
  local c_dark  = ep and 0x808080 or SQ_DARK
  local dot_col = mix(ACCENT, 0x101820, 0.72)
  local dot_r = s // 6; if dot_r < 3 then dot_r = 3 end

  for dr = 0, 7 do
    local r = flipped and (8 - dr) or (dr + 1)
    local oy = dr * s
    if gx > 0 then
      cv:text(1, oy + (s - 10) // 2, tostring(9 - r), SUB, 12)
    end
    for dc = 0, 7 do
      local c = flipped and (8 - dc) or (dc + 1)
      local i = sq_idx(r, c)
      local ox = gx + dc * s

      local is_l = ((r + c) & 1) == 0
      local col = is_l and c_light or c_dark
      if not ep then
        if i == last_from or i == last_to then col = mix(SQ_LAST, col, 0.55) end
        if i == sel_sq then col = mix(SQ_SEL, col, 0.65) end
        if i == chk_sq then col = mix(SQ_CHK, col, 0.72) end
      end

      cv:rect(ox, oy, s, s, col, true)

      if ep and (i == last_from or i == last_to) then
        cv:rect(ox + 1, oy + 1, s - 2, s - 2, 0x000000, false)
      end

      local p = pos.b[i]
      if p then
        draw_piece(cv, p, ox, oy, s, ep)
      end

      local dm = dests[i]
      if dm then
        if p or dm.flag == "ep" then
          cv:rect(ox + 1, oy + 1, s - 2, s - 2, ACCENT, false)
          cv:rect(ox + 2, oy + 2, s - 4, s - 4, ACCENT, false)
        else
          cv:circle(ox + (s >> 1), oy + (s >> 1), dot_r, dot_col)
        end
      end

      if i == chk_sq then cv:rect(ox, oy, s, s, BAD, false) end
      if i == sel_sq then cv:rect(ox, oy, s, s, ACCENT, false) end
      if r == cur_r and c == cur_c then
        cv:rect(ox + 1, oy + 1, s - 2, s - 2, WARN, false)
      end
    end
  end

  if gx > 0 then
    for dc = 0, 7 do
      local c = flipped and (8 - dc) or (dc + 1)
      cv:text(gx + dc * s + (s - 6) // 2, bsz + 1, FILES[c], SUB, 12)
    end
  end

  cv:rect(gx, 0, bsz, bsz, BORDER, false)
end

-- Screens -------------------------------------------------------------------

local function clear_screen()
  board_cv = nil
  board_box = nil
  status_lbl = nil
  buf_lbl = nil
  side, side_style = {}, {}
  if ui.clear then ui.clear() end
end

local function status_text(g, pos)
  if g.status == "w_mate" then return "White wins (#)", GOOD end
  if g.status == "b_mate" then return "Black wins (#)", GOOD end
  if g.status == "w_res"  then return "White resigned", WARN end
  if g.status == "b_res"  then return "Black resigned", WARN end
  if g.status == "stale"  then return "Stalemate", SUB end
  if g.status == "draw"   then return "Draw", SUB end
  local chk = in_check(pos.b, pos.turn)
  if g.mode == "local" then
    local who = pos.turn == "w" and "White" or "Black"
    return who .. (chk and " CHECK!" or " to move"), chk and BAD or ACCENT
  end
  if pos.turn == g.my then
    return chk and "YOUR CHECK!" or "YOUR TURN", chk and BAD or GOOD
  end
  return "Waiting...", SUB
end

local function open_game(idx)
  local g = games[idx]
  if not g then return end
  active_idx = idx
  g.unread = false
  flipped = (g.mode == "dm" and g.my == "b")
  sel_sq = nil; sel_moves = {}; promo_mv = nil; key_buf = ""; confirm_resign = false
  cur_r = (g.my == "b") and 2 or 7
  cur_c = 5
  screen = "play"
  app.render()
end

local function start_local_game()
  if #games >= MAX_GAMES then table.remove(games) end
  local ng = {
    id = new_gid(),
    mode = "local",
    opp = "Pass & Play",
    my = "both",
    fen = START_FEN,
    last = "",
    hist = {},
    prev_fen = {},
    status = "play",
    draw_by = "",
    unread = false,
  }
  table.insert(games, 1, ng)
  mark_dirty()
  open_game(1)
end

local function start_dm_game(contact_name, my_col)
  if #games >= MAX_GAMES then table.remove(games) end
  local gid = new_gid()
  local ng = {
    id = gid,
    mode = "dm",
    opp = contact_name,
    my = my_col,
    fen = START_FEN,
    last = "",
    hist = {},
    prev_fen = {},
    status = "play",
    draw_by = "",
    unread = false,
  }
  table.insert(games, 1, ng)
  active_idx = 1
  flipped = (my_col == "b")
  sel_sq = nil; sel_moves = {}; promo_mv = nil; key_buf = ""; confirm_resign = false
  cur_r = (my_col == "b") and 2 or 7; cur_c = 5
  screen = "play"
  local wire = PFX .. gid .. ":NEW:" .. my_col
  if send_wire(ng, wire, false) then
    sys.toast("Invited " .. contact_name)
  end
  mark_dirty()
  if screen == "play" then app.render() end
end

local function build_lobby()
  local pad = 4
  local inner = W - pad * 2

  ui.label("Mesh Chess", pad + 2, 4, 16, TEXT, true)
  local bw_dm = 76
  local bw_lo = 64
  local blo = ui.button("+ Local", W - pad - bw_lo - bw_dm - 4, 2, bw_lo, 22, start_local_game)
  style_btn(blo, PANEL, BORDER, TEXT)
  local bdm = ui.button("+ DM Game", W - pad - bw_dm, 2, bw_dm, 22, function()
    if not (caps.sdk_ext and mesh and mesh.send_dm) then
      sys.toast("DM needs extended SDK")
      return
    end
    screen = "new"; app.render()
  end)
  style_btn(bdm, mix(ACCENT, PANEL, 0.30), ACCENT, TEXT)

  local y = 28
  if #games == 0 then
    panel(pad, y, inner, H - y - 32, PANEL, 6)
    local l1 = ui.label("No active games yet.", pad + 10, y + 18, 14, TEXT, true)
    l1:width(inner - 20)
    local l2 = ui.label(
      "Tap + DM Game to challenge a MeshCore contact, or + Local for pass-and-play. Incoming MCH: invites show up here while open.",
      pad + 10, y + 40, 12, SUB)
    l2:width(inner - 20)
  else
    local lh = H - y - 30
    local lst = ui.list(pad, y, inner, lh)
    for i, g in ipairs(games) do
      local gi = i
      local pos = parse_fen(g.fen)
      local tag
      if g.status ~= "play" then
        tag = g.status:find("mate") and "MATE" or (g.status:find("res") and "RES" or "DRAW")
      elseif g.mode == "local" then
        tag = (pos and pos.turn == "w") and "W>" or "B>"
      elseif pos and pos.turn == g.my then
        tag = "YOURS"
      else
        tag = "WAIT"
      end
      local dot = g.unread and "*" or " "
      local side = g.mode == "local" and "L" or g.my:upper()
      local row = string.format("%s[%s] %-11s %-5s %s",
        dot, side, short(g.opp, 11), tag, g.last ~= "" and g.last or g.id)
      lst:add(row, function() open_game(gi) end)
      if tag == "YOURS" then lst:color(i, GOOD)
      elseif g.status ~= "play" then lst:color(i, SUB)
      else lst:color(i, TEXT) end
    end
  end

  local fy = H - 25
  local bp = ui.button("Paste MCH:", pad, fy, 88, 22, function()
    if not ui.input then return end
    ui.input("Paste MCH:... message", "", function(txt)
      if not txt or txt == "" then return end
      if not process_wire("Manual", txt, true) then
        sys.toast("Invalid MCH message")
      end
    end, 180)
  end)
  style_btn(bp, PANEL, BORDER, ACCENT)

  if #games > 0 then
    local bdel = ui.button("Del Oldest", pad + 92, fy, 82, 22, function()
      table.remove(games)
      if active_idx and active_idx > #games then active_idx = nil end
      mark_dirty(); app.render()
    end)
    style_btn(bdel, PANEL, BORDER, SUB)
  end

  local bhelp = ui.button("Perms", W - pad - 54, fy, 54, 22, function()
    perm_reason = ""; screen = "permhelp"; app.render()
  end)
  style_btn(bhelp, PANEL, BORDER, SUB)
end

local function build_new_dm()
  local pad = 4
  local inner = W - pad * 2
  ui.label("Challenge Contact", pad + 2, 5, 14, TEXT, true)
  local bb = ui.button("Back", W - pad - 52, 2, 52, 22, function()
    screen = "lobby"; app.render()
  end)
  style_btn(bb, PANEL, BORDER, TEXT)

  local y = 28
  local cw = math.floor((inner - 4) / 2)
  local bw = ui.button("Play White (1st)", pad, y, cw, 22, function()
    new_color = "w"; app.render()
  end)
  style_btn(bw, new_color == "w" and mix(GOOD, PANEL, 0.28) or PANEL,
    new_color == "w" and GOOD or BORDER, TEXT)
  local bbl = ui.button("Play Black (2nd)", pad + cw + 4, y, cw, 22, function()
    new_color = "b"; app.render()
  end)
  style_btn(bbl, new_color == "b" and mix(GOOD, PANEL, 0.28) or PANEL,
    new_color == "b" and GOOD or BORDER, TEXT)
  y = y + 26

  local contacts = {}
  if mesh and mesh.contacts then
    local total = (mesh.contact_count and mesh.contact_count()) or 100
    if total > 250 then total = 250 end
    local ok, batch = pcall(mesh.contacts, 0, total)
    if ok and type(batch) == "table" then
      for _, c in ipairs(batch) do
        -- Prefer chat companion nodes (type == 1), skip repeaters (2) & sensors (4)
        if c.name and (c.type == 1 or c.type == nil) then
          contacts[#contacts + 1] = c.name
        end
      end
    end
  end
  table.sort(contacts, function(a, b) return a:lower() < b:lower() end)

  local lst = ui.list(pad, y, inner, H - y - 4)
  if #contacts == 0 then
    lst:add("No chat contacts found yet")
  else
    for _, nm in ipairs(contacts) do
      local cap = nm
      lst:add(cap, function() start_dm_game(cap, new_color) end)
    end
  end
end

local function open_move_input()
  local g = cur_game()
  if not g or not ui.input then return end
  ui.input("Move (e2e4) or paste MCH:", key_buf, function(txt)
    if not txt or txt == "" then return end
    txt = txt:match("^%s*(.-)%s*$")
    if txt:sub(1, #PFX) == PFX then
      if not process_wire(g.opp, txt, true) then
        sys.toast("Bad MCH message")
      end
      return
    end
    local pos = parse_fen(g.fen)
    if not pos then return end
    local mv, pr = find_legal_uci(pos, txt)
    if not mv then
      sys.toast("Illegal move: " .. txt)
      return
    end
    -- Allow manually entering opponent's missed DM move when waiting!
    if g.mode == "dm" and pos.turn ~= g.my then
      local uci, note, st = apply_move(pos, mv, pr)
      g.fen = to_fen(pos); g.last = uci; g.status = st; g.draw_by = ""
      push_hist(g, note); mark_dirty()
      sys.toast("Applied " .. g.opp .. ": " .. note)
      app.render()
      return
    end
    if mv.flag == "promo" and not pr then
      promo_mv = mv; app.render(); return
    end
    execute_local_move(mv, pr)
  end, 180)
end

local function build_play()
  local g = cur_game()
  if not g then screen = "lobby"; build_lobby(); return end
  local pos = parse_fen(g.fen)
  if not pos then screen = "lobby"; build_lobby(); return end

  local landscape = W >= 280
  local gx, gy_bot = 10, 12
  local sq, cx0, cy0
  if landscape then
    sq = math.floor(math.min(H - 4 - gy_bot, W - 118 - gx) / 8)
    sq = math.max(18, math.min(sq, 56))
    cx0 = 2
    cy0 = math.max(2, (H - (sq * 8 + gy_bot)) // 2)
  else
    sq = math.floor(math.min(W - 6 - gx, H - 84 - gy_bot) / 8)
    sq = math.max(18, math.min(sq, 48))
    cx0 = math.max(2, (W - (sq * 8 + gx)) // 2)
    cy0 = 2
  end
  local bsz = sq * 8

  board_cv = ui.canvas(bsz + gx, bsz + gy_bot)
  board_cv:pos(cx0, cy0)
  board_box = { x = cx0 + gx, y = cy0, size = bsz, sq = sq, gx = gx }
  draw_board()

  local sx, sy, sw, sh
  if landscape then
    sx = cx0 + gx + bsz + 5
    sy = 3
    sw = W - sx - 3
    sh = H - 6
  else
    sx = 4
    sy = cy0 + bsz + gy_bot + 2
    sw = W - 8
    sh = H - sy - 2
  end

  local st_txt, st_col = status_text(g, pos)
  local md = material_diff(pos.b)
  local md_s = md == 0 and "" or (md > 0 and (" W+" .. md) or (" B+" .. (-md)))

  if landscape then
    -- Top header panel
    panel(sx, sy, sw, 40, PANEL, 4)
    local side_tag = g.mode == "local" and "LOC" or g.my:upper()
    local hl = ui.label(short(g.opp, 10) .. " [" .. side_tag .. "]", sx + 4, sy + 2, 12, TEXT, true)
    hl:width(sw - 8)
    status_lbl = ui.label(st_txt, sx + 4, sy + 16, 12, st_col, true)
    status_lbl:width(sw - 8)
    local ml = ui.label("#" .. g.id .. md_s, sx + 4, sy + 28, 12, SUB)
    ml:width(sw - 8)

    local y = sy + 44

    -- Inline promotion picker when pawn reaches last rank
    if promo_mv then
      panel(sx, y, sw, 56, mix(ACCENT, PANEL, 0.2), 4)
      ui.label("Promote to:", sx + 5, y + 4, 12, TEXT, true)
      local pw = math.floor((sw - 12) / 4)
      local opts = { "q", "r", "b", "n" }
      for i, pr in ipairs(opts) do
        local ch = pr
        local bp = side_button(ch:upper(), sx + 3 + (i - 1) * (pw + 2), y + 22, pw, 28, function()
          execute_local_move(promo_mv, ch)
        end)
        style_btn(bp, ACCENT, ACCENT, BG)
      end
      y = y + 60
    elseif g.draw_by ~= "" and g.mode == "dm" and g.draw_by ~= g.my and g.status == "play" then
      -- Incoming draw offer banner
      panel(sx, y, sw, 48, mix(WARN, PANEL, 0.22), 4)
      ui.label("Draw offered!", sx + 5, y + 3, 12, WARN, true)
      local hw = math.floor((sw - 10) / 2)
      local ba = side_button("Accept", sx + 3, y + 20, hw, 24, function()
        g.status = "draw"; g.draw_by = ""; mark_dirty()
        send_wire(g, PFX .. g.id .. ":DAC", false)
        app.render()
      end)
      style_btn(ba, GOOD, GOOD, BG)
      local bd = side_button("No", sx + 5 + hw, y + 20, hw, 24, function()
        g.draw_by = ""; mark_dirty()
        send_wire(g, PFX .. g.id .. ":DNO", false)
        app.render()
      end)
      style_btn(bd, PANEL, BAD, TEXT)
      y = y + 52
    else
      -- Recent moves log box
      local log_h = math.max(38, sh - 126)
      panel(sx, y, sw, log_h, PANEL, 4)
      local hist = g.hist or {}
      if #hist == 0 then
        ui.label("Tap or type", sx + 5, y + 5, 12, SUB)
        ui.label("e.g. e2e4", sx + 5, y + 19, 12, ACCENT)
      else
        local max_rows = math.max(2, math.floor((log_h - 6) / 13))
        local pairs_t = {}
        local base_full = math.max(1, (pos.fm or 1) - (#hist // 2))
        for i = 1, #hist, 2 do
          local num_m = base_full + ((i - 1) // 2)
          local s1 = hist[i] or ""
          local s2 = hist[i + 1] or ""
          pairs_t[#pairs_t + 1] = string.format("%d.%s %s", num_m, s1, s2)
        end
        local start_i = math.max(1, #pairs_t - max_rows + 1)
        for ri = start_i, #pairs_t do
          local ly = y + 3 + (ri - start_i) * 13
          local ll = ui.label(pairs_t[ri], sx + 4, ly, 12, ri == #pairs_t and TEXT or SUB)
          ll:width(sw - 6)
        end
      end
      y = y + log_h + 3
    end

    -- Typed UCI keyboard buffer / pending resend indicator
    local btxt = key_buf ~= "" and ("Key: " .. key_buf .. "_")
      or (g.pending_msg and "Pending send!" or ("Cur: " .. FILES[cur_c] .. (9 - cur_r)))
    buf_lbl = ui.label(btxt, sx + 2, y, 12, key_buf ~= "" and ACCENT or (g.pending_msg and WARN or SUB))
    buf_lbl:width(sw - 4)
    y = y + 15

    -- 3x2 compact action buttons
    local bw = math.floor((sw - 2) / 2)
    local bh = 21
    local function add_pair(y0, l1, c1, f1, l2, c2, f2)
      local b1 = side_button(l1, sx, y0, bw, bh, f1)
      style_btn(b1, PANEL, c1 or BORDER, TEXT)
      local b2 = side_button(l2, sx + bw + 2, y0, bw, bh, f2)
      style_btn(b2, PANEL, c2 or BORDER, TEXT)
    end

    add_pair(y,
      "Lobby", BORDER, function() screen = "lobby"; app.render() end,
      "Type",  ACCENT, open_move_input)
    y = y + bh + 2

    if g.pending_msg then
      add_pair(y,
        "Resend", WARN, function()
          if send_wire(g, g.pending_msg, false) then
            sys.toast("Resent!"); mark_dirty(); app.render()
          end
        end,
        "Flip", BORDER, function() flipped = not flipped; draw_board() end)
    elseif g.mode == "dm" then
      add_pair(y,
        "Sync", BORDER, function()
          if send_wire(g, PFX .. g.id .. ":REQ", false) then
            sys.toast("Sync requested")
          elseif screen == "play" then
            app.render()
          end
        end,
        "Flip", BORDER, function() flipped = not flipped; draw_board() end)
    else
      add_pair(y,
        "Undo", BORDER, function()
          if g.prev_fen and #g.prev_fen > 0 then
            local prev = table.remove(g.prev_fen)
            g.fen = prev.fen; g.last = prev.last; g.status = "play"
            while #g.hist > prev.hist_n do table.remove(g.hist) end
            sel_sq = nil; sel_moves = {}; promo_mv = nil
            mark_dirty(); app.render()
          else
            sys.toast("Nothing to undo")
          end
        end,
        "Flip", BORDER, function() flipped = not flipped; draw_board() end)
    end
    y = y + bh + 2

    if g.status ~= "play" then
      local bdel = side_button("Delete Game", sx, y, sw, bh, function()
        table.remove(games, active_idx)
        active_idx = nil; mark_dirty(); screen = "lobby"; app.render()
      end)
      style_btn(bdel, PANEL, BAD, BAD)
    elseif g.mode == "dm" then
      add_pair(y,
        "Draw", g.draw_by == g.my and WARN or BORDER, function()
          g.draw_by = g.my; mark_dirty()
          if send_wire(g, PFX .. g.id .. ":DRW", false) then
            sys.toast("Draw offered")
          end
          app.render()
        end,
        confirm_resign and "Sure?" or "Resign", confirm_resign and BAD or BORDER, function()
          if not confirm_resign then
            confirm_resign = true; app.render(); return
          end
          g.status = g.my .. "_res"; confirm_resign = false; mark_dirty()
          send_wire(g, PFX .. g.id .. ":RES", false)
          app.render()
        end)
    else
      add_pair(y,
        "Reset", BORDER, function()
          g.fen = START_FEN; g.last = ""; g.hist = {}; g.prev_fen = {}; g.status = "play"
          sel_sq = nil; sel_moves = {}; promo_mv = nil; mark_dirty(); app.render()
        end,
        "Del", BAD, function()
          table.remove(games, active_idx); active_idx = nil
          mark_dirty(); screen = "lobby"; app.render()
        end)
    end
  else
    -- Portrait layout (below board)
    status_lbl = ui.label(short(g.opp, 10) .. ": " .. st_txt .. md_s, sx, sy, 12, st_col, true)
    status_lbl:width(sw)
    local by2 = sy + 18
    if promo_mv then
      local pw = math.floor((sw - 6) / 4)
      for i, pr in ipairs({ "q", "r", "b", "n" }) do
        local ch = pr
        local bp = side_button(ch:upper(), sx + (i - 1) * (pw + 2), by2, pw, 26, function()
          execute_local_move(promo_mv, ch)
        end)
        style_btn(bp, ACCENT, ACCENT, BG)
      end
    else
      local bw = math.floor((sw - 6) / 4)
      local b1 = side_button("Lobby", sx, by2, bw, 24, function() screen = "lobby"; app.render() end)
      local b2 = side_button("Type", sx + bw + 2, by2, bw, 24, open_move_input)
      local b3 = side_button("Flip", sx + (bw + 2) * 2, by2, bw, 24, function() flipped = not flipped; draw_board() end)
      local b4 = side_button(g.mode == "dm" and "Sync" or "Undo", sx + (bw + 2) * 3, by2, bw, 24, function()
        if g.mode == "dm" then
          send_wire(g, PFX .. g.id .. ":REQ", false)
        elseif g.prev_fen and #g.prev_fen > 0 then
          local prev = table.remove(g.prev_fen)
          g.fen = prev.fen; g.last = prev.last; g.status = "play"
          while #g.hist > prev.hist_n do table.remove(g.hist) end
          mark_dirty(); app.render()
        end
      end)
      style_btn(b1, PANEL, BORDER, TEXT)
      style_btn(b2, PANEL, ACCENT, TEXT)
      style_btn(b3, PANEL, BORDER, TEXT)
      style_btn(b4, PANEL, BORDER, TEXT)
    end
  end
end

local function build_permhelp()
  local pad = 6
  local inner = W - pad * 2
  local y = 4
  ui.label("DM Permissions", pad, y, 16, TEXT, true)
  y = y + 21
  if perm_reason ~= "" then
    local ld = ui.label("Last error: " .. perm_reason, pad, y, 12, BAD)
    ld:width(inner)
    y = y + 16
  end
  local note_s = "Enable both switches for live DM play:"
  local note = ui.label(note_s, pad, y, 12, SUB)
  note:width(inner)
  local nlines = (ui.text_lines and ui.text_lines(note_s, inner, 12)) or 2
  y = y + math.max(18, nlines * ((ui.text_h and ui.text_h(12)) or 14) + 2)
  local lst = ui.list(pad, y, inner, H - y - 34)
  lst:add("1. Close Mesh Chess")
  lst:add("2. Settings > App permissions")
  lst:add("3. Open Mesh Chess")
  lst:add("4. ON: Send private messages")
  lst:add("5. ON: Read private messages")
  lst:add("6. Reopen app & tap Resend")
  local bg = ui.button("Got it", pad, H - 28, inner, 24, function()
    screen = active_idx and "play" or "lobby"
    app.render()
  end)
  style_btn(bg, ACCENT, ACCENT, BG)
end

-- Selection / click logic ---------------------------------------------------

local function interact_square(r, c)
  local g = cur_game()
  if not g or g.status ~= "play" or promo_mv then return end
  local pos = parse_fen(g.fen)
  if not pos then return end
  cur_r, cur_c = r, c
  confirm_resign = false

  if not is_my_turn(g, pos) then
    draw_board()
    if buf_lbl then buf_lbl:set("Cur: " .. FILES[c] .. (9 - r)) end
    return
  end

  local i = sq_idx(r, c)
  -- If tapping a legal destination for the currently selected piece, move it!
  if sel_sq then
    for _, m in ipairs(sel_moves) do
      if m.to == i then
        if m.flag == "promo" then
          promo_mv = m
          app.render()
        else
          execute_local_move(m, nil)
        end
        return
      end
    end
  end

  local p = pos.b[i]
  if i == sel_sq then
    sel_sq = nil; sel_moves = {}
  elseif p and p_color(p) == pos.turn then
    sel_sq = i
    sel_moves = gen_sq_moves(pos, i, false)
  else
    sel_sq = nil; sel_moves = {}
  end
  draw_board()
  if buf_lbl and key_buf == "" then
    buf_lbl:set("Cur: " .. FILES[c] .. (9 - r))
  end
end

-- Master render -------------------------------------------------------------

function app.render()
  clear_screen()
  if ui.scroll then ui.scroll(false) end
  if screen == "lobby" then build_lobby()
  elseif screen == "new" then build_new_dm()
  elseif screen == "play" then build_play()
  elseif screen == "permhelp" then build_permhelp()
  end
  -- No touch: menus are all buttons and lists, which the firmware's cursor walks by itself
  -- as long as the app does not take the keys; only the board needs them.
  if caps.touch == false then app.on_input = screen == "play" and app.input or nil end
  if screen ~= side_screen then side_at = nil
  elseif promo_mv and caps.touch == false then side_at = 1 end   -- straight to the pieces
  if side_at and not side[side_at] then side_at = #side > 0 and #side or nil end
  side_screen = screen
  side_draw(side_at, true)
end

-- Lifecycle & Events --------------------------------------------------------

function app.on_open(w, h)
  W, H = w or 320, h or 204
  caps = (sys.caps and sys.caps()) or {}
  load_saved_games()
  app.render()
end

function app.on_message(m)
  if not m or m.kind ~= "dm" then return end
  process_wire(m.sender, tostring(m.text or ""), false)
end

-- One step of the cursor, on the board or between the buttons.
local function move_cursor(dir)
  if side_at then side_move(dir); return end
  if promo_mv then return end
  local dr = dir == "up" and -1 or (dir == "down" and 1 or 0)
  local dc = dir == "left" and -1 or (dir == "right" and 1 or 0)
  if flipped then dr, dc = -dr, -dc end
  local r = math.max(1, math.min(8, cur_r + dr))
  local c = math.max(1, math.min(8, cur_c + dc))
  if r == cur_r and c == cur_c then
    if caps.touch == false and board_box and dir == (W >= 280 and "right" or "down") then
      local dr_px = flipped and (8 - cur_r) or (cur_r - 1)
      side_enter(board_box.y + dr_px * board_box.sq + board_box.sq // 2)
    end
    return
  end
  cur_r, cur_c = r, c
  draw_board()
  if buf_lbl and key_buf == "" then
    buf_lbl:set("Cur: " .. FILES[cur_c] .. (9 - cur_r))
  end
end

function app.input(ev)
  if not ev then return end
  if ev.type == "down" then
    swiped = false
    return
  end
  if ev.type == "swipe" then
    swiped = true
    if screen == "play" then move_cursor(ev.dir) end
    return
  end
  if ev.type == "up" then
    if swiped then swiped = false; return end
    if caps.touch == false then return end        -- the select key: its "enter" follows
    if screen == "play" and is_select(ev) then interact_square(cur_r, cur_c); return end
    if screen == "play" and board_box then
      local x, y = ev.x or 0, ev.y or 0
      local bx, by, bsz, s = board_box.x, board_box.y, board_box.size, board_box.sq
      if x >= bx and x < bx + bsz and y >= by and y < by + bsz then
        local dc = (x - bx) // s
        local dr = (y - by) // s
        local r = flipped and (8 - dr) or (dr + 1)
        local c = flipped and (8 - dc) or (dc + 1)
        interact_square(r, c)
      end
    end
    return
  end
  if ev.type == "key" and screen == "play" then
    local k = ev.key
    if not k then return end
    local kl = tostring(k):lower()

    if promo_mv and kl ~= "enter" and kl ~= "left" and kl ~= "right" and kl ~= "up" and kl ~= "down" then
      if kl == "q" or kl == "r" or kl == "b" or kl == "n" then
        execute_local_move(promo_mv, kl)
      elseif kl == "esc" then
        promo_mv = nil; app.render()
      end
      return
    end

    if kl == "up" or kl == "down" or kl == "left" or kl == "right" then
      move_cursor(kl)
    elseif kl == "enter" then
      if side_at and side[side_at] then
        side[side_at].fn()
      elseif #key_buf >= 4 then
        local g = cur_game()
        local pos = g and parse_fen(g.fen)
        local mv, pr = pos and find_legal_uci(pos, key_buf)
        if mv then
          if mv.flag == "promo" and not pr then
            promo_mv = mv; key_buf = ""; app.render()
          else
            execute_local_move(mv, pr)
          end
        else
          sys.toast("Illegal: " .. key_buf)
          key_buf = ""
          if buf_lbl then buf_lbl:set("Cur: " .. FILES[cur_c] .. (9 - cur_r)); buf_lbl:color(SUB) end
        end
      else
        interact_square(cur_r, cur_c)
      end
    elseif kl == "backspace" then
      if #key_buf > 0 then
        key_buf = key_buf:sub(1, -2)
        if buf_lbl then
          buf_lbl:set(key_buf ~= "" and ("Key: " .. key_buf .. "_") or ("Cur: " .. FILES[cur_c] .. (9 - cur_r)))
          buf_lbl:color(key_buf ~= "" and ACCENT or SUB)
        end
      end
    elseif kl == "esc" then
      if #key_buf > 0 then
        key_buf = ""
        if buf_lbl then buf_lbl:set("Cur: " .. FILES[cur_c] .. (9 - cur_r)); buf_lbl:color(SUB) end
      elseif sel_sq then
        sel_sq = nil; sel_moves = {}; draw_board()
      else
        screen = "lobby"; app.render()
      end
    elseif #kl == 1 then
      -- Smart direct UCI entry on physical QWERTY keyboard (e.g. e2e4 or e7e8q)
      local len = #key_buf
      local accept = false
      if (len == 0 or len == 2) and kl:match("^[a-h]$") then accept = true
      elseif (len == 1 or len == 3) and kl:match("^[1-8]$") then accept = true
      elseif len == 4 and kl:match("^[qrbn]$") then accept = true end
      if accept then
        key_buf = key_buf .. kl
        if buf_lbl then buf_lbl:set("Key: " .. key_buf .. "_"); buf_lbl:color(ACCENT) end
      end
    end
  elseif ev.type == "key" and ev.key == "esc" and screen ~= "lobby" then
    screen = "lobby"; app.render()
  end
end

app.on_input = app.input

function app.on_close()
  if save_dirty then flush_save(true) end
end

return app
