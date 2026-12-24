-- Calc — scientific calculator (T-Deck, 5x10 keypad)
-- VERSION: 6.6
--   * The D-pad walks the keys on boards without touch, Enter presses one
--     (typing keeps working; Enter with no key picked is "=")
-- VERSION: 6.5
--   * Tappable Deg/Rad badge + Dec rounding selector (NA/0/1/2/3)
--   * No visible caret in expression strip; tap strip to place caret
--   * Popup expression editor removed entirely
--   * x^y styled like other scientific keys (not operator colour)
--   * Numeric keypad (0-9 and .) dark blue fill
--   * Mode toggle disabled (fixed at Scientific)

local ui, sys = wada.ui, wada.sys
local C = ui.colors

local app = {}
local cv, W, H

-- ---------------------------------------------------------------- state
local input_text   = ""
local caret        = 1
local last_result  = ""
local error_msg    = ""
local hyp_mode     = false
local angle_deg    = true       -- true = Deg, false = Rad (Deg by default)
local sound_on     = false
local memory       = 0

local decimal_round = nil       -- nil = NA, else 0..3
local popup_dec     = false

local history      = {}
local history_pos  = 0

local MODES = { "Scientific" }  -- single mode for now
local mode_idx = 1
local function current_mode() return MODES[mode_idx] end

-- ---------------------------------------------------------------- math safe
local sinh = math.sinh or function(x) return (math.exp(x) - math.exp(-x)) / 2 end
local cosh = math.cosh or function(x) return (math.exp(x) + math.exp(-x)) / 2 end
local tanh = math.tanh or function(x) return sinh(x) / cosh(x) end
local asinh = math.asinh or function(x) return math.log(x + math.sqrt(x*x + 1)) end
local acosh = math.acosh or function(x) return math.log(x + math.sqrt(x*x - 1)) end
local atanh = math.atanh or function(x) return 0.5 * math.log((1+x)/(1-x)) end

-- ---------------------------------------------------------------- precision
local PRECISE       = false
local EXACT_INT_MAX = 16777216
local SIG_DIGITS    = 7

local function literal_exceeds_precision(s)
  s = s:match("^%s*(.-)%s*$"); if s == "" then return false end
  local _, body = s:match("^(%-?)(.*)$")
  local int, frac = body:match("^(%d*)%.?(%d*)$")
  if int == nil then return false end
  int  = int  == "" and "0" or int; frac = frac or ""
  local iv = tonumber(int)
  if iv and math.abs(iv) > EXACT_INT_MAX then return true end
  local f = frac:gsub("0+$", ""); if f == "" then return false end
  local int_sig = int:gsub("^0+", "")
  if #int_sig + #f > SIG_DIGITS then return true end
  local d = tonumber(f); local den = 10 ^ #f
  local a, b = d, den
  while b ~= 0 do a, b = b, a % b end
  local red = den / a
  local p = 2 ^ math.floor(math.log(red) / math.log(2))
  if p ~= red and p * 2 ~= red then return true end
  return false
end

local function is_approx(v)
  if v == nil or v ~= v then return false end
  if math.floor(v) == v then return math.abs(v) > EXACT_INT_MAX end
  if PRECISE then return tonumber(string.format("%.17g", v)) ~= v end
  return tonumber(string.format("%.9g", v)) ~= v
end

-- ---------------------------------------------------------------- eval
local FUNCS = {
  sin=true,cos=true,tan=true,asin=true,acos=true,atan=true,
  sinh=true,cosh=true,tanh=true,
  asinh=true,acosh=true,atanh=true,
  log=true,ln=true,exp=true,sqrt=true,cbrt=true,
  abs=true,pow10=true,fact=true,round=true,floor=true,ceil=true,
  ncr=true,npr=true,
}
local CONSTS = { pi = math.pi, e = math.exp(1) }

local function to_rad(a) if angle_deg == false then return a end; return math.rad(a) end
local function from_rad(a) if angle_deg == false then return a end; return math.deg(a) end

local function factorial(n)
  if n < 0 or n ~= math.floor(n) or n > 170 then return nil end
  local r = 1; for i = 2, n do r = r * i end; return r
end

local function ncr(n, r)
  if r < 0 or r > n then return nil end
  local num, den = 1, 1
  for i = 1, r do num = num * (n - i + 1); den = den * i end
  return num / den
end

