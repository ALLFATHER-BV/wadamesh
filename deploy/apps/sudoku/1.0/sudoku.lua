-- SPDX-License-Identifier: GPL-3.0-or-later
-- Sudoku: four levels, notes, hints, ranks and badges, and your game kept while the app is closed.
-- The puzzles are made on a computer, each with only one answer, then shuffled here so they keep looking new.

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
-- YOUR GAME

app.tick_ms = 100
G.name, G.icon, G.levels, G.pay, G.helper = "Sudoku", "grid", { "Easy", "Normal", "Hard", "Expert" }, 2, { "hint", "bulb" }
G.par = { 600, 1200, 1800, 2700 }                            -- seconds for the third star
G.help = "Fill the squares so each row, column and 3x3 box has 1 to 9 once. "
  .. (TOUCH and "Tap a square, then a number. Keys work too: " or "Arrows move. OK counts up, or press ")
  .. "W E R for 1 2 3, S D F for 4 5 6, Z X C for 7 8 9. Space clears, N turns small notes on, H gives a hint. Red numbers clash."
  .. " Three stars: no hints, and under 10, 20, 30 or 45 minutes for the four levels."
G.stats = { "fast1", "fast2", "clean", "noted" }
G.badges = {
  { "First solve", "Finish any puzzle", "tick", 1, "wins" },
  { "Warmed up", "Finish 3 Easy puzzles", "book", 3, "w1" },
  { "Steady hand", "Finish 3 Normal puzzles", "pencil", 3, "w2" },
  { "Hard worker", "Finish 3 Hard puzzles", "flame", 3, "w3" },
  { "Expert", "Finish an Expert puzzle", "bolt", 1, "w4", expert = true },
  { "Quick", "Finish Easy in under 5 minutes", "clock", 1, "fast1" },
  { "Very quick", "Finish Normal in under 10 minutes", "eye", 1, "fast2" },
  { "All my own work", "Finish 5 puzzles without a hint", "shield", 5, "own" },
  { "No slips", "Finish without a single clash", "heart", 1, "clean" },
  { "Note taker", "Finish a puzzle using notes", "slant", 1, "noted" },
  { "Star collector", "Earn 30 stars", "star", 30, "stars" },
  { "Grand solver", "Finish 25 puzzles", "cup", 25, "wins" },
}
local BANK = {                                               -- letters are the numbers you're given (a = 1), digits are the answers
  {
    "d8e72f13i921hd3f5g7361ie2h4ei72a4hf31db3689ge3fhe79dab65d93agbhb13dh75i6hg96eb3d1",
    "3eh46a9gb14297efchfg932815dbcge4ih1feiagh6b4386421379e91fh3de2gd256i7c81g8c1ebd6i",
    "i1he273d66bc4iaghee4gchf912d3186e29g2feagi83dg8i23de6a15b9d3678c74f581bi8i671bd5c",
    "fi2e71h3475482ca9fhc19f4gb54g9fc8b5aea6bi73dhbhc4aeif7id7386e1ba25749683cfh1e24g9",
    "f782eidc1a5bc84679d9cfg1258g8159fc42id5a23hfg23fh4g91e524gf8aich1idcegb63f79ab584",
    "cfd5a7b9h857if21cdi1bhd365gg4c19852fa9eg2f48c6bhce47a94c168e97bbh9d71cf557fbc9h41",
    "5384gafbi94gc26he1a2689egc4bh37a4ei6g1e6c92d869d58b17cc6ib58dag8e1i47362dgbaf39he",
    "543g62ai8fb9a5hc47h7a34926ea8ef2cig4b6gdi1e8393d5hgf2a3ib8147e6416bgeh3i7589cfdab",
  },
  {
    "8cbi6age4e4g283a6if9145723h1643bhi75925a7d683c78695dba4a6h32e97be3719h46g8i5dfc1b",
    "h947fea2cbg38i1564ea6d32ig893e28g4af78165d2c964bc1i7h532ie7hfd1d5h12f397a67i43852",
    "i8642e7ca3e7ha92d64ab367ieh14e67c8926289d15g3gc9eh216487ca5f4b95idb3hf1g2f179438e",
    "4h6gi12533e9642g1hb173he694962eac487h35i7daf2g4ah26i3eficd57hba178bc9ed6524168379",
    "7bfce18d9ai47286ec38ef4ib17ef38ig421da9e6b738b781345ifh3gd15962f4b9831759512gfc8d",
    "7f819d2ec3e4h26791912gcehdf597681432b41573i68h3f2die1gf8c45ba7947ic1h6b5a25ifg38d",
    "197e8c24f8bfg4i5c1534f21g89789bedf13c4b9afh576e13789b42734iea6896ha32dg5da5867cib",
    "f54gc2h91b13i84e76g896aecd25i246ga3843he21if716g398b5432517f48i8df25igac9gah436b5",
  },
  {
    "4189352g63i57f2184g26814c5if5712i43h8di65c71ba32dg89f5bf15i7hd3974c86e215hc24a697",
    "78idf2135b51i8c47f436715h2i64bhe79a3ai53b47f8cg819625492763854ahf45g139b5ac2496h7",
    "43b69a8e71983e7642f57h2da3926547h3913ga9fbehd9841c527f716e894b352c7d691hhd9b1c765",
    "278f9a53da5c8gdi2649f532187gh4c15fib5f1729h4c932468g5ac47i5621hhbe147369619b83475",
    "4c5279fah86g1432e9i1b58fg343e4ha7i62bi146e387678392a45eh6i2147c12375dh96g4i6c8521",
    "14h3759fb5fi8427ac27c196d5862175i38485gf341b9c942ah67ei86db753a73e98a2464abe63h97",
    "37bda8i5689d675321a65c298dggca5f42892891cge6d45f9h2713e17b96d389b3841fg564875c1i2",
    "e894f3ab7241i87e366372a548ig12ci8f5485d176ci2396524871d28731i6e9f58db7a317c6eib4h",
  },
  {
    "gdc82651ie16493b8g8i21e73649387a26d5f71e48i2c4256c98g11f7c8549225di61g383hi274a56",
    "8c9e2g61d5bf41h937a47if3825g526394h19adg85362683b417eic6517d29827a8i654c4983e2176",
    "41i53726h7681bd39e523896ad735dg68iabfh12e9g342i73418569764835b1845i12f73ac267e4h9",
    "c2798ae6d84a3562976594bg8c158613274iia467ec28732h9da561i32d867eb78569413df5g139hb",
    "4c8f2975a7654hab3ii213578d68g321e9f419d768c2e65b9341h72498g6e1358g14c6923af5i2478",
    "8f3759b1454183b796i2g1d63h5d852i1f37g96c84152a32f759d8bei4178fc37496he216185b34g9",
    "19b8c574f8edg1639b3762die815634982a7d2g1e3h699a86bg4537c5i641b8641382i7e28957a634",
    "5b9a38674418i67ebc73652dh198e3d9126gi4768b35a1f2375948285g4c19fc942a67he6g1859d32",
  },
}
local PAD = { w = 1, e = 2, r = 3, s = 4, d = 5, f = 6, z = 7, x = 8, c = 9, [" "] = 0 }      -- where the digits are printed on both keyboards
local LETTERS = { "W", "E", "R", "S", "D", "F", "Z", "X", "C" }
local TINY = { "26227", "71747", "71717", "55711", "74717", "74757", "71122", "75757", "75717" }      -- notes: digits 3 dots wide, 5 high
local cell, given, answer, note, bad, left, flash = {}, {}, {}, {}, {}, {}, {}
local empty, clashes, flashes, b, big, below, noting, slipped, used_notes = 0, 0, 0, nil, 14, false, false, false, false
local dots, kept_notes = {}, nil
for d, t in ipairs(TINY) do                                  -- turn each into a few small rectangles, once
  local list = {}
  for y = 0, 4 do
    local v, from = tonumber(t:sub(y + 1, y + 1)) << 1, nil
    for x = 0, 3 do
      local on = v >> (3 - x) & 1 == 1
      if on and not from then from = x elseif not on and from then list[#list + 1] = { from, y, x - from }; from = nil end
    end
  end
  dots[d] = list
end

local function units(i)                                      -- the row, column and box of a square, as three lists
  local r, c, t = i // 9, i % 9, { {}, {}, {} }
  local br, bc = r // 3 * 3, c // 3 * 3
  for k = 0, 8 do
    t[1][k + 1], t[2][k + 1], t[3][k + 1] = r * 9 + k, k * 9 + c, (br + k // 3) * 9 + bc + k % 3
  end
  return t
end
local function check()                                       -- mark every number that appears twice in a row, column or box
  bad, empty, clashes = {}, 0, 0
  for d = 1, 9 do left[d] = 9 end
  local seen = {}
  for i = 0, 80 do
    local v = cell[i]
    if v == 0 then empty = empty + 1
    else
      left[v] = left[v] - 1
      local r, c = i // 9, i % 9
      for _, k in ipairs{ v + r * 10, 100 + v + c * 10, 200 + v + (r // 3 * 3 + c // 3) * 10 } do
        local o = seen[k]
        if o then bad[i], bad[o], clashes = true, true, clashes + 1 else seen[k] = i end
      end
    end
  end
  if clashes > 0 then slipped = true end
end
local function fill(i, n)
  cell[i] = n
  check()
  if n > 0 then
    note[i] = nil
    for _, u in ipairs(units(i)) do
      local full = true
      for _, j in ipairs(u) do
        if note[j] then note[j] = note[j] & ~(1 << n) end    -- a number you place leaves the notes it rules out
        if cell[j] == 0 or bad[j] then full = false end
      end
      if full then for _, j in ipairs(u) do flash[j] = true end flashes = 6 end
    end
  end
  if empty == 0 and clashes == 0 then
    if G.level == 1 and G.secs < 300 then S.fast1 = S.fast1 + 1 end
    if G.level == 2 and G.secs < 600 then S.fast2 = S.fast2 + 1 end
    if not slipped then S.clean = S.clean + 1 end
    if used_notes then S.noted = S.noted + 1 end
    finish("Solved", level_name() .. " in " .. clock(G.secs) .. ".", G.secs, stars_for(G.secs))
  end
end
local function put(n)
  local i = (b.cy - 1) * 9 + b.cx - 1
  if given[i] then return end
  if noting and n > 0 then
    if cell[i] == 0 then note[i] = (note[i] or 0) ~ 1 << n; used_notes = true end
    return
  end
  if n == 0 then note[i] = nil end
  fill(i, n)
end
local function hint()                                        -- fills the square you're on, or another when that one is right already
  local i = (b.cy - 1) * 9 + b.cx - 1
  if cell[i] == answer[i] then
    local t = {}
    for j = 0, 80 do if cell[j] ~= answer[j] then t[#t + 1] = j end end
    i = t[sys.random(1, #t)]
  end
  if not use_help() then return end
  b.cx, b.cy, given[i] = i % 9 + 1, i // 9 + 1, true
  flash[i], flashes = true, 6
  fill(i, answer[i])
end
local function notes_on() noting = not noting end
function G.setup()
  local size
  size, below = best_size(9, 9, TOUCH and 106 or 96, TOUCH and 66 or 4 * ui.text_h(12) + 6)
  big = size >= 36 and 24 or size >= 20 and 16 or size >= 17 and 14 or 12
  b = board(9, 9, size, below and (W - size * 9) // 2 or 4, HEAD + 2, function(c, r)
    if TOUCH then return end                                 -- on the T-Deck a tap or click only picks the square
    local i = (r - 1) * 9 + c - 1
    if not given[i] then
      if noting then toast("Notes: press a number") else put((cell[i] + 1) % 10) end
    end
  end)
end
local function order()                                       -- rows (or columns) mixed up inside their threes, and the threes too
  local t = {}
  for _, band in ipairs(shuffle{ 0, 1, 2 }) do
    for _, r in ipairs(shuffle{ 0, 1, 2 }) do t[#t + 1] = band * 3 + r end
  end
  return t
end
function G.new()
  local list = BANK[G.level]
  local p, rows, cols, digits, turn = list[sys.random(1, #list)], order(), order(), shuffle{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, sys.random(0, 1) == 1
  given, note, flash, noting, slipped, used_notes = {}, {}, {}, false, false, false
  for r = 0, 8 do
    for c = 0, 8 do
      local a, d = rows[r + 1], cols[c + 1]
      if turn then a, d = d, a end
      local i, v = r * 9 + c, p:byte(a * 9 + d + 1)
      given[i] = v > 96 or nil
      answer[i] = digits[v > 96 and v - 96 or v - 48]
      cell[i] = given[i] and answer[i] or 0
    end
  end
  check()
end
function G.pack()                                            -- for each square: yours (or a letter for the puzzle's own), then the answer
  local t, n = {}, {}
  for i = 0, 80 do
    t[i + 1] = (given[i] and string.char(96 + cell[i]) or tostring(cell[i])) .. answer[i]
    local v = (note[i] or 0) >> 1
    if cell[i] == 0 then n[#n + 1] = string.char(48 + (v >> 5), 48 + (v & 31)) end
  end
  local text = table.concat(n)
  if text ~= kept_notes then kept_notes = text; save_value("notes", text) end
  return table.concat(t) .. (G.helped and 1 or 0) .. (slipped and 1 or 0) .. (used_notes and 1 or 0) .. min(G.secs, 99999)
end
function G.unpack(s)
  local flags, secs = s:sub(163, 165), tonumber(s:sub(166))
  if #s < 166 or #s > 170 or not s:sub(1, 162):match("^[%da-i]+$") or not flags:match("^[01]+$") or not secs then return end
  given, note = {}, {}
  local notes, at = load_value("notes", ""), 0
  for i = 0, 80 do
    local n, a = s:byte(i * 2 + 1), tonumber(s:sub(i * 2 + 2, i * 2 + 2))
    if not a or a < 1 then return end
    given[i] = n > 96 or nil
    cell[i], answer[i] = n > 96 and n - 96 or n - 48, floor(a)
    if cell[i] == 0 then
      local x, y = notes:byte(at + 1, at + 2)
      if y and x >= 48 and y >= 48 then
        local v = ((x - 48) << 5 | (y - 48)) << 1 & 1022
        note[i] = v > 0 and v or nil
      end
      at = at + 2
    end
  end
  check()
  G.helped, slipped, used_notes = flags:sub(1, 1) == "1", flags:sub(2, 2) == "1", flags:sub(3, 3) == "1"
  G.secs = floor(secs)
  return true
end
function G.title() return "Sudoku   " .. clock(G.secs) end
function G.anim()
  if flashes == 0 then return false end
  flashes = flashes - 1
  if flashes == 0 then flash = {} end
  return true
end
local function draw_notes(i, x, y, s)
  local k, step = s >= 36 and 2 or 1, s // 3
  local v = note[i]
  for d = 1, 9 do
    if v >> d & 1 == 1 then
      local px, py = x + (d - 1) % 3 * step + (step - 3 * k) // 2 + 1, y + (d - 1) // 3 * step + (step - 5 * k + 1) // 2 + 1
      if s < 18 then cv:rect(px, py + 1, 2, 2, ACCENT)       -- too small to read: a dot in the number's place
      else for _, q in ipairs(dots[d]) do cv:rect(px + q[1] * k, py + q[2] * k, q[3] * k, k, ACCENT) end end
    end
  end
end
local function draw_board()
  local s = b.size
  local here = (b.cy - 1) * 9 + b.cx - 1
  local at = cell[here]
  local cross = mix(BOX, ACCENT, 12)
  cv:rect(b.x, b.y, s * 9, s * 9, BOX)
  for k = 0, 8 do if k % 2 == 0 then cv:rect(b.x + k % 3 * 3 * s, b.y + k // 3 * 3 * s, s * 3, s * 3, ALT) end end
  if G.on then
    cv:rect(b.x, b.y + (b.cy - 1) * s, s * 9, s, cross)      -- the row and column you're on
    cv:rect(b.x + (b.cx - 1) * s, b.y, s, s * 9, cross)
  end
  for i = 0, 80 do
    local v, c, r = cell[i], i % 9 + 1, i // 9 + 1
    local x, y = b.xy(c, r)
    if flash[i] then cv:rect(x, y, s, s, mix(BOX, GOLD, flashes * 14))
    elseif v > 0 and v == at then cv:rect(x, y, s, s, SOFT) end
    if v > 0 then b.letter(c, r, tostring(v), bad[i] and RED or given[i] and WHITE or ACCENT, big)
    elseif note[i] and note[i] > 0 then draw_notes(i, x, y, s) end
  end
  for i = 0, 9 do if i % 3 > 0 then
    local color = mix(BOX, LINE, 55)
    cv:line(b.x + i * s, b.y, b.x + i * s, b.y + s * 9, color)
    cv:line(b.x, b.y + i * s, b.x + s * 9, b.y + i * s, color)
  end end
  for i = 0, 9, 3 do
    cv:rect(b.x + i * s - (i > 0 and 1 or 0), b.y, 2, s * 9, LINE)
    cv:rect(b.x, b.y + i * s - (i > 0 and 1 or 0), s * 9, 2, LINE)
  end
  b.seen = true
  if G.on then b.cursor() end
end
function G.draw()
  draw_board()
  local s = b.size
  local x = b.x + s * 9 + 10
  local w = W - x - 6
  local fill_on, dim = mix(BG, GOLD, 45), mix(BG, GREY, 45)
  local function digit(n) return left[n] < 1 and dim or WHITE end
  if below and TOUCH then                                    -- an upright page: everything in two rows under the board
    local k, y = (W - 6) // 6, b.y + s * 9 + 5
    for n = 1, 9 do key(tostring(n), 3 + (n - 1) % 6 * k, y + (n - 1) // 6 * 31, k - 4, 28, function() put(n) end, nil, digit(n)) end
    key("X", 3 + 3 * k, y + 31, k - 4, 28, function() put(0) end)
    key("", 3 + 4 * k, y + 31, k - 4, 28, notes_on, noting and fill_on or nil, WHITE, "pencil")
    key("", 3 + 5 * k, y + 31, k - 4, 28, hint, nil, S.help > 0 and GOLD or dim, "bulb")
  elseif below or (H < 170 and not TOUCH) then
    if below then x, w = 6, W - 12 end
    para((noting and "NOTES ON. " or "") .. empty .. " to fill. W E R = 123, S D F = 456, Z X C = 789, Space = clear, N = notes, H = hint (" .. S.help .. ")",
      x, below and b.y + s * 9 + 4 or HEAD + 4, w, 12, noting and GOLD or GREY)
  elseif TOUCH then
    local k = w // 3
    for n = 1, 9 do key(tostring(n), x + (n - 1) % 3 * k, HEAD + 3 + (n - 1) // 3 * 33, k - 4, 30, function() put(n) end, nil, digit(n)) end
    local half = k * 3 // 2
    key("Clear", x, HEAD + 103, half - 4, 26, function() put(0) end)
    key("Notes", x + half, HEAD + 103, half - 4, 26, notes_on, noting and fill_on or nil)
    key("Hint: " .. S.help, x, HEAD + 133, half * 2 - 4, 26, hint, nil, S.help > 0 and GOLD or dim)
    bar(x, H - 8, half * 2 - 4, 5, 81 - empty, 81, ACCENT)
    if H - HEAD > 185 then middle(empty .. " to fill", H - 10 - ui.text_h(12), GREY, 12, x, half * 2 - 4) end
  else                                                       -- the number keys as they sit on the keyboard
    local k = w // 3
    for n = 1, 9 do
      local px, py = x + (n - 1) % 3 * k, HEAD + 3 + (n - 1) // 3 * 30
      cv:rect(px, py, k - 4, 27, ALT, true, 5)
      cv:text(px + 5, py + 3, tostring(n), digit(n), 16)
      cv:text(px + k - 17, py + 10, LETTERS[n], GREY, 12)
    end
    local y, lh = HEAD + 95, min(17, (H - HEAD - 100) // 4)
    cv:text(x, y, noting and "N: notes ON" or "N: notes off", noting and GOLD or WHITE, 12)
    cv:text(x, y + lh, "H: hint, " .. S.help .. " left", S.help > 0 and WHITE or dim, 12)
    cv:text(x, y + 2 * lh, "Space: clear", WHITE, 12)
    cv:text(x, y + 3 * lh, empty .. " to fill", GREY, 12)
  end
end
function G.tap(x, y) b.tap(x, y) end
G.keys = setmetatable({}, { __index = function(_, k) return b.keys[k] end })
function G.typed(k)
  k = k:lower()
  if k == "n" then notes_on() elseif k == "h" then hint() end
  local n = PAD[k] or tonumber(k)
  if n then put(floor(n)) end
end

return app
