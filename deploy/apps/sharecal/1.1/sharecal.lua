-- SPDX-License-Identifier: GPL-3.0-or-later
-- Provided as is, with no ongoing maintenance planned. Anyone is welcome to change, fix,
-- extend or translate it under the same licence.
-- sharecal.lua: Shared Calendar. The red-and-white month calendar, plus sending single events
-- to your family or team over a PRIVATE channel, where each one waits for you to add or reject.
--
-- Setup: one of you makes a private channel in WADAMESH and shares it with the group; everyone
-- picks it in Menu > Channel. Public, #hashtag and test channels are never used.
-- Share an event: open its note and pick "Send to <channel>". It goes out as one short line:
--   [SC1] 20261225 a3f9c2 Christmas lunch at Gran's ~1b2c
-- (date, an event id so repeats are dropped, the text, a check code so garbled or hand-typed
-- lines are ignored). Everyone with the app open on that channel gets it in their Inbox, to add
-- to their own calendar or reject. Nothing is added without your OK, and nothing is sent
-- unless you pick Send. The app only hears the channel while it's open.
-- Repeating events: "+ Add a repeating event" on a day, or "Make it repeat" on a note, opens the
-- Repeat screen: every week, 2 weeks, month or year, ending never or after 4 to 52 times. They
-- show on every matching day without being copied, and send as one line with a short flag on
-- the date: 20261226+W8 = weekly from 26 Dec, 8 times (W0 = no end; F 2-weekly, M monthly,
-- Y yearly).
-- Keys: arrows/trackball move the day · OK/Enter open the day · , . month · T today · M menu ·
-- I inbox. Touch: tap a day, < > by the month, the month name for today, the line under it
-- for the Inbox, Menu top right.
-- Permissions: WADAMESH never asks for "Read channel messages" by itself (it would pop up on
-- other people's traffic), so without it nothing ever arrives. Turn it on in Settings > App
-- permissions > Shared Calendar; "Post to channels as me" is asked on the first Send. The Setup
-- guide (Menu > Help > Setup guide) walks through both and shows whether each works.
-- The firmware only hands messages to an app while it is OPEN, and apps can't read the chat
-- history, so events sent while your app is closed can't be picked up later.
-- Events are sent one at a time (a full calendar would take an hour at the firmware's one
-- message a minute). A line packing several events with | is read too:
--   [SC1] b a3f00c 20261226 Swimming 4pm|20261227+W8 Football ~1b2c
-- Whatever arrives waits in the Inbox: Add all, or tap one to Add or Reject.
-- A channel post is "YourName: text" and MeshCore caps that at 160 characters, so lines are
-- sized to fit after your node name.
-- Kept on this device: notes.txt and repeats.txt (your calendar), inbox.txt (events waiting).
-- Install: /meshcomod/apps/sharecal.lua (+ sharecal.json) on the SD card.

local app = {}
local ui, mesh, sys, store = wada.ui, wada.mesh, wada.sys, wada.store
local fs = wada.fs
local C = ui.colors
local caps = sys.caps()
local TOUCH = caps.touch ~= false

-- Touch without app.on_tap (firmware beta_112 and older; on_tap came in beta_113): a touch then
-- reaches on_input only as "down" and "up", x and y in the app body. Rebuild the tap from those
-- and fire it on the next tick, only on the screen it began on, and not for an OK or trackball
-- click (which also sends "enter").
local tapfb = { on = TOUCH and not caps.tap, enter = -1e9 }
local function tap_input(ev, scr)                            -- true: a touch event, used here
  if not tapfb.on then return false end
  local t = ev.type
  if t == "down" then
    tapfb.down = (ev.x and ev.y) and { x = ev.x, y = ev.y, ms = sys.millis(), scr = scr } or nil
    return true
  elseif t == "up" then
    local p = tapfb.down
    tapfb.down = nil
    if p and sys.millis() - tapfb.enter > 300 then
      local ux, uy = ev.x or p.x, ev.y or p.y
      if math.abs(ux - p.x) <= 12 and math.abs(uy - p.y) <= 12 then
        tapfb.fire = { type = (sys.millis() - p.ms >= 600) and "long" or "tap", x = p.x, y = p.y, scr = p.scr }
      end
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
  if f.scr == scr and app.on_tap then app.on_tap({ type = f.type, x = f.x, y = f.y }) end
end
local floor, min, max = math.floor, math.min, math.max

-- ---------- look: classic paper calendar ----------
local PAPER, RED, DARKRED, INK = 0xFFFFFF, 0xD62828, 0x9E1B1B, 0x1A1A1A
local GREY, SHADE, TODAY, SEL = 0xB8B8B8, 0xF2F2F2, 0xFFD9D9, 0x1F4E9E
local BLUE = 0x1F4E9E
local LISTBG = C.panel or 0x16191F        -- list rows use the firmware's light theme text: they sit on dark
local DAYS = { "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN" }
local LONG_DAY = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }
local MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August",
  "September", "October", "November", "December" }
local NOTE_MAX = 200                     -- characters in one note
local SEND_MAX = 110                     -- characters of a note that fit in one mesh line
local INBOX_MAX = 20                     -- events waiting; the oldest goes when it's full
local SEEN_MAX = 120                     -- event ids remembered, so a repeat isn't asked twice
local FILE, INBOX_FILE, REP_FILE = "notes.txt", "inbox.txt", "repeats.txt"
local REPS_MAX = 40                      -- repeating events kept
local FREQS = { "W", "F", "M", "Y" }
local FREQ_LONG = { W = "Every week", F = "Every 2 weeks", M = "Every month", Y = "Every year" }
local FREQ_SHORT = { W = "weekly", F = "2-weekly", M = "monthly", Y = "yearly" }
local ENDS = { 0, 4, 8, 12, 26, 52 }     -- 0 = never
local TAG = "[SC1] "

-- ---------- state ----------
local W, H = 320, 216
local TITLE_H, INFO_H, DAYS_H = 24, 15, 16
local CELL_W, CELL_H, GX                  -- worked out in on_open
local view = "month"
local cv, list
local year, month = 2026, 1               -- the month on show
local sel = { y = 2026, m = 1, d = 1 }    -- the chosen day
local today = { y = 2026, m = 1, d = 1 }
local notes = {}                          -- "YYYYMMDD" -> { text, text, ... }
local reps = {}                           -- repeating events: { start = "YYYYMMDD", f = "W", n = 8, text }
local inbox = {}                          -- { id, date, f, n, from, text }, oldest first (f nil: one day)
local seen, seen_order = {}, {}           -- event ids already handled
local dirty_draw, dirty_notes, dirty_inbox, dirty_reps, file_ms = true, false, false, false, 0
local widget_key, toast_until, toast_msg = "", 0, ""
local chan                                -- the group's private channel, or nil
local me = { tag = "000", n = 0 }         -- this device's 3-hex tag and a send counter
local outbox, out_next_ms, out_denied = {}, 0, false
local heard = { run = 0, ever = false }   -- channel lines heard: proves "Read channel messages" is on
local send_state = "untried"              -- "untried", "asking", "ok", "denied"
local perm_said_ms = -1e9
local WIRE_MAX = 160                      -- MeshCore's cap on "Name: text"
local pending_ok, ok_ms = false, -1e9

