-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- enigma.lua: a chat for a PRIVATE channel, enciphered on an Enigma M3. Each message shows the letters
-- that came over the air and, under them, what your machine makes of them.
--
-- For fun, not for secrets: Enigma was broken in the 1940s. What keeps a message private is the
-- channel's own encryption. Public, #hashtag and test channels are never used.
--
-- The machine: rotors I to VIII, reflectors B and C, ring settings, up to 13 plug leads, and the real
-- double step. Everyone needs the same setup: type the same key word in Menu > Machine setup, or
-- set each part by hand. The 3-letter setup code shows whether two machines match.
--
-- One message is one mesh line:   [EN1] a3f9c2 KQP WZA UHL BDZGOWCXLT ~1b2c
--   id, setup code, start position, message key (enciphered from that position), text, check code
-- The message key is new and random every time, as operators did from 1940. MeshCore caps
-- "YourName: text" at 160 characters, so the counter shows how many letters are left.
-- Enigma has only A to Z. Space goes as X; X, Q, figures and . , ? ' ! / - : @ + & ( ) " go as Q and a letter,
-- so they take two letters and come back exactly.
--
-- Keys: just type, OK/Enter sends, Backspace deletes. Up/Down pick a message, OK opens it. With no touch
-- screen: right is the menu. Touch: tap a message to open it, tap the box and type (no real keys: a typing window).
-- Permissions: the firmware never asks about "Read channel messages": turn it on in Settings > App
-- permissions > Enigma. The app says so when you pick a channel, and in the chat until it hears a line. "Post to channels as me" is asked on the first Send. The app hears the
-- channel only while it's OPEN; for a line that came while it was closed: Menu > Paste a message.
-- Kept on this device: chat.txt.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local fs = wada.fs
local C = ui.colors
local caps = sys.caps()
local TOUCH = caps.touch ~= false
local KEYS = caps.keyboard or not TOUCH    -- real keys: you type straight into the box
local floor, min, max = math.floor, math.min, math.max

-- Touch without app.on_tap (firmware beta_112 and older): build the tap from "down" and "up", fire it
-- on the next tick, only on the screen it began on, and not for an OK or trackball click.
local tapfb = { on = TOUCH and not caps.tap, enter = -1e9 }
local function tap_input(ev, scr)
  if not tapfb.on then return false end
  local t = ev.type
  if t == "down" then
    tapfb.down = (ev.x and ev.y) and { x = ev.x, y = ev.y, scr = scr } or nil
    return true
  elseif t == "up" then
    local p = tapfb.down
    tapfb.down = nil
    if p and sys.millis() - tapfb.enter > 300 then
      local ux, uy = ev.x or p.x, ev.y or p.y
      if math.abs(ux - p.x) <= 12 and math.abs(uy - p.y) <= 12 then tapfb.fire = p end
    end
    return true
  elseif t == "swipe" then tapfb.down = nil
  elseif t == "key" and ev.key == "enter" then tapfb.enter = sys.millis(); tapfb.fire = nil end
  return false
end
local function tap_tick(scr)
  local f = tapfb.fire
  if not f then return end
  tapfb.fire = nil
  if f.scr == scr and app.on_tap then app.on_tap({ type = "tap", x = f.x, y = f.y }) end
end

-- ---------- look: Meshlog's chat ----------
local BG, PANEL, MINE, OTHER = 0x0D121B, 0x060A18, 0x17324A, 0x1B2230
local GOLD, CYAN, WHITE, GREY, WARN = 0xFFC94A, 0x5FD7E8, 0xFFFFFF, 0x8A919C, 0xFF6B6B
local PALETTE = { 0xFF6B6B, 0x4DD07A, 0x5AA9FF, 0xFFC94A, 0xC58BFF, 0xFF9F5A, 0x3DD6C6, 0xFF7FC4 }
local LISTBG = C.panel or 0x16191F
local CHAT_MAX, SEEN_MAX = 30, 120
local CHAT_FILE, TAG = "chat.txt", "[EN1] "
local WIRE_MAX = 160                      -- MeshCore's cap on "Name: text"
local OVERHEAD = 31                       -- everything in a line except the enciphered text

-- ---------- the machine ----------
local ROTORS = {
  { "I", "EKMFLGDQVZNTOWYHXUSPAIBRCJ", "Q" }, { "II", "AJDKSIRUXBLHWTMCQGZNPYFVOE", "E" },
  { "III", "BDFHJLCPRTXVZNYEIWGAKMUSQO", "V" }, { "IV", "ESOVPZJAYQUIRHXLNFTGKDCMWB", "J" },
  { "V", "VZBRGITYUPSDNHLXAWMJQOFECK", "Z" }, { "VI", "JPGVOUMFYQBENHZRDKASXLICTW", "ZM" },
  { "VII", "NZJHGRCXMYSWBOUFAIVLPEKQDT", "ZM" }, { "VIII", "FKQHTLXOCBJSPDZRAMEWNIUYGV", "ZM" },
}
local REFLECTORS = { B = "YRUHQSLDPXNGOKMIEBFZCWVJAT", C = "FVPJIAOYEDRZXWGCTKUQSBNMHL" }

-- the setup everyone shares, and the wheels built from it
local setup = { ref = "B", rot = { 1, 2, 3 }, ring = { 0, 0, 0 }, plugs = "" }
local wheel = {}                          -- 1 left, 2 middle, 3 right: { fwd, back, notch }
local mirror, plug = {}, {}
local code = "AAA"                        -- the setup code

local function letter(n) return string.char(65 + n) end
local function num(s, i) return s:byte(i) - 65 end

