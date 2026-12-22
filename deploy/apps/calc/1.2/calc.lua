-- Calc+: scientific calculator (T-Deck, 5x10 keypad)
-- Contributor: Hernan Moraga (ecosol.ca/meshcore)
-- VERSION: 1.2
--   * The D-pad walks the keys and IN/OUT/CALC on boards without touch, Enter
--     presses one (typing keeps working; Enter with no key picked is EXE).
--   * CALC asks for each variable in the firmware's own text field, so it
--     works on touch-only boards too.
--   * Replaced "Sound On/Off" button with MEMORY FUNCTION selector.
--   * Added MEMORY FUNCTIONS and user-defined variables (like in Casio fx-850p)
--     - IN store an expression in MEMORY (ie, "y=sin(x)*ln((1+x)/(1-x)").
--     - CALC: prompt for every free RHS variable and evaluates the expression.
--     - OUT: display the stored expression in MEMORY.
--     - Created variables (ie, x, y, z) are substituted into ANY calculation.
--     - Using an uninitialized variable in a calculation -> Error.
--     - AC erases created variables.
--     - Help popup when IN/OUT/CALC pressed with empty MEMORY store.
--   * Fixed M+ / M- crash.
--   * Repositioned several function keys for a better user experience.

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
local angle_deg    = true
local sound_on     = false
local memory       = 0

local decimal_round = nil
local popup_dec     = false
local popup_help    = false

-- MEMORY FUNCTION state
local stored_expr   = ""        -- e.g. "z=x^2 : q=y+1"
local var_values    = {}        -- persisted x/y/z values until AC
local calc_prompt   = nil       -- { vars={...}, idx=1, segs={...} }
local calc_prompt_buf = ""

local history      = {}
local history_pos  = 0

local MODES = { "Scientific" }
local mode_idx = 1
local function current_mode() return MODES[mode_idx] end

-- forward declarations (defined later in MEMORY FN section)
local eval_full_expression, calc_suffix_from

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
  ncr=true,npr=true, rnd=true, Rnd=true,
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
    if type(t) == "string" and (t == "rnd" or t == "Rnd") then
      advance(); return math.random()
    end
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

local function substitute_and_check(s)
  local bad = false
  local out = s:gsub("([a-zA-Z_][a-zA-Z0-9_]*)", function(w)
    if #w == 1 and not FUNCS[w] and not CONSTS[w] then
      local v = var_values[w]
      if v == nil then bad = true; return w end
      return "(" .. string.format("%.17g", v) .. ")"
    end
    return w
  end)
  if bad then return nil end
  return out
end

local function evaluate(s)
  if not s or s == "" then return nil end
  local pre = substitute_and_check(s)
  if pre == nil then return nil end
  local tokens = tokenise(pre)
  if not tokens or #tokens == 0 then return nil end
  return eval_tokens(tokens)
end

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

local function is_formula_shape(s)
  if not s or s == "" then return false end
  local depth = 0
  for i = 1, #s do
    local ch = s:sub(i,i)
    if ch == "(" then depth = depth + 1
    elseif ch == ")" then depth = depth - 1
    elseif ch == "=" and depth == 0 then return true end
  end
  return false
end

-- ---------------------------------------------------------------- assignments
local function parse_assignment(s)
  local lhs, rhs = s:match("^%s*([%a])%s*=%s*(.-)%s*$")
  if lhs and rhs ~= "" then return lhs, rhs end
  return nil
end

local function evaluate_with_assignment(s)
  if not s or s == "" then return false, nil, false end
  local lhs, rhs = parse_assignment(s)
  if lhs then
    local v = evaluate(rhs)
    if v == nil then return false, nil, true end
    var_values[lhs] = v
    return true, v, true
  end
  local v = evaluate(s)
  if v == nil then return false, nil, false end
  return true, v, false
end