-- Long texts are joined this way, a line each: table.concat asks for its room without clearing up
-- first, so near the memory limit it can fail with plenty to clear.
function app.join(t, a, b)
  a, b = a or 1, b or #t
  if a >= b then return t[a] or "" end
  local m = (a + b) // 2
  return app.join(t, a, m) .. "\n" .. app.join(t, m + 1, b)
end
function app.lines(t)                                       -- the same, ending in a new line
  if #t == 0 then return "\n" end
  t[#t + 1] = ""
  return app.join(t)
end

-- ---------- dates ----------
-- days since 1970-01-01 (Howard Hinnant's days_from_civil), exact for any Gregorian date
local function days_of(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end
local function weekday(y, m, d) return (days_of(y, m, d) + 3) % 7 + 1 end   -- 1 = Monday .. 7 = Sunday
local function month_len(y, m)
  if m == 2 then return ((y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0) and 29 or 28 end
  return (m == 4 or m == 6 or m == 9 or m == 11) and 30 or 31
end
local function add_months(y, m, n)
  local k = y * 12 + (m - 1) + n
  return k // 12, k % 12 + 1
end
local function key_of(y, m, d) return string.format("%04d%02d%02d", y, m, d) end
local function from_key(k)
  local y, m, d = tonumber(k:sub(1, 4)), tonumber(k:sub(5, 6)), tonumber(k:sub(7, 8))
  if not (y and m and d) or y < 2000 or y > 2099 or m < 1 or m > 12 or d < 1 or d > month_len(y, m) then return nil end
  return { y = y, m = m, d = d }
end
local function same(a, y, m, d) return a.y == y and a.m == m and a.d == d end
local function short_date(s)
  local wd = DAYS[weekday(s.y, s.m, s.d)]
  return wd:sub(1, 1) .. wd:sub(2):lower() .. " " .. s.d .. " " .. MONTHS[s.m]:sub(1, 3)
end

local function read_today()
  local t = sys.datetime and sys.datetime()
  if t and t.year and t.year >= 2000 then today = { y = t.year, m = t.month, d = t.day }; return true end
  return false                                              -- clock not set yet
end

-- one line of plain text: no line breaks or control characters, trimmed, at most n bytes
local function clean(s, n)
  s = tostring(s or ""):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s:sub(1, n)
end

-- ---------- repeating events ----------
local function rule_ok(f, n) return FREQ_LONG[f] ~= nil and type(n) == "number" and n >= 0 and n <= 99 end
local function rule_text(f, n)                              -- "Every week, 8 times"
  return FREQ_LONG[f] .. (n > 0 and (", " .. n .. " times") or "")
end

-- which occurrence (0 = the first) falls on day number dn = days_of(y, m, d), or nil
local function occurrence(r, dn, y, m, d)
  local s = r.s
  local k
  if r.f == "W" or r.f == "F" then
    local step, diff = r.f == "W" and 7 or 14, dn - r.sn
    if diff < 0 or diff % step ~= 0 then return nil end
    k = diff // step
  elseif r.f == "M" then
    k = (y * 12 + m) - (s.y * 12 + s.m)
    if k < 0 or d ~= min(s.d, month_len(y, m)) then return nil end
  else
    k = y - s.y
    if k < 0 or m ~= s.m or d ~= min(s.d, month_len(y, m)) then return nil end
  end
  if r.n > 0 and k >= r.n then return nil end
  return k
end

local function add_rep(k, f, n, text)                       -- false if it's already there or full
  local s = from_key(k)
  if not s or not rule_ok(f, n) or text == "" then return false end
  for _, r in ipairs(reps) do
    if r.start == k and r.f == f and r.n == n and r.text == text then return false end
  end
  if #reps >= REPS_MAX then return false end
  reps[#reps + 1] = { start = k, s = s, sn = days_of(s.y, s.m, s.d), f = f, n = n, text = text }
  dirty_reps = true
  return true
end

local function has_rep(k, f, n, text)
  for _, r in ipairs(reps) do
    if r.start == k and r.f == f and r.n == n and r.text == text then return true end
  end
  return false
end

-- the repeating events on one day: { index, ... }
local function reps_on(y, m, d)
  local out, dn = {}, days_of(y, m, d)
  for j, r in ipairs(reps) do if occurrence(r, dn, y, m, d) then out[#out + 1] = j end end
  return out
end

-- all occurrences on the 42-day page starting at day number n0: day number -> first text, count
local function page_reps(n0, months)
  local hit = {}
  local function mark(dn, text)
    local i = dn - n0
    if i < 0 or i > 41 then return end
    local h = hit[i]
    if h then h.c = h.c + 1 else hit[i] = { t = text, c = 1 } end
  end
  for _, r in ipairs(reps) do
    if r.f == "W" or r.f == "F" then
      local step = r.f == "W" and 7 or 14
      local k = r.sn >= n0 and 0 or ((n0 - r.sn) + step - 1) // step
      while true do
        if r.n > 0 and k >= r.n then break end
        local dn = r.sn + k * step
        if dn > n0 + 41 then break end
        mark(dn, r.text); k = k + 1
      end
    else
      for _, ym in ipairs(months) do
        local y, m = ym[1], ym[2]
        if r.f == "M" or m == r.s.m then
          local d = min(r.s.d, month_len(y, m))
          if occurrence(r, days_of(y, m, d), y, m, d) then mark(days_of(y, m, d), r.text) end
        end
      end
    end
  end
  return hit
end

local function load_reps()
  reps = {}
  if not (fs and fs.read) then return end
  local data = fs.read(REP_FILE)
  if not data then return end
  for line in data:gmatch("[^\n]+") do
    local k, f, n, text = line:match("^(%d%d%d%d%d%d%d%d) (%u) (%d+) (.+)$")
    if k then add_rep(k, f, tonumber(n), text) end
  end
  dirty_reps = false
end

local function reps_text()
  local out = {}
  for _, r in ipairs(reps) do out[#out + 1] = r.start .. " " .. r.f .. " " .. r.n .. " " .. r.text end
  return app.lines(out)
end

-- ---------- files ----------
local function load_notes()
  notes = {}
  if not (fs and fs.read) then return end
  local data = fs.read(FILE)
  if not data then return end
  for line in data:gmatch("[^\n]+") do
    local k, text = line:match("^(%d%d%d%d%d%d%d%d) (.*)$")
    if k and text ~= "" then
      notes[k] = notes[k] or {}
      notes[k][#notes[k] + 1] = text
    end
  end
end

local function notes_text()
  local keys = {}
  for k, l in pairs(notes) do if #l > 0 then keys[#keys + 1] = k end end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do
    for _, t in ipairs(notes[k]) do out[#out + 1] = k .. " " .. t end
  end
  return app.lines(out)
end

local function mark_seen(id)
  if seen[id] then return end
  seen[id] = true
  seen_order[#seen_order + 1] = id
  while #seen_order > SEEN_MAX do seen[table.remove(seen_order, 1)] = nil end
end

-- inbox.txt: "Q id date[+W8] from<TAB>text" for each waiting event, "S id" for ids handled
local function load_inbox()
  inbox, seen, seen_order = {}, {}, {}
  if not (fs and fs.read) then return end
  local data = fs.read(INBOX_FILE)
  if not data then return end
  for line in data:gmatch("[^\n]+") do
    local id, k, f, n, from, text = line:match("^Q (%x+) (%d%d%d%d%d%d%d%d)%+?(%u?)(%d*) ([^\t]*)\t(.+)$")
    n = tonumber(n)
    if f == "" then f, n = nil, nil end
    if id and from_key(k) and (not f or rule_ok(f, n)) and #inbox < INBOX_MAX then
      inbox[#inbox + 1] = { id = id, date = k, f = f, n = n, from = from, text = text }
      mark_seen(id)
    else
      local s = line:match("^S (%x+)$")
      if s then mark_seen(s) end
    end
  end
end

local function inbox_text()
  local out, waiting = {}, {}
  for _, e in ipairs(inbox) do
    out[#out + 1] = "Q " .. e.id .. " " .. e.date .. (e.f and ("+" .. e.f .. e.n) or "") .. " " .. e.from .. "\t" .. e.text
    waiting[e.id] = true
  end
  for _, id in ipairs(seen_order) do if not waiting[id] then out[#out + 1] = "S " .. id end end
  return app.lines(out)
end

-- written only after a change; the file system takes one write a second, so one file a tick
local function save_files()
  if not (dirty_notes or dirty_inbox or dirty_reps) or not (fs and fs.write) then return end
  local now = sys.millis()
  if now - file_ms < 1200 then return end
  file_ms = now
  if dirty_notes then
    if fs.write(FILE, notes_text()) then dirty_notes = false end
  elseif dirty_reps then
    if fs.write(REP_FILE, reps_text()) then dirty_reps = false end
  elseif fs.write(INBOX_FILE, inbox_text()) then dirty_inbox = false end
end

-- how full the calendar is, of 30000: the size of its files. Before beta_113 an app gets half the
-- memory, and there an event counts for more: its text twice, and 50 for the room each one takes
local function used_bytes()
  local n, small = 2, caps.tap == nil
  local function count(len, text) n = n + len + (small and text + 50 or 0) end
  for _, l in pairs(notes) do for _, t in ipairs(l) do count(#t + 10, #t) end end
  for _, r in ipairs(reps) do count(#r.text + #tostring(r.n) + 13, #r.text) end
  return n
end

local function toast(m)
  toast_msg, toast_until = m, sys.millis() + 2500
  dirty_draw = true
  if view ~= "month" and sys.toast then sys.toast(m) end      -- the month page draws its own
end

-- ---------- the group channel ----------
-- A private channel the group made. Never Public, a #hashtag channel (anyone can join one just
-- by knowing its name) or a test channel. The app only sees channel names, never their secrets,
-- so this goes by the name.
local function chan_ok(c)
  if type(c) ~= "string" or c == "" then return false end
  local n = c:lower()
  return n ~= "public" and n:sub(1, 1) ~= "#" and not n:find("test", 1, true)
end

local function private_channels()
  local out = {}
  for _, c in ipairs(mesh and mesh.channels and mesh.channels() or {}) do
    if chan_ok(c) then out[#out + 1] = c end
  end
  return out
end

-- keeps the channel you picked if it's still there and allowed. The app never picks one for
-- you: which private channel is the group's is your choice.
local function settle_channel()
  for _, c in ipairs(private_channels()) do if c == chan then return true end end
  if chan then chan = nil; store.set("chan", "") end
  return false
end

-- ---------- event lines ----------
local function sig(body)                                    -- a check code, not a secret
  local h1, h2 = 7, 11
  for i = 1, #body do
    local b = body:byte(i)
    h1 = (h1 * 131 + b) % 65521
    h2 = (h2 * 137 + b + h1) % 65519
  end
  return string.format("%04x", (h1 ~ h2) & 0xFFFF)
end

local function line_max()                                   -- room left after "Name: "
  local nm = ""
  if mesh and mesh.self then
    local ok, me_ = pcall(mesh.self)
    if ok and type(me_) == "table" and type(me_.name) == "string" then nm = me_.name end
  end
  return max(90, min(178, WIRE_MAX - #nm - 2))
end

local function new_id()
  me.n = (me.n + 1) % 4096
  store.set("n", tostring(me.n))
  return me.tag .. string.format("%03x", me.n)
end

local function event_line(k, text, f, n)
  me.n = (me.n + 1) % 4096
  store.set("n", tostring(me.n))
  local id = me.tag .. string.format("%03x", me.n)
  local head = TAG .. k .. (f and ("+" .. f .. n) or "") .. " " .. id .. " "
  local body = head .. clean(text, min(SEND_MAX, line_max() - #head - 6))
  return body .. " ~" .. sig(body), id
end

-- one event "YYYYMMDD[+W8] text" -> k, text, f, n (nil and a reason if it's not right)
local function parse_event(e)
  local k, rule, text = e:match("^(%d%d%d%d%d%d%d%d)(%S*) (.+)$")
  if not k then return nil, "garbled" end
  if not from_key(k) then return nil, "bad date" end
  local f, n
  if rule ~= "" then
    f, n = rule:match("^%+(%u)(%d%d?)$")
    n = tonumber(n)
    if not (f and rule_ok(f, n)) then return nil, "bad repeat" end
  end
  text = clean(text, SEND_MAX)
  if text == "" then return nil, "empty" end
  return k, text, f, n
end

-- a line -> list of { id, k, text, f, n }, or nil and a reason ("not ours" for other chat)
local function parse_line(t)
  if type(t) ~= "string" then return nil, "not ours" end
  local at = t:find("[SC1] ", 1, true)                       -- tolerate anything in front of it
  if not at then return nil, "not ours" end
  t = t:sub(at):gsub("%s+$", "")
  local body, code = t:match("^(.-) ~(%x%x%x%x)$")
  if not body then return nil, "cut short or garbled" end
  if code:lower() ~= sig(body) then return nil, "check code wrong (changed or cut short)" end
  local out = {}
  local bid, items = body:match("^%[SC1%] b (%x%x%x%x%x%x) (.+)$")
  if bid then                                                -- a bundle: events split by |
    local i = 0
    for e in (items .. "|"):gmatch("([^|]*)|") do
      i = i + 1
      local k, text, f, n = parse_event(e)
      if k then out[#out + 1] = { id = bid:lower() .. string.format("%x", i), k = k, text = text, f = f, n = n } end
    end
    if #out == 0 then return nil, "no events in it" end
    return out
  end
  local k, rule, id, text = body:match("^%[SC1%] (%d%d%d%d%d%d%d%d)(%S*) (%x%x%x%x%x%x) (.+)$")
  if not k then return nil, "garbled" end
  local kk, tt, f, n = parse_event(k .. rule .. " " .. text)
  if not kk then return nil, tt end
  out[1] = { id = id:lower(), k = kk, text = tt, f = f, n = n }
  return out
end

-- ---------- sending ----------
local function pump_outbox(now)
  if #outbox == 0 or now < out_next_ms or out_denied then return end
  if not (mesh and mesh.send) then outbox = {}; return end
  if not chan_ok(chan) then outbox = {}; toast("No group channel: nothing sent"); return end   -- never Public or test
  local item = outbox[1]
  local ok, err, wait = mesh.send(chan, item.t)
  if ok then
    table.remove(outbox, 1)
    out_next_ms = now + 5200
    send_state = "ok"
    toast(item.done or ("Sent to " .. chan))
  elseif err == "permission requested" or err == "permission denied" then
    -- the first send raises WADAMESH's Allow prompt and fails; while it is up the answer reads
    -- as "denied". Keep the event and try again every few seconds while the app is open.
    send_state = err == "permission requested" and "asking" or (send_state == "asking" and "asking" or "denied")
    out_next_ms = now + 3000
    if now - perm_said_ms > 20000 then
      perm_said_ms = now
      toast(err == "permission requested" and "Tap Allow to let Shared Calendar post"
            or "Not allowed to post: Settings > App permissions > Shared Calendar")
    end
  elseif err == "duplicate" or err == "bad length" or err == "no such channel" then
    table.remove(outbox, 1)
    toast(err == "duplicate" and "Already sent that one" or err == "bad length" and "Too long to send"
          or ("No channel called " .. chan .. " on this device"))
  else                                                       -- "too fast" / "rate limited": wait, retry
    out_next_ms = now + ((tonumber(wait) or 5) * 1000) + 200
  end
end

local function send_event(k, text, f, n)
  if #outbox >= 4 then toast("Still sending: try again in a moment"); return false end
  local line, id = event_line(k, text, f, n)
  mark_seen(id); dirty_inbox = true                          -- our own echo is never asked about
  outbox[#outbox + 1] = { t = line }
  if out_next_ms < sys.millis() then out_next_ms = 0 end
  return true
end

-- ---------- receiving ----------
local function has_note(k, text)
  for _, t in ipairs(notes[k] or {}) do
    if t == text or (t:gsub("|", "/")) == text then return true end   -- | goes out as /
  end
  return false
end

function app.on_message(m)
  if not m or m.kind ~= "channel" or type(m.text) ~= "string" then return end
  if not chan or m.channel ~= chan then return end           -- only the group's channel
  heard.run = heard.run + 1
  dirty_draw = true                                          -- the group line shows it
  if not heard.ever then heard.ever = true; store.set("heard", "1") end
  local from = clean(m.sender, 20)
  if from == "" then from = "?" end
  local evs = parse_line(m.text)
  if not evs then return end                                 -- chat, or not a good line
  local added = 0
  for _, e in ipairs(evs) do
    local k, f, n, text = e.k, e.f, e.n, e.text
    local dup = false
    for _, q in ipairs(inbox) do
      if q.date == k and q.f == f and q.n == n and q.text == text then dup = true end
    end
    if seen[e.id] then                                       -- had it
    elseif (f and has_rep(k, f, n, text)) or (not f and has_note(k, text)) or dup then
      mark_seen(e.id)                                        -- already in the calendar or waiting
    else
      mark_seen(e.id)
      if #inbox >= INBOX_MAX then table.remove(inbox, 1) end
      inbox[#inbox + 1] = { id = e.id, date = k, f = f, n = n, from = from, text = text }
      added = added + 1
    end
  end
  dirty_inbox = true; widget_key = ""
  if added > 0 then
    toast(added == 1 and ("New event from " .. from .. ". See Inbox") or (added .. " events from " .. from .. ". See Inbox"))
    if sys.beep then sys.beep() end
  end
  if view == "inbox" and app.refresh_inbox then app.refresh_inbox() end
end

-- ---------- the month page ----------
local function cell_xy(i)                                   -- i = 0..41, row by row from Monday
  return GX + (i % 7) * CELL_W, TITLE_H + INFO_H + DAYS_H + (i // 7) * CELL_H
end

-- the 42 days on the page: the month, with the end of the last and start of the next greyed
local function page_days()
  local first = weekday(year, month, 1)
  local py, pm = add_months(year, month, -1)
  local ny, nm = add_months(year, month, 1)
  local plen, len = month_len(py, pm), month_len(year, month)
  local t = {}
  for i = 0, 41 do
    local d = i - (first - 1) + 1
    if d < 1 then t[i] = { y = py, m = pm, d = plen + d, out = true }
    elseif d > len then t[i] = { y = ny, m = nm, d = d - len, out = true }
    else t[i] = { y = year, m = month, d = d } end
  end
  return t
end

-- the first words that fit, remembered: the month page asks for the same few texts every draw
local snip_cache, snip_n = {}, 0
local function snippet(s, w, size)
  size = size or 10
  local ck = size .. ":" .. w .. ":" .. s
  local hit = snip_cache[ck]
  if hit then return hit end
  local out = s
  if ui.text_w(s, size) > w then
    local lo, hi = 1, #s                                     -- the longest cut that fits, by halves
    while lo < hi do
      local mid = (lo + hi + 1) // 2
      if ui.text_w(s:sub(1, mid) .. ".", size) <= w then lo = mid else hi = mid - 1 end
    end
    out = (s:sub(1, lo):gsub("%s+$", "")) .. "."
  end
  if snip_n > 300 then snip_cache, snip_n = {}, 0 end
  snip_cache[ck], snip_n = out, snip_n + 1
  return out
end

local function info_text()
  if not chan then return "No group yet: Menu > Channel", DARKRED end
  if #inbox > 0 then return "Inbox: " .. #inbox .. " new" .. (TOUCH and " (tap)" or ""), BLUE end
  return "Group: " .. chan, DARKRED
end

local function draw_menu_btn()                               -- drawn, not a widget: on_tap checks it
  cv:rect(W - 46, 2, 42, 18, 0x2A323C, true, 6)
  cv:text(W - 25 - ui.text_w("Menu", 12) // 2, 4, "Menu", PAPER, 12)
end

local function draw_month()
  cv:fill(PAPER)
  -- title: < Month Year >, the Menu button sits top right
  local title = MONTHS[month] .. " " .. year
  local tw = ui.text_w(title, 16)
  cv:text(8, 3, "<", RED, 16)
  cv:text(26, 3, title, DARKRED, 16)
  cv:text(34 + tw, 3, ">", RED, 16)
  draw_menu_btn()
  -- the group line: channel and inbox
  local it, ic = info_text()
  if #inbox > 0 then cv:rect(4, TITLE_H, W - 8, INFO_H - 1, 0xDCE6F7, true, 4) end
  cv:text(8, TITLE_H + 1, snippet(it, W - 16, 10), ic, 10)
  -- weekday band
  local by = TITLE_H + INFO_H
  cv:rect(0, by, W, DAYS_H, RED, true, 0)
  for c = 1, 7 do
    local x = GX + (c - 1) * CELL_W + (CELL_W - ui.text_w(DAYS[c], 10)) // 2
    cv:text(x, by + 2, DAYS[c], PAPER, 10)
  end
  -- the days
  local days = page_days()
  local n0 = days_of(days[0].y, days[0].m, days[0].d)
  local months, seen_m = {}, {}                             -- the (up to 3) months on the page, once each
  for _, dd in ipairs({ days[0], { y = year, m = month }, days[41] }) do
    local mk = dd.y * 12 + dd.m
    if not seen_m[mk] then seen_m[mk] = true; months[#months + 1] = { dd.y, dd.m } end
  end
  local hits = page_reps(n0, months)
  for i = 0, 41 do
    local x, y = cell_xy(i)
    local dd = days[i]
    local is_today = same(today, dd.y, dd.m, dd.d)
    if is_today then cv:rect(x, y, CELL_W, CELL_H, TODAY, true, 0)
    elseif dd.out then cv:rect(x, y, CELL_W, CELL_H, SHADE, true, 0) end
    local wd = i % 7 + 1
    local col = dd.out and GREY or (wd == 7 and RED or INK)
    local num = tostring(dd.d)
    local nw = ui.text_w(num, 12)
    local l, h = notes[key_of(dd.y, dd.m, dd.d)], hits[i]
    local count = (l and #l or 0) + (h and h.c or 0)
    if count == 0 then cv:text(x + 5, y, num, col, 12) end
    if count > 0 then
      -- something's on: a red tag behind the number (12 is the firmware's smallest font, so
      -- the number and one line of text need all the room the cell has)
      cv:rect(x + 2, y + 2, nw + 6, 12, dd.out and SHADE or 0xF6C9C5, true, 2)
      cv:text(x + 5, y, num, col, 12)
      if h and not dd.out then cv:rect(x + nw + 10, y + 10, 3, 3, BLUE, true, 0) end   -- a repeat: blue dot
      if count > 1 then cv:text(x + nw + 14, y, "+" .. (count - 1), dd.out and GREY or DARKRED, 12) end
      local first = (l and l[1]) or h.t
      if CELL_H >= 24 then cv:text(x + 2, y + CELL_H - 15, snippet(first, CELL_W - 4, 12), dd.out and GREY or INK, 12) end
    end
  end
  -- red grid lines
  local gy = TITLE_H + INFO_H + DAYS_H
  for r = 0, 6 do cv:line(GX, gy + r * CELL_H, GX + 7 * CELL_W, gy + r * CELL_H, RED) end
  for c = 0, 7 do cv:line(GX + c * CELL_W, gy, GX + c * CELL_W, gy + 6 * CELL_H, RED) end
  -- the chosen day
  for i = 0, 41 do
    if same(sel, days[i].y, days[i].m, days[i].d) then
      local x, y = cell_xy(i)
      cv:rect(x + 1, y + 1, CELL_W - 1, CELL_H - 1, SEL, false, 0)
      cv:rect(x + 2, y + 2, CELL_W - 3, CELL_H - 3, SEL, false, 0)
    end
  end
  if sys.millis() < toast_until then
    local msg = snippet(toast_msg, W - 40, 12)
    local tw2 = ui.text_w(msg, 12) + 16
    cv:rect((W - tw2) // 2, H - 26, tw2, 22, INK, true, 8)
    cv:text((W - tw2) // 2 + 8, H - 22, msg, PAPER, 12)
  end
end

local function show_month(y, m)
  year, month = y, m
  dirty_draw = true
end

-- move the chosen day, turning the page when it leaves the month
local function move_sel(n)
  local y, m, d = sel.y, sel.m, sel.d + n
  while d < 1 do y, m = add_months(y, m, -1); d = d + month_len(y, m) end
  while d > month_len(y, m) do d = d - month_len(y, m); y, m = add_months(y, m, 1) end
  sel = { y = y, m = m, d = d }
  if y ~= year or m ~= month then show_month(y, m) end
  dirty_draw = true
end

local function turn(n)
  local y, m = add_months(year, month, n)
  show_month(y, m)
  sel = { y = y, m = m, d = min(sel.d, month_len(y, m)) }
end

local function go_today()
  read_today()
  sel = { y = today.y, m = today.m, d = today.d }
  show_month(today.y, today.m)
end

-- ---------- screens ----------
local open_month, open_day, open_note, open_inbox, open_item, open_menu, open_chan, open_help, sync_input
local open_series, open_repeat, open_setup

local function heading(t, sub)
  cv:fill(PAPER)
  cv:rect(0, 0, W, 26, RED, true, 0)
  cv:text(8, 4, snippet(t, W - 16, 16), PAPER, 16)
  if sub then cv:text(8, 27, snippet(sub, W - 16, 12), DARKRED, 12) end
end

local function list_area(y) cv:rect(0, y, W, H - y, LISTBG, true, 0); cv:line(0, y, W, y, RED) end

-- One drawing area and one list, made once and used by every screen. The firmware keeps the memory
-- of each canvas until the app closes, so a new one per screen would slowly use it all up.
local function new_screen(v)
  view = v
  if not cv then cv = ui.canvas(W, H); cv:pos(0, 0) end
  if list then list:clear(); list:pos(W + 20, 0) end        -- out of sight until a screen needs it
  cv:fill(PAPER)
end
-- where the list's dark area starts: room for n rows at the bottom, or the whole page under the title
local function list_top(n)
  if not n then return 46 end
  return max(46, H - n * ((ui.text_h and ui.text_h(12) or 15) + 14) - 8)
end
local function place_list(x, y)                              -- as tall as the tallest page needs: lower
  if not list then list = ui.list(8, 50, W - 16, H - 52) end -- down it hangs off the bottom, empty there
  list:pos(x, y)
end
local function make_list(n) local y = list_top(n); list_area(y); place_list(8, y + 4) end

local function day_title(s)
  return LONG_DAY[weekday(s.y, s.m, s.d)] .. " " .. s.d .. " " .. MONTHS[s.m] .. " " .. s.y
end

local function wrap(text, x, y, w, size, col, bottom)
  local line, lh = "", (ui.text_h and ui.text_h(size) or size + 3)
  if y + lh > bottom then return end                         -- no room for even one line
  for word in text:gmatch("%S+") do
    local try = line == "" and word or (line .. " " .. word)
    if ui.text_w(try, size) > w and line ~= "" then
      if y + 2 * lh > bottom then cv:text(x, y, line .. " ...", col, size); return end
      cv:text(x, y, line, col, size); y = y + lh; line = word
    else line = try end
  end
  if line ~= "" then cv:text(x, y, line, col, size) end
end

local function inbox_label() return #inbox == 0 and "Inbox" or ("Inbox (" .. #inbox .. ")") end

local function add_note()
  local k = key_of(sel.y, sel.m, sel.d)
  ui.input("Note for " .. sel.d .. " " .. MONTHS[sel.m]:sub(1, 3), "", function(t)
    if not t then return end
    t = clean(t, NOTE_MAX)
    if t == "" then return end
    if used_bytes() + #t + 10 > 30000 then toast("Notes are full: delete some old ones"); return end
    notes[k] = notes[k] or {}
    notes[k][#notes[k] + 1] = t
    dirty_notes = true
    open_day()
  end, NOTE_MAX)
end

open_month = function()
  new_screen("month")
  dirty_draw = true
  sync_input()
end

local function add_repeating()
  ui.input("Repeats from " .. sel.d .. " " .. MONTHS[sel.m]:sub(1, 3), "", function(t)
    if not t then return end
    t = clean(t, NOTE_MAX)
    if t == "" then return end
    open_repeat({ text = t, start = key_of(sel.y, sel.m, sel.d), f = "W", n = 0 })
  end, NOTE_MAX)
end

open_day = function()
  new_screen("day")
  local l = notes[key_of(sel.y, sel.m, sel.d)] or {}
  local rs = reps_on(sel.y, sel.m, sel.d)
  local count = #l + #rs
  heading(day_title(sel), count == 0 and "Nothing on yet" or (count == 1 and "1 event: open it to send it" or count .. " events: open one to send it"))
  make_list()
  for i, t in ipairs(l) do
    list:add(snippet(t, W - 50, 14), function() open_note(i) end)
  end
  for _, j in ipairs(rs) do
    local r = reps[j]
    local tail = "  (" .. FREQ_SHORT[r.f] .. ")"
    list:add(snippet(r.text, W - 50 - ui.text_w(tail, 14), 14) .. tail, function() open_series(j) end)
  end
  list:add("+ Add a note", add_note)
  list:add("+ Add a repeating event", add_repeating)
  if #inbox > 0 then list:add(inbox_label(), function() open_inbox() end) end
  list:add("Menu >", function() open_menu() end)
  list:add("< Back to " .. MONTHS[month], open_month)
  sync_input()
end

-- asks before anything goes out; back() returns to the screen it came from
local function open_send(k, full, f, n, back)
  new_screen("send")
  local text = clean(full, SEND_MAX)
  local s = from_key(k)
  local when = f and (rule_text(f, n) .. " from " .. short_date(s)) or short_date(s)
  heading("Send to " .. chan .. "?", when .. (#full > SEND_MAX and "  (first " .. SEND_MAX .. " characters)" or ""))
  wrap(text, 10, 48, W - 20, 14, INK, list_top(2) - 16)
  cv:text(10, list_top(2) - 15, "Everyone on " .. snippet(chan, 120, 10) .. " can add it.", GREY, 10)
  make_list(2)
  list:add("Yes, send it", function()
    if send_event(k, text, f, n) then toast("Sending to " .. chan) end
    back()
  end)
  list:add("No", back)
  sync_input()
end

open_note = function(i)
  local l = notes[key_of(sel.y, sel.m, sel.d)]
  if not (l and l[i]) then open_day(); return end
  new_screen("note")
  heading(day_title(sel) .. (#l > 1 and ("  (" .. i .. "/" .. #l .. ")") or ""))
  local rows = 5
  wrap(l[i], 10, 28, W - 20, 14, INK, list_top(rows))
  make_list(rows)
  if chan then
    list:add("Send to " .. chan, function() open_send(key_of(sel.y, sel.m, sel.d), l[i], nil, nil, function() open_note(i) end) end)
  else
    list:add("Send (pick a group channel first)", function() open_chan() end)
  end
  list:add("Make it repeat", function()
    open_repeat({ text = l[i], start = key_of(sel.y, sel.m, sel.d), f = "W", n = 0, note = i })
  end)
  list:add("Edit", function()
    ui.input("Edit note", l[i], function(t)
      if not t then return end
      t = clean(t, NOTE_MAX)
      if t == "" then return end
      l[i] = t
      dirty_notes = true
      open_note(i)
    end, NOTE_MAX)
  end)
  list:add("Delete", function()                             -- asks first
    new_screen("del")
    heading("Delete this note?", day_title(sel))
    wrap(l[i], 10, 48, W - 20, 12, INK, list_top(2))
    make_list(2)
    list:add("No, keep it", function() open_note(i) end)
    list:add("Yes, delete it", function()
      table.remove(l, i)
      if #l == 0 then notes[key_of(sel.y, sel.m, sel.d)] = nil end
      dirty_notes = true
      open_day()
    end)
    sync_input()
  end)
  list:add("< Back", open_day)
  sync_input()
end

-- ---------- repeating events: the series screen and the Repeat screen ----------
open_series = function(j)
  local r = reps[j]
  if not r then open_day(); return end
  new_screen("series")
  heading(snippet(r.text, W - 16, 16), rule_text(r.f, r.n) .. " from " .. short_date(r.s))
  local rows = 5
  wrap(r.text, 10, 44, W - 20, 12, INK, list_top(rows))
  make_list(rows)
  if chan then
    list:add("Send to " .. chan, function() open_send(r.start, r.text, r.f, r.n, function() open_series(j) end) end)
  else
    list:add("Send (pick a group channel first)", function() open_chan() end)
  end
  list:add("Change the repeat", function()
    open_repeat({ text = r.text, start = r.start, f = r.f, n = r.n, edit = j })
  end)
  list:add("Edit the text", function()
    ui.input("Edit event", r.text, function(t)
      if not t then return end
      t = clean(t, NOTE_MAX)
      if t == "" then return end
      r.text = t; dirty_reps = true; widget_key = ""
      open_series(j)
    end, NOTE_MAX)
  end)
  list:add("Delete the whole series", function()             -- asks first
    new_screen("del")
    heading("Delete this series?", rule_text(r.f, r.n) .. " from " .. short_date(r.s))
    wrap(r.text, 10, 48, W - 20, 12, INK, list_top(2))
    make_list(2)
    list:add("No, keep it", function() open_series(j) end)
    list:add("Yes, delete every date", function()
      table.remove(reps, j); dirty_reps = true; widget_key = ""
      open_day()
    end)
    sync_input()
  end)
  list:add("< Back", open_day)
  sync_input()
end

-- draft = { text, start, f, n, note = index of the note it replaces, edit = index of the series }
open_repeat = function(draft)
  new_screen("repeat")
  local s = from_key(draft.start)
  local function describe()
    local top = list_top(4)                                  -- the two lines sit just above the rows
    local size = top < 80 and 12 or 14
    cv:rect(0, 42, W, top - 42, PAPER, true, 0)
    local on = ({ W = "on " .. LONG_DAY[weekday(s.y, s.m, s.d)] .. "s",
                  F = "on alternate " .. LONG_DAY[weekday(s.y, s.m, s.d)] .. "s",
                  M = "on the " .. s.d .. (s.d > 28 and " (or the month's last day)" or ""),
                  Y = "on " .. s.d .. " " .. MONTHS[s.m] })[draft.f]
    cv:text(10, top - 15 - (size == 14 and 18 or 15), snippet(FREQ_LONG[draft.f] .. ", " .. on, W - 20, size), INK, size)
    cv:text(10, top - 15, "Starts " .. short_date(s) .. (draft.n > 0 and (", ends after " .. draft.n .. " times") or ", no end"), DARKRED, 12)
  end
  heading("Repeat", snippet(draft.text, W - 16, 12))
  describe()
  make_list(4)
  local function often_label() return "How often: " .. FREQ_LONG[draft.f] end
  local function ends_label() return "Ends: " .. (draft.n == 0 and "never" or ("after " .. draft.n .. " times")) end
  list:add(often_label(), function()
    local i = 1
    for k, f in ipairs(FREQS) do if f == draft.f then i = k end end
    draft.f = FREQS[i % #FREQS + 1]
    if list.set then list:set(1, often_label()); describe() else open_repeat(draft) end
  end)
  list:add(ends_label(), function()
    local i = 1
    for k, n in ipairs(ENDS) do if n == draft.n then i = k end end
    draft.n = ENDS[i % #ENDS + 1]
    if list.set then list:set(2, ends_label()); describe() else open_repeat(draft) end
  end)
  list:add("Save", function()
    if draft.edit then
      local r = reps[draft.edit]
      if r then r.f, r.n = draft.f, draft.n; dirty_reps = true end
    else
      if used_bytes() + #draft.text + 20 > 30000 then toast("Calendar is full: delete some old events"); return end
      if not add_rep(draft.start, draft.f, draft.n, draft.text) then
        toast(#reps >= REPS_MAX and ("Up to " .. REPS_MAX .. " repeating events") or "That one is already there"); return
      end
      if draft.note then                                     -- the note became the series
        local k = draft.start
        local l = notes[k]
        if l and l[draft.note] == draft.text then
          table.remove(l, draft.note)
          if #l == 0 then notes[k] = nil end
          dirty_notes = true
        end
      end
    end
    widget_key = ""
    sel = { y = s.y, m = s.m, d = s.d }; show_month(s.y, s.m)
    open_month(); toast(FREQ_LONG[draft.f] .. ": saved")
  end)
  list:add("Cancel", function()
    if draft.edit then open_series(draft.edit) elseif draft.note then open_note(draft.note) else open_day() end
  end)
  sync_input()
end

-- ---------- the inbox: events from the group, waiting for you ----------
local add_all_received
open_inbox = function()
  new_screen("inbox")
  heading("Inbox", #inbox == 0 and "Nothing new" or ("From " .. (chan or "your group") .. ". Tap one to add or reject"))
  make_list()
  if #inbox > 1 then
    list:add("Add all " .. #inbox, function()
      local n, full = add_all_received()
      open_inbox()
      toast(full and ("Added " .. n .. ". Repeats are full") or ("Added " .. n))
    end)
  end
  for i = #inbox, 1, -1 do                                   -- newest first
    local e = inbox[i]
    local s = from_key(e.date)
    list:add(snippet(short_date(s) .. (e.f and (" " .. FREQ_SHORT[e.f]) or "") .. "  " .. e.from .. ": " .. e.text, W - 40, 14),
      function() open_item(e.id) end)
  end
  if #inbox > 1 then
    list:add("Reject all " .. #inbox, function()
      new_screen("rejall")
      heading("Reject all " .. #inbox .. "?")
      make_list(2)
      list:add("No", function() open_inbox() end)
      list:add("Yes, reject all", function()
        inbox = {}; dirty_inbox = true; widget_key = ""
        open_inbox(); toast("Inbox cleared")
      end)
      sync_input()
    end)
  end
  list:add("< Back", open_month)
  sync_input()
end
app.refresh_inbox = function() open_inbox() end

local function find_item(id)
  for i, e in ipairs(inbox) do if e.id == id then return i, e end end
end

open_item = function(id)
  local i, e = find_item(id)
  if not e then open_inbox(); return end
  local s = from_key(e.date)
  new_screen("item")
  local l = notes[e.date] or {}
  if e.f then
    heading("From " .. e.from, rule_text(e.f, e.n) .. " from " .. short_date(s))
  else
    heading("From " .. e.from, day_title(s) .. (#l > 0 and ("  (" .. #l .. " already)") or ""))
  end
  local rows = 3
  wrap(e.text, 10, 48, W - 20, 14, INK, list_top(rows))
  make_list(rows)
  list:add("Add", function()
    if used_bytes() + #e.text + 20 > 30000 then toast("Notes are full: delete some old ones"); return end
    if e.f then
      if not has_rep(e.date, e.f, e.n, e.text) and not add_rep(e.date, e.f, e.n, e.text) then
        toast("Up to " .. REPS_MAX .. " repeating events: delete one first"); return
      end
    elseif not has_note(e.date, e.text) then
      notes[e.date] = notes[e.date] or {}
      notes[e.date][#notes[e.date] + 1] = e.text
      dirty_notes = true
    end
    table.remove(inbox, i); dirty_inbox = true; widget_key = ""
    sel = s; show_month(s.y, s.m); open_inbox()
    toast("Added to " .. short_date(s))
  end)
  list:add("Reject", function()
    table.remove(inbox, i); dirty_inbox = true; widget_key = ""
    open_inbox()
    toast("Rejected")
  end)
  list:add("< Back", function() open_inbox() end)
  sync_input()
end

-- ---------- Add all ----------
add_all_received = function()
  local n, full = 0, false
  for i = #inbox, 1, -1 do
    local e = inbox[i]
    if e.f then
      if has_rep(e.date, e.f, e.n, e.text) or add_rep(e.date, e.f, e.n, e.text) then n = n + 1; table.remove(inbox, i)
      else full = true end
    else
      if not has_note(e.date, e.text) then
        notes[e.date] = notes[e.date] or {}
        notes[e.date][#notes[e.date] + 1] = e.text
        dirty_notes = true
      end
      n = n + 1; table.remove(inbox, i)
    end
  end
  dirty_inbox = true; widget_key = ""; dirty_draw = true
  return n, full
end

-- ---------- setup: permissions and channel, with a live check of each ----------
open_setup = function()
  new_screen("setup")
  heading("Setup guide", "Once per device. Hears only while open")
  local y = 44
  local function step(ok, t1, t2)
    cv:text(8, y, ok and "OK" or "--", ok and 0x1E8E3E or RED, 12)
    cv:text(34, y, t1, INK, 12); y = y + 14
    if t2 then cv:text(34, y, t2, 0x6B6B6B, 10); y = y + 12 end
    y = y + 1
  end
  step(chan ~= nil, "1. Pick the group's private channel", chan and ("Using " .. chan) or "Below: Channel")
  step(heard.ever, "2. Settings > App permissions > Shared",
       heard.ever and "Calendar: Read channel messages is ON" or "Calendar: turn ON Read channel messages")
  step(send_state == "ok", "3. Post to channels as me: Allow it",
       send_state == "ok" and "Sending works" or send_state == "denied" and "Refused: turn it ON in the same place"
       or "Asked on your first Send, or turn it ON there")
  make_list(2)
  list:add(chan and ("Channel: " .. chan) or "Pick the channel >", function() open_chan(open_setup) end)
  list:add("< Back", function() open_help() end)
  sync_input()
end

-- ---------- menu, channel, help ----------
local function chan_label() return "Channel: " .. (chan or "(pick one)") end

open_menu = function()
  new_screen("menu")
  heading("Menu", chan and ("Group channel: " .. chan) or "No group channel yet")
  make_list()
  list:add(inbox_label(), function() open_inbox() end)
  list:add(chan_label(), function() open_chan() end)
  list:add("Help", function() open_help() end)
  list:add("< Back", open_month)
  sync_input()
end

open_chan = function(back)
  back = back or open_menu
  new_screen("chan")
  local cs = private_channels()
  heading("Group channel", #cs == 0 and "No private channel on this device yet" or "Pick the channel your group shares")
  local rows = #cs + (chan and 2 or 1)
  local y = 44
  if list_top(rows) >= y + 45 then for _, t in ipairs({ "One of you makes a private channel in", "WADAMESH and shares it. Everyone picks it", "here. Not Public, #hashtag or test channels." }) do
    cv:text(10, y, t, INK, 12); y = y + 15
  end end
  make_list(rows)
  for _, c in ipairs(cs) do
    list:add((c == chan and "* " or "") .. c, function()
      if c ~= chan then chan = c; store.set("chan", "c:" .. c); outbox = {} end
      back()
      toast("Group channel: " .. c)
    end)
  end
  if chan then
    list:add("Stop using " .. chan, function()
      chan = nil; store.set("chan", ""); outbox = {}
      toast("No group channel: nothing sent or received"); back()
    end)
  end
  list:add("< Back", function() back() end)
  sync_input()
end

local HELP = {
  "First time? Open the Setup guide below.",
  "Send: open an event, then Send to your group.",
  "Received events wait in the Inbox: Add or Reject.",
  "Repeats: + Add a repeating event (blue dot).",
  "It only hears the group while the app is open.",
  "Keys: M menu, I inbox, T today, , . month.",
}
open_help = function()
  new_screen("help")
  heading("Help")
  local y = 30
  for _, para in ipairs(HELP) do
    local line = ""
    for word in para:gmatch("%S+") do
      local try = line == "" and word or (line .. " " .. word)
      if ui.text_w(try, 12) > W - 20 and line ~= "" then cv:text(10, y, line, INK, 12); y = y + 15; line = word
      else line = try end
    end
    cv:text(10, y, line, INK, 12); y = y + 16
  end
  make_list(2)
  list:add("Setup guide >", function() open_setup() end)
  list:add("< Back", function() open_menu() end)
  sync_input()
end

-- ---------- home widget ----------
local function publish()
  if not (caps.widget and wada.widget) then return end
  local l = {}
  for _, t in ipairs(notes[key_of(today.y, today.m, today.d)] or {}) do l[#l + 1] = t end
  for _, j in ipairs(reps_on(today.y, today.m, today.d)) do l[#l + 1] = reps[j].text end
  local value = short_date(today)
  local line = #l == 0 and "Nothing on today" or ((#l > 1 and (#l .. " on: ") or "") .. l[1])
  if #inbox > 0 then line = #inbox .. " new. " .. line end
  line = line:sub(1, 47)
  local k = value .. "|" .. line
  if k == widget_key then return end                         -- the widget is a file: only on change
  if wada.widget.set({ title = "Shared Calendar", value = value, line = line }) ~= false then widget_key = k end
end

-- ---------- lifecycle ----------
function app.on_open(w, h)
  W, H = w, h
  CELL_W = W // 7
  GX = (W - CELL_W * 7) // 2
  CELL_H = (H - TITLE_H - INFO_H - DAYS_H - 1) // 6
  local c = tostring(store.get("chan", ""))
  if c:sub(1, 2) == "c:" then c = c:sub(3) end
  chan = c ~= "" and c or nil
  -- the store hands back anything that looks like a number AS a number ("407" -> 407.0) once
  -- it has been saved, so text values go in with a letter in front
  local tag = tostring(store.get("tag", "")):match("^t(%x%x%x)$")
  if not tag then
    tag = string.format("%03x", (sys.random and sys.random(0, 4095)) or (sys.millis() % 4096))
    store.set("tag", "t" .. tag)
  end
  me.tag = tag
  me.n = math.tointeger(tonumber(store.get("n", 0)) or 0) or 0
  settle_channel()
  heard.ever = tostring(store.get("heard", "")):sub(1, 1) == "1"
  load_notes()
  load_reps()
  load_inbox()
  if not read_today() then toast("Clock not set yet: showing January") end
  go_today()
  open_month()                                               -- always the calendar first
  if not chan then toast("New here? Menu > Help > Setup guide") end
  wada.timer.every(250)
end

local frame = 0
function app.on_tick()
  tap_tick(view)
  frame = frame + 1
  local now = sys.millis()
  if pending_ok then pending_ok = false; if view == "month" then open_day() end end
  pump_outbox(now)
  save_files()
  if frame % 240 == 1 then                                  -- once a minute: has the date changed?
    local was = key_of(today.y, today.m, today.d)
    read_today()
    if key_of(today.y, today.m, today.d) ~= was then dirty_draw = true end
  end
  if frame % 8 == 1 then publish() end                      -- writes only when the text changes
  if view == "month" then
    if toast_until > 0 and now >= toast_until then toast_until = 0; dirty_draw = true end
    if dirty_draw then dirty_draw = false; draw_month() end
  end
end

local function handle_input(ev)
  if tap_input(ev, view) then return end
  if view ~= "month" then return end
  local d = ev.type == "swipe" and ev.dir or ev.type == "key" and ev.key or nil
  if type(d) == "string" and #d == 1 then d = d:lower() end
  -- OK on a d-pad board arrives as down, up and "enter": count it once, and open the day on the
  -- next tick so the rest of the press can't pick a row there by itself
  local ok = d == "enter" or (not TOUCH and ev.type == "up")
  if ok then
    local now = sys.millis()
    if now - ok_ms >= 400 then ok_ms = now; pending_ok = true end
    return
  end
  if d == "left" then move_sel(-1)
  elseif d == "right" then move_sel(1)
  elseif d == "up" then move_sel(-7)
  elseif d == "down" then move_sel(7)
  elseif d == "," or d == "[" then turn(-1)
  elseif d == "." or d == "]" then turn(1)
  elseif d == "t" then go_today()
  elseif d == "m" or d == "l" then open_menu()
  elseif d == "i" or d == "q" then open_inbox()
  end
end
app.on_input = handle_input

-- With no touch screen the firmware walks its cursor over lists only while the app has no
-- on_input: the app takes the keys on the month page and hands them back on the others.
sync_input = function()
  if TOUCH then return end
  local want = handle_input
  if view ~= "month" then want = nil end
  if app.on_input ~= want then app.on_input = want end
end

function app.on_tap(ev)
  if view ~= "month" then return end
  if ev.y < TITLE_H then
    if ev.x > W - 50 then open_menu(); return end           -- the Menu button
    local tw = ui.text_w(MONTHS[month] .. " " .. year, 16)
    if ev.x < 24 then turn(-1) elseif ev.x > 28 + tw then turn(1) else go_today() end
    return
  end
  if ev.y < TITLE_H + INFO_H then                           -- the group line
    if not chan then open_chan() else open_inbox() end
    return
  end
  local gy = TITLE_H + INFO_H + DAYS_H
  if ev.y < gy then return end
  local c, r = (ev.x - GX) // CELL_W, (ev.y - gy) // CELL_H
  if c < 0 or c > 6 or r < 0 or r > 5 then return end
  local dd = page_days()[r * 7 + c]
  sel = { y = dd.y, m = dd.m, d = dd.d }
  if dd.out then show_month(dd.y, dd.m) end
  open_day()
end

function app.on_close()
  if fs and fs.write then
    if dirty_notes then fs.write(FILE, notes_text()) end
    if dirty_inbox then fs.write(INBOX_FILE, inbox_text()) end
    if dirty_reps then fs.write(REP_FILE, reps_text()) end
  end
end

return app
