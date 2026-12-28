-- SPDX-License-Identifier: GPL-3.0-or-later
-- Four in a row: beat four opponents, with undos, ranks, badges and discs to open.
-- The device thinks ahead without freezing the app.

-- ======================================================================================
-- UI KIT: the same in every template. You can leave it alone and scroll down to YOUR APP.
--
--   show{ title = "Menu", text = "...", rows = { { "Settings >", open_settings }, ... } }     a list page
--   show{ title = "Home", draw = fn, menu = open_menu, back = fn, tick = fn, tap = fn(x, y),
--         keys = { ok = fn, up = fn, down = fn, left = fn, right = fn, m = fn }, typed = fn(letter) }    a drawn page
--   button("Save", x, y, w, h, fn)   inside draw: a button to tap      redraw()   draw the page again soon
--   ask(title, start_text, fn, max)  the typing window                 toast(text)   a short message
--   confirm(title, text, "Yes, delete", yes, no)                       choose(title, options, current, fn, back)
--   fit(text, w, size)  cut to a width                                 para(text, x, y, w, size, color, bottom)  wrapped
--   save_soon("file.txt", function() return text end)                  save_value(key, text), load_value(key, default)
--
-- It works by touch on the T-Deck and by keys on the ThinkNode M9, where Right opens the menu and Left goes back.
local app = {}
local ui, sys, store, mesh, fs = wada.ui, wada.sys, wada.store, wada.mesh, wada.fs
local floor, min, max = math.floor, math.min, math.max
local caps = sys.caps()
local TOUCH = caps.touch ~= false
local BG, PANEL, BOX, MINE, EDGE = 0x0D121B, 0x060A18, 0x1B2230, 0x17324A, 0x46515F
local WHITE, GREY, GOLD, CYAN, GREEN, RED = 0xFFFFFF, 0x8A919C, 0xFFC94A, 0x5FD7E8, 0x4DD07A, 0xFF6B6B
local W, H, HEAD = 320, 218, 26            -- the page, and the height of the title bar
local cv, list, page                       -- one canvas and one list, reused: a canvas's memory is only freed on closing
local btns, dirty, ok_next, ok_ms = {}, false, nil, -1e9
local to_save, save_ms = {}, -1e9
local finger = { on = TOUCH and not caps.tap, enter = -1e9 }     -- beta_112 has no app.on_tap: build taps from down and up

local function toast(text) sys.toast(text) end
local function redraw() dirty = true end
local function clean(s, n) return (tostring(s or ""):gsub("%c+", " "):gsub("^%s+", ""):gsub("%s+$", "")):sub(1, n or 200) end
local function fit(s, w, size)
  if ui.text_w(s, size) <= w then return s end
  local lo, hi = 0, #s
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if ui.text_w(s:sub(1, mid) .. "..", size) <= w then lo = mid else hi = mid - 1 end
  end
  return s:sub(1, lo) .. ".."
