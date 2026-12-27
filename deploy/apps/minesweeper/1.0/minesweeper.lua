-- SPDX-License-Identifier: GPL-3.0-or-later
-- Minesweeper: open every square that isn't a mine, with shields to save you, ranks and badges.
-- The first square you open is always safe.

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
G.name, G.icon, G.levels, G.helper, G.first_help = "Minesweeper", "mine", { "Easy", "Normal", "Hard", "Expert" }, { "shield", "shield" }, 1
G.par = { 120, 240, 400, 600 }                               -- seconds for the third star
local FAST = 3                                               -- the rank that opens Fast open
G.unlocks = { { FAST, "Fast open", "Press an open number to open round it", "grid" } }
G.help = "A number tells you how many mines touch that square. "
  .. (TOUCH and "Tap to open. To mark a mine, press the Open/Flag button first, or press F on the square." or "OK opens a square. F or Space marks a mine.")
  .. " A shield saves you from one mine in each game. From rank 3, pressing an open number with all its mines marked opens the squares round it."
  .. " Three stars: shield not used, and under 2, 4, 7 or 10 minutes for the four levels."
G.stats = { "opened", "sweep", "noflag", "fast" }
G.badges = {
  { "First field", "Clear any field", "tick", 1, "wins" },
  { "Warmed up", "Clear 3 Easy fields", "book", 3, "w1" },
  { "Steady boots", "Clear 3 Normal fields", "flag", 3, "w2" },
  { "Hard ground", "Clear 3 Hard fields", "flame", 3, "w3" },
  { "Bomb expert", "Clear an Expert field", "bolt", 1, "w4", expert = true },
  { "Quick feet", "Clear a field in under 90 seconds", "clock", 1, "fast" },
  { "Three in a row", "Clear 3 fields without losing", "crown", 3, "run" },
  { "No flags", "Clear a field without a flag", "eye", 1, "noflag" },
  { "Big sweep", "Open 40 squares in one go", "grid", 40, "sweep" },
  { "Brave", "Clear 10 fields without a shield", "shield", 10, "own" },
  { "Star collector", "Earn 40 stars", "star", 40, "stars" },
  { "Ground covered", "Open 1500 squares", "cup", 1500, "opened" },
}
local COLS, ROWS, MINES = 14, 9, { 14, 20, 26, 32 }
local COLORS = { 0x6FB1FF, GREEN, RED, 0xB58CFF, GOLD, CYAN, WHITE, GREY }
local mine, near, open, flag, left, flags, laid, dead, marking, b, below, fs
local fresh, fades, boom, flagged = {}, 0, 0, false          -- squares just opened, the bang, and whether a flag was used