local function evaluate_current()
  error_msg = ""
  -- Multi-segment form such as "y=sin(x): x=50" — evaluate via segment engine.
  if input_text:find(":", 1, true) then
    local label, v = eval_full_expression(input_text, true)
    if v == nil then
      error_msg = "Error"; last_result = ""; return
    end
    local shown = fmt(v)
    if is_approx(v) then shown = "~" .. shown end
    last_result = label .. "=" .. shown
    record_history(input_text, last_result)
    return
  end
  local ok, v, is_assign = evaluate_with_assignment(input_text)
  if not ok then
    error_msg = "Error"; last_result = ""
    return
  end
  local shown = fmt(v)
  local approx = is_approx(v) or literal_exceeds_precision(input_text)
  if not approx and not PRECISE and v == EXACT_INT_MAX then approx = true end
  if approx then shown = "~" .. shown end
  if is_assign then
    local lhs = parse_assignment(input_text)
    last_result = lhs .. "=" .. shown
  else
    last_result = shown
  end
  record_history(input_text, last_result)
end

-- ---------------------------------------------------------------- MEMORY FN
local function split_formula(s)
  s = s:match("^%s*(.-)%s*$")
  local lhs, rhs = s:match("^([%a][%w]*)%s*=%s*(.+)$")
  if lhs then return lhs, rhs end
  return nil, s
end