local function tokenise(s)
  local tokens, i, n = {}, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c:match("%d") or c == "." then
      local num = c; i = i + 1
      while i <= n do
        local d = s:sub(i, i)
        if d:match("%d") or d == "." then num = num .. d; i = i + 1
        elseif (d == "e" or d == "E") then
          local nxt = s:sub(i+1, i+1)
          local nxt2 = s:sub(i+2, i+2)
          if nxt:match("%d") or ((nxt == "+" or nxt == "-") and nxt2:match("%d")) then
            num = num .. d; i = i + 1
          else break end
        else break end
      end
      local v = tonumber(num); if not v then return nil end
      tokens[#tokens + 1] = v
    elseif c:match("[a-zA-Z]") then
      local word = c; i = i + 1
      while i <= n do
        local d = s:sub(i, i)
        if d:match("[a-zA-Z0-9]") then word = word .. d; i = i + 1 else break end
      end
      if not (FUNCS[word] or CONSTS[word]) then return nil end
      tokens[#tokens + 1] = word
    elseif c == "+" or c == "-" or c == "*" or c == "/"
        or c == "(" or c == ")" or c == "%" or c == "^" or c == "!"
        or c == "," then
      tokens[#tokens + 1] = c; i = i + 1
    elseif c == " " or c == "\t" then i = i + 1
    else return nil end
  end
  return tokens
end

local function eval_tokens(tokens)
  local pos = 1
  local parse_expr, parse_term, parse_factor, parse_pow, parse_postfix
  local function advance() pos = pos + 1 end

  parse_postfix = function()
    local v = parse_factor()
    while tokens[pos] == "!" do
      advance()
      local f = factorial(v); if f == nil then error("fact") end
      v = f
    end
    return v
  end

  parse_pow = function()
    local base = parse_postfix()
    if tokens[pos] == "^" then advance(); return base ^ parse_pow() end
    return base
  end

  parse_factor = function()
    local t = tokens[pos]
    if type(t) == "number" then advance(); return t end
    if type(t) == "string" and CONSTS[t] then advance(); return CONSTS[t] end
    if type(t) == "string" and FUNCS[t] then
      local fn = t; advance(); local v
      if tokens[pos] == "(" then
        advance()
        if fn == "ncr" or fn == "npr" then
          local a = parse_expr()
          if tokens[pos] == "," then advance() end
          local b = parse_expr()
          if tokens[pos] == ")" then advance() end
          if fn == "ncr" then return ncr(a, b) or error("ncr") end
          local f = factorial(a); local g = factorial(a - b)
          if not f or not g then error("npr") end
          return f / g
        end
        v = parse_expr()
        if tokens[pos] == ")" then advance() end
      else v = parse_factor() end
      if fn=="sin"  then return math.sin(to_rad(v)) end
      if fn=="cos"  then return math.cos(to_rad(v)) end
      if fn=="tan"  then return math.tan(to_rad(v)) end
      if fn=="asin" then return from_rad(math.asin(v)) end
      if fn=="acos" then return from_rad(math.acos(v)) end
      if fn=="atan" then return from_rad(math.atan(v)) end
      if fn=="sinh" then return sinh(v) end
      if fn=="cosh" then return cosh(v) end
      if fn=="tanh" then return tanh(v) end
      if fn=="asinh" then return asinh(v) end
      if fn=="acosh" then return acosh(v) end
      if fn=="atanh" then return atanh(v) end
      if fn=="log"  then if v<=0 then error("log") end; return math.log(v)/math.log(10) end
      if fn=="ln"   then if v<=0 then error("ln") end; return math.log(v) end
      if fn=="exp"  then return math.exp(v) end
      if fn=="sqrt" then if v<0 then error("sqrt") end; return math.sqrt(v) end
      if fn=="cbrt" then return math.exp(math.log(math.abs(v))/3)*(v<0 and -1 or 1) end
      if fn=="abs"  then return math.abs(v) end
      if fn=="pow10" then return 10^v end
      if fn=="round" then return math.floor(v+0.5) end
      if fn=="floor" then return math.floor(v) end
      if fn=="ceil" then return math.ceil(v) end
      if fn=="fact" then local f=factorial(v); if not f then error("fact") end; return f end
      error("func")
    end
    if t == "(" then
      advance(); local v = parse_expr()
      if tokens[pos] == ")" then advance() end
      return v
    end
    if t == "-" then advance(); return -parse_postfix() end
    if t == "+" then advance(); return parse_postfix() end
    error("parse")
  end

  parse_term = function()
    local v = parse_pow()
    while tokens[pos]=="*" or tokens[pos]=="/" or tokens[pos]=="%" do
      local op = tokens[pos]; advance(); local r = parse_pow()
      if op=="*" then v = v*r
      elseif op=="/" then if r==0 then error("div0") end; v = v/r
      else v = v % r end
    end
    return v
  end

  parse_expr = function()
    local v = parse_term()
    while tokens[pos]=="+" or tokens[pos]=="-" do
      local op = tokens[pos]; advance(); local r = parse_term()
      if op=="+" then v = v+r else v = v-r end
    end
    return v
  end

  local ok, result = pcall(parse_expr)
  if not ok then return nil end
  if pos <= #tokens then return nil end
  return result
end

local function evaluate(s)
  if not s or s == "" then return nil end
  local tokens = tokenise(s)
  if not tokens or #tokens == 0 then return nil end
  return eval_tokens(tokens)
end

-- Apply decimal_round: nil = no rounding (NA), else round to N decimals.
local function apply_rounding(v)
  if v == nil or decimal_round == nil then return v end
  local m = 10 ^ decimal_round
  return math.floor(v * m + 0.5) / m
end

local function fmt(v)
  if v == nil or v ~= v then return "Err" end
  if v == math.huge or v == -math.huge then return "Err" end
  if math.abs(v) < 1e-12 then v = 0 end
  v = apply_rounding(v)
  if math.floor(v) == v and math.abs(v) <= 1e15 then return string.format("%.0f", v) end
  if decimal_round ~= nil then
    return string.format("%." .. decimal_round .. "f", v)
  end
  local s = string.format(PRECISE and "%.15g" or "%.7g", v)
  if #s > 18 then s = string.format(PRECISE and "%.10e" or "%.6e", v) end
  return s
end

-- ---------------------------------------------------------------- sound
local function soft_beep()
  if not sound_on then return end
  pcall(function() if sys.beep then sys.beep() end end)
end

-- ---------------------------------------------------------------- editing
local input_imprecise = false
local function refresh_precision_flag()
  input_imprecise = literal_exceeds_precision(input_text)
end

local function insert_at_caret(s)
  input_text = input_text:sub(1,caret-1) .. s .. input_text:sub(caret)
  caret = caret + #s
  refresh_precision_flag()
end

local function delete_at_caret()
  if caret <= 1 then return end
  input_text = input_text:sub(1,caret-2) .. input_text:sub(caret)
  caret = caret - 1
  refresh_precision_flag()
end

local function clear_input()
  input_text=""; caret=1; last_result=""; error_msg=""; input_imprecise=false
end

local function clear_entry()
  input_text=""; caret=1; error_msg=""; input_imprecise=false
  last_result=""
end

local function toggle_sign()
  local j = caret - 1
  while j >= 1 and input_text:sub(j,j):match("[%d%.]") do j = j - 1 end
  if j == caret - 1 then insert_at_caret("-"); return end
  if input_text:sub(j,j)=="-" and (j==1 or not input_text:sub(j-1,j-1):match("[%d%.]")) then
    input_text = input_text:sub(1,j-1) .. input_text:sub(j+1)
    caret = caret - 1; refresh_precision_flag(); return
  end
  input_text = input_text:sub(1,j) .. "-" .. input_text:sub(j+1)
  caret = caret + 1; refresh_precision_flag()
end

-- ---------------------------------------------------------------- history
local function record_history(s, result)
  if s=="" or result==nil or result=="Err" then return end
  history[#history+1] = { expr=s, result=result }
  if #history > 20 then table.remove(history,1) end
  history_pos = 0
end

local function clear_history() history={}; history_pos=0 end

local function evaluate_current()
  error_msg = ""
  local v = evaluate(input_text)
  if v == nil then error_msg="Error"; last_result=""; return end
  last_result = fmt(v)
  local approx = literal_exceeds_precision(input_text) or is_approx(v)
  if not approx and not PRECISE and v == EXACT_INT_MAX then approx = true end
  if approx then last_result = "~" .. last_result end
  record_history(input_text, last_result)
end

-- ---------------------------------------------------------------- layout
local TOP         = 4
local MODE_ROW_H  = 22
local FORMULA_H   = 26
local RESULT_H    = 24
local GAP_MAIN    = 2
local PAD         = 2
local COLS        = 10
local ROWS        = 5

local mode_row_y = 0
local formula_y  = 0
local result_y   = 0
local panel_top  = 0
local panel_bot  = 0
local BW, BH = 0, 0
local RESULT_X, RESULT_W = 0, 0

local mode_btn  = { x=0, y=0, w=0, h=0 }
local sound_btn = { x=0, y=0, w=0, h=0 }
local angle_lbl = { x=0, y=0, w=0, h=0 }
local dec_lbl   = { x=0, y=0, w=0, h=0 }
local prev_btn  = { x=0, y=0, w=0, h=0 }
local next_btn  = { x=0, y=0, w=0, h=0 }

-- ---------------------------------------------------------------- theme
local THEME = {
  bg         = C.bg,
  strip_bg   = C.panel,
  strip_blue = C.accent,
  strip_dark = C.text,
  fn_fill    = C.panel,
  fn_text    = C.text,
  num_fill   = C.accent,
  num_text   = C.bg,
  op_fill    = C.good,
  op_text    = C.bg,
  eq_fill    = C.good,
  eq_text    = C.bg,
  clr_fill   = C.bad,
  clr_text   = C.bg,
  mem_fill   = C.accent,
  mem_text   = C.bg,
  hyp_text   = C.bad,
  popup      = C.panel,
  warn       = C.bad,
}

-- ---------------------------------------------------------------- keypad
local KEYPAD = {
  { { "hyp",   "@hyp",   "hyp"  },
    { "sin",   "@trig",  "trig", "sin"  },
    { "cos",   "@trig",  "trig", "cos"  },
    { "tan",   "@trig",  "trig", "tan"  },
    { "sin-1", "@trig",  "trig", "asin" },
    { "7", "7", "num" },
    { "8", "8", "num" },
    { "9", "9", "num" },
    { "*", "*", "op"  },
    { "Del", "@back", "clear" } },
  { { "cos-1", "@trig",  "trig", "acos" },
    { "tan-1", "@trig",  "trig", "atan" },
    { "pi",  "pi",      "fn" },
    { "e",   "e",       "fn" },
    { "e^x", "exp(",    "fn" },
    { "4", "4", "num" },
    { "5", "5", "num" },
    { "6", "6", "num" },
    { "/", "/", "op"  },
    { "CE", "@ce", "clear" } },
  { { "1/x",  "1/",     "fn" },
    { "sqrt", "sqrt(",  "fn" },
    { "yroot","^(1/",   "fn" },
    { "x^2",  "^2",     "fn" },
    { "x^y",  "^",      "fn" },
    { "1", "1", "num" },
    { "2", "2", "num" },
    { "3", "3", "num" },
    { "-", "-", "op"  },
    { "M+", "@mem+", "mem" } },
  { { "ln",  "ln(",    "fn" },
    { "log", "log(",   "fn" },
    { "n!",  "!",      "fn" },
    { "abs", "abs(",   "fn" },
    { ",",   ",",      "fn" },
    { "0", "0", "num" },
    { ".", ".", "num" },
    { "EXP", "@exp", "fn" },
    { "+", "+", "op"  },
    { "M-", "@mem-", "mem" } },
  { { "(",  "(",        "fn" },
    { ")",  ")",        "fn" },
    { "nPr", "npr(",    "fn" },
    { "nCr", "ncr(",    "fn" },
    { "Rnd", "@rnd",    "fn" },
    { "+/-", "@sign",   "fn" },
    { "Ans", "@ans",    "fn" },
    { "AC", "@clear_all", "clear" },
    { "=", "@equals",   "eq"  },
    { "MR", "@mr",      "mem" } },
}

-- ---------------------------------------------------------------- drawing
local function draw_key(x, y, w, h, label, kind)
  local fill, text_col
  if kind == "num" then fill, text_col = THEME.num_fill, THEME.num_text
  elseif kind == "op" then fill, text_col = THEME.op_fill, THEME.op_text
  elseif kind == "eq" then fill, text_col = THEME.eq_fill, THEME.eq_text
  elseif kind == "clear" then fill, text_col = THEME.clr_fill, THEME.clr_text
  elseif kind == "mem" then fill, text_col = THEME.mem_fill, THEME.mem_text
  elseif kind == "hyp" then fill, text_col = THEME.fn_fill, THEME.hyp_text
  elseif kind == "trig" then
    fill = THEME.fn_fill
    text_col = hyp_mode and THEME.hyp_text or THEME.fn_text
  else fill, text_col = THEME.fn_fill, THEME.fn_text end

  local r = math.min(3, math.floor(h / 4))
  cv:rect(x, y, w, h, fill, true, r)

  local fs = 12
  if #label >= 4 then fs = 11 end
  if #label >= 5 then fs = 10 end
  if #label >= 6 then fs = 9  end

  local lw = #label * math.floor(fs * 0.6)
  local tx = x + math.floor((w - lw) / 2)
  local ty = y + math.floor((h - fs) / 2)
  if tx < x + 1 then tx = x + 1 end

  cv:text(tx + 1, ty + 1, label, C.bg, fs)
  cv:text(tx, ty, label, text_col, fs)
end

local function draw_top_row()
  -- Mode button: static label, no action
  cv:rect(mode_btn.x, mode_btn.y, mode_btn.w, mode_btn.h, C.accent, true, 3)
  local mlbl = current_mode()
  cv:text(mode_btn.x + math.floor((mode_btn.w - #mlbl * 6) / 2),
          mode_btn.y + math.floor((mode_btn.h - 13) / 2), mlbl, C.bg, 11)

  local slab = sound_on and "Sound on" or "Sound off"
  cv:rect(sound_btn.x, sound_btn.y, sound_btn.w, sound_btn.h,
          sound_on and C.good or C.panel, true, 3)
  cv:text(sound_btn.x + math.floor((sound_btn.w - #slab * 6) / 2),
          sound_btn.y + math.floor((sound_btn.h - 13) / 2),
          slab, sound_on and C.bg or C.text, 11)

  -- Angle badge: always shown; tap toggles Deg <-> Rad
  local badge = angle_deg and "Deg" or "Rad"
  cv:rect(angle_lbl.x, angle_lbl.y, angle_lbl.w, angle_lbl.h, C.panel, true, 3)
  cv:text(angle_lbl.x + 2,
          angle_lbl.y + math.floor((angle_lbl.h - 13) / 2),
          badge, C.accent, 11)

  -- Decimals badge: tap opens radio popup
  local dlab = "Dec: " .. (decimal_round == nil and "-" or tostring(decimal_round))
  cv:rect(dec_lbl.x, dec_lbl.y, dec_lbl.w, dec_lbl.h, C.panel, true, 3)
  cv:text(dec_lbl.x + 2,
          dec_lbl.y + math.floor((dec_lbl.h - 13) / 2),
          dlab, C.accent, 11)

  cv:rect(prev_btn.x, prev_btn.y, prev_btn.w, prev_btn.h, C.accent, true, 3)
  cv:text(prev_btn.x + math.floor((prev_btn.w - #"Prev" * 6) / 2),
          prev_btn.y + math.floor((prev_btn.h - 13) / 2), "Prev", C.bg, 11)

  cv:rect(next_btn.x, next_btn.y, next_btn.w, next_btn.h, C.accent, true, 3)
  cv:text(next_btn.x + math.floor((next_btn.w - #"Next" * 6) / 2),
          next_btn.y + math.floor((next_btn.h - 13) / 2), "Next", C.bg, 11)
end

local function draw_strip()
  cv:rect(RESULT_X, formula_y, RESULT_W, FORMULA_H, THEME.strip_bg, true, 2)
  local char_w = 7
  local maxc = math.max(10, math.floor((RESULT_W - 16) / char_w))
  local view_start = 1
  if caret > maxc then view_start = caret - maxc + 1 end
  local visible = input_text:sub(view_start, view_start + maxc - 1)
  cv:text(RESULT_X + 6, formula_y + math.floor((FORMULA_H - 13) / 2),
          visible, THEME.strip_blue, 13)

  cv:rect(RESULT_X, result_y, RESULT_W, RESULT_H, THEME.strip_bg, true, 2)
  local rtxt = (error_msg ~= "") and error_msg or last_result
  local rcol = (error_msg ~= "") and THEME.warn or THEME.strip_dark
  cv:text(RESULT_X + 6, result_y + math.floor((RESULT_H - 12) / 2),
          rtxt, rcol, 12)
end

-- Map a tap inside the formula strip to the nearest character boundary.
local function caret_from_formula_tap(px)
  local char_w = 7
  local text_x = RESULT_X + 6
  local maxc = math.max(10, math.floor((RESULT_W - 16) / char_w))
  local view_start = 1
  if caret > maxc then view_start = caret - maxc + 1 end

  local rel = px - text_x
  if rel < 0 then rel = 0 end
  local col_in_view = math.floor(rel / char_w + 0.5)
  local target = view_start + col_in_view

  if target < 1 then target = 1 end
  if target > #input_text + 1 then target = #input_text + 1 end
  return target
end

local function draw_keypad()
  for r, row in ipairs(KEYPAD) do
    for c, cell in ipairs(row) do
      if cell then
        local x = 4 + (c - 1) * (BW + PAD)
        local y = panel_top + (r - 1) * (BH + PAD)
        local label = cell[1]
        if hyp_mode and cell[3] == "trig" then
          if label == "sin"   then label = "sinh"
          elseif label == "cos"   then label = "cosh"
          elseif label == "tan"   then label = "tanh"
          elseif label == "sin-1" then label = "sinh-1"
          elseif label == "cos-1" then label = "cosh-1"
          elseif label == "tan-1" then label = "tanh-1"
          end
        end
        draw_key(x, y, BW, BH, label, cell[3])
      end
    end
  end
end

-- ---------------------------------------------------------------- dec popup
local DEC_OPTIONS = { "NA", "0", "1", "2", "3" }

local function dec_popup_rect()
  local w, h = 180, 40 + #DEC_OPTIONS * 26 + 10
  return math.floor((W - w) / 2), math.floor((H - h) / 2), w, h
end

local function draw_dec_popup()
  cv:rect(0, 0, W, H, C.bg, true, 0)
  local x, y, w, h = dec_popup_rect()
  cv:rect(x, y, w, h, THEME.popup, true, 4)
  cv:text(x + 10, y + 8, "Round to Decimals:", C.text, 12)

  local oy = y + 32
  for i, opt in ipairs(DEC_OPTIONS) do
    local ry = oy + (i - 1) * 26
    local selected = false
    if opt == "NA" and decimal_round == nil then selected = true
    elseif opt ~= "NA" and decimal_round == tonumber(opt) then selected = true end

    -- radio circle
    local cx, cy, cr = x + 16, ry + 9, 6
    cv:circle(cx, cy, cr, C.text, false, 1)
    if selected then
      cv:circle(cx, cy, cr - 2, C.good, true, 0)
    end
    cv:text(x + 32, ry, opt, C.text, 12)
  end
end

local function dec_popup_hit(px, py)
  local x, y, w, h = dec_popup_rect()
  if px < x or px >= x + w or py < y or py >= y + h then return false end
  local oy = y + 32
  for i, opt in ipairs(DEC_OPTIONS) do
    local ry = oy + (i - 1) * 26
    if py >= ry and py < ry + 24 and px >= x and px < x + w then
      if opt == "NA" then decimal_round = nil
      else decimal_round = tonumber(opt) end
      popup_dec = false
      -- re-evaluate so the result line reflects new rounding immediately
      if last_result ~= "" then evaluate_current() end
      return true
    end
  end
  -- tap outside closes
  popup_dec = false
  return true
end

-- ---------------------------------------------------------------- layout compute
local function compute_layout()
  mode_row_y = TOP
  mode_btn.x = 4; mode_btn.y = mode_row_y
  mode_btn.w = math.max(70, #current_mode() * 6 + 14) - 12  -- 2 chars narrower
  mode_btn.h = MODE_ROW_H
  sound_btn.x = mode_btn.x + mode_btn.w + PAD
  sound_btn.y = mode_row_y
  sound_btn.w = 66
  sound_btn.h = MODE_ROW_H
  angle_lbl.x = sound_btn.x + sound_btn.w + PAD
  angle_lbl.y = mode_row_y
  angle_lbl.w = 44 - 6   -- 1 char narrower
  angle_lbl.h = MODE_ROW_H
  dec_lbl.x = angle_lbl.x + angle_lbl.w + PAD
  dec_lbl.y = mode_row_y
  dec_lbl.w = 54
  dec_lbl.h = MODE_ROW_H
  prev_btn.w = 42; prev_btn.h = MODE_ROW_H; prev_btn.y = mode_row_y
  next_btn.w = 42; next_btn.h = MODE_ROW_H; next_btn.y = mode_row_y
  next_btn.x = W - 4 - next_btn.w
  prev_btn.x = next_btn.x - PAD - prev_btn.w

  formula_y = mode_row_y + MODE_ROW_H + GAP_MAIN
  result_y  = formula_y + FORMULA_H + 1
  RESULT_X  = 4
  RESULT_W  = W - 8

  panel_top = result_y + RESULT_H + GAP_MAIN
  panel_bot = H - 4

  BW = math.floor((W - 8 - PAD * (COLS - 1)) / COLS)
  local panel_h = panel_bot - panel_top
  BH = math.floor((panel_h - PAD * (ROWS - 1)) / ROWS)
end

-- ---------------------------------------------------------------- D-pad cursor
-- Everything that can be pressed on the page now shown, with what pressing does.
local no_touch = false
local cur = nil              -- index into targets(), nil while the cursor is hidden
local press, close_popup     -- defined below
local C_CUR = C.warn or 0xE8A33D

local function targets()
  local t = {}
  local function add(b, fn) t[#t + 1] = { x = b.x, y = b.y, w = b.w, h = b.h, fn = fn } end
  if popup_dec then
    local x, y, w = dec_popup_rect()
    for i, opt in ipairs(DEC_OPTIONS) do
      add({ x = x + 4, y = y + 30 + (i - 1) * 26, w = w - 8, h = 22 }, function() close_popup(opt) end)
    end
    return t
  end
  add(sound_btn, function() press("@sound") end)
  add(angle_lbl, function() angle_deg = not angle_deg; soft_beep() end)
  add(dec_lbl,   function() popup_dec = true; cur = 1; soft_beep() end)
  add(prev_btn,  function() press("@prev") end)
  add(next_btn,  function() press("@next") end)
  for r, row in ipairs(KEYPAD) do
    for c, cell in ipairs(row) do
      if cell then
        add({ x = 4 + (c - 1) * (BW + PAD), y = panel_top + (r - 1) * (BH + PAD), w = BW, h = BH },
            function() press(cell[2], cell[3], cell[4]) end)
      end
    end
  end
  return t
end

local function cursor_move(dir)
  local t = targets()
  if not t[cur or 0] then                    -- first use: start in the middle of the keys
    local best, bd
    for i, b in ipairs(t) do
      local d = math.abs(b.x + b.w / 2 - W / 2) + math.abs(b.y + b.h / 2 - (panel_top + H) / 2)
      if not bd or d < bd then best, bd = i, d end
    end
    cur = best
    return
  end
  local c = t[cur]
  local cx, cy = c.x + c.w / 2, c.y + c.h / 2
  local best, bd
  for i, b in ipairs(t) do
    local dx, dy = b.x + b.w / 2 - cx, b.y + b.h / 2 - cy
    local d
    if dir == "left" and dx < -1 then d = -dx + math.abs(dy) * 6
    elseif dir == "right" and dx > 1 then d = dx + math.abs(dy) * 6
    elseif dir == "up" and dy < -1 then d = -dy * 3 + math.abs(dx)
    elseif dir == "down" and dy > 1 then d = dy * 3 + math.abs(dx) end
    if d and (dir == "up" or dir == "down" or math.abs(dy) < c.h) and (not bd or d < bd) then
      best, bd = i, d
    end
  end
  if best then cur = best end
end

local function draw_cursor()
  local b = cur and targets()[cur]
  if not b then return end
  cv:rect(b.x - 1, b.y - 1, b.w + 2, b.h + 2, C_CUR, false, 3)
  cv:rect(b.x, b.y, b.w, b.h, C_CUR, false, 3)
end

local function draw()
  cv:fill(THEME.bg)
  compute_layout()
  if popup_dec then draw_dec_popup(); draw_cursor(); return end
  draw_top_row()
  draw_strip()
  draw_keypad()
  draw_cursor()
end

-- ---------------------------------------------------------------- history nav
local function do_prev()
  soft_beep()
  if #history == 0 then return end
  if history_pos <= 0 then history_pos = #history
  else history_pos = math.max(1, history_pos - 1) end
  local h = history[history_pos]
  input_text = h.expr
  caret = #input_text + 1
  last_result = h.result
  error_msg = ""
  refresh_precision_flag()
end

local function do_next()
  soft_beep()
  if #history == 0 then return end
  if history_pos <= 0 then return end
  if history_pos >= #history then
    history_pos = 0
    clear_input()
    return
  end
  history_pos = math.min(#history, history_pos + 1)
  local h = history[history_pos]
  input_text = h.expr
  caret = #input_text + 1
  last_result = h.result
  error_msg = ""
  refresh_precision_flag()
end

-- ---------------------------------------------------------------- trig / hyp
local function trig_press(base)
  local fn = base
  if hyp_mode then
    if base == "sin" then fn = "sinh"
    elseif base == "cos" then fn = "cosh"
    elseif base == "tan" then fn = "tanh"
    elseif base == "asin" then fn = "asinh"
    elseif base == "acos" then fn = "acosh"
    elseif base == "atan" then fn = "atanh"
    end
  end
  insert_at_caret(fn .. "(")
end

-- ---------------------------------------------------------------- actions
function press(insert, kind, trig_base)
  soft_beep()
  if insert == nil then return end
  if insert == "@back" then delete_at_caret(); return end
  if insert == "@ce" then clear_entry(); return end
  if insert == "@clear_all" then clear_input(); clear_history(); return end
  if insert == "@equals" then evaluate_current(); return end
  if insert == "@sign" then toggle_sign(); return end
  if insert == "@hyp" then hyp_mode = not hyp_mode; return end
  if insert == "@trig" then trig_press(trig_base); return end
  if insert == "@rnd" then
    insert_at_caret(string.format("%.6f", math.random()))
    return
  end
  if insert == "@exp" then insert_at_caret("e"); return end
  if insert == "@ans" then
    if last_result ~= "" and last_result ~= "Err" then
      insert_at_caret(last_result:gsub("^~", ""))
    elseif #history > 0 then
      insert_at_caret(history[#history].result:gsub("^~", ""))
    end
    return
  end
  if insert == "@mem+" then
    local v = tonumber(last_result:gsub("^~",""))
    if v then memory = memory + v end
    return
  end
  if insert == "@mem-" then
    local v = tonumber(last_result:gsub("^~",""))
    if v then memory = memory - v end
    return
  end
  if insert == "@mr" then insert_at_caret(fmt(memory)); return end
  if insert == "@mode" then return end
  if insert == "@sound" then sound_on = not sound_on; return end
  if insert == "@prev" then do_prev(); return end
  if insert == "@next" then do_next(); return end
  insert_at_caret(insert)
end

function close_popup(opt)
  if opt == "NA" then decimal_round = nil elseif opt then decimal_round = tonumber(opt) end
  popup_dec = false
  cur = 3                                    -- back on the Dec badge
  if opt and last_result ~= "" then evaluate_current() end
end

-- ---------------------------------------------------------------- input
-- D-pad and arrow keys. True when the event was one of theirs.
local function pad_input(ev)
  local dir = ev.type == "swipe" and no_touch and ev.dir or nil
  local key = ev.type == "key" and ev.key or nil
  if key == "up" or key == "down" or key == "left" or key == "right" then dir = key end
  if dir then cursor_move(dir); draw(); return true end
  if key == "enter" and cur then
    local t = targets()[cur]
    if t then t.fn() end
    draw(); return true
  end
  if key == "esc" and popup_dec then close_popup(nil); draw(); return true end
  if key and not popup_dec then cur = nil end   -- typing: the cursor steps aside
  -- Without touch "down" and "up" are only the select key, always at the middle.
  return no_touch and (ev.type == "down" or ev.type == "up")
end

function app.on_input(ev)
  if pad_input(ev) then return end
  if popup_dec then
    if ev.type == "down" and ev.x and ev.y then
      dec_popup_hit(ev.x, ev.y)
      draw(); return
    end
    return
  end

  if ev.type == "down" and ev.x and ev.y then
    -- angle badge tap
    if ev.x >= angle_lbl.x and ev.x < angle_lbl.x + angle_lbl.w and
       ev.y >= angle_lbl.y and ev.y < angle_lbl.y + angle_lbl.h then
      angle_deg = not angle_deg
      soft_beep()
      draw(); return
    end

    -- dec badge tap
    if ev.x >= dec_lbl.x and ev.x < dec_lbl.x + dec_lbl.w and
       ev.y >= dec_lbl.y and ev.y < dec_lbl.y + dec_lbl.h then
      popup_dec = true
      soft_beep()
      draw(); return
    end

    if ev.x >= sound_btn.x and ev.x < sound_btn.x + sound_btn.w and
       ev.y >= sound_btn.y and ev.y < sound_btn.y + sound_btn.h then
      press("@sound"); draw(); return
    end
    if ev.x >= prev_btn.x and ev.x < prev_btn.x + prev_btn.w and
       ev.y >= prev_btn.y and ev.y < prev_btn.y + prev_btn.h then
      press("@prev"); draw(); return
    end
    if ev.x >= next_btn.x and ev.x < next_btn.x + next_btn.w and
       ev.y >= next_btn.y and ev.y < next_btn.y + next_btn.h then
      press("@next"); draw(); return
    end

    -- expression strip tap
    if ev.y >= formula_y and ev.y < formula_y + FORMULA_H and
       ev.x >= RESULT_X and ev.x < RESULT_X + RESULT_W then
      caret = caret_from_formula_tap(ev.x)
      soft_beep()
      draw(); return
    end

    for r, row in ipairs(KEYPAD) do
      for c, cell in ipairs(row) do
        if cell then
          local x = 4 + (c - 1) * (BW + PAD)
          local y = panel_top + (r - 1) * (BH + PAD)
          if ev.x >= x and ev.x < x + BW and
             ev.y >= y and ev.y < y + BH then
            press(cell[2], cell[3], cell[4]); draw(); return
          end
        end
      end
    end
  elseif ev.type == "key" and ev.key then
    local k = ev.key
    if k == "\r" or k == "\n" or k == "enter" or k == "Enter" then evaluate_current()
    elseif k == "\8" or k == "\127" or k == "backspace" then delete_at_caret()
    elseif k == "\27" or k == "esc" or k == "Escape" then clear_input()
    elseif k == "=" then evaluate_current()
    elseif k:match("^%d$") or k=="." or k=="+" or k=="-" or k=="*"
        or k=="/" or k=="(" or k==")" or k=="^" or k=="%" or k=="!" or k==","
        or k:match("[a-zA-Z]") then insert_at_caret(k) end
    draw()
  end
end

-- ---------------------------------------------------------------- lifecycle
function app.on_open(w, h)
  W, H = w, h
  no_touch = sys.caps and sys.caps().touch == false
  compute_layout()
  cv = ui.canvas(W, H)
  cv:pos(0, 0)
  draw()
end

function app.on_close()
  history = {}; history_pos = 0
end

return app