local function hash2(s)
  local h1, h2 = 7, 11
  for i = 1, #s do
    local b = s:byte(i)
    h1 = (h1 * 131 + b) % 65521
    h2 = (h2 * 137 + b + h1) % 65519
  end
  return h1, h2
end

local function plug_pairs(s)                                -- "ab CD" -> "AB CD", or nil and why
  local used, out = {}, {}
  s = s:upper():gsub("[^A-Z]", "")
  if #s % 2 == 1 then return nil, "Letters go in pairs, like AB CD" end
  for i = 1, #s, 2 do
    local a, b = s:sub(i, i), s:sub(i + 1, i + 1)
    if a == b or used[a] or used[b] then return nil, "Each letter can be used once" end
    used[a], used[b] = true, true
    out[#out + 1] = a < b and a .. b or b .. a
  end
  table.sort(out)
  return table.concat(out, " ")
end

local function rings_text() return letter(setup.ring[1]) .. " " .. letter(setup.ring[2]) .. " " .. letter(setup.ring[3]) end
local function rotors_text()
  return ROTORS[setup.rot[1]][1] .. " " .. ROTORS[setup.rot[2]][1] .. " " .. ROTORS[setup.rot[3]][1]
end

local function build()                                      -- after any change to the setup
  for i = 1, 3 do
    local r = ROTORS[setup.rot[i]]
    local w = { fwd = {}, back = {}, notch = {} }
    for k = 0, 25 do
      local o = num(r[2], k + 1)
      w.fwd[k], w.back[o] = o, k
    end
    for k = 1, #r[3] do w.notch[num(r[3], k)] = true end
    wheel[i] = w
  end
  for k = 0, 25 do mirror[k] = num(REFLECTORS[setup.ref], k + 1); plug[k] = k end
  for a, b in setup.plugs:gmatch("(%u)(%u)") do
    plug[num(a, 1)], plug[num(b, 1)] = num(b, 1), num(a, 1)
  end
  local a, b = hash2(setup.ref .. " " .. rotors_text() .. " " .. rings_text() .. " " .. setup.plugs)
  code = letter(a % 26) .. letter(b % 26) .. letter((a // 26 + b // 26) % 26)
end

local function step(p)                                      -- p = { left, middle, right }: turns before each letter
  if wheel[2].notch[p[2]] then                              -- the double step: the middle rotor takes the left with it
    p[2] = (p[2] + 1) % 26
    p[1] = (p[1] + 1) % 26
  elseif wheel[3].notch[p[3]] then p[2] = (p[2] + 1) % 26 end
  p[3] = (p[3] + 1) % 26
end

local function encipher(c, p)                               -- one letter 0..25, turning the rotors at p
  step(p)
  c = plug[c]
  for i = 3, 1, -1 do
    local o = p[i] - setup.ring[i]
    c = (wheel[i].fwd[(c + o) % 26] - o) % 26
  end
  c = mirror[c]
  for i = 1, 3 do
    local o = p[i] - setup.ring[i]
    c = (wheel[i].back[(c + o) % 26] - o) % 26
  end
  return plug[c]
end

local function place(s) return { num(s, 1), num(s, 2), num(s, 3) } end
local function run_text(s, p)
  local out = ""
  for i = 1, #s do out = out .. letter(encipher(num(s, i), p)) end
  return out
end

-- a whole setup from one word: the same word gives the same machine everywhere
local function from_word(w)
  w = w:upper():gsub("[^A-Z0-9]", "")
  if #w < 4 then return false end
  local a, b = hash2("ENIGMA " .. w)
  local function rnd(n)
    a = (a * 131 + b + 7) % 65521
    b = (b * 137 + a + 3) % 65519
    return (a ~ b) % n
  end
  for _ = 1, 16 do rnd(2) end
  local pool = { 1, 2, 3, 4, 5, 6, 7, 8 }
  local rot = {}
  for i = 1, 3 do rot[i] = table.remove(pool, rnd(#pool) + 1) end
  local abc, pairs_ = {}, ""
  for i = 0, 25 do abc[i + 1] = letter(i) end
  local ring = { rnd(26), rnd(26), rnd(26) }
  for _ = 1, 10 do
    pairs_ = pairs_ .. table.remove(abc, rnd(#abc) + 1) .. table.remove(abc, rnd(#abc) + 1)
  end
  setup = { ref = rnd(2) == 0 and "B" or "C", rot = rot, ring = ring, plugs = plug_pairs(pairs_) }
  return true
end

local function setup_text()                                 -- for the store: "sB123AAA" and the plugs
  return "s" .. setup.ref .. setup.rot[1] .. setup.rot[2] .. setup.rot[3]
    .. rings_text():gsub(" ", "") .. " " .. setup.plugs
end
local function setup_read(s)
  local r, a, b, c, g, p = tostring(s):match("^s([BC])([1-8])([1-8])([1-8])(%u%u%u) ?(.*)$")
  if not r or a == b or b == c or a == c then return end
  local pl = plug_pairs(p)
  if not pl then return end
  setup = { ref = r, rot = { math.tointeger(tonumber(a)), math.tointeger(tonumber(b)), math.tointeger(tonumber(c)) }, ring = place(g), plugs = pl }
end

-- ---------- letters only: how other characters travel ----------
local OUT, BACK = { [" "] = "X", X = "QX", Q = "QQ" }, { X = "X", Q = "Q" }
for i = 1, 24 do                                            -- Q then: A..J figures, then punctuation
  local ch, l = ("1234567890.,?'!/-:@+&()\""):sub(i, i), ("ABCDEFGHIJKLMNOPRSTUVWYZ"):sub(i, i)
  OUT[ch], BACK[l] = "Q" .. l, ch
end
local function letters_for(ch) return OUT[ch] or (ch:match("^%u$") and ch) end
local function read_back(s)                                
  local out, esc = "", false
  for i = 1, #s do
    local ch = s:sub(i, i)
    if esc then out = out .. (BACK[ch] or "?"); esc = false
    elseif ch == "Q" then esc = true
    else out = out .. (ch == "X" and " " or ch) end
  end
  return out
end

-- ---------- state ----------
local W, H = 320, 216
local view = "chat"
local cv, list
local btns = {}                           -- buttons are drawn: { t, x, y, w, h, fn }
local chan                                -- the group's private channel, or nil
local me = { tag = "000", n = 0 }
-- { id, ts, from, w = "KQP WZA UHL LETTERS", text once deciphered, new, me, wait, failed }, oldest first
local chat = {}
local bot, sel, top_vis, dirty = 0, nil, 1, true      -- the message at the bottom, and the one picked
local seen, seen_order = {}, {}
local dirty_file, file_ms = false, 0
local outbox, out_next_ms, out_denied_said = {}, 0, -1e9       -- { line, m = its chat message }
local heard, send_state = false, "untried"
local widget_key
local pending_ok, ok_ms = false, -1e9
local focus = false                       -- you tapped the message box: it shows a cursor
local draft, limit = "", 100              -- what you're typing, and how many enciphered letters fit
local draw_chat, open_chat, open_item, open_menu, open_chan, open_help, open_setup, open_guide, open_read, sync_input

local function clean(s, n)
  s = tostring(s or ""):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s:sub(1, n)
end

local function toast(m) if sys.toast then sys.toast(m) end end

local function room()                                       -- enciphered letters that fit after "Name: "
  local nm = ""
  if mesh and mesh.self then
    local ok, s = pcall(mesh.self)
    if ok and type(s) == "table" and type(s.name) == "string" then nm = s.name end
  end
  return max(50, min(160, WIRE_MAX - #nm - 2) - OVERHEAD)
end

-- ---------- writing a message ----------
local function random3()
  return letter(sys.random(0, 25)) .. letter(sys.random(0, 25)) .. letter(sys.random(0, 25))
end
local function as_letters(s)                                -- the text as the machine takes it
  local out = ""
  for ch in s:gmatch(".") do out = out .. (letters_for(ch) or "") end
  return out
end
local function type_text(s)                                 -- adds to the draft; false: no room, nil: can't be sent
  local n, all = #as_letters(draft), true
  for ch in s:upper():gmatch(".") do
    local l = letters_for(ch)
    if not l then all = nil
    elseif n + #l > limit then return false
    elseif ch ~= " " or draft ~= "" then draft = draft .. ch; n = n + #l end
  end
  return all
end

-- ---------- lines ----------
local function sig(body)                                    -- a check code, not a secret
  local a, b = hash2(body)
  return string.format("%04x", (a ~ b) & 0xFFFF)
end
local function make_line(text)                              -- line, id, and the part the chat keeps
  me.n = (me.n + 1) % 4096
  store.set("n", tostring(me.n))
  local id = me.tag .. string.format("%03x", me.n)
  local ground, key = random3(), random3()                  -- a fresh message key every time
  local body = TAG .. id .. " " .. code .. " " .. ground .. " " .. run_text(key, place(ground)) .. " " .. run_text(as_letters(text), place(key))
  return body .. " ~" .. sig(body), id, body:sub(14)
end
local function parse_line(t)                                -- { id, w }, or nil and a reason
  local at = type(t) == "string" and t:find(TAG, 1, true)   -- tolerate anything in front of it
  if not at then return nil, "That isn't an Enigma message" end
  local body, chk = t:sub(at):match("^(.-) ~(%x%x%x%x)%s*$")
  if not body then return nil, "The end is missing: it was cut short" end
  if chk:lower() ~= sig(body) then return nil, "Check code wrong: a letter was changed" end
  local id, w = body:match("^%[EN1%] (%x%x%x%x%x%x) (%u%u%u %u%u%u %u%u%u %u+)$")
  if not id or #w > 12 + 160 then return nil, "Garbled" end
  return { id = id:lower(), w = w }
end

-- ---------- the chat and its file ----------
local function join(t, a, b)                                -- in halves: table.concat can run out of memory needlessly
  a, b = a or 1, b or #t
  if a >= b then return t[a] or "" end
  local m = (a + b) // 2
  return join(t, a, m) .. "\n" .. join(t, m + 1, b)
end
local function mark_seen(id)
  if seen[id] then return end
  seen[id] = true
  seen_order[#seen_order + 1] = id
  while #seen_order > SEEN_MAX do seen[table.remove(seen_order, 1)] = nil end
end
local function now_s() return (sys.epoch and sys.epoch()) or 0 end
local function touch_chat() dirty, dirty_file = true, true end
local function load_chat()                                  -- "M id kind ts from<TAB>line<TAB>text", "S id" for ids handled
  local data = fs and fs.read and fs.read(CHAT_FILE)        -- kind: n new, r read, m mine, f mine but never sent
  if not data then return end
  for l in data:gmatch("[^\n]+") do
    local id, k, ts, from, w, text = l:match("^M (%x+) ([nrmf]) (%d+) ([^\t]*)\t(%u%u%u %u%u%u %u%u%u %u+)\t(.*)$")
    if id and #chat < CHAT_MAX then
      chat[#chat + 1] = { id = id, ts = math.tointeger(tonumber(ts)) or 0, from = from, w = w, text = text ~= "" and text or nil,
        new = k == "n" or nil, me = k == "m" or k == "f" or nil, failed = k == "f" or nil }
      mark_seen(id)
    else
      local s = l:match("^S (%x+)$")
      if s then mark_seen(s) end
    end
  end
  bot = #chat
end
local function chat_text()
  local out, here = {}, {}
  for _, e in ipairs(chat) do
    local k = e.me and ((e.wait or e.failed) and "f" or "m") or e.new and "n" or "r"
    out[#out + 1] = "M " .. e.id .. " " .. k .. " " .. e.ts .. " " .. e.from .. "\t" .. e.w .. "\t" .. (e.text or "")
    here[e.id] = true
  end
  for _, id in ipairs(seen_order) do if not here[id] then out[#out + 1] = "S " .. id end end
  return join(out) .. "\n"
end
local function save_files()
  if not dirty_file or not (fs and fs.write) then return end
  local now = sys.millis()
  if now - file_ms < 1200 then return end                   -- one write a second at most
  file_ms = now
  if fs.write(CHAT_FILE, chat_text()) then dirty_file = false end
end
local function count_new()
  local n = 0
  for _, e in ipairs(chat) do if e.new then n = n + 1 end end
  return n
end
local function add_chat(m)
  mark_seen(m.id)
  local follow = bot >= #chat                               -- stay put if you've scrolled up to read
  chat[#chat + 1] = m
  if follow or m.me then bot = #chat end
  if #chat > CHAT_MAX then
    table.remove(chat, 1)
    bot = max(1, bot - 1)
    if sel then sel = sel > 1 and sel - 1 or nil end
  end
  touch_chat()
end
local function find_item(id) for i, e in ipairs(chat) do if e.id == id then return i, e end end end

-- ---------- the group channel: private ones only ----------
local function chan_ok(c)
  if type(c) ~= "string" or c == "" then return false end
  local n = c:lower()
  return n ~= "public" and n:sub(1, 1) ~= "#" and not n:find("test", 1, true)
end
local function private_channels()
  local out = {}
  for _, c in ipairs(mesh and mesh.channels and mesh.channels() or {}) do if chan_ok(c) then out[#out + 1] = c end end
  return out
end
local function settle_channel()                             -- keeps your pick if it's still there; never picks for you
  for _, c in ipairs(private_channels()) do if c == chan then return end end
  if chan then chan = nil; store.set("chan", "") end
end

-- ---------- sending and receiving ----------
local function drop_first(why)                              -- the first line in the queue won't be sent
  local o = table.remove(outbox, 1)
  o.m.wait, o.m.failed = nil, true
  touch_chat()
  toast(why)
end
local function outbox_stop() while #outbox > 0 do drop_first("Not sent: the channel changed") end end
local function pump_outbox(now)
  if #outbox == 0 or now < out_next_ms then return end
  if not (mesh and mesh.send) then drop_first("This firmware can't send"); return end
  if not chan_ok(chan) then drop_first("No group channel: nothing sent"); return end
  local ok, err, wait = mesh.send(chan, outbox[1].line)
  if ok then
    table.remove(outbox, 1).m.wait = nil
    touch_chat()
    out_next_ms = now + 5200
    send_state = "ok"
  elseif err == "permission requested" or err == "permission denied" then
    -- the first send raises the Allow prompt and fails; keep the message and try again
    send_state = err == "permission requested" and "asking" or (send_state == "asking" and "asking" or "denied")
    out_next_ms = now + 3000
    if now - out_denied_said > 20000 then
      out_denied_said = now
      toast(err == "permission requested" and "Tap Allow to let Enigma post" or "Not allowed: Settings > App permissions")
    end
  elseif err == "duplicate" or err == "bad length" or err == "no such channel" then
    drop_first(err == "duplicate" and "Already sent that one" or err == "bad length" and "Too long to send" or "That channel is gone")
  else out_next_ms = now + (tonumber(wait) or 5) * 1000 + 200 end      -- too fast or rate limited: wait
end

function app.on_message(m)
  if not m or m.kind ~= "channel" or type(m.text) ~= "string" then return end
  if not chan or m.channel ~= chan then return end
  if not heard then heard, dirty = true, true; store.set("heard", "y") end
  local p = parse_line(m.text)
  if not p or seen[p.id] then return end                    -- chat, a bad line, a repeat, or our own
  local from = clean(m.sender, 20)
  if from == "" then from = "?" end
  add_chat({ id = p.id, ts = now_s(), from = from, w = p.w, new = true })
  if sys.beep then sys.beep() end
  if view ~= "chat" then toast("Message from " .. from) end
end

-- One message a tick, so a new key word never costs too much at once: anything this setup can read
local function decipher_step()
  for _, e in ipairs(chat) do
    if not e.text and e.w:sub(1, 3) == code then
      local key = run_text(e.w:sub(9, 11), place(e.w:sub(5, 7)))
      e.text, e.lines = read_back(run_text(e.w:sub(13), place(key))), nil
      touch_chat()
      return
    end
  end
end

-- ---------- drawing helpers ----------
local function fit(s, w, size)                              -- the start of a text that fits
  if ui.text_w(s, size) <= w then return s end
  local lo, hi = 0, #s
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if ui.text_w(s:sub(1, mid) .. "..", size) <= w then lo = mid else hi = mid - 1 end
  end
  return s:sub(1, lo) .. ".."
end
local function tail(s, w, size)                             -- the end of one
  s = s:sub(-70)
  while #s > 0 and ui.text_w(s, size) > w do s = s:sub(2) end
  return s
end
local function groups(s) return (s:gsub("(%u%u%u%u%u)", "%1 ")) end
local function mid_text(x, y, s, col, size) cv:text(x - ui.text_w(s, size) // 2, y, s, col, size) end

local function draw_btns()
  for _, b in ipairs(btns) do
    cv:rect(b.x, b.y, b.w, b.h, 0x2A323C, true, 6)
    cv:rect(b.x, b.y, b.w, b.h, 0x46515F, false, 6)
    mid_text(b.x + b.w // 2, b.y + (b.h - (ui.text_h and ui.text_h(14) or 17)) // 2, b.t, WHITE, 14)
  end
end
local function button(t, x, y, w, h, fn) btns[#btns + 1] = { t = t, x = x, y = y, w = w, h = h, fn = fn } end

-- ---------- screens: one canvas and one list, made once (the firmware never frees a canvas early) ----------
local function heading(t, sub)
  cv:fill(BG)
  cv:rect(0, 0, W, 26, PANEL)
  cv:text(8, 4, fit(t, W - 16, 16), WHITE, 16)
  if sub then cv:text(8, 28, fit(sub, W - 16, 12), GREY, 12) end
end
local function new_screen(v)
  view, btns, ok_ms = v, {}, sys.millis()                   -- the end of an OK press must not act on the new page
  if not cv then cv = ui.canvas(W, H); cv:pos(0, 0) end
  if list then list:clear(); list:pos(W + 20, 0) end
end
local function list_top(n)                                  -- room for n rows at the bottom, or the whole page
  if not n then return 46 end
  return max(46, H - n * ((ui.text_h and ui.text_h(12) or 15) + 14) - 8)
end
local function make_list(n)
  local y = list_top(n)
  cv:rect(0, y, W, H - y, LISTBG)
  if not list then list = ui.list(8, 50, W - 16, H - 52) end
  list:pos(8, y + 4)
end
local function wrap_lines(text, w, size)
  local out, line = {}, ""
  for word in text:gmatch("%S+") do
    while ui.text_w(word, size) > w do                      -- a word wider than the page: cut it
      if line ~= "" then out[#out + 1] = line; line = "" end
      local n = #word
      while n > 1 and ui.text_w(word:sub(1, n), size) > w do n = n - 1 end
      out[#out + 1], word = word:sub(1, n), word:sub(n + 1)
    end
    local try = line == "" and word or (line .. " " .. word)
    if line ~= "" and ui.text_w(try, size) > w then out[#out + 1] = line; line = word else line = try end
  end
  if line ~= "" then out[#out + 1] = line end
  return out
end
local function line_h(size) return ui.text_h and ui.text_h(size) or size + 3 end
local function wrap(text, x, y, w, size, col, bottom)
  local lh, ls = line_h(size), wrap_lines(text, w, size)
  for i, l in ipairs(ls) do
    if y + lh > bottom then break end
    if i < #ls and y + 2 * lh > bottom then l = l .. " ..." end
    cv:text(x, y, l, col, size)
    y = y + lh
  end
  return y
end
-- ---------- the chat page ----------
local HEAD_H, FOOT_H = 24, 28
local function layout_msg(e)                                -- one line as received, then what it says
  if not e.lines then
    local w, s = W - 48, e.text or e.w:sub(1, 3) ~= code and "Needs setup " .. e.w:sub(1, 3) .. ", yours is " .. code or "..."
    e.raw = fit(groups(e.w:sub(13)), w, 12)                 -- the whole of it is a tap away
    e.size, e.lines = 14, wrap_lines(s, w, 14)
    if #e.lines > 5 then e.size, e.lines = 12, wrap_lines(s, w, 12) end   -- so the longest fits the M9's page
  end
  return 32 + #e.lines * (e.size == 14 and 17 or 15) + 4
end
local BAR_H, bar = 17, 0                                    -- the "turn on reading" line, and its height now
local function bar_height()                                 -- gone once a line is heard; makes way for a very long message
  if heard or not chan or not (mesh and mesh.send) then return 0 end
  return (not chat[bot] or layout_msg(chat[bot]) + 8 + BAR_H <= H - HEAD_H - FOOT_H) and BAR_H or 0
end
local function rows_shown()                                 -- the first message that still fits above `bot`
  local space, first = H - HEAD_H - FOOT_H - 4 - bar_height(), bot
  for i = bot, 1, -1 do
    space = space - layout_msg(chat[i]) - 4
    if space < 0 and i < bot then break end
    first = i
  end
  return first
end
local function clock(ts) return ts <= 0 and "" or string.format("%02d:%02d", ts % 86400 // 3600, ts % 3600 // 60) end
local function empty_text()
  if not (mesh and mesh.send) then return { "Can't run here", "This firmware can't let apps hear or send." } end
  if not chan then return { "Welcome to Enigma", "A cipher machine for your private channel.",
    (TOUCH and "Tap here" or "Press OK") .. " to pick the channel.", "Then Menu > Machine setup: same key word for all." } end
  return { "Listening on " .. chan, "Nothing yet. Just start typing." }
end

local function draw_foot()                                  -- the box you type in
  cv:rect(0, H - FOOT_H, W, FOOT_H, PANEL)
  local x, y, w = 4, H - FOOT_H + 3, TOUCH and W - 62 or W - 8
  cv:rect(x, y, w, 22, OTHER, true, 6)
  cv:rect(x, y, w, 22, focus and CYAN or 0x46515F, false, 6)
  if draft == "" then
    if focus then cv:rect(x + 8, y + 4, 2, 14, CYAN); return end
    local s = TOUCH and "Type a message" or sel and "OK: open   Right: menu" or "Type a message   Right: menu"
    cv:text(x + 8, y + 3, fit(s, w - 16, 12), GREY, 12)
  else
    local left = limit - #as_letters(draft)
    local n = tostring(left)
    local nw = ui.text_w(n, 12)
    local s = tail(draft, w - nw - 26, 14)
    cv:text(x + 8, y + 2, s, WHITE, 14)
    cv:rect(x + 10 + ui.text_w(s:gsub(" $", "."), 14), y + 4, 2, 14, CYAN)
    cv:text(x + w - nw - 7, y + 3, n, left <= 10 and GOLD or GREY, 12)
  end
end

draw_chat = function()
  cv:fill(BG)
  if #chat == 0 then
    local e = empty_text()
    cv:text(12, 60, e[1], WHITE, 16)
    for i = 2, #e do cv:text(12, 66 + i * 17, fit(e[i], W - 20, 12), GREY, 12) end
  else
    if sel then                                             -- keep the picked one on the page
      if sel > bot then bot = sel end
      while sel < rows_shown() and bot > 1 do bot = bot - 1 end
    end
    top_vis = rows_shown()
    local y = H - FOOT_H - 2 - bar_height()
    for i = bot, top_vis, -1 do
      local e = chat[i]
      local h, x, w = layout_msg(e), e.me and 26 or 6, W - 32
      y = y - h - 4
      e.y, e.hgt = y, h
      cv:rect(x, y, w, h, e.me and MINE or OTHER, true, 6)
      if i == sel then cv:rect(x, y, w, h, WHITE, false, 6) end
      local s = e.failed and "not sent" or e.wait and "sending..." or clock(e.ts)
      local sw = ui.text_w(s, 12)
      local a = hash2(e.from)
      cv:text(x + 8, y + 1, fit(e.me and "Me" or e.from, w - sw - 26, 12), e.me and CYAN or PALETTE[a % #PALETTE + 1], 12)
      cv:text(x + w - sw - 7, y + 1, s, e.failed and WARN or e.wait and GOLD or GREY, 12)
      cv:text(x + 8, y + 16, e.raw, GREY, 12)
      local lh = e.size == 14 and 17 or 15
      for k, l in ipairs(e.lines) do cv:text(x + 8, y + 32 + (k - 1) * lh, l, e.text and WHITE or GOLD, e.size) end
      if e.new then e.new = nil; dirty_file = true end      -- it's been on the screen
    end
  end
  -- header and footer go on top, over a bubble that sticks out
  cv:rect(0, 0, W, HEAD_H, PANEL)
  local below = #chat - bot
  local s = below > 0 and below .. " newer" or ""
  local sw = ui.text_w(s, 12)
  cv:text(8, 3, fit((chan or "no channel") .. "  " .. code, W - 74 - sw, 14), WHITE, 14)
  cv:text(W - 58 - sw, 5, s, GOLD, 12)
  bar = bar_height()
  if bar > 0 then
    cv:rect(0, H - FOOT_H - bar, W, bar, LISTBG)
    cv:text(8, H - FOOT_H - bar + 1, fit("Can't hear anyone yet? " .. (TOUCH and "Turn on reading >" or "Menu > Turn on reading"), W - 16, 12), GOLD, 12)
  end
  draw_foot()
  draw_btns()
end

local function typed(s)                                     -- true if all of it went in
  local r = type_text(s)
  if r == nil then toast("Enigma has no letter for that")
  elseif r == false then toast("Full: one mesh message holds " .. limit .. " letters") end
  return r
end
local function type_box()                                   -- ready to type; without real keys, the firmware's window
  if KEYS then focus, sel, bot, dirty = true, nil, #chat, true; return end
  ui.input("Message", draft, function(s)
    if not s then return end
    draft = ""
    typed(clean(s, 200))
    dirty = true
  end, limit)
end

local function send()
  if draft:gsub(" ", "") == "" then draft = ""; dirty = true; return end
  if not chan then open_chan(open_chat); return end
  if #outbox >= 3 then toast("Still sending: try again in a moment"); return end
  local text = draft:gsub(" +$", "")
  local line, id, w = make_line(text)
  local m = { id = id, ts = now_s(), from = "me", w = w, text = text, me = true, wait = true }
  add_chat(m)                                               -- its id counts as seen: our own echo isn't shown twice
  outbox[#outbox + 1] = { line = line, m = m }
  draft, sel = "", nil
end

open_chat = function(keep)                                  -- keep: stay at the message you were on
  limit = room()
  new_screen("chat")
  if not keep then bot, sel = #chat, nil end
  focus = false
  dirty = true
  button("Menu", W - 50, 2, 46, 20, function() open_menu() end)
  if TOUCH then button("Send", W - 54, H - FOOT_H + 3, 50, 22, send) end
  sync_input()
end

open_item = function(id)
  local _, e = find_item(id)
  if not e then open_chat(); return end
  new_screen("item")
  local need = e.w:sub(1, 3)
  heading(e.me and "Your message" or "From " .. e.from, e.failed and "Never sent"
    or need == code and "As it went over the air, and deciphered:" or "Made with setup " .. need .. ", yours is " .. code)
  local rows = (e.failed or need ~= code) and 3 or 2
  local bottom = list_top(rows)
  local y = wrap(groups(e.w:sub(13)), 10, 46, W - 20, 12, GREY, bottom)
  if e.text then wrap(e.text, 10, y + 2, W - 20, 12, WHITE, bottom) end
  make_list(rows)
  if e.failed then list:add("Write it again", function() draft = e.text; open_chat() end)
  elseif need ~= code then list:add("Machine setup >", function() open_setup(function() open_item(id) end) end) end
  list:add("< Back to the chat", function() open_chat(true) end)
  list:add("Delete", function()
    if e.wait then toast("Still sending: try again in a moment"); return end
    local i = find_item(id)
    if i then table.remove(chat, i); touch_chat() end
    open_chat(); toast("Deleted on this device")
  end)
  sync_input()
end

local function paste()
  ui.input("Paste the whole [EN1] line", "", function(t)
    if not t or t == "" then return end
    local p, why = parse_line(t)
    if not p then toast(why); return end
    if not find_item(p.id) then add_chat({ id = p.id, ts = now_s(), from = "Pasted", w = p.w, new = true }) end
    open_chat(); sel = find_item(p.id)
  end, 200)
end

-- ---------- machine setup ----------
open_setup = function(back)
  back = back or open_menu
  new_screen("setup")
  heading("Machine setup", "Setup code " .. code .. ": everyone needs the same")
  make_list()
  local function changed()
    build()
    store.set("setup", setup_text())
    for _, e in ipairs(chat) do e.lines = nil end           -- "needs setup" may have changed
    open_setup(back)
  end
  list:add("Set everything from a key word", function()
    ui.input("Key word (4 letters or more)", "", function(t)
      if not t or t == "" then return end
      if not from_word(t) then toast("Use at least 4 letters or figures"); return end
      changed(); toast("Setup code " .. code)
    end, 40)
  end)
  for i, name in ipairs({ "Left", "Middle", "Right" }) do
    list:add(name .. " rotor: " .. ROTORS[setup.rot[i]][1], function()
      local r = setup.rot[i]
      repeat
        r = r % 8 + 1
        local taken = false
        for k = 1, 3 do if k ~= i and setup.rot[k] == r then taken = true end end
      until not taken
      setup.rot[i] = r
      changed()
      if list.select then list:select(i + 1) end
    end)
  end
  list:add("Rings: " .. rings_text(), function()
    ui.input("Rings: 3 letters", rings_text():gsub(" ", ""), function(t)
      if not t then return end
      t = t:upper():gsub("[^A-Z]", "")
      if #t ~= 3 then toast("Three letters, like ABC"); return end
      setup.ring = place(t); changed()
    end, 5)
  end)
  list:add("Plugs: " .. (setup.plugs == "" and "none" or setup.plugs), function()
    ui.input("Plug pairs, like AB CD", setup.plugs, function(t)
      if not t then return end
      local p, why = plug_pairs(t)
      if not p then toast(why); return end
      setup.plugs = p; changed()
    end, 40)
  end)
  list:add("Reflector: " .. setup.ref, function()
    setup.ref = setup.ref == "B" and "C" or "B"
    changed()
    if list.select then list:select(7) end
  end)
  list:add("< Back", function() back() end)
  sync_input()
end

-- ---------- menu, channel, help ----------
open_menu = function()
  new_screen("menu")
  heading("Menu", chan and ("Group channel: " .. chan) or "No group channel yet")
  make_list()
  if chan and not heard then list:add("Turn on reading >", function() open_read(open_menu) end) end
  list:add("Channel: " .. (chan or "(pick one)"), function() open_chan() end)
  list:add("Machine setup: " .. code, function() open_setup() end)
  list:add("Help", function() open_help() end)
  list:add("Paste a message", paste)
  if #chat > 0 then
    list:add("Clear the chat", function()
      new_screen("clear")
      heading("Clear the chat?", #chat .. (#chat == 1 and " message" or " messages") .. ", on this device only")
      make_list(2)
      list:add("No", function() open_menu() end)
      list:add("Yes, clear it", function()
        if #outbox > 0 then toast("Still sending: try again in a moment"); return end
        chat = {}; touch_chat(); open_chat()
      end)
      sync_input()
    end)
  end
  list:add("< Back to the chat", function() open_chat() end)
  sync_input()
end

open_chan = function(back)
  back = back or open_menu
  new_screen("chan")
  local cs = private_channels()
  heading("Group channel", #cs == 0 and "No private channel on this device yet" or "Pick the channel your group shares")
  local rows = #cs + (chan and 2 or 1)
  if list_top(rows) >= 92 then
    wrap("One of you makes a private channel in WADAMESH and shares it. Everyone picks it here. Not Public, #hashtag or test channels.",
      10, 46, W - 20, 12, WHITE, list_top(rows))
  end
  make_list(rows)
  for _, c in ipairs(cs) do
    list:add((c == chan and "* " or "") .. c, function()
      if c ~= chan then outbox_stop(); chan = c; store.set("chan", "c:" .. c) end
      if heard then back(); toast("Group channel: " .. c) else open_read(back) end
    end)
  end
  if chan then
    list:add("Stop using " .. chan, function()
      outbox_stop(); chan = nil; store.set("chan", "")
      back(); toast("No group channel: nothing sent or received")
    end)
  end
  list:add("< Back", function() back() end)
  sync_input()
end

open_read = function(back)                                  -- the one permission the firmware never asks about
  new_screen("read")
  heading("One switch to turn on", "So Enigma can hear " .. (chan or "your group"))
  local y, bottom = 46, list_top(1)
  for i, s in ipairs({ "Your device won't ask about this one:", "1. Close Enigma and open Settings", "2. App permissions > Enigma",
    "3. Turn on Read channel messages", "Then open Enigma again. Already on? Carry on." }) do
    y = wrap(s, 10, y, W - 20, 12, i > 1 and i < 5 and WHITE or GREY, bottom) + 3
  end
  make_list(1)
  list:add("OK, carry on", function() back() end)
  sync_input()
end

open_guide = function()
  new_screen("guide")
  heading("Setup guide", "Once per device. Hears only while open")
  local y = 44
  local function line(ok, a, b)
    cv:text(8, y, ok and "OK" or "--", ok and C.good or GOLD, 12)
    cv:text(34, y, a, WHITE, 12)
    cv:text(34, y + 14, fit(b, W - 40, 12), GREY, 12)
    y = y + 29
  end
  line(chan ~= nil, "1. Pick the group's private channel", chan and ("Using " .. chan) or "Below: Channel")
  line(heard, "2. Turn on Read channel messages", heard and "It works" or "Settings > App permissions > Enigma")
  line(send_state == "ok", "3. Allow posting to channels", send_state == "ok" and "Sending works"
    or send_state == "denied" and "Refused: turn it on in the same place" or "Asked on your first Send")
  make_list(2)
  list:add("Channel: " .. (chan or "(pick one)"), function() open_chan(open_guide) end)
  list:add("< Back", function() open_help() end)
  sync_input()
end

local HELP = {                            -- six lines is all the M9's page holds
  "Machine setup: all of you use the same key word.",
  "Just type; OK sends. Top line: as received.",
  "Figures, X, Q and signs use two letters.",
  "It hears the group only while it's open.",
  "Just for fun: Enigma was broken long ago. The private channel is what keeps this secret.",
}
open_help = function()
  new_screen("help")
  heading("Help")
  local y, bottom = 29, list_top(2)
  for _, p in ipairs(HELP) do y = wrap(p, 10, y, W - 20, 12, WHITE, bottom) end
  make_list(2)
  list:add("Setup guide >", function() open_guide() end)
  list:add("< Back", function() open_menu() end)
  sync_input()
end

-- ---------- home widget ----------
local function publish()
  if not (caps.widget and wada.widget) then return end
  local n = count_new()
  local value = n == 0 and "No messages" or (n .. " new")
  if value == widget_key then return end                    -- the widget is a file: only on change
  if wada.widget.set({ title = "Enigma", value = value, line = n > 0 and ("From " .. chat[#chat].from) or ("Setup " .. code) }) ~= false then
    widget_key = value
  end
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  setup_read(store.get("setup", ""))
  build()
  local c = tostring(store.get("chan", ""))
  chan = c:match("^c:(.+)$")
  local tag = tostring(store.get("tag", "")):match("^t(%x%x%x)$")   -- letters in front: the store turns "407" into a number
  if not tag then
    tag = string.format("%03x", sys.random(0, 4095))
    store.set("tag", "t" .. tag)
  end
  me.tag = tag
  me.n = floor(tonumber(store.get("n", 0)) or 0) % 4096
  heard = store.get("heard", "") == "y"
  settle_channel()
  load_chat()
  limit = room()
  type_text(tostring(store.get("draft", "")):match("^d:(.*)$") or "")
  open_chat()
  wada.timer.every(250)
end

local function ok_pressed()
  if draft ~= "" then send()
  elseif not chan then open_chan(open_chat)
  elseif sel then open_item(chat[sel].id)
  else type_box() end
end

local frame = 0
function app.on_tick()
  tap_tick(view)
  frame = frame + 1
  local now = sys.millis()
  if pending_ok then pending_ok = false; if view == "chat" then ok_pressed() end end
  pump_outbox(now)
  save_files()
  if frame % 8 == 1 then publish() end
  decipher_step()
  if view == "chat" and dirty then dirty = false; draw_chat() end
end

local function pick(d)                                      -- the next message up or down; past the newest: none
  if #chat == 0 then return end
  if not sel then sel = d < 0 and bot or nil
  else sel = max(1, sel + d); if sel > #chat then sel = nil end end
  if not sel then bot = #chat end
  focus, dirty = false, true
end
local function handle_input(ev)
  if tap_input(ev, view) or view ~= "chat" then return end
  local k = ev.type == "key" and ev.key or nil
  -- OK on a d-pad board arrives as down, up and "enter": count it once, and act on the next tick so
  -- the rest of the press can't pick a row on the next screen
  if k == "enter" or (not TOUCH and ev.type == "up") then
    local now = sys.millis()
    if now - ok_ms >= 400 then ok_ms = now; pending_ok = true end
    return
  end
  local d = ev.type == "swipe" and ev.dir or (k == "up" or k == "down" or k == "left" or k == "right") and k or nil
  if d == "up" then pick(-1) elseif d == "down" then pick(1)
  elseif d == "right" and not TOUCH then open_menu()
  elseif k == "backspace" or (d == "left" and not TOUCH) then
    if draft ~= "" then draft = draft:sub(1, -2); draw_foot(); draw_btns() end
  elseif k and #k == 1 then
    ok_ms = -1e9                                            -- Enter counts straight after typing
    if sel or bot < #chat then sel, bot, dirty = nil, #chat, true end
    typed(k); draw_foot(); draw_btns()                      -- at once, not on the next tick
  end
end
app.on_input = handle_input

-- With no touch screen the firmware walks its cursor over lists only while the app has no on_input.
sync_input = function()
  if TOUCH then return end
  local want = view == "chat" and handle_input or nil
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  for _, b in ipairs(btns) do
    if ev.x >= b.x - 3 and ev.x <= b.x + b.w + 3 and ev.y >= b.y - 4 and ev.y <= b.y + b.h + 4 then b.fn(); return end
  end
  if view == "chat" then
    if ev.y > H - FOOT_H then type_box(); return end
    if ev.y > H - FOOT_H - bar then open_read(function() open_chat(true) end); return end
    if ev.y < HEAD_H then bot, sel, dirty = #chat, nil, true; return end
    if #chat == 0 then if not chan then open_chan(open_chat) end return end
    for i = bot, top_vis, -1 do
      local e = chat[i]
      if e and e.y and ev.y >= e.y and ev.y <= e.y + e.hgt then open_item(e.id); return end
    end
    return
  end
end

function app.on_close()
  store.set("draft", draft ~= "" and "d:" .. draft or nil)
  if dirty_file and fs and fs.write then fs.write(CHAT_FILE, chat_text()) end
end

return app