local function split_segments(s)
  local segs = {}
  for part in (s .. ":"):gmatch("(.-):") do
    local p = part:match("^%s*(.-)%s*$")
    if p ~= "" then segs[#segs+1] = p end
  end
  return segs
end

local function collect_vars_in(rhs)
  local vars = {}
  for word in rhs:gmatch("[a-zA-Z_][a-zA-Z0-9_]*") do
    if #word == 1 and not FUNCS[word] and not CONSTS[word] then
      vars[#vars+1] = word
    end
  end
  return vars
end

local function collect_all_vars(segs)
  local vars, seen = {}, {}
  for _, seg in ipairs(segs) do
    local _, rhs = split_formula(seg)
    for _, v in ipairs(collect_vars_in(rhs)) do
      if not seen[v] then seen[v] = true; vars[#vars+1] = v end
    end
  end
  return vars
end

-- Build ": x=50" / ": x=50, q=3" from an explicit snapshot of used values.
function calc_suffix_from(used, vars)
  local parts = {}
  for _, v in ipairs(vars or {}) do
    if used[v] ~= nil then
      parts[#parts+1] = v .. "=" .. fmt(used[v])
    end
  end
  if #parts == 0 then return "" end
  return ": " .. table.concat(parts, ", ")
end

-- Collect literal "var = number" defaults from segments, for the given vars.
local function collect_literal_defaults(segs, vars)
  local defaults = {}
  local wanted = {}
  for _, v in ipairs(vars or {}) do wanted[v] = true end
  for _, seg in ipairs(segs) do
    local lhs, rhs = split_formula(seg)
    if lhs and wanted[lhs] then
      local n = tonumber(rhs)
      if n ~= nil then defaults[lhs] = n end
    end
  end
  return defaults
end

-- Rebuild an expression with the given vars' literal "var=number"
-- segments removed (so stale suffix defaults don't shadow fresh values).
local function strip_var_segments(s, vars)
  local drop = {}
  for _, v in ipairs(vars or {}) do drop[v] = true end
  local keep = {}
  for _, seg in ipairs(split_segments(s)) do
    local lhs, rhs = split_formula(seg)
    if lhs and drop[lhs] and tonumber(rhs) ~= nil then
      -- drop literal assignment for a prompted var
    else
      keep[#keep+1] = seg
    end
  end
  return table.concat(keep, ": ")
end

-- Evaluate a full (possibly multi-segment) expression, honoring ":x=...".
--
-- Segments 2..N of the form "var = <expr>" (var being a single-letter free
-- variable) are HOISTED and evaluated FIRST, so that "y=sin(x): x=0" is
-- guaranteed to run sin(0), not sin(<stale x>). The leading segment (the
-- formula itself, e.g. "y=sin(x)") is NEVER hoisted, so it is always
-- evaluated and its LHS value is what we return.
--
-- Returns the leading LHS value (y) — not the trailing segment's value.
-- When `persist` is true (live CALC/EXE run), the snapshot and computed LHS
-- results are written back into the global var_values. When browsing history,
-- persist = false so visits don't disturb remembered state.
function eval_full_expression(s, persist)
  local segs = split_segments(s)
  if #segs == 0 then return nil end

  -- 1. Split segments into hoistable assignments (segments 2..N) and
  --    formula segments (segment 1, plus any non-assignment later segments).
  local assignments = {}
  local work = {}
  for i, seg in ipairs(segs) do
    local lhs, rhs = split_formula(seg)
    local is_assignment = lhs and #lhs == 1 and not FUNCS[lhs] and not CONSTS[lhs]
    if is_assignment and i > 1 then
      assignments[#assignments+1] = { lhs = lhs, rhs = rhs }
    else
      work[#work+1] = seg
    end
  end
  if #work == 0 then return nil end

  -- 2. Seed a temporary evaluation environment from the persisted store,
  --    then apply hoisted assignments in their written order.
  local saved = {}
  for k, v in pairs(var_values) do saved[k] = v end
  for _, a in ipairs(assignments) do
    local val = evaluate(a.rhs)
    if val ~= nil then var_values[a.lhs] = val end
  end

  -- 3. Evaluate the formula segments against the fully seeded environment.
  local values = {}
  local last_val = nil
  local failed = false
  for _, seg in ipairs(work) do
    local lhs, rhs = split_formula(seg)
    local v = evaluate(rhs)
    if v == nil then failed = true; break end
    if lhs then values[lhs] = v end
    last_val = v
  end

  -- 4. Restore persisted store unless persisting this run.
  if not persist then
    for k, _ in pairs(var_values) do var_values[k] = saved[k] end
    for k, val in pairs(saved) do var_values[k] = val end
  else
    for k, val in pairs(values) do var_values[k] = val end
  end

  if failed then return nil end

  local lhs = split_formula(s)
  local out = (lhs and values[lhs] ~= nil) and values[lhs] or last_val
  return (lhs or "y"), out, collect_all_vars(segs)
end

-- Help popup text
local HELP_LINES = {
  "Analog to Casio fx-850p's MEMORY FUNCTION:",
  "  IN stores expression in memory (i.e., y=sin(x));",
  "  OUT shows the expression in memory; and",
  "  CALC evaluates the expression in memory.",
  "",
  "Values of the variables remain in memory",
  "until the AC key is pressed.",
}

local function memory_guard(which)
  local line_empty = (input_text:match("^%s*$") ~= nil)
  if which == "IN" then
    if line_empty then popup_help = true; return false end
    return true
  end
  if stored_expr == "" then popup_help = true; return false end
  return true
end

local function do_in()
  if not memory_guard("IN") then return end
  local e = input_text:match("^%s*(.-)%s*$")
  if is_formula_shape(e) then
    stored_expr = e
  else
    stored_expr = "y=" .. e
  end
  error_msg = ""
  last_result = "Stored: " .. stored_expr
  record_history(input_text, last_result)
end

local function do_out()
  if not memory_guard("OUT") then return end
  input_text = stored_expr
  caret = #input_text + 1
  last_result = "To evaluate this expression press CALC"
  error_msg = ""
  refresh_precision_flag()
end

local function start_calc()
  if not memory_guard("CALC") then return end
  local segs = split_segments(stored_expr)
  if #segs == 0 then popup_help = true; return end
  local vars = collect_all_vars(segs)
  if #vars == 0 then
    local label, out = eval_full_expression(stored_expr, true)
    input_text = stored_expr
    caret = #input_text + 1
    if out == nil then
      error_msg = "Error"; last_result = ""
    else
      error_msg = ""
      local lbl = label or "y"
      last_result = lbl .. "=" .. fmt(out)
      record_history(stored_expr, last_result)
    end
    return
  end
  calc_prompt = { segs = segs, vars = vars, idx = 1 }
  -- Seed var_values from literal suffix defaults like "x=0", so the prompt
  -- can show them, and so they act as the initial remembered values.
  local defaults = collect_literal_defaults(segs, vars)
  for k, v in pairs(defaults) do
    if var_values[k] == nil then var_values[k] = v end
  end
  local v0 = vars[1]
  if var_values[v0] ~= nil then calc_prompt_buf = fmt(var_values[v0]) else calc_prompt_buf = "" end
end

local function advance_calc_prompt(accept)
  local cp = calc_prompt
  if not cp then return end
  if not accept then
    calc_prompt = nil; calc_prompt_buf = ""
    return
  end
  local var = cp.vars[cp.idx]
  local val = tonumber(calc_prompt_buf)
  if var and val ~= nil then var_values[var] = val end
  cp.idx = cp.idx + 1
  calc_prompt_buf = ""
  if cp.idx > #cp.vars then
    -- Snapshot the values the user actually entered, so the ":x=..." suffix
    -- reflects the prompt input even if evaluate later writes a same-named LHS.
    local used = {}
    for _, v in ipairs(cp.vars) do
      if var_values[v] ~= nil then used[v] = var_values[v] end
    end
    -- Build a base expression without the stale literal "var=..." segments
    -- for prompted variables, so the fresh values aren't shadowed by hoisting.
    local base_expr = strip_var_segments(stored_expr, cp.vars)
    local label, out = eval_full_expression(base_expr, true)
    local suffix = calc_suffix_from(used, cp.vars)
    if out == nil then
      error_msg = "Error"; last_result = ""
    else
      error_msg = ""
      input_text = base_expr .. suffix
      caret = #input_text + 1
      local lbl = label or "y"
      last_result = lbl .. "=" .. fmt(out)
      record_history(input_text, last_result)
    end
    calc_prompt = nil; calc_prompt_buf = ""
  else
    local nv = cp.vars[cp.idx]
    if nv and var_values[nv] ~= nil then
      calc_prompt_buf = fmt(var_values[nv])
    else
      calc_prompt_buf = ""
    end
  end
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
local mem_btn   = { x=0, y=0, w=0, h=0 }
local angle_lbl = { x=0, y=0, w=0, h=0 }
local dec_lbl   = { x=0, y=0, w=0, h=0 }
local prev_btn  = { x=0, y=0, w=0, h=0 }
local next_btn  = { x=0, y=0, w=0, h=0 }

local in_zone, out_zone, calc_zone =
  {x=0,y=0,w=0,h=0}, {x=0,y=0,w=0,h=0}, {x=0,y=0,w=0,h=0}

-- ---------------------------------------------------------------- theme
local PINK = C.pink or C.bad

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
  hyp_text   = PINK,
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
    { "1/x",  "1/",     "fn" },
    { "4", "4", "num" },
    { "5", "5", "num" },
    { "6", "6", "num" },
    { "/", "/", "op"  },
    { "CE", "@ce", "clear" } },
  { { "sqrt", "sqrt(",  "fn" },
    { "yroot","^(1/",   "fn" },
    { "x^2",  "^2",     "fn" },
    { "x^y",  "^",      "fn" },
    { "n!",  "!",      "fn" },
    { "1", "1", "num" },
    { "2", "2", "num" },
    { "3", "3", "num" },
    { "-", "-", "op"  },
    { "M+", "@mem+", "mem" } },
  { { "ln",  "ln(",    "fn" },
    { "log", "log(",   "fn" },
    { "abs", "abs(",   "fn" },
    { "(",   "(",      "fn" },
    { ")",   ")",      "fn" },
    { "0", "0", "num" },
    { ".", ".", "num" },
    { "EXP", "@exp", "fn" },
    { "+", "+", "op"  },
    { "M-", "@mem-", "mem" } },
  { { "nPr", "npr(",   "fn" },
    { "nCr", "ncr(",   "fn" },
    { ",",   ",",      "fn" },
    { "Rnd", "@rnd",   "fn" },
    { "Ans", "@ans",  "fn" },
    { "=", "=",        "num" },
    { "+/-", "@sign",   "fn" },
    { "AC", "@clear_all", "clear" },
    { "EXE", "@exe",   "eq"  },
    { "MR", "@mr",     "mem" } },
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

local function draw_mem_label()
  cv:rect(mem_btn.x, mem_btn.y, mem_btn.w, mem_btn.h, THEME.op_fill, true, 3)
  local text = "  IN  OUT  CALC  "
  local cw = 6
  local tw = #text * cw
  local tx = mem_btn.x + math.floor((mem_btn.w - tw) / 2)
  local ty = mem_btn.y + math.floor((mem_btn.h - 13) / 2)
  local function span(a, b)
    return { x = tx + (a-1)*cw, w = (b-a+1)*cw, y = mem_btn.y, h = mem_btn.h }
  end
  in_zone   = span(3, 4)
  out_zone  = span(7, 9)
  calc_zone = span(12, 15)
  cv:text(tx, ty, text, THEME.op_text, 11)
end

local function draw_top_row()
  cv:rect(mode_btn.x, mode_btn.y, mode_btn.w, mode_btn.h, C.accent, true, 3)
  local mlbl = current_mode()
  local mfs = 11
  local mlw = #mlbl * math.floor(mfs * 0.6)
  if mlw > (mode_btn.w - 6) - 4 then mfs = 10 end
  mlw = #mlbl * math.floor(mfs * 0.6)
  local inner_x = mode_btn.x + 6
  local inner_w = mode_btn.w - 6
  cv:text(inner_x + math.floor((inner_w - mlw) / 2),
          mode_btn.y + math.floor((mode_btn.h - mfs) / 2), mlbl, C.bg, mfs)

  draw_mem_label()

  local badge = (angle_deg and "Deg" or "Rad") .. " "
  cv:rect(angle_lbl.x, angle_lbl.y, angle_lbl.w, angle_lbl.h, C.panel, true, 3)
  cv:text(angle_lbl.x + 2,
          angle_lbl.y + math.floor((angle_lbl.h - 13) / 2),
          badge, C.accent, 11)

  local dlab = "Dec:" .. (decimal_round == nil and "-" or tostring(decimal_round))
  cv:rect(dec_lbl.x, dec_lbl.y, dec_lbl.w, dec_lbl.h, C.panel, true, 3)
  cv:text(dec_lbl.x + 2,
          dec_lbl.y + math.floor((dec_lbl.h - 13) / 2),
          dlab, C.accent, 11)

  cv:rect(prev_btn.x, prev_btn.y, prev_btn.w, prev_btn.h, C.accent, true, 3)
  cv:text(prev_btn.x + math.floor((prev_btn.w - #"Prev" * 6) / 2),
          prev_btn.y + math.floor((prev_btn.h - 10) / 2), "Prev", C.bg, 10)

  cv:rect(next_btn.x, next_btn.y, next_btn.w, next_btn.h, C.accent, true, 3)
  cv:text(next_btn.x + math.floor((next_btn.w - #"Next" * 6) / 2),
          next_btn.y + math.floor((next_btn.h - 10) / 2), "Next", C.bg, 10)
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
      if last_result ~= "" then evaluate_current() end
      return true
    end
  end
  popup_dec = false
  return true
end

-- ---------------------------------------------------------------- HELP popup
local function help_popup_rect()
  local w = math.min(W - 20, 420)
  local h = 40 + #HELP_LINES * 18 + 20
  return math.floor((W - w) / 2), math.floor((H - h) / 2), w, h
end

local function draw_help_popup()
  cv:rect(0, 0, W, H, C.bg, true, 0)
  local x, y, w, h = help_popup_rect()
  cv:rect(x, y, w, h, THEME.popup, true, 4)
  cv:rect(x+2, y+2, w-4, 22, C.accent, true, 2)
  cv:text(x + 8, y + 6, "MEMORY FUNCTION", C.bg, 12)
  local ty = y + 30
  for _, ln in ipairs(HELP_LINES) do
    cv:text(x + 10, ty, ln, C.text, 11)
    ty = ty + 18
  end
  cv:text(x + 10, y + h - 18, "tap or press a key to close", C.panel, 10)
end

-- ---------------------------------------------------------------- CALC popup
local function calc_popup_rect()
  local w = math.min(W - 20, 300)
  local h = 130
  return math.floor((W - w) / 2), math.floor((H - h) / 2), w, h
end

local function calc_cancel_rect()
  local x, y, w, h = calc_popup_rect()
  local bw, bh = 64, 26
  return x + w - bw * 2 - 8 - 12, y + h - bh - 12, bw, bh
end

local function calc_ok_rect()
  local cx, cy, cw, ch = calc_cancel_rect()
  return cx + cw + 8, cy, 64, 26
end

local function draw_calc_popup()
  cv:rect(0, 0, W, H, C.bg, true, 0)
  local x, y, w, h = calc_popup_rect()
  cv:rect(x, y, w, h, THEME.popup, true, 4)

  local cp = calc_prompt
  local var = cp.vars[cp.idx]
  cv:text(x + 12, y + 12, "Value for '" .. var .. "'?", C.accent, 12)

  local fx, fy, fw, fh = x + 12, y + 38, w - 24, 26
  cv:rect(fx, fy, fw, fh, C.bg, true, 3)
  cv:text(fx + 6, fy + math.floor((fh - 13) / 2), calc_prompt_buf, C.text, 12)

  local cx, cy, cw, ch = calc_cancel_rect()
  cv:rect(cx, cy, cw, ch, C.bad, true, 3)
  cv:text(cx + math.floor((cw - #"Cancel" * 6) / 2),
          cy + math.floor((ch - 13) / 2), "Cancel", C.bg, 11)

  local ox, oy, ow, oh = calc_ok_rect()
  cv:rect(ox, oy, ow, oh, C.good, true, 3)
  cv:text(ox + math.floor((ow - #"OK" * 6) / 2),
          oy + math.floor((oh - 13) / 2), "OK", C.bg, 11)
end

local function calc_popup_hit(px, py)
  local x, y, w, h = calc_popup_rect()
  if px < x or px >= x + w or py < y or py >= y + h then
    advance_calc_prompt(false); return true
  end
  local cx, cy, cw, ch = calc_cancel_rect()
  if px >= cx and px < cx + cw and py >= cy and py < cy + ch then
    advance_calc_prompt(false); return true
  end
  local ox, oy, ow, oh = calc_ok_rect()
  if px >= ox and px < ox + ow and py >= oy and py < oy + oh then
    advance_calc_prompt(true); return true
  end
  return true
end

-- ---------------------------------------------------------------- layout compute
local function compute_layout()
  mode_row_y = TOP

  mode_btn.x = 4; mode_btn.y = mode_row_y
  mode_btn.w = math.max(60, #current_mode() * 6 + 14) - 12 - 6 + 6
  mode_btn.h = MODE_ROW_H

  mem_btn.x = mode_btn.x + mode_btn.w + PAD
  mem_btn.y = mode_row_y
  mem_btn.w = 108
  mem_btn.h = MODE_ROW_H

  angle_lbl.x = mem_btn.x + mem_btn.w + PAD
  angle_lbl.y = mode_row_y
  angle_lbl.w = (44 - 6) - 12
  angle_lbl.h = MODE_ROW_H

  dec_lbl.x = angle_lbl.x + angle_lbl.w + PAD
  dec_lbl.y = mode_row_y
  dec_lbl.w = 54 - 12
  dec_lbl.h = MODE_ROW_H

  prev_btn.w = 30; prev_btn.h = MODE_ROW_H; prev_btn.y = mode_row_y
  next_btn.w = 30; next_btn.h = MODE_ROW_H; next_btn.y = mode_row_y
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
local press, close_popup, do_calc   -- defined below
local C_CUR = C.warn or 0xE8A33D
local DEC_TARGET = 5         -- the Dec badge's place in targets()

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
  if popup_help or calc_prompt then return t end
  add(in_zone,   function() do_in(); soft_beep() end)
  add(out_zone,  function() do_out(); soft_beep() end)
  add(calc_zone, function() do_calc(); soft_beep() end)
  add(angle_lbl, function() angle_deg = not angle_deg; soft_beep() end)
  add(dec_lbl,   function() popup_dec = true; cur = 1; soft_beep() end)   -- DEC_TARGET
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
  if #t == 0 then return end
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
  if popup_help then draw_help_popup(); return end
  if calc_prompt and not ui.input then draw_calc_popup(); return end
  draw_top_row()
  draw_strip()
  draw_keypad()
  draw_cursor()
end

-- CALC: ask for each free variable in turn in the firmware's text field, which
-- works with touch, a keyboard or a D-pad alike. Firmware without ui.input
-- falls back to the drawn prompt below, which takes keyboard digits.
local function ask_calc_value()
  local cp = calc_prompt
  if not cp then return end
  local var = cp.vars[cp.idx]
  ui.input("Value for '" .. var .. "'", calc_prompt_buf, function(text)
    if calc_prompt ~= cp then return end
    if text == nil then advance_calc_prompt(false); draw(); return end
    local v = text:match("^%s*(.-)%s*$")
    if tonumber(v) == nil then
      sys.toast("Not a number", 1500)
      ask_calc_value()
      return
    end
    calc_prompt_buf = v
    advance_calc_prompt(true)
    if calc_prompt then ask_calc_value() end
    draw()
  end, 32)
end

function do_calc()
  start_calc()
  if calc_prompt and ui.input then ask_calc_value() end
end

-- ---------------------------------------------------------------- history nav
local function show_history_entry(h)
  input_text = h.expr
  caret = #input_text + 1
  error_msg = ""
  if is_formula_shape(input_text) then
    -- Re-evaluate the stored formula at the recorded :x=value point.
    -- persist = false: browsing must not disturb the remembered variables.
    local label, v = eval_full_expression(input_text, false)
    if v ~= nil then
      last_result = label .. "=" .. fmt(v)
    else
      last_result = "To evaluate this expression press CALC"
    end
  else
    last_result = h.result
  end
  refresh_precision_flag()
end

local function do_prev()
  soft_beep()
  if #history == 0 then return end
  if history_pos <= 0 then history_pos = #history
  else history_pos = math.max(1, history_pos - 1) end
  show_history_entry(history[history_pos])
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
  show_history_entry(history[history_pos])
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
  if insert == "@ce" then
    calc_prompt = nil; calc_prompt_buf = ""
    clear_entry(); return
  end
  if insert == "@clear_all" then
    calc_prompt = nil; calc_prompt_buf = ""
    var_values = {}
    clear_input(); clear_history(); return
  end
  if insert == "@exe" then evaluate_current(); return end
  if insert == "@sign" then toggle_sign(); return end
  if insert == "@hyp" then hyp_mode = not hyp_mode; return end
  if insert == "@trig" then trig_press(trig_base); return end
  if insert == "@rnd" then insert_at_caret("Rnd"); return end
  if insert == "@exp" then insert_at_caret("e"); return end
  if insert == "@ans" then
    if last_result ~= "" and last_result ~= "Err"
       and not is_formula_shape(last_result) then
      insert_at_caret((last_result:gsub("^~", "")))
    elseif #history > 0 then
      local hr = history[#history].result
      if not is_formula_shape(hr) then
        insert_at_caret((hr:gsub("^~", "")))
      end
    end
    return
  end
  if insert == "@mem+" then
    local v = tonumber((last_result:gsub("^~","")))
    if v then memory = memory + v end
    return
  end
  if insert == "@mem-" then
    local v = tonumber((last_result:gsub("^~","")))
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
  cur = DEC_TARGET                           -- back on the Dec badge
  if opt and last_result ~= "" then evaluate_current() end
end

-- ---------------------------------------------------------------- input
-- D-pad and arrow keys. True when the event was one of theirs.
local function pad_input(ev)
  local key = ev.type == "key" and ev.key or nil
  -- Without touch "down" and "up" are only the select key, always at the middle.
  local select_only = no_touch and (ev.type == "down" or ev.type == "up")
  if popup_help then                         -- any key or D-pad move closes the help
    if key or (no_touch and ev.type == "swipe") then popup_help = false; draw(); return true end
    return select_only
  end
  if calc_prompt then return false end       -- the drawn prompt (old firmware) keeps its keys
  local dir = ev.type == "swipe" and no_touch and ev.dir or nil
  if key == "up" or key == "down" or key == "left" or key == "right" then dir = key end
  if dir then cursor_move(dir); draw(); return true end
  if key == "enter" and cur then
    local t = targets()[cur]
    if t then t.fn() end
    draw(); return true
  end
  if key == "esc" and popup_dec then close_popup(nil); draw(); return true end
  if key and not popup_dec then cur = nil end   -- typing: the cursor steps aside
  return select_only
end

function app.on_input(ev)
  if calc_prompt and ui.input then return end   -- the firmware's field has the input
  if pad_input(ev) then return end
  if popup_dec then
    if ev.type == "down" and ev.x and ev.y then
      dec_popup_hit(ev.x, ev.y); draw(); return
    end
    return
  end

  if popup_help then
    if ev.type == "down" or (ev.type == "key" and ev.key) then
      popup_help = false; draw(); return
    end
    return
  end

  if calc_prompt then
    if ev.type == "down" and ev.x and ev.y then
      calc_popup_hit(ev.x, ev.y); draw(); return
    elseif ev.type == "key" and ev.key then
      local k = ev.key
      if k == "\27" or k == "esc" or k == "Escape" then
        advance_calc_prompt(false); draw(); return
      elseif k == "\r" or k == "\n" or k == "enter" or k == "Enter" then
        advance_calc_prompt(true); draw(); return
      elseif k == "\8" or k == "\127" or k == "backspace" then
        calc_prompt_buf = calc_prompt_buf:sub(1, #calc_prompt_buf - 1)
      elseif k:match("^%d$") or k=="." or k=="-" or k=="+" then
        calc_prompt_buf = calc_prompt_buf .. k
      end
      draw(); return
    end
    return
  end

  if ev.type == "down" and ev.x and ev.y then
    if ev.y >= mem_btn.y and ev.y < mem_btn.y + mem_btn.h then
      local function hit(z)
        return ev.x >= z.x and ev.x < z.x + z.w
      end
      if hit(in_zone) then do_in(); soft_beep(); draw(); return
      elseif hit(out_zone) then do_out(); soft_beep(); draw(); return
      elseif hit(calc_zone) then do_calc(); soft_beep(); draw(); return end
    end

    if ev.x >= angle_lbl.x and ev.x < angle_lbl.x + angle_lbl.w and
       ev.y >= angle_lbl.y and ev.y < angle_lbl.y + angle_lbl.h then
      angle_deg = not angle_deg; soft_beep(); draw(); return
    end

    if ev.x >= dec_lbl.x and ev.x < dec_lbl.x + dec_lbl.w and
       ev.y >= dec_lbl.y and ev.y < dec_lbl.y + dec_lbl.h then
      popup_dec = true; soft_beep(); draw(); return
    end

    if ev.x >= prev_btn.x and ev.x < prev_btn.x + prev_btn.w and
       ev.y >= prev_btn.y and ev.y < prev_btn.y + prev_btn.h then
      press("@prev"); draw(); return
    end
    if ev.x >= next_btn.x and ev.x < next_btn.x + next_btn.w and
       ev.y >= next_btn.y and ev.y < next_btn.y + next_btn.h then
      press("@next"); draw(); return
    end

    if ev.y >= formula_y and ev.y < formula_y + FORMULA_H and
       ev.x >= RESULT_X and ev.x < RESULT_X + RESULT_W then
      caret = caret_from_formula_tap(ev.x)
      soft_beep(); draw(); return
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
    elseif k == "\27" or k == "esc" or k == "Escape" then
      calc_prompt = nil; calc_prompt_buf = ""
      clear_input()
    elseif k == "=" then insert_at_caret("=")
    elseif k:match("^%d$") or k=="." or k=="+" or k=="-" or k=="*"
        or k=="/" or k=="(" or k==")" or k=="^" or k=="%" or k=="!" or k==","
        or k==":" or k:match("^[a-zA-Z]$") then insert_at_caret(k) end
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