end
local function wrap(text, w, size)
  local out, line = {}, ""
  for word in text:gmatch("%S+") do
    word = fit(word, w, size)
    local try = line == "" and word or line .. " " .. word
    if line ~= "" and ui.text_w(try, size) > w then out[#out + 1] = line; line = word else line = try end
  end
  if line ~= "" then out[#out + 1] = line end
  return out
end
local function para(text, x, y, w, size, color, bottom)      -- returns the y below it
  local lh = ui.text_h(size)
  for _, l in ipairs(wrap(text, w, size)) do
    if y + lh > (bottom or H) then break end
    cv:text(x, y, l, color, size)
    y = y + lh
  end
  return y
end
local function button(text, x, y, w, h, fn)
  btns[#btns + 1] = { x = x, y = y, w = w, h = h, fn = fn }
  cv:rect(x, y, w, h, 0x2A323C, true, 6)
  cv:rect(x, y, w, h, EDGE, false, 6)
  cv:text(x + (w - ui.text_w(text, 14)) // 2, y + (h - ui.text_h(14)) // 2, text, WHITE, 14)
end

local function rows_top(n) return max(HEAD + 20, H - n * (ui.text_h(12) + 14) - 8) end
local function draw_page()
  dirty, btns = false, {}
  cv:fill(BG)
  if page.draw then page.draw() end
  if page.rows then
    local top = rows_top(#page.rows)
    cv:rect(0, top, W, H - top, 0x16191F)
    if page.text then para(page.text, 10, HEAD + 4, W - 20, 12, GREY, top) end
  end
  cv:rect(0, 0, W, HEAD, PANEL)                              -- last, over anything that sticks out
  local label = page.menu and (page.menu_label or (TOUCH and "Menu" or "Menu >"))
  local mw = label and ui.text_w(label, 14) + 14 or 0
  cv:text(8, 4, fit(page.title or "", W - mw - 20, 16), WHITE, 16)
  if label then button(label, W - mw - 4, 3, mw, 20, page.menu) end
end

local on_key
local function show(p)
  if page and page.leave then page.leave() end
  page, ok_next, ok_ms = p, nil, sys.millis()                -- the end of an OK press must not act on the new page
  if not cv then cv = ui.canvas(W, H); cv:pos(0, 0) end
  if list then list:clear(); list:pos(W + 20, 0) end
  draw_page()
  if p.rows then
    if not list then list = ui.list(8, HEAD + 24, W - 16, H - HEAD - 26) end
    list:pos(8, rows_top(#p.rows) + 4)
    for _, r in ipairs(p.rows) do list:add(r[1], function() if r[2] then r[2]() end end) end
    if p.select then list:select(p.select) end
  end
  if not TOUCH then app.on_input = not p.rows and on_key or nil end     -- the M9's cursor walks a list only without on_input
end

local function ask(title, start, fn, n)
  ui.input(title, tostring(start or ""), function(t) if t then fn(clean(t, n)) end redraw() end, n or 60)
end
local function confirm(title, text, yes_text, yes, no)
  show{ title = title, text = text, rows = { { "No", no }, { yes_text, yes } } }
end
local function choose(title, options, current, fn, back)
  local rows, at = {}, nil
  for i, o in ipairs(options) do
    if o == current then at = i end
    rows[i] = { (o == current and "* " or "") .. o, function() fn(o, i) end }
  end
  rows[#rows + 1] = { "< Back", back }
  show{ title = title, rows = rows, select = at }
end

local function load_value(key, default) return tostring(store.get(key, "")):match("^=(.*)$") or default end
local function save_value(key, text) store.set(key, "=" .. text) end      -- the = keeps "007" from coming back as the number 7
local function save_soon(name, fn) to_save[name] = fn end                 -- files take one write a second
local function save_files(now)
  if now - save_ms < 1200 then return end
  local name, fn = next(to_save)
  if not name then return end
  save_ms = now
  if fs.write(name, fn()) then to_save[name] = nil end
end

local function press(k)
  local p = page
  local f = p.keys and p.keys[k]
  if f then f()
  elseif #k == 1 and p.typed then p.typed(k)
  elseif k == "right" and p.menu and not TOUCH then p.menu()
  elseif (k == "backspace" or (k == "left" and not TOUCH)) and p.back then p.back()
  else return end
  redraw()
end
on_key = function(ev)
  local t, now = ev.type, sys.millis()
  if finger.on then
    if t == "down" then finger.at = { x = ev.x, y = ev.y, page = page }; return
    elseif t == "up" then
      local d = finger.at
      finger.at = nil
      if d and now - finger.enter > 300 and math.abs(ev.x - d.x) <= 12 and math.abs(ev.y - d.y) <= 12 then finger.tap = d end
      return
    elseif t == "swipe" then finger.at = nil
    elseif ev.key == "enter" then finger.enter, finger.tap = now, nil end
  end
  local k = t == "swipe" and ev.dir or t == "key" and ev.key or nil
  if k == "enter" or (t == "up" and not TOUCH) then          -- OK on the M9 comes as down, up and enter: count it once
    if now - ok_ms >= 400 then ok_ms, ok_next = now, page end
  elseif k then
    if #k == 1 then ok_ms = -1e9 end                         -- Enter counts straight after typing
    press(k)
  end
end
app.on_input = on_key
function app.on_tap(ev)
  if ev.type == "long" then if page.hold then page.hold(ev.x, ev.y); redraw() end return end
  for _, b in ipairs(btns) do
    if ev.x >= b.x - 3 and ev.x <= b.x + b.w + 3 and ev.y >= b.y - 3 and ev.y <= b.y + b.h + 3 then b.fn(); redraw(); return end
  end
  if page.tap then page.tap(ev.x, ev.y); redraw() end
end
function app.on_open(w, h)
  W, H = w, h
  app.start()
  wada.timer.every(app.tick_ms or 250)
end
function app.on_tick()
  local t, p = finger.tap, ok_next
  finger.tap, ok_next = nil, nil
  if t and t.page == page then app.on_tap({ type = "tap", x = t.x, y = t.y }) end
  if p and p == page then press("ok") end                    -- on the tick, so the rest of the press can't pick a row
  if page.tick then page.tick() end
  save_files(sys.millis())
  if dirty then draw_page() end
end
function app.on_close()
  if app.stop then app.stop() end
  if page and page.leave then page.leave() end
  for name, fn in pairs(to_save) do fs.write(name, fn()) end
end
-- ================================ END OF THE UI KIT ==================================

-- GOAL KIT: title page, ranks, badges, unlocks, board colours, rewards and best scores, the same in every game that has goals.
-- A game fills in G: name, icon, help, levels, par, new(), draw(), title(), badges, unlocks, stats, helper, and any of keys,
-- tap(x, y), hold(x, y), typed(letter), tick(), anim() (true while something moves), pack() and unpack(text).
-- It calls finish(title, text, result, stars) at the end; stars is nil when the game was lost.
local G = { level = 1, secs = 0, on = false, unlocks = {}, stats = {} }
local open_title, open_pause, open_menu, play, kept
local function middle(text, y, color, size, x, w) cv:text((x or 0) + ((w or W) - ui.text_w(text, size)) // 2, y, text, color, size) end
local function clock(s) return string.format("%d:%02d", s // 60, s % 60) end
local function shuffle(t) for i = #t, 2, -1 do local j = sys.random(1, i); t[i], t[j] = t[j], t[i] end return t end
local function level_name() return G.levels[G.level] end
local function mix(a, b, part)                               -- a colour between two, part is 0 to 100
  local out = 0
  for s = 0, 16, 8 do
    local x, y = a >> s & 255, b >> s & 255
    out = out | (x + (y - x) * part // 100) << s
  end
  return out
end

-- BOARD COLOURS: name, the rank that opens it, page, title bar, board, second shade, lines, bright
local LOOKS = {
  { "Night", 1, 0x0D121B, 0x060A18, 0x1B2230, 0x273246, 0x506078, 0x5FD7E8 },
  { "Forest", 2, 0x0C1710, 0x06100A, 0x17291D, 0x213C2C, 0x4C7158, 0x7BE08A },
  { "Ocean", 4, 0x081826, 0x04101C, 0x10283E, 0x183A5A, 0x43709A, 0x63B8FF },
  { "Sunset", 7, 0x1E1016, 0x14080E, 0x331B24, 0x4A2733, 0x86505D, 0xFF9F6B },
  { "Candy", 10, 0x1C1024, 0x130918, 0x2E1B3C, 0x422855, 0x7B5796, 0xFF8AD8 },
  { "Royal", 14, 0x14120A, 0x0C0A04, 0x282310, 0x3C3419, 0x85743A, 0xFFD75E },
}
local ALT, LINE, SOFT, ACCENT
local function set_look(n)
  local l = LOOKS[n] or LOOKS[1]
  BG, PANEL, BOX, ALT, LINE, ACCENT = l[3], l[4], l[5], l[6], l[7], l[8]
  SOFT = mix(BOX, ACCENT, 32)
end

-- PICTURES: 8 rows of 8 dots, two hex digits a row
local ART = {
  star = "1818FF7E3C7E66C3", cup = "7EFFBD7E3C18183C", clock = "3C4291919D81423C", flame = "1018387C7EFE7E3C",
  bolt = "0E1C387E0C183020", crown = "8199DBFFFFFF00FF", heart = "66FFFFFF7E3C1800", lock = "3C6666FFE7E7FF7E",
  eye = "003C7EDBDB7E3C00", pencil = "070F1E3C78F0E080", flag = "607C7F7C606060F0", mine = "185A3CFFFF3C5A18",
  shield = "FFFFFFFF7E7E3C18", grid = "FF9999FFFF9999FF", disc = "3C7EFFFFFFFF7E3C", book = "00EEFFFFFFFFEE00",
  bulb = "3C7EFFFF7E3C3C18", undo = "2060FEFF6323033E", tick = "0103060CD8F06000", slant = "C0E070381C0E0703",
}
local runs = {}
local function art(name, x, y, k, color)                     -- k is the size of each dot
  local r = runs[name]
  if not r then
    r = {}
    for j = 0, 7 do
      local v, from = tonumber(ART[name]:sub(j * 2 + 1, j * 2 + 2), 16) << 1, nil
      for i = 0, 8 do
        local on = v >> (8 - i) & 1 == 1
        if on and not from then from = i elseif not on and from then r[#r + 1] = { from, j, i - from }; from = nil end
      end
    end
    runs[name] = r
  end
  for _, q in ipairs(r) do cv:rect(x + q[1] * k, y + q[2] * k, q[3] * k, k, color) end
end
local function medal(x, y, r, name, got)                     -- a badge, bright once you have it
  cv:circle(x, y, r, got and GOLD or LINE)
  cv:circle(x, y, r - 2, got and mix(BG, GOLD, 30) or BOX)
  local k = max(1, r * 3 // 20)
  art(name, x - 4 * k, y - 4 * k, k, got and GOLD or mix(BOX, GREY, 70))
end
local function face(x, y, r, color, mood)                    -- mood: happy, sad or think
  cv:circle(x, y, r, mix(color, 0, 45))
  cv:circle(x, y, r - 2, color)
  local e, d = max(1, r // 7), r // 3
  local up = mood == "think" and e or 0
  cv:circle(x - d, y - d // 2 - up, e, 0x10141C)
  cv:circle(x + d, y - d // 2 - up, e, 0x10141C)
  local a, b = y + d, y + d + (mood == "happy" and r // 4 or mood == "sad" and -(r // 4) or 0)
  for t = 0, max(0, r // 12) do
    cv:line(x - r // 2, a + t, x - r // 5, b + t, 0x10141C)
    cv:line(x - r // 5, b + t, x + r // 5, b + t, 0x10141C)
    cv:line(x + r // 5, b + t, x + r // 2, a + t, 0x10141C)
  end
end
local function bar(x, y, w, h, now, all, color)
  cv:rect(x, y, w, h, mix(BG, LINE, 45), true, h // 2)
  local n = min(w, w * now // max(1, all))
  if n > 0 then cv:rect(x, y, max(n, min(w, h)), h, color, true, h // 2) end
end
local function key(text, x, y, w, h, fn, fill, color, picture)      -- a button in any colour, with words or a picture
  btns[#btns + 1] = { x = x, y = y, w = w, h = h, fn = fn }
  cv:rect(x, y, w, h, fill or ALT, true, 6)
  cv:rect(x, y, w, h, LINE, false, 6)
  if picture then art(picture, x + w // 2 - 8, y + h // 2 - 8, 2, color or WHITE)
  else
    local fs = ui.text_w(text, 14) <= w - 4 and 14 or 12
    cv:text(x + (w - ui.text_w(text, fs)) // 2, y + (h - ui.text_h(fs)) // 2, text, color or WHITE, fs)
  end
end
local PARTY = { GOLD, RED, GREEN, CYAN, 0xFF8AD8, 0xB58CFF }
local function confetti(n)
  for i = 1, 26 do
    cv:rect((i * 53 + n * (i % 5 - 2) * 2) % (W - 5), HEAD + (i * 37 + n * (4 + i % 4)) % (H - HEAD - 6), 3 + i % 3, 4, PARTY[i % #PARTY + 1])
  end
end

-- WHAT IS REMEMBERED: one line of whole numbers, in this order. Only ever add names at the end.
local STATS = { "points", "help", "look", "badges", "games", "wins", "streak", "run", "stars", "own", "w1", "w2", "w3", "w4" }
local S = {}
local function save_stats()
  local t = {}
  for i, k in ipairs(STATS) do t[i] = tostring(S[k]) end
  save_value("prog", table.concat(t, ","))
end
local function load_stats()
  local n = 0
  for _, k in ipairs(STATS) do S[k] = 0 end
  for v in load_value("prog", ""):gmatch("%d+") do
    n = n + 1
    if STATS[n] then S[STATS[n]] = floor(tonumber(v) or 0) end
  end
  if n == 0 then S.help, S.look = G.first_help or 3, 1 end
end

-- RANKS: each takes a little more than the one before
local TOP = 20
local TITLES = { { 20, "Legend" }, { 16, "Grandmaster" }, { 13, "Master" }, { 10, "Ace" }, { 7, "Clever" }, { 5, "Sharp" }, { 3, "Regular" }, { 1, "Newcomer" } }
local function rank_of(points)                               -- the rank, the points into it, and the points it takes
  local r, need = 1, 20
  while r < TOP and points >= need do points, r, need = points - need, r + 1, need + 15 end
  return r, points, need
end
local function my_rank() return (rank_of(S.points)) end
local function rank_title(r) for _, t in ipairs(TITLES) do if r >= t[1] then return t[2] end end end
local EXPERT = 5                                             -- the rank that opens the fourth level
local function level_open(l) return l < 4 or my_rank() >= EXPERT end
local function all_unlocks()
  local t = { { EXPERT, G.levels[4] .. " level", "The hardest one", "bolt" } }
  for i = 2, #LOOKS do t[#t + 1] = { LOOKS[i][2], LOOKS[i][1] .. " colours", "For the board, in the menu", "heart" } end
  for _, u in ipairs(G.unlocks) do t[#t + 1] = u end
  table.sort(t, function(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2]) end)
  return t
end

-- BADGES: { name, how to get it, picture, how many, a name from STATS or a function }
local function has(i) return S.badges >> (i - 1) & 1 == 1 end
local function count(b) return min(b[4], type(b[5]) == "function" and b[5]() or S[b[5]]) end
local function badge_total() local n = 0; for i = 1, #G.badges do if has(i) then n = n + 1 end end return n end
local function next_goal()                                   -- the one you're nearest to
  local best, far
  for i, b in ipairs(G.badges) do
    local part = count(b) * 100 // b[4]
    if not has(i) and not (b.expert and not level_open(4)) and (not far or part > far) then best, far = i, part end
  end
  return best
end
local function award(stars, drawn)                           -- counts the game, gives points, and returns what's new
  local r = { from = S.points, news = {}, stars = stars }
  local was = my_rank()
  S.games = S.games + 1
  if stars then
    S.wins, S.streak, S.stars = S.wins + 1, S.streak + 1, S.stars + stars
    S.run = max(S.run, S.streak)
    local w = "w" .. G.level
    S[w] = S[w] + 1
    if not G.helped then S.own = S.own + 1 end
    r.pay = (({ 10, 20, 30, 45 })[G.level] + 5 * stars) * (G.pay or 1)
  else
    if not drawn then S.streak = 0 end
    r.pay = drawn and 6 or 3
  end
  local gifts = 0
  for i, b in ipairs(G.badges) do
    if not has(i) and count(b) >= b[4] then
      S.badges = S.badges | 1 << (i - 1)
      r.pay, gifts = r.pay + 10, gifts + 1
      r.news[#r.news + 1] = { b[3], b[1], b[2] }
    end
  end
  S.points = S.points + r.pay
  local now, list = my_rank(), all_unlocks()
  for n = was + 1, now do
    gifts = gifts + 1
    r.news[#r.news + 1] = { "crown", "Rank " .. n, rank_title(n) }
    for _, u in ipairs(list) do if u[1] == n then r.news[#r.news + 1] = { u[4], u[2], u[3] } end end
  end
  gifts = min(gifts, 9 - S.help)
  if gifts > 0 then
    S.help = S.help + gifts
    r.news[#r.news + 1] = { G.helper[2], "+" .. gifts .. " " .. G.helper[1] .. (gifts > 1 and "s" or ""), "You have " .. S.help .. " now" }
  end
  save_stats()
  return r
end
local function use_help()                                    -- spends a hint, shield or undo
  if S.help < 1 then toast("No " .. G.helper[1] .. "s left: earn badges for more"); return false end
  S.help, G.helped = S.help - 1, true
  save_stats()
  return true
end
local function stars_for(n) return 3 - (G.helped and 1 or 0) - (n > G.par[G.level] and 1 or 0) end

-- BEST SCORES
local function best_key(l) return (G.versus and "vs" or "best") .. (l or G.level) end
local function versus()                                      -- games won, lost and drawn against the device
  local a, b, c = load_value(best_key(), "0,0,0"):match("(%d+),(%d+),(%d+)")
  return { won = floor(tonumber(a) or 0), lost = floor(tonumber(b) or 0), drawn = floor(tonumber(c) or 0) }
end
local function best_text()
  if G.versus then local v = versus(); return "Won " .. v.won .. ", lost " .. v.lost .. (v.drawn > 0 and ", drawn " .. v.drawn or "") end
  local b = tonumber(load_value(best_key(), ""))
  return b and "Best: " .. clock(floor(b)) or "No best time yet"
end
local function keep()                                        -- remember an unfinished game, or that there isn't one
  if not G.pack then return end
  local text = G.on and G.level .. G.pack() or ""
  if text ~= kept then kept = text; save_value("game", text) end
end

-- SHARED PIECES OF THE PAGES
local function short() return H < 170 end                    -- a very short page: only the main things
local function rank_bar(y, points)
  local r, now, all = rank_of(points)
  local w = min(W - 24, 360)
  local x = (W - w) // 2
  cv:text(x, y, "Rank " .. r .. "  " .. rank_title(r), WHITE, 12)
  local t = r == TOP and "Top rank" or now .. " of " .. all
  cv:text(x + w - ui.text_w(t, 12), y, t, GREY, 12)
  y = y + ui.text_h(12) + 1
  bar(x, y, w, 6, now, all, ACCENT)
  return y + 10
end
local function goal_card(y)                                  -- the badge you're nearest to, and how far along it is
  local i = next_goal()
  local w = min(W - 12, 372)
  local x = (W - w) // 2
  local b = G.badges[i or 0]
  local name = b and (W < 300 and "Goal: " or "Next goal: ") .. b[1] or badge_total() == #G.badges and "Every badge earned!" or "Next goal: rank " .. EXPERT
  local n = b and b[4] > 1 and count(b) .. "/" .. b[4] or ""
  if short() then
    local t = b and name .. ", " .. b[2] or name
    cv:text(x + 6, y, fit(t, w - 12, 12), GOLD, 12)
    return y + ui.text_h(12) + 2
  end
  local a, c = ui.text_h(14), ui.text_h(12)
  local h = a + c + 14
  cv:rect(x, y, w, h, BOX, true, 8)
  medal(x + 22, y + h // 2, 15, b and b[3] or "cup", not b)
  local nw = ui.text_w(n, 14)
  cv:text(x + 44, y + 3, fit(name, w - 58 - nw, 14), GOLD, 14)
  cv:text(x + w - nw - 8, y + 3, n, WHITE, 14)
  cv:text(x + 44, y + 3 + a, fit(b and b[2] or "Keep playing for points", w - 52, 12), WHITE, 12)
  if b then bar(x + 44, y + h - 8, w - 54, 4, count(b), b[4], GOLD) end
  return y + h + 4
end

local function start()
  if not level_open(G.level) then toast("Reach rank " .. EXPERT .. " to open " .. level_name()); return end
  G.on, G.secs, G.helped = true, 0, false
  G.new()
  play()
end
play = function()
  local last, saved = sys.millis(), sys.millis()
  local me
  me = { title = G.title(), draw = G.draw, keys = G.keys, tap = function(x, y) if y >= HEAD and G.tap then G.tap(x, y) end end,
    hold = G.hold, typed = G.typed, menu = open_pause, back = open_pause, menu_label = TOUCH and "Menu" or "Del: menu", leave = keep,
    tick = function()
      local now = sys.millis()
      while now - last >= 1000 do last = last + 1000; G.secs = G.secs + 1 end
      if G.tick then G.tick(now) end
      if page ~= me then return end
      if G.anim and G.anim() then redraw() end
      if now - saved > 60000 then saved = now; keep() end    -- in case the battery runs out
      local t = G.title()
      if t ~= me.title then me.title = t; redraw() end
    end }
  show(me)
end

-- THE END OF A GAME: the board, then anything new, then points and the next goal, with Play again one press away
local function open_reward(r)
  local n = 0
  show{ title = r.title, menu = open_menu, back = open_title, keys = { ok = start },
    tick = function() if n < 12 then n = n + 1; redraw() end end,
    draw = function()
      local y = HEAD + 5
      local k = short() and 2 or H > 300 and 5 or 3
      if r.stars then
        local x = W // 2 - 12 * k - 8
        for i = 1, 3 do art("star", x + (i - 1) * (8 * k + 8), y, k, i <= r.stars and n >= i * 2 and GOLD or mix(BG, LINE, 45)) end
        y = y + 8 * k + 3
      end
      middle(fit(r.text, W - 12, short() and 12 or 14), y, WHITE, short() and 12 or 14)
      y = y + ui.text_h(short() and 12 or 14)
      local got = r.pay * min(n, 10) // 10
      if short() then cv:text(8, HEAD + 5, "+" .. got, GREEN, 14)
      else middle("+" .. got .. " points", y, GREEN, 16); y = y + ui.text_h(16) + 1 end
      y = goal_card(rank_bar(y, r.from + got))
      if TOUCH then
        local h = min(32, H - y - 3)
        key("Play again", 8, H - h - 3, W // 2 - 12, h, start, mix(BG, GREEN, 45))
        key("Title page", W // 2 + 4, H - h - 3, W // 2 - 12, h, open_title)
      else middle("OK: play again    Left: title", H - ui.text_h(12) - 1, WHITE, 12) end
    end }
end
local function open_news(r, from)                            -- a few at a time, as many as the page has room for
  local n = 0
  from = from or 1
  local foot = ui.text_h(12) + 2
  local h = max(36, ui.text_h(16) + ui.text_h(12) + 4)
  local fits = max(1, (H - HEAD - foot) // h)
  local last = min(#r.news, from + fits - 1)
  local function on() if last < #r.news then open_news(r, last + 1) else open_reward(r) end end
  show{ title = #r.news > fits and "New! " .. last .. " of " .. #r.news or "New!", keys = { ok = on }, tap = on, back = on,
    tick = function() if n < 40 then n = n + 1; redraw() end end,
    draw = function()
      if n < 40 then confetti(n) end
      local w = min(W - 16, 360)
      local x, y = (W - w) // 2, HEAD + 2
      for i = from, last do
        local e = r.news[i]
        cv:rect(x, y, w, h - 3, BOX, true, 8)
        medal(x + 22, y + (h - 3) // 2, 15, e[1], true)
        cv:text(x + 44, y + 1, fit(e[2], w - 50, 16), GOLD, 16)
        cv:text(x + 44, y + ui.text_h(16), fit(e[3], w - 50, 12), WHITE, 12)
        y = y + h
      end
      middle(TOUCH and "Tap to go on" or "OK: go on", H - foot, WHITE, 12)
    end }
end
-- result: the time, or "won", "lost" or "drawn" in a game against the device; nil when there's nothing to record
local function finish(title, text, result, stars)
  G.on = false
  if G.versus and result then
    local v = versus()
    v[result] = v[result] + 1
    save_value(best_key(), v.won .. "," .. v.lost .. "," .. v.drawn)
  elseif result and not G.helped then
    local b = tonumber(load_value(best_key(), ""))
    if not b or result < b then save_value(best_key(), tostring(result)); text = text .. " New best!" end
  end
  local r = award(stars, result == "drawn")
  r.title, r.text = title, text
  local function on() if #r.news > 0 then open_news(r) else open_reward(r) end end
  show{ title = title, tap = on, back = on, keys = { ok = on }, tick = function() if G.anim and G.anim() then redraw() end end,
    draw = function()                                        -- the last look at the board
      G.draw()
      local h = ui.text_h(14) + 9
      cv:rect(20, H - h - 6, W - 40, h, PANEL, true, 6)
      cv:rect(20, H - h - 6, W - 40, h, stars and GOLD or LINE, false, 6)
      local t = title .. (TOUCH and ". Tap to go on" or ". OK: go on")
      middle(ui.text_w(t, 14) <= W - 48 and t or title, H - h - 2, WHITE, 14)
    end }
end

-- BADGES AND UNLOCKS
local function open_badges(back)
  local cols = W >= 300 and 4 or 3
  local rows = (#G.badges + cols - 1) // cols
  local at = next_goal() or 1
  local low = ui.text_h(14) + (short() and 1 or 2) * ui.text_h(12) + 4
  local cw, ch = W // cols, (H - HEAD - low) // rows
  local function go(d) return function() at = (at - 1 + d) % #G.badges + 1 end end
  show{ title = "Badges: " .. badge_total() .. " of " .. #G.badges, back = back, menu = back, menu_label = TOUCH and "Back" or "Del: back",
    keys = { left = go(-1), right = go(1), up = go(-cols), down = go(cols), ok = back },
    tap = function(x, y)
      local i = (y - HEAD) // ch * cols + x // cw + 1
      if y >= HEAD and y < HEAD + ch * rows and x < cw * cols and G.badges[i] then at = i end
    end,
    draw = function()
      local r = min(ch // 2 - 2, cw // 2 - 4, 26)
      for i, b in ipairs(G.badges) do
        local x, y = (i - 1) % cols * cw, HEAD + (i - 1) // cols * ch
        if i == at then cv:rect(x + 1, y, cw - 2, ch, SOFT, true, 8) end
        medal(x + cw // 2, y + ch // 2, r, b[3], has(i))
      end
      local b, y = G.badges[at], HEAD + ch * rows + 2
      local t = has(at) and "Earned" or b[4] > 1 and count(b) .. " of " .. b[4] or "Not yet"
      cv:text(8, y, b[1], has(at) and GOLD or WHITE, 14)
      cv:text(W - 8 - ui.text_w(t, 14), y, t, has(at) and GREEN or GREY, 14)
      para(b[2] .. (b.expert and not level_open(4) and " (opens at rank " .. EXPERT .. ")" or ""), 8, y + ui.text_h(14), W - 16, 12, WHITE)
    end }
end
local function open_unlocks(back)
  local list, r = all_unlocks(), my_rank()
  local lh = max(18, ui.text_h(14) + 2)
  local fits = (H - HEAD - 6) // lh
  local top = 0
  for i, u in ipairs(list) do if u[1] <= r then top = i - 1 end end
  local function go(d) return function() top = max(0, min(#list - fits, top + d)) end end
  go(0)()
  show{ title = "Unlocks: rank " .. r, back = back, menu = back, menu_label = TOUCH and "Back" or "Del: back",
    keys = { up = go(-1), down = go(1), ok = back },
    tap = function(_, y) go(y < H // 2 and -3 or 3)() end,
    draw = function()
      for i = 1, min(fits, #list) do
        local u, y = list[top + i], HEAD + 4 + (i - 1) * lh
        local open = u[1] <= r
        art(open and "tick" or "lock", 10, y + lh // 2 - 8, 2, open and GREEN or GREY)
        cv:text(34, y, "Rank " .. u[1], open and GREY or GOLD, 14)
        cv:text(94, y, fit(u[2], W - 100, 14), open and WHITE or GREY, 14)
      end
    end }
end
local function open_looks()
  local rows = {}
  for i, l in ipairs(LOOKS) do
    local open = l[2] <= my_rank()
    rows[i] = { (i == S.look and "* " or "") .. l[1] .. (open and "" or " (rank " .. l[2] .. ")"), function()
      if not open then toast("Opens at rank " .. l[2]); return end
      S.look = i
      set_look(i)
      save_stats()
      open_title()
    end }
  end
  rows[#rows + 1] = { "< Back", open_menu }
  show{ title = "Board colours", rows = rows, back = open_menu, select = S.look }
end
local function open_help(back)
  show{ title = "How to play", text = G.help .. " Every game earns points. Ranks and badges give you " .. G.helper[1] .. "s and open new things.", rows = { { "< Back", back } } }
end
open_pause = function()
  local rows = { { "Go on", play }, { "How to play", function() open_help(open_pause) end }, { "Badges", function() open_badges(open_pause) end },
    { "Start again", start }, { "< Title page", open_title } }
  if G.pause then table.insert(rows, 2, G.pause()) end
  show{ title = "Paused", rows = rows }
end
open_menu = function()
  local rows = { { "Badges: " .. badge_total() .. " of " .. #G.badges, function() open_badges(open_menu) end }, { "Unlocks", function() open_unlocks(open_menu) end },
    { "Board colours: " .. LOOKS[S.look][1], open_looks } }
  if G.extra then rows[#rows + 1] = G.extra() end
  rows[#rows + 1] = { "How to play", function() open_help(open_menu) end }
  rows[#rows + 1] = { "Start over", function()
    confirm("Start over?", "This clears your rank, badges, unlocks and best scores.", "Yes, clear them", function()
      for i = 1, #G.levels do store.set(best_key(i), nil) end
      store.set("prog", nil)
      G.on, G.level = false, 1
      save_value("level", "1")
      keep()
      load_stats()
      set_look(S.look)
      open_title()
    end, open_menu)
  end }
  rows[#rows + 1] = { "< Back", open_title }
  show{ title = "Menu", rows = rows, back = open_title }
end
open_title = function()
  local function level(d)
    if G.on then return end                                  -- a game waiting to go on keeps its level
    G.level = (G.level - 1 + d) % #G.levels + 1
    if level_open(G.level) then save_value("level", tostring(G.level)) end
  end
  local go = G.on and play or start
  show{ title = badge_total() .. " of " .. #G.badges .. " badges", menu = open_menu,
    keys = { ok = go, up = function() level(-1) end, down = function() level(1) end },
    draw = function()
      local y, fs = HEAD + 4, short() and 16 or 24
      local k = short() and 2 or 3
      local w = ui.text_w(G.name, fs)
      middle(G.name, y, ACCENT, fs)
      if W - w > 16 * k + 28 then
        for _, x in ipairs{ (W - w) // 2 - 8 * k - 10, (W + w) // 2 + 10 } do art(G.icon, x, y + (ui.text_h(fs) - 8 * k) // 2, k, GOLD) end
      end
      y = goal_card(rank_bar(y + ui.text_h(fs) + 2, S.points))
      local open = level_open(G.level)
      local name = level_name() .. (open and "" or ": rank " .. EXPERT)
      if TOUCH then
        local h = 34
        if H - h - 4 - y >= ui.text_h(12) then middle(best_text(), y + (H - h - 4 - y - ui.text_h(12)) // 2, GREY, 12) end
        key(G.on and "Go on" or "Play", 8, H - h - 4, W // 2 - 12, h, go, open and mix(BG, GREEN, 45) or BOX)
        key(name, W // 2 + 4, H - h - 4, W // 2 - 12, h, function() level(1) end)
      else
        local low = H - ui.text_h(12) - 2
        middle(G.on and "Playing: " .. name or fit("Up, Down: " .. name .. "   " .. best_text(), W - 8, 12), low, GREY, 12)
        middle(G.on and "OK: go on" or open and "OK: play" or "Locked until rank " .. EXPERT, y + (low - y - ui.text_h(16)) // 2, open and GREEN or GREY, 16)
      end
    end }
end
function app.start()
  for _, k in ipairs(G.stats) do STATS[#STATS + 1] = k end
  load_stats()
  if not LOOKS[S.look] then S.look = 1 end
  set_look(S.look)
  G.level = max(1, min(#G.levels, floor(tonumber(load_value("level", "1")) or 1)))
  if not level_open(G.level) then G.level = 1 end
  if G.setup then G.setup() end                              -- the page size is known from here on
  kept = load_value("game", "")
  local l = tonumber(kept:sub(1, 1))
  if G.unpack and l and l >= 1 and l <= #G.levels and G.unpack(kept:sub(2)) then G.level, G.on = floor(l), true end
  open_title()
end

-- The biggest square size for a board: `side` pixels kept free beside it, or `low` below it on an upright page (then true).
local function best_size(cols, rows, side, low)
  local a = min((H - HEAD - 4) // rows, (W - 4 - side) // cols)
  local b = min((H - HEAD - 4 - low) // rows, (W - 2) // cols)
  if b > a then return b, true end
  return a, false
end
-- A board of squares with a cursor: arrows move it, OK or a tap calls press(column, row).
local function board(cols, rows, size, x, y, pick)
  local b = { cols = cols, rows = rows, size = size, x = x, y = y, cx = (cols + 1) // 2, cy = (rows + 1) // 2, seen = not TOUCH }
  local function go(dx, dy) return function()
    b.seen = true
    b.cx, b.cy = (b.cx - 1 + dx) % cols + 1, (b.cy - 1 + dy) % rows + 1
  end end
  b.keys = { left = go(-1, 0), right = go(1, 0), up = go(0, -1), down = go(0, 1), ok = function() b.seen = true; pick(b.cx, b.cy) end }
  function b.at(px, py)
    local c, r = (px - b.x) // size + 1, (py - b.y) // size + 1
    if c >= 1 and c <= cols and r >= 1 and r <= rows then return c, r end
  end
  function b.tap(px, py)
    local c, r = b.at(px, py)
    if c then b.cx, b.cy = c, r; pick(c, r) end
  end
  function b.xy(c, r) return b.x + (c - 1) * size, b.y + (r - 1) * size end
  local wide = {}                                            -- how far in each letter sits, measured once
  function b.letter(c, r, text, color, fs)
    local t = wide[fs]
    if not t then t = { down = (size - ui.text_h(fs)) // 2 }; wide[fs] = t end
    local x = t[text]
    if not x then x = (size - ui.text_w(text, fs)) // 2; t[text] = x end
    cv:text(b.x + (c - 1) * size + x, b.y + (r - 1) * size + t.down, text, color, fs)
  end
  function b.cursor(color)
    if not b.seen then return end
    local px, py = b.xy(b.cx, b.cy)
    cv:rect(px, py, size, size, color or GOLD, false)
    cv:rect(px + 1, py + 1, size - 2, size - 2, color or GOLD, false)
  end
  return b
end
-- ================================ END OF THE GOAL KIT =================================

-- THE DEVICE'S PLAYER: looks a few moves ahead, a little on each tick so the app never works too long at once.
-- cell[i] is 0 empty, 1 you, 2 the device. lines are the rows that win, NEED long.
local cell, lines, through = {}, {}, {}
local mine, his, worth, full_line = {}, {}, 0, nil           -- for each line: how many are the device's, how many are yours
local VALUE = { [0] = 0, 1, 6, 30, 1000 }
local function make_lines(cols, rows, need)
  lines, through = {}, {}
  for i = 1, cols * rows do through[i] = {} end
  for r = 0, rows - 1 do
    for c = 0, cols - 1 do
      for _, d in ipairs{ { 1, 0 }, { 0, 1 }, { 1, 1 }, { 1, -1 } } do
        local ex, ey = c + d[1] * (need - 1), r + d[2] * (need - 1)
        if ex >= 0 and ex < cols and ey >= 0 and ey < rows then
          local l = {}
          for k = 0, need - 1 do l[k + 1] = (r + d[2] * k) * cols + c + d[1] * k + 1 end
          lines[#lines + 1] = l
          for _, i in ipairs(l) do local t = through[i]; t[#t + 1] = #lines end
        end
      end
    end
  end
end
local function clear_board()
  for i = 1, #through do cell[i] = 0 end
  for l = 1, #lines do mine[l], his[l] = 0, 0 end
  worth, full_line = 0, nil
end
local function put(i, who, n)                                -- n is 1 to place, -1 to take back; true if that wins
  cell[i] = n == 1 and who or 0
  local a, b, need, win = who == 2 and mine or his, who == 2 and his or mine, #lines[1], false
  local sign = who == 2 and 1 or -1
  for _, l in ipairs(through[i]) do
    local x, y = a[l], b[l]
    if y == 0 then worth = worth + sign * (VALUE[x + n] - VALUE[x])
    elseif x == 0 and n == 1 then worth = worth + sign * VALUE[y]      -- a line both have a piece in is worth nothing
    elseif x == 1 and n == -1 then worth = worth - sign * VALUE[y] end
    a[l] = x + n
    if x + n == need then win = true; if n == 1 then full_line = l end end
  end
  return win
end
local moves                                                  -- each game gives its own: the squares that can be played, best ones first
local function look(who, depth, lo, hi)                      -- how good the board is for who, about to play
  if depth == 0 then return who == 2 and worth or -worth end
  local best
  for _, i in ipairs(moves()) do
    local v = put(i, who, 1) and 10000 + depth or -look(3 - who, depth - 1, -hi, -lo)
    put(i, who, -1)
    if not best or v > best then best = v end
    if v > lo then lo = v end
    if lo >= hi then break end
  end
  return best or 0                                           -- nowhere left to play: a draw
end
local job
local function think(depth, careless)                        -- a long look starts with a short one, to try the best moves first
  job = { list = moves(), at = 1, depth = depth > 2 and 1 or depth, careless = careless, long = depth > 2 and depth }
end
local function think_more()                                  -- one reply to one move per call; gives the move when it's sure
  local j = job
  local i = j.list[j.at]
  if not i and j.long then
    table.sort(j.list, function(a, b) return j[a] > j[b] or (j[a] == j[b] and a < b) end)
    job = { list = j.list, at = 1, depth = j.long, stop = sys.millis() + 4000 }
    return
  end
  if not i or (j.stop and j.best and sys.millis() > j.stop) then      -- done, or it has thought for long enough
    local pool = {}
    for _, m in ipairs(j.list) do if j[m] == j.best then pool[#pool + 1] = m end end
    job = nil
    return pool[1]
  end
  if not j.replies then
    if j.careless and sys.random(1, 100) <= j.careless then job = nil; return j.list[sys.random(1, #j.list)] end
    j.careless = nil
    j.worst = put(i, 2, 1) and 20000 or nil
    j.replies, j.next = moves(), 1
    for n, m in ipairs(j.replies) do if m == j.killer then table.remove(j.replies, n); table.insert(j.replies, 1, m); break end end
    put(i, 2, -1)
  end
  local reply = j.replies[j.next]
  if j.worst ~= 20000 and reply then
    put(i, 2, 1)
    local lo, hi, v = (j.best or -99999) - 1, j.worst or 99999, nil      -- skip what can't matter
    if put(reply, 1, 1) then v = -10000 - j.depth
    elseif j.depth < 3 then v = look(2, j.depth, lo, hi)
    else                                                     -- looking further: one more move per call, so no call is long
      local d = j.deep or { list = moves(), at = 1 }
      j.deep = d
      local m = d.list[d.at]
      if m then
        local x = put(m, 2, 1) and 10000 + j.depth or -look(1, j.depth - 1, -hi, -max(lo, d.best or lo))
        put(m, 2, -1)
        d.best, d.at = max(d.best or x, x), d.at + 1
      end
      if d.at > #d.list or d.best >= hi then v, j.deep = d.best or 0, nil end
    end
    put(reply, 1, -1)
    put(i, 2, -1)
    if v then
      if not j.worst or v < j.worst then j.worst, j.killer = v, reply end      -- the best answer so far is tried first next time
      j.next = j.next + 1
    end
  end
  if j.worst == 20000 or j.next > #j.replies or (j.best and j.worst and j.worst < j.best) then      -- done with this move
    local v = j.worst or 0
    j[i] = v
    if not j.best or v > j.best then j.best = v end
    j.at, j.replies, j.worst = j.at + 1, nil, nil
  end
end-- YOUR GAME

app.tick_ms = 66
G.name, G.icon, G.versus, G.levels, G.helper = "Four in a row", "disc", true, { "Easy", "Normal", "Hard", "Expert" }, { "undo", "undo" }
G.par = { 8, 10, 12, 15 }                                    -- discs for the third star
G.help = (TOUCH and "Tap a column to drop your disc." or "Left and right pick a column, OK drops your disc.")
  .. " The first to get four in a line wins: across, up or slanting. You take turns to start. U takes back your last disc."
  .. " Three stars: no undo, and with 8, 10, 12 or 15 discs or fewer for the four levels."
local FOES = { { "Pip", 0x7BE08A }, { "Rusty", 0xFF9F43 }, { "Vex", 0xB58CFF }, { "Titan", 0xFF6B6B } }
local SETS = { { "Plain", 1, GOLD, RED }, { "Ringed", 3, GOLD, RED }, { "Stars", 6, GOLD, RED }, { "Blue and pink", 8, 0x59B7FF, 0xFF7EC8 }, { "Crowns", 12, 0xFFD75E, 0xB9C4D4 } }
for i = 2, #SETS do G.unlocks[#G.unlocks + 1] = { SETS[i][2], SETS[i][1] .. " discs", "Pick them in the menu", "disc" } end
G.stats = { "discs", "quick", "second", "slant" }
G.badges = {
  { "First win", "Win any game", "tick", 1, "wins" },
  { "Bye, Pip", "Beat Pip 3 times (Easy)", "heart", 3, "w1" },
  { "Rust remover", "Beat Rusty 3 times (Normal)", "flag", 3, "w2" },
  { "Vexed", "Beat Vex 3 times (Hard)", "flame", 3, "w3" },
  { "Giant killer", "Beat Titan (Expert)", "bolt", 1, "w4", expert = true },
  { "Lightning", "Win with 6 discs or fewer", "clock", 1, "quick" },
  { "Slanted", "Win with a slanting line", "slant", 1, "slant" },
  { "From behind", "Win when the device starts", "eye", 1, "second" },
  { "Hat trick", "Win 3 in a row", "crown", 3, "run" },
  { "Unstoppable", "Win 7 in a row", "shield", 7, "run" },
  { "Star collector", "Earn 40 stars", "star", 40, "stars" },
  { "Champion", "Win 40 games", "cup", 40, "wins" },
}
local COLS, ROWS, ORDER = 7, 6, { 4, 3, 5, 2, 6, 1, 7 }
local col, turn, size, bx, by, starter, went_first = 4, 1, 27, 0, 0, 2, 1
local past, fall, ready, blink = {}, nil, nil, 0             -- the moves so far, the disc in the air, and the device's choice

moves = function()                                           -- the lowest empty square of each column, the middle first
  local t = {}
  for _, c in ipairs(ORDER) do
    if cell[c] == 0 then
      local i = c
      while i + COLS <= 42 and cell[i + COLS] == 0 do i = i + COLS end
      t[#t + 1] = i
    end
  end
  return t
end
local function think_now() ready = nil; think(G.level - 1, ({ 50, 12 })[G.level]) end
local function play_at(i)
  local win = put(i, turn, 1)
  local t = turn
  past[#past + 1] = i
  fall = { at = i, y = -size // 2, speed = size // 5 }
  turn = 3 - turn
  if win then
    blink = 24
    if t == 2 then finish(FOES[G.level][1] .. " wins", "Four in a row. Try again!", "lost"); return end
    local mine_used, step = 0, math.abs(lines[full_line][2] - lines[full_line][1])
    for k = 1, 42 do if cell[k] == 1 then mine_used = mine_used + 1 end end
    if mine_used <= 6 then S.quick = S.quick + 1 end
    if step == COLS + 1 or step == COLS - 1 then S.slant = S.slant + 1 end
    if went_first == 2 then S.second = S.second + 1 end
    finish("You win", "You beat " .. FOES[G.level][1] .. " with " .. mine_used .. " discs.", "won", stars_for(mine_used))
  elseif #moves() == 0 then finish("A draw", "The board is full.", "drawn")
  elseif turn == 2 then think_now() end
end
local function landing(c)                                    -- where a disc dropped in this column would stop
  if cell[c] ~= 0 then return end
  local i = c
  while i + COLS <= 42 and cell[i + COLS] == 0 do i = i + COLS end
  return i
end
local function drop(c)
  local i = turn == 1 and landing(c)
  if i then play_at(i) end
end
local function undo()                                        -- takes back the device's reply and your last disc
  if turn ~= 1 or #past < 2 or (#past == 2 and went_first == 2) then toast(turn == 1 and "Nothing to take back" or "Wait for your turn"); return end
  if not use_help() then return end
  for _ = 1, 2 do
    local i = table.remove(past)
    put(i, cell[i], -1)
  end
  fall = nil
end
function G.setup()
  make_lines(COLS, ROWS, 4)
  size = (H - HEAD - 6) // ROWS
  bx, by = (W - size * COLS) // 2, H - size * ROWS - 3
  if bx < 4 then                                             -- an upright page: as wide as it goes, in the middle
    size = (W - 8) // COLS
    bx, by = (W - size * COLS) // 2, HEAD + (H - HEAD - size * ROWS) // 2
  end
end
function G.new()
  clear_board()
  starter = 3 - starter                                      -- take turns to go first
  col, turn, went_first, job, past, fall, ready, blink = 4, starter, starter, nil, {}, nil, nil, 0
  if turn == 2 then think(G.level - 1) end
end
function G.tick()
  if job then
    for _ = 1, G.level == 4 and fall and 1 or 2 do
      local i = think_more()
      if i then ready = i; break end
    end
  end
  if ready and not fall then                                 -- your disc lands before the reply drops
    local i = ready
    ready = nil
    play_at(i)
    redraw()
  end
end
function G.anim()
  if blink > 0 then blink = blink - 1 end
  if not fall then return blink > 0 end
  fall.y, fall.speed = fall.y + fall.speed, fall.speed + max(3, size // 4)
  if fall.y >= (fall.at - 1) // COLS * size + size // 2 then fall = nil end
  return true
end
function G.title() return turn == 1 and "Your turn" or FOES[G.level][1] .. " is thinking" end
function G.pause() return { "Take back a disc (" .. S.help .. " left)", function() undo(); play() end } end
function G.extra()
  local function open()
    local rows = {}
    for i, t in ipairs(SETS) do
      local ok = t[2] <= my_rank()
      rows[i] = { (S.discs == i - 1 and "* " or "") .. t[1] .. (ok and "" or " (rank " .. t[2] .. ")"), function()
        if not ok then toast("Opens at rank " .. t[2]); return end
        S.discs = i - 1; save_stats(); open_title()
      end }
    end
    rows[#rows + 1] = { "< Back", open_menu }
    show{ title = "Discs", rows = rows, back = open_menu, select = S.discs + 1 }
  end
  return { "Discs: " .. (SETS[S.discs + 1] or SETS[1])[1], open }
end
local shades = {}                                            -- each disc colour's darker edge, inner face and glint, worked out once
local function disc(x, y, r, who)                            -- darker edge, bright face, a glint, and the pattern you chose
  local n = SETS[S.discs + 1] and S.discs + 1 or 1
  local color = SETS[n][who + 2]
  local t = shades[color]
  if not t then t = { mix(color, 0, 40), mix(color, 0, 12), mix(color, WHITE, 70) }; shades[color] = t end
  cv:circle(x, y, r, t[1])
  cv:circle(x, y, r - 2, color)
  if n == 1 or n == 4 then cv:circle(x, y, r * 5 // 9, t[2])
  elseif n == 2 then cv:circle(x, y, r * 6 // 9, t[1]); cv:circle(x, y, r * 6 // 9 - 2, color)
  else
    local k = max(1, r // 7)
    art(n == 3 and "star" or "crown", x - 4 * k, y - 4 * k, k, t[1])
  end
  cv:circle(x - r // 3, y - r // 2 + 1, max(1, r // 7), t[3])
end
local function panels()                                      -- who's playing, at the sides or above and below
  local foe = FOES[G.level]
  local won = full_line and turn == 2                        -- the turn has already passed on when the game ends
  local mood = full_line and (won and "sad" or "happy") or turn == 2 and "think" or "happy"
  local v = "Undo: " .. S.help
  if bx >= 48 then
    local w = bx - 4
    local r = min(20, w // 2 - 4)
    face(w // 2, HEAD + r + 8, r, foe[2], mood)
    middle(fit(foe[1], w - 2, 14), HEAD + 2 * r + 12, WHITE, 14, 0, w)
    disc(w // 2, HEAD + 2 * r + 42, 9, 2)
    if H >= 170 then for i = 0, G.level - 1 do art("star", w // 2 - G.level * 5 + i * 10, HEAD + 2 * r + 58, 1, foe[2]) end end
    local x = W - w
    middle("You", HEAD + 4, WHITE, 14, x, w)
    disc(x + w // 2, HEAD + 38, 12, 1)
    if S.streak > 1 and H >= 170 then
      art("flame", x + w // 2 - 20, HEAD + 60, 2, 0xFF9F43)
      cv:text(x + w // 2 + 2, HEAD + 59, "x" .. S.streak, WHITE, 14)
    end
    if G.on then
      if TOUCH then key(v, x + 1, H - 38, w - 4, 32, undo, nil, S.help > 0 and WHITE or GREY)
      else middle("U: undo", H - 2 * ui.text_h(12) - 4, S.help > 0 and WHITE or GREY, 12, x, w); middle(S.help .. " left", H - ui.text_h(12) - 4, GREY, 12, x, w) end
    end
  elseif by - HEAD >= 24 then
    local r = min(20, (by - HEAD) // 2 - 3)
    local y = HEAD + (by - HEAD) // 2 - 1
    face(8 + r, y, r, foe[2], mood)
    cv:text(16 + 2 * r, y - ui.text_h(14) // 2, foe[1], WHITE, 14)
    disc(26 + 2 * r + ui.text_w(foe[1], 14), y, 7, 2)
    local low = by + size * ROWS + 4
    y = low + (H - low) // 2
    cv:text(10, y - ui.text_h(14) // 2, "You", WHITE, 14)
    disc(20 + ui.text_w("You", 14), y, 7, 1)
    if G.on and TOUCH then local h = min(30, H - low - 1); key(v, W - 84, y - h // 2, 80, h, undo, nil, S.help > 0 and WHITE or GREY)
    elseif G.on then local t = "U: undo, " .. S.help; cv:text(W - 8 - ui.text_w(t, 12), y - ui.text_h(12) // 2, t, WHITE, 12) end
  end
end
function G.draw()
  local frame = mix(0x1F4C8F, ACCENT, 18)
  local hole, r = mix(BG, 0, 30), size // 2 - 3
  panels()
  cv:rect(bx - 3, by - 3, size * COLS + 6, size * ROWS + 6, mix(frame, 0, 40), true, 8)
  cv:rect(bx - 2, by - 3, size * COLS + 4, size * ROWS + 4, frame, true, 8)
  local mine_now = G.on and turn == 1
  if mine_now then cv:rect(bx + (col - 1) * size, by - 1, size, size * ROWS + 1, mix(frame, WHITE, 25), true, 4) end
  local target = mine_now and landing(col)
  local last = past[#past]
  for i = 1, 42 do
    local x, y = bx + (i - 1) % COLS * size + size // 2, by + (i - 1) // COLS * size + size // 2
    if cell[i] == 0 or (fall and fall.at == i) then
      cv:circle(x, y, r, i == target and mix(hole, (SETS[S.discs + 1] or SETS[1])[3], 45) or hole)
      if i == target then cv:circle(x, y, r - 2, hole) end
    else
      disc(x, y, r, cell[i])
      if i == last and G.on then cv:circle(x, y, max(2, r // 5), WHITE) end
    end
  end
  if fall then
    local i = fall.at
    disc(bx + (i - 1) % COLS * size + size // 2, by + max(r, min(fall.y, (i - 1) // COLS * size + size // 2)), r, cell[i])
  end
  if full_line and not G.on and not fall then
    for _, i in ipairs(lines[full_line]) do
      local x, y = bx + (i - 1) % COLS * size + size // 2, by + (i - 1) // COLS * size + size // 2
      if blink // 3 % 2 == 0 then cv:circle(x, y, r, WHITE); disc(x, y, r - 2, cell[i]) end
      art("star", x - 4 * max(1, r // 8), y - 4 * max(1, r // 8), max(1, r // 8), WHITE)
    end
  end
end
G.keys = { left = function() col = (col - 2) % COLS + 1 end, right = function() col = col % COLS + 1 end, ok = function() drop(col) end, down = function() drop(col) end }
function G.tap(x)
  local c = (x - bx) // size + 1
  if c >= 1 and c <= COLS then col = c; drop(c) end
end
function G.typed(k) if k == "u" or k == "U" then undo() end end

return app