local touching = {}
local function around(i)                                     -- the squares touching square i, worked out once
  if touching[i] then return touching[i] end
  local c, r, t = (i - 1) % COLS, (i - 1) // COLS, {}
  touching[i] = t
  for y = max(0, r - 1), min(ROWS - 1, r + 1) do
    for x = max(0, c - 1), min(COLS - 1, c + 1) do
      local j = y * COLS + x + 1
      if j ~= i then t[#t + 1] = j end
    end
  end
  return t
end
function G.new()
  mine, near, open, flag, flags, laid, dead, marking = {}, {}, {}, {}, 0, false, nil, false
  fresh, fades, boom, flagged = {}, 0, 0, false
  left = COLS * ROWS - MINES[G.level]
end
local function lay(safe)
  local keep_off, spots = { [safe] = true }, {}
  for _, j in ipairs(around(safe)) do keep_off[j] = true end
  for i = 1, COLS * ROWS do if not keep_off[i] then spots[#spots + 1] = i end end
  shuffle(spots)
  for n = 1, MINES[G.level] do
    local i = spots[n]
    mine[i] = true
    for _, j in ipairs(around(i)) do near[j] = (near[j] or 0) + 1 end
  end
  laid = true
end
local function mark(i)
  if open[i] then return end
  flag[i] = not flag[i] or nil
  flags = flags + (flag[i] and 1 or -1)
  flagged = true
end
local function dig(i)
  if open[i] or flag[i] then return end
  if not laid then lay(i) end
  if mine[i] then
    if S.help > 0 and not G.helped then                      -- the shield takes it, and leaves a flag there
      use_help()
      flag[i], flags = true, flags + 1
      toast("Your shield took that mine")
      return
    end
    dead, boom = i, 9
    finish("Boom", "That was a mine. " .. left .. " safe squares were left.")
    return
  end
  local todo, n = { i }, 0
  while #todo > 0 do                                         -- an empty square opens its neighbours too
    local j = table.remove(todo)
    if not open[j] and not flag[j] then
      open[j], left, n = true, left - 1, n + 1
      fresh[j] = true
      if not near[j] then for _, k in ipairs(around(j)) do if not open[k] then todo[#todo + 1] = k end end end
    end
  end
  fades = 4
  S.opened, S.sweep = S.opened + n, max(S.sweep, n)
  if left == 0 then
    if G.secs < 90 then S.fast = S.fast + 1 end
    if not flagged then S.noflag = S.noflag + 1 end
    finish("Cleared", level_name() .. " in " .. clock(G.secs) .. ".", G.secs, stars_for(G.secs))
  end
end
local function dig_round(i)                                  -- Fast open: when a number has all its flags, open the rest
  if my_rank() < FAST or not near[i] then return end
  local t, n = around(i), 0
  for _, j in ipairs(t) do if flag[j] then n = n + 1 end end
  if n ~= near[i] then return end
  for _, j in ipairs(t) do if G.on then dig(j) end end
end
function G.setup()
  local s, low = nil, TOUCH and 42 or ui.text_h(12) + 4
  s, below = best_size(COLS, ROWS, 64, low)
  if not below then low = 0 end
  fs = s >= 36 and 24 or s >= 26 and 16 or 12
  b = board(COLS, ROWS, s, below and (W - s * COLS) // 2 or 4, HEAD + (H - HEAD - low - s * ROWS) // 2, function(c, r)
    local i = (r - 1) * COLS + c
    if open[i] then dig_round(i) elseif marking then mark(i) else dig(i) end
  end)
end
function G.title() return "Mines " .. MINES[G.level] - flags .. "   " .. clock(G.secs) end
function G.anim()
  if fades == 0 and boom == 0 then return false end
  fades, boom = max(0, fades - 1), max(0, boom - 1)
  if fades == 0 then fresh = {} end
  return true
end
local function draw_mine(x, y, s, color)                     -- x, y is the middle
  local r = max(3, s // 4)
  cv:rect(x - r - 2, y, 2 * r + 5, 1, color)
  cv:rect(x, y - r - 2, 1, 2 * r + 5, color)
  cv:circle(x, y, r, color)
  cv:circle(x - r // 3, y - r // 3, max(1, r // 4), WHITE)
end
local function draw_flag(x, y, s, wrong)                     -- x, y is the corner of the square
  if s < 14 then                                             -- a very small square: just the essentials
    cv:rect(x + 3, y + 2, 1, s - 4, WHITE)
    cv:rect(x + 4, y + 2, max(3, s - 7), max(3, s // 2 - 1), RED)
    return
  end
  local k = max(1, s // 16)
  local px = x + s // 2 - 2 * k
  cv:rect(px, y + 3 * k, k, s - 7 * k, WHITE)
  cv:rect(px + k, y + 3 * k, 3 * k, 5 * k, RED)
  cv:rect(px + 4 * k, y + 4 * k, 3 * k, 3 * k, RED)
  cv:rect(px - 2 * k, y + s - 5 * k, 5 * k, k, WHITE)
  if wrong then cv:line(x + 3, y + 3, x + s - 4, y + s - 4, GOLD); cv:line(x + 3, y + s - 4, x + s - 4, y + 3, GOLD) end
end
function G.draw()
  local s = b.size
  local tile = mix(ALT, LINE, 45)
  local light, dark, flat = mix(tile, WHITE, 28), mix(tile, 0, 40), mix(BOX, BG, 40)
  local bw, bh = s * COLS, s * ROWS
  cv:rect(b.x - 2, b.y - 2, bw + 3, bh + 3, dark, true, 3)
  cv:rect(b.x, b.y, bw - 1, bh - 1, tile)                    -- raised tiles, drawn as strips: light at the top and left, dark below
  for c = 0, COLS - 1 do
    cv:rect(b.x + c * s, b.y, 1, bh - 1, light)
    cv:rect(b.x + c * s + s - 2, b.y, 2, bh - 1, dark)
  end
  for r = 0, ROWS - 1 do
    cv:rect(b.x, b.y + r * s, bw - 1, 1, light)
    cv:rect(b.x, b.y + r * s + s - 2, bw - 1, 2, dark)
  end
  local lit, letter = mix(flat, ACCENT, fades * 14), b.letter
  for r = 0, ROWS - 1 do                                     -- open ground: neighbours in a row are one long rectangle
    local from, color
    for c = 0, COLS do
      local i = r * COLS + c + 1
      local now = c < COLS and open[i] and (fresh[i] and lit or flat) or nil
      if now ~= color then
        if color then cv:rect(b.x + from * s, b.y + r * s, (c - from) * s - 1, s - 1, color) end
        from, color = c, now
      end
    end
  end
  for c = 1, COLS - 1 do cv:rect(b.x + c * s - 1, b.y, 1, bh - 1, dark) end
  for i = 1, COLS * ROWS do
    local c, r = (i - 1) % COLS + 1, (i - 1) // COLS + 1
    local x, y, n = b.x + (c - 1) * s, b.y + (r - 1) * s, near[i]
    if open[i] then
      if n then letter(c, r, tostring(n), COLORS[n], fs) end
    elseif not G.on and mine[i] and not (flag[i] and i ~= dead) then
      cv:rect(x, y, s - 1, s - 1, i == dead and RED or flat)
      draw_mine(x + s // 2 - 1, y + s // 2 - 1, s, i == dead and 0x10141C or GREY)
    elseif flag[i] then draw_flag(x, y, s - 1, not G.on and not mine[i]) end
  end
  if dead and boom > 0 then                                  -- the bang
    local x, y = b.xy((dead - 1) % COLS + 1, (dead - 1) // COLS + 1)
    local n = 9 - boom
    for i = 0, 2 do cv:circle(x + s // 2, y + s // 2, max(1, s * (n + 2) // 4 - i * s // 3), ({ RED, 0xFF9F43, 0xFFE58A })[i + 1]) end
  end
  if G.on then b.cursor() end
  local x, y, w = b.x + s * COLS + 4, b.y + s * ROWS + 4, 0
  local shield = S.help > 0 and not G.helped
  local function toggle() marking = not marking end
  if below then                                              -- an upright page: under the board
    if not G.on then return end
    if TOUCH then key(marking and "Tap: flag" or "Tap: open", W // 2 - 60, y, 120, 34, toggle, marking and mix(BG, RED, 50) or nil)
      art("shield", 10, y + 8, 2, shield and ACCENT or LINE)
      cv:text(30, y + 9, tostring(S.help), WHITE, 14)
    else middle("F: flag    Shields: " .. S.help, y, WHITE, 12) end
    return
  end
  w = W - x
  local mood = dead and "sad" or left == 0 and "happy" or left < 15 and "think" or "happy"
  local tall = H >= 170
  if tall then face(x + w // 2, HEAD + 20, 15, dead and RED or GOLD, mood) end
  local at = HEAD + (tall and 42 or 4)
  art("mine", x + 6, at, 2, GREY)
  cv:text(x + 27, at, tostring(MINES[G.level] - flags), WHITE, 14)
  art("shield", x + 6, at + 22, 2, shield and ACCENT or LINE)
  cv:text(x + 27, at + 22, tostring(S.help), shield and WHITE or GREY, 14)
  bar(x + 6, at + 44, w - 12, 5, COLS * ROWS - MINES[G.level] - left, COLS * ROWS - MINES[G.level], ACCENT)
  if TOUCH then
    if G.on then key("", x + 2, at + 56, w - 6, 42, toggle, marking and mix(BG, RED, 50) or nil, WHITE, marking and "flag" or "pencil")
      middle(marking and "Flag" or "Open", at + 100, WHITE, 12, x, w) end
  else middle("F: flag", at + 54, WHITE, 12, x, w) end
end
function G.tap(x, y) b.tap(x, y) end
function G.hold(x, y)
  local c, r = b.at(x, y)
  if c then mark((r - 1) * COLS + c) end
end
G.keys = setmetatable({}, { __index = function(_, k) return b.keys[k] end })
function G.typed(k)
  if k == "f" or k == "F" or k == " " then b.seen = true; mark((b.cy - 1) * COLS + b.cx) end
end

return app
