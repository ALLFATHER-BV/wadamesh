-- MECP: write and read Mesh Emergency Communication Protocol messages.
-- A MECP message is plain text, MECP/<severity>/<codes> [extras], so it travels
-- over any channel and every reader with a code table sees it in their own
-- language. Pick a severity and the codes; the app adds the head count and your
-- position, shows the exact text, and posts it to the channel you choose.
-- Decode turns a MECP line back into words, and lines heard on your channels
-- while the app is open are listed decoded. Requires: sdk_ext (channel send).

local ui, sys, mesh, store = wada.ui, wada.sys, wada.mesh, wada.store
local C = ui.colors
local clear = ui.clear or function() end

local MAX_LEN    = 180   -- wada.mesh.send refuses longer text
local KEEP_HEARD = 20
local PAD = 6

local SEVERITIES = {}  -- {name, label} by severity, from 0
local CATS = {}        -- {id, name}, in file order
local CODES = {}       -- label by code
local CAT_CODES = {}   -- codes by category id, in file order

-- Not wada.json: firmware before beta_103 lacks it, and its tables lose the order of the file.
-- Skip wada.json.decode because it doesn't exist before beta_103.
-- https://github.com/mecp-org/MECP/blob/83f4a5279ff6bc684d8d270dc7090330df47261c/languages/en.json
local function load_codes()
  local pack = wada.fs.read("en.json")
  if not pack then return false end
  for sev, name, label in pack:gmatch('"(%d)":%s*{%s*"local":%s*"([^"]*)",%s*"label":%s*"([^"]*)"') do
    SEVERITIES[tonumber(sev)] = { name = name, label = label }
  end
  for id, name in pack:gmatch('"(%u)":%s*{%s*"name":%s*"([^"]*)"') do
    CATS[#CATS + 1] = { id = id, name = name }
    CAT_CODES[id] = {}
  end
  for code, label in pack:gmatch('"(%u%d%d)":%s*"([^"]*)"') do
    CODES[code] = label
    table.insert(CAT_CODES[code:sub(1, 1)], code)
  end
  return true
end

local app = {}
local W, H = 240, 240
local st = { sev = 3, codes = {}, pax = 0, gps = true, note = "", chan = nil }
local heard = {}         -- {from, raw, words, sev}, newest first, this session only
local screen             -- the builder of the screen on display
local cur_cat            -- the category open in the code picker

local function th(size) return ui.text_h and ui.text_h(size) or (size + 4) end
local function btn_h() return th(14) + 14 end
local function lines(text, width, size)
  return ui.text_lines and ui.text_lines(text, width, size) or 1
end

local function go(fn)
  screen = fn
  clear()
  fn()
end

-- ---- encode / decode -------------------------------------------------------

local function has_code(c)
  for i, v in ipairs(st.codes) do if v == c then return i end end
end

local function position()
  local f = sys.gps and sys.gps()
  if not f then return nil end
  return (string.format("%.4f,%.4f", f.lat, f.lon):gsub("(%.%d%d-)0+%f[%D]", "%1"))
end

-- MECP/<sev>/<codes> <lat>,<lon> <n>pax <note>
local function encode()
  local pos = st.gps and position()
  local parts = {}
  for _, c in ipairs(st.codes) do parts[#parts + 1] = c end
  if pos and not has_code("P05") then parts[#parts + 1] = "P05" end
  if pos then parts[#parts + 1] = pos end
  if st.pax > 0 then parts[#parts + 1] = st.pax .. "pax" end
  if st.note ~= "" then parts[#parts + 1] = st.note end
  return "MECP/" .. st.sev .. "/" .. table.concat(parts, " ")
end

local LINE_BREAKS = { "\n", "\f", "\r", "\u{85}", "\u{2028}", "\u{2029}" }

-- The sandbox has no utf8 library; this is its utf8.charpattern.
local UTF8_CHAR = "[\0-\x7F\xC2-\xFD][\x80-\xBF]*"

local function char_set(chars)
  local set = {}
  for char in chars:gmatch(UTF8_CHAR) do set[char] = true end
  return set
end

-- The §6.6 whitespace set, MECP v1.6.0 §6.1: the decode separators.
local WHITESPACE = char_set("\t \u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}"
  .. "\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{202F}\u{205F}\u{3000}")

local function skip_whitespace(s, pos)
  for char, after in s:gmatch("(" .. UTF8_CHAR .. ")()", pos) do
    if not WHITESPACE[char] then return pos end
    pos = after
  end
  return pos
end

local function trim_end(s)
  local last = 0
  for char, after in s:gmatch("(" .. UTF8_CHAR .. ")()") do
    if not WHITESPACE[char] then last = after - 1 end
  end
  return s:sub(1, last)
end

-- The severity, codes and free text (nil when there is none) of a MECP message,
-- or nil when text is not one: decoder preprocessing and the decode pattern of
-- MECP v1.6.0 §6.1.
local function parse(text)
  text = text:match("^(.-)\r?\n?$")
  for _, line_break in ipairs(LINE_BREAKS) do
    if text:find(line_break, 1, true) then return nil end
  end
  local sev, body = trim_end(text):match("^MECP/([0-3])/(.*)$")
  if not sev then return nil end

  local codes, pos = {}, 1
  while pos <= #body do
    local code, after = body:match("^(%u%d%d)()", pos)
    local next_token = code and skip_whitespace(body, after)
    if not code or (next_token == after and after <= #body) then break end
    codes[#codes + 1], pos = code, next_token
  end
  if #codes == 0 then return nil end
  return tonumber(sev), codes, pos <= #body and body:sub(pos) or nil
end

-- Boundary class B, MECP v1.5.0 §6.1 rule 4.
local BOUNDARY = char_set("\t\n\f\r ,.;:!?'\"()[]{}"
    .. "\u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}"
    .. "\u{2008}\u{2009}\u{200A}\u{202F}\u{205F}\u{3000}\u{60C}\u{61B}\u{61F}\u{6D4}"
    .. "\u{AB}\u{BB}\u{2013}\u{2014}\u{2018}\u{2019}\u{201A}\u{201B}\u{201C}\u{201D}\u{2026}"
    .. "\u{3001}\u{3002}\u{300C}\u{300D}\u{300E}\u{300F}\u{3010}\u{3011}"
    .. "\u{FF01}\u{FF08}\u{FF09}\u{FF0C}\u{FF0E}\u{FF1A}\u{FF1B}\u{FF1F}")

-- Compares digits because the device's 32-bit floats round 90.000001 to 90.
local function within(number, limit)
  local whole, fraction = number:match("(%d+)%.(%d+)")
  whole = tonumber(whole)
  return whole < limit or (whole == limit and not fraction:find("[1-9]"))
end

local GPS = {
  pattern = "^[+-]?%d+%.%d+, ?[+-]?%d+%.%d+()",
  words = function(token)
    local lat, lon = token:match("^(.-), ?(.*)$")
    return within(lat, 90) and within(lon, 180) and "at " .. token
  end,
}
local TIMESTAMP = {
  pattern = "^@%d%d?:?%d%d()",
  words = function(token)
    local hour, minute = token:match("^@(%d%d?):?(%d%d)$")
    return tonumber(hour) < 24 and tonumber(minute) < 60
       and string.format("at %02d:%s", tonumber(hour), minute)
  end,
}
local PERSON_COUNT = {
  pattern = "^%d+ ?[Pp][Aa][Xx]()",
  words = function(token, before)
    local number = token:match("^%d+")
    local count = number:match("[1-9]%d*")
    local is_fraction = before:find("%d[.,]$")
    local hour = before:match("(%d+):$")
    local is_clock_minute = hour and #hour <= 2 and tonumber(hour) < 24 and number:find("^[0-5]%d$")
    return count and not is_fraction and not is_clock_minute and count .. " people"
  end,
}

-- The position after the first boundary at or after pos, or nil.
local function next_start(s, pos)
  for char, after in s:gmatch("(" .. UTF8_CHAR .. ")()", pos) do
    if BOUNDARY[char] then return after end
  end
end

local function ends_at(s, pos)
  return pos > #s or BOUNDARY[s:match("^" .. UTF8_CHAR, pos)]
end

-- The convention's first valid value in text: where it starts and ends, and its words.
local function find_value(text, convention)
  local first = 1
  while first do
    local after = text:match(convention.pattern, first)
    if after and ends_at(text, after) then
      local words = convention.words(text:sub(first, after - 1), text:sub(1, first - 1))
      if words then return first, after, words end
      first = after   -- MECP v1.5.0 §6.1 rule 6: never look for a value inside a rejected one
    end
    if convention.first_token_only then return end
    first = next_start(text, first)
  end
end

local function has_private_use_code(codes)
  for _, code in ipairs(codes) do
    if code:find("^U") then return true end
  end
end

-- The app shows none of these, but claims them so the values after them read right.
-- Each pattern takes the whole run of the characters its value may hold: none of
-- them is a boundary, so a shorter match could never end at one.
local MAX_APP_DESIGNATOR = 32
local APP_DESIGNATOR = {
  pattern = "^[a-z][a-z0-9-]*()",
  first_token_only = true,
  in_scope = has_private_use_code,
  words = function(token) return #token <= MAX_APP_DESIGNATOR and token end,
}
local LANGUAGE = {
  pattern = "^@[A-Za-z0-9_-]+()",
  words = function(token)
    local primary, subtags = token:match("^@([A-Za-z]+)(.*)$")
    local leftover = subtags and subtags:gsub("[-_]([A-Za-z0-9]+)", function(subtag)
      if #subtag >= 2 and #subtag <= 8 then return "" end
    end)
    return primary and #primary >= 2 and #primary <= 3 and leftover == "" and token
  end,
}
local MAX_CALLSIGN = 12
local CALLSIGN = {
  pattern = "^~[A-Za-z0-9/]+()",
  words = function(token)
    local valid = #token - 1 <= MAX_CALLSIGN and not token:find("^~/") and not token:find("//", 1, true) and not token:find("/$")
    return valid and token
  end,
}
local REFERENCE = {
  pattern = "^#[A-Za-z0-9_-]+()",
  words = function(token) return not token:find("^#[-_]") and not token:find("[-_]$") and token end,
}

-- MECP v1.6.0 §6.1 rule 5 order, up to the person count, the last value the app reads.
local CONVENTIONS = { APP_DESIGNATOR, GPS, TIMESTAMP, LANGUAGE, CALLSIGN, REFERENCE, PERSON_COUNT }

-- Each convention's value in the free text, as {first, after, words}, in convention order.
-- Searches a copy with claimed values blanked: MECP v1.6.0 §6.1 rule 6 reads claimed
-- characters as spaces, so @1430,4pax is 4 people at 14:30.
local function claim_values(freetext, codes)
  local blanked, values = freetext, {}
  for _, convention in ipairs(CONVENTIONS) do
    local first, after, words
    if not convention.in_scope or convention.in_scope(codes) then
      first, after, words = find_value(blanked, convention)
    end
    if first then
      blanked = blanked:sub(1, first - 1) .. (" "):rep(after - first) .. blanked:sub(after)
      values[#values + 1] = { first = first, after = after, words = words }
    end
  end
  return values
end

local function with_words(freetext, codes)
  local values = claim_values(freetext, codes)
  table.sort(values, function(a, b) return a.first > b.first end)
  for _, value in ipairs(values) do
    freetext = freetext:sub(1, value.first - 1) .. value.words .. freetext:sub(value.after)
  end
  return freetext
end

-- Words for a MECP line, or nil when it is not one. Unknown codes stay as they are.
local function decode(text)
  local sev, codes, freetext = parse(tostring(text or ""))
  if not sev then return nil end
  if freetext then freetext = with_words(freetext, codes) end

  local words = {}
  for _, code in ipairs(codes) do
    words[#words + 1] = CODES[code] or code
  end
  local s = SEVERITIES[sev].name .. ": " .. table.concat(words, ", ")
  if freetext then s = s .. ' "' .. freetext .. '"' end
  return s, sev
end

-- ---- screens ---------------------------------------------------------------

local compose, pick_severity, pick_category, pick_codes, pick_channel, confirm_mayday, show_heard

local function title(text)
  ui.label(text, PAD, PAD, 14, C.text)
  return PAD + th(14) + 6
end

local function list_screen(heading)
  ui.scroll(false)
  local top = title(heading)
  return ui.list(PAD, top, W - 2 * PAD, H - top - PAD)
end

local function do_send()
  if #st.codes == 0 then sys.toast("Pick at least one code", 1500) return end
  if not st.chan then go(pick_channel) return end
  local text = encode()
  if #text > MAX_LEN then sys.toast("Too long: " .. #text .. " of " .. MAX_LEN, 2000) return end
  local ok, err, wait = mesh.send(st.chan, text)
  if ok then
    sys.toast("Sent to " .. st.chan, 1500)
  elseif err == "rate limited" then
    sys.toast("Sent too often, wait " .. tostring(wait or "a few") .. " s", 2500)
  else
    sys.toast("Not sent: " .. tostring(err), 2500)
  end
end

compose = function()
  ui.scroll(true)
  local bw, bh = W - 2 * PAD, btn_h()
  local half = math.floor((bw - PAD) / 2)
  local y = PAD

  ui.button("Severity: " .. SEVERITIES[st.sev].name, PAD, y, bw, bh, function() go(pick_severity) end)
  y = y + bh + 4
  ui.button(#st.codes == 0 and "Pick codes" or ("Codes: " .. #st.codes), PAD, y, bw, bh,
            function() go(pick_category) end)
  y = y + bh + 4
  if #st.codes > 0 then
    local names = {}
    for _, c in ipairs(st.codes) do names[#names + 1] = c .. " " .. (CODES[c] or "") end
    local text = table.concat(names, "\n")
    local l = ui.label(text, PAD, y, 12, C.sub)
    l:width(bw)
    y = y + lines(text, bw, 12) * th(12) + 4
  end
  ui.button("People: " .. (st.pax > 0 and st.pax or "-"), PAD, y, half, bh, function()
    ui.input("How many people", st.pax > 0 and tostring(st.pax) or "", function(t)
      if t then st.pax = math.max(0, math.min(999, math.floor(tonumber(t) or 0))) end
      go(compose)
    end)
  end)
  ui.button("Position: " .. (st.gps and "on" or "off"), PAD + half + PAD, y, half, bh, function()
    st.gps = not st.gps
    go(compose)
  end)
  y = y + bh + 4
  ui.button(st.note == "" and "Add a note" or ("Note: " .. st.note), PAD, y, bw, bh, function()
    ui.input("Note (plain words)", st.note, function(t)
      if t then st.note = t:gsub("[\r\n]", " "):gsub("^%s+", ""):gsub("%s+$", "") end
      go(compose)
    end)
  end)
  y = y + bh + 4
  ui.button("Channel: " .. (st.chan or "pick one"), PAD, y, bw, bh, function() go(pick_channel) end)
  y = y + bh + 6

  local text = encode()
  local too_long = #text > MAX_LEN
  local pv = ui.label(text, PAD, y, 14, too_long and C.bad or (st.sev == 0 and C.bad or C.accent))
  pv:width(bw)
  y = y + lines(text, bw, 14) * th(14) + 2
  if st.gps and not position() then
    ui.label("No GPS fix: sent without a position", PAD, y, 12, C.sub)
    y = y + th(12) + 2
  end
  y = y + 4

  ui.button(st.sev == 0 and "Send MAYDAY" or "Send", PAD, y, half, bh, function()
    if st.sev == 0 then go(confirm_mayday) else do_send() end
  end)
  ui.button("Decode", PAD + half + PAD, y, half, bh, function()
    ui.input("MECP text", "MECP/", function(t)
      if t then
        local words, sev = decode(t)
        if words then
          table.insert(heard, 1, { from = "Decoded", raw = t, words = words, sev = sev })
          while #heard > KEEP_HEARD do table.remove(heard) end
          go(show_heard)
          return
        end
        sys.toast("Not a MECP message", 1500)
      end
      go(compose)
    end)
  end)
  y = y + bh + 4
  ui.button("Heard (" .. #heard .. ")", PAD, y, half, bh, function() go(show_heard) end)
  ui.button("Start over", PAD + half + PAD, y, half, bh, function()
    st.sev, st.codes, st.pax, st.note = 3, {}, 0, ""
    go(compose)
  end)
end

pick_severity = function()
  local l = list_screen("Severity")
  for s = 0, 3 do
    local i = l:add(SEVERITIES[s].label, function() st.sev = s; go(compose) end)
    if s == 0 then l:color(i or (s + 1), C.bad) end
  end
  l:select(st.sev + 1)
end

pick_category = function()
  local l = list_screen("Codes: pick a category")
  l:add("Done", function() go(compose) end)
  for _, cat in ipairs(CATS) do
    local n = 0
    for _, c in ipairs(st.codes) do if c:sub(1, 1) == cat.id then n = n + 1 end end
    local i = l:add(cat.id .. "  " .. cat.name .. (n > 0 and ("  (" .. n .. ")") or ""), function()
      cur_cat = cat
      go(pick_codes)
    end)
    if n > 0 and i then l:color(i, C.accent) end
  end
end

pick_codes = function()
  local l = list_screen(cur_cat.name)
  l:add("Back", function() go(pick_category) end)
  for _, code in ipairs(CAT_CODES[cur_cat.id] or {}) do
    local function text() return (has_code(code) and "[x] " or "[ ] ") .. code .. " " .. CODES[code] end
    local i
    i = l:add(text(), function()
      local at = has_code(code)
      if at then table.remove(st.codes, at) else st.codes[#st.codes + 1] = code end
      if i then
        l:set(i, text())
        l:color(i, has_code(code) and C.accent or C.text)
      end
    end)
    if i and has_code(code) then l:color(i, C.accent) end
  end
end

pick_channel = function()
  local chans = mesh.channels and mesh.channels() or {}
  local l = list_screen("Post to channel")
  if #chans == 0 then l:add("No channels on this device", function() go(compose) end) return end
  for _, name in ipairs(chans) do
    local i = l:add(name, function()
      st.chan = name
      store.set("chan", name)
      go(compose)
    end)
    if name == st.chan and i then l:select(i) end
  end
end

confirm_mayday = function()
  ui.scroll(true)
  local bw, bh = W - 2 * PAD, btn_h()
  local y = title("Send a MAYDAY?")
  local msg = "A MAYDAY asks everyone who hears it for immediate help. It goes to "
           .. tostring(st.chan or "the channel you pick") .. " as:\n" .. encode()
  local l = ui.label(msg, PAD, y, 12, C.text)
  l:width(bw)
  y = y + lines(msg, bw, 12) * th(12) + 8
  ui.button("Send MAYDAY", PAD, y, bw, bh, function() do_send(); go(compose) end)
  y = y + bh + 4
  ui.button("Cancel", PAD, y, bw, bh, function() go(compose) end)
end

show_heard = function()
  ui.scroll(true)
  local bw, bh = W - 2 * PAD, btn_h()
  local y = PAD
  ui.button("Back", PAD, y, bw, bh, function() go(compose) end)
  y = y + bh + 6
  if #heard == 0 then
    local t = "Nothing yet. MECP messages on your channels show up here, decoded, while this app is open."
    local l = ui.label(t, PAD, y, 12, C.sub)
    l:width(bw)
    return
  end
  for _, h in ipairs(heard) do
    local head = h.from .. ": " .. h.words
    local l = ui.label(head, PAD, y, 12, h.sev == 0 and C.bad or C.text)
    l:width(bw)
    y = y + lines(head, bw, 12) * th(12)
    local r = ui.label(h.raw, PAD, y, 12, C.sub)
    r:width(bw)
    y = y + lines(h.raw, bw, 12) * th(12) + 8
  end
end

-- ---- lifecycle -------------------------------------------------------------

function app.on_message(m)
  if not next(CODES) then return end
  local words, sev = decode(m.text)
  if not words then return end
  local from = tostring(m.sender or "?")
  if m.channel then from = m.channel .. ", " .. from end
  table.insert(heard, 1, { from = from, raw = tostring(m.text), words = words, sev = sev })
  while #heard > KEEP_HEARD do table.remove(heard) end
  if sev == 0 then sys.toast(from .. ": " .. words, 5000) end
  -- MECP traffic is rare, so a rebuild is cheap: the list grows, or the Heard
  -- count on the compose screen moves.
  if screen == show_heard or screen == compose then go(screen) end
end

function app.on_open(w, h)
  W, H = w, h
  if not mesh.send then
    local l = ui.label("MECP needs a board with the extended app SDK (it posts to channels).",
                       PAD, PAD, 14, C.text)
    l:width(W - 2 * PAD)
    return
  end
  if not next(CODES) and not load_codes() then
    local l = ui.label("Code table missing: reinstall MECP from the Store.", PAD, PAD, 14, C.text)
    l:width(W - 2 * PAD)
    return
  end
  local saved = store.get("chan")
  local chans = mesh.channels and mesh.channels() or {}
  for _, name in ipairs(chans) do
    if name == saved then st.chan = name end
  end
  if not st.chan then
    for _, name in ipairs(chans) do
      if not st.chan and name:lower():find("emergency", 1, true) then st.chan = name end
    end
  end
  go(compose)
end

function app.on_close() end

return app
