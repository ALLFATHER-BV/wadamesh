-- SPDX-License-Identifier: GPL-3.0-or-later
-- Smack a Node 3D: nodes pop up out of nine holes. Smack them with the hammer before they get away. Ranks, badges and boosts.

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


-- 3D KIT, PART 1: small pictures, and a steady frame. Measured on a T-Deck: each shape takes about 0.2 ms whatever its size, and
-- sending the page to the screen about 80 ms. So pictures are cut into as few rectangles as possible, to stay under 100 a frame.
app.tick_ms = 33
local sin, cos, abs = math.sin, math.cos, math.abs
local millis = sys.millis
local VW, VH, MID = 320, 192, 96                             -- the 3D view, below the title bar
local DARK = 0x05070C
local function rnd(n) return sys.random(1, n) end
local function near(v, a, b) return max(a, min(b, v)) end

local INK = { w = 0xF4F4F4, k = 0x10131A, y = 0xFFD75E, o = 0xF08A3C, r = 0xE0483E, e = 0x3FD07A, m = 0x9AA3B5, d = 0x4A5262, c = 0x5FD7E8, n = 0x8A5A34, p = 0xB58CFF, u = 0x2F6FD0 }
local function picture(rows)                                 -- 8 rows of 8 letters, into rectangles; b is the thing's own colour, . is clear
  local out, done = {}, {}
  for y = 0, 7 do
    for x = 0, 7 do
      local ch = rows[y + 1]:sub(x + 1, x + 1)
      if ch ~= "." and not done[y * 8 + x] then
        local w, h = 1, 1
        while x + w < 8 and rows[y + 1]:sub(x + w + 1, x + w + 1) == ch and not done[y * 8 + x + w] do w = w + 1 end
        while y + h < 8 and rows[y + h + 1]:sub(x + 1, x + w) == ch:rep(w) do h = h + 1 end
        for j = y, y + h - 1 do for i = x, x + w - 1 do done[j * 8 + i] = true end end
        out[#out + 1] = { x, y, x + w, y + h, INK[ch] }
      end
    end
  end
  return out
end
local function draw_picture(p, x0, y0, size, color, left, right)      -- in the view, kept between left and right
  left, right = left or 0, right or VW
  for i = 1, #p do
    local q = p[i]
    local a, b = x0 + size * q[1] // 8, x0 + size * q[3] // 8
    local c, d = y0 + size * q[2] // 8, y0 + size * q[4] // 8
    if a < left then a = left end
    if b > right then b = right end
    if c < 0 then c = 0 end
    if d > VH then d = VH end
    if b > a and d > c then cv:rect(a, HEAD + c, b - a, d - c, q[5] or color) end
  end
end

-- THE FRAME: update(seconds) moves things, draw_view() paints the 3D part. Both are safe: a frame that asks too much is skipped.
local last_ms, flash_ms, note_text, note_ms = 0, 0, "", -1e9
local function note(text) note_text, note_ms = text, millis() end      -- a line at the bottom of the view for a moment
local function flash() flash_ms = millis() + 260 end         -- a red edge: that hurt
local function over_view()                                   -- what lies on top of the 3D
  local now = millis()
  if now < flash_ms then for i = 0, 2 do cv:rect(i, HEAD + i, VW - 2 * i, VH - 2 * i, RED, false) end end
  if now - note_ms < 2200 then
    local h = ui.text_h(12) + 4
    cv:rect(0, HEAD + VH - h, VW, h, DARK)
    cv:text(6, HEAD + VH - h + 2, fit(note_text, VW - 12, 12), WHITE, 12)
  end
end
local ball                                                   -- the maze games set this, to make sense of the trackball
-- Building a game and painting its first picture can be too much work for one go. So a game with a lot to build has a G.draw that
-- only says G.wait = 2: the first tick then paints nothing, the next one first(), what stands beside the view, and then it runs.
local function frame(update, draw_view, too_much, first)
  return function(now)
    if (G.wait or 0) > 0 then
      G.wait, last_ms, dirty = G.wait - 1, now, false
      if G.wait == 0 and first then first() end
      return
    end
    local dt = near((now - last_ms) / 1000, 0, 0.25)
    last_ms = now
    local p = page
    if ball then ball(now); if page ~= p then return end end
    update(dt)
    if page ~= p then return end                             -- the game ended, or asked something
    if not pcall(draw_view) and too_much then too_much() end
    dirty = false                                            -- the view is painted already: no need for the whole page
  end
end
local function last_chance(why, yes, lose)                   -- out of lives: spend one of the things badges give you?
  if S.help < 1 then lose(); return end
  confirm(why, "You have " .. S.help .. " " .. G.helper[1] .. (S.help > 1 and "s" or "") .. ". Use one to go on?", "Yes, go on", function() if use_help() then yes(); play() end end, lose)
end
local function letters(k)                                    -- W A S D, Y G H J and Space do the same as the arrows and OK
  k = k:lower()
  local f = G.keys[({ w = "up", a = "left", s = "down", d = "right", y = "up", g = "left", h = "down", j = "right", [" "] = "ok" })[k] or ""]
  if f then f() elseif k == "e" and G.use then G.use() end
end
G.typed = letters

-- SOUND: small retro sounds. The app makes its own .wav files the first time it opens, so there is nothing to download.
-- A game lists G.sounds = { { name, how much it matters 1 to 4, notes }, ... } and calls sound(name). A note is { Hz at the start,
-- Hz at the end, milliseconds, loudness 0 to 100, "noise" or nothing }. One sound plays at a time: one that matters less won't cut
-- off one that matters more. A device with only a beeper (the M9) beeps for 4s and keeps quiet for the rest.
local sound
do
  local audio, RATE = caps.audio_wav and fs and wada.audio, 11025
  local all, on, ready, tries, checked = {}, true, {}, {}, {}
  local until_ms, level, last_beep, n, total, worst, why = 0, 0, -1e9, 0, 0, 0, nil
  local slow, last_start = 0, -1e9                             -- how long starting a sound took last time
  local function file(name) return "s1_" .. name .. ".wav" end
  local function le(v, bytes) local s = ""; for _ = 1, bytes do s = s .. string.char(v & 255); v = v >> 8 end return s end
  local function join(t, a, b)                               -- .. takes exactly the memory it needs, table.concat up to twice that
    if a == b then return t[a] end
    local m = (a + b) // 2
    return join(t, a, m) .. join(t, m + 1, b)
  end
  local function make(notes)                                 -- a square wave, one half of a wave at a time: few steps for a lot of sound
    local out, parts, size, up = {}, { "" }, 0, false
    for _, q in ipairs(notes) do
      local count, at, part = RATE * q[3] // 1000, 0, 0
      while at < count do
        local done = at / count
        part = part + RATE / 2 / (q[1] + (q[2] - q[1]) * done)
        local k = max(1, floor(part))
        part = part - floor(part)
        k = min(k, count - at)
        local v = floor(q[4] * 80 * (1 - 0.85 * done))
        if q[5] then v = sys.random(-v, v) elseif up then v = -v end
        up = not up
        out[#out + 1] = string.char(v & 255, v >> 8 & 255):rep(k)
        at = at + k
        if #out > 63 then parts[#parts + 1] = table.concat(out); out = {} end
      end
      size = size + count
    end
    parts[#parts + 1] = table.concat(out)
    parts[#parts + 1] = ("\0"):rep(2400)                         -- the speaker drops the last moment of a file: let that be silence
    size = size * 2 + 2400
    out = nil
    parts[1] = "RIFF" .. le(36 + size, 4) .. "WAVEfmt " .. le(16, 4) .. le(1, 2) .. le(1, 2) .. le(RATE, 4) .. le(RATE * 2, 4) .. le(2, 2) .. le(16, 2) .. "data" .. le(size, 4)
    return join(parts, 1, #parts)
  end
  -- MAKING ROOM. When memory is full Lua clears out what's no longer used, but not while it enlarges its call stack: a deeper call then
  -- fails with "not enough memory". So enlarge the stack first, where nothing is lost; if that fails, asking for text clears things out.
  -- Keep this flat: a long a .. b .. c line in 0.6 overflowed the T-Deck's own 9 KB stack while the game was being loaded.
  local K, NONE, unpack = ("\0"):rep(4096), {}, table.unpack
  local function room()
    if pcall(unpack, NONE, 1, 250) then return end
    local _ = K .. K
    pcall(unpack, NONE, 1, 250)
  end
  local function length(notes) local ms = 0; for _, q in ipairs(notes) do ms = ms + q[3] end return ms end
  local function bytes(notes) local b = 2444; for _, q in ipairs(notes) do b = b + RATE * q[3] // 1000 * 2 end return b end
  sound = function(name)
    local s, now = all[name], sys.millis()
    if not on or not s then return end
    if not audio then
      if s[2] > 3 and sys.beep and now - last_beep > 1500 then last_beep = now; sys.beep() end
      return
    end
    if not ready[name] or now < until_ms and s[2] < level then return end
    if slow > 30 and (s[2] == 1 or now - last_start < (s[2] == 2 and 2500 or s[2] == 3 and 900 or 0)) then return end      -- the game waits while
    -- the device opens the file (135 ms on a T-Deck): then leave out the small sounds, and leave a gap between the others
    local ok, err = audio.play(file(name))
    why = not ok and err or nil
    if not ok then return end
    local ms = sys.millis() - now
    n, total, worst, last_start = n + 1, total + ms, max(worst, ms), now
    if n == 1 and slow == 0 or total // n > 30 ~= (slow > 30) then slow = max(1, total // n); save_value("sslow", tostring(slow)) end
    until_ms, level = now + length(s[3]), s[2]
  end
  local function work()                                      -- one small job a tick: find a sound's file, or make it
    local now = sys.millis()
    for i = 1, #G.sounds do
      local s = G.sounds[i]
      local name = s[1]
      if not checked[name] then
        checked[name] = true
        local data, size = fs.read(file(name), 0, 1)
        ready[name] = data ~= nil and (size or #data) == bytes(s[3])
        return
      elseif not ready[name] and (tries[name] or 0) < 3 then
        if next(to_save) or now - save_ms < 1200 then return end      -- one file a second
        if not tries.told then tries.told = true; toast("Making the sounds, first time only") end
        tries[name], save_ms = (tries[name] or 0) + 1, now
        if fs.write(file(name), make(s[3])) then ready[name] = true end
        return true
      end
    end
  end
  local function row()
    local bad = why == "muted" and " (device is muted)" or why and " (" .. why .. ")" or ""
    return { "Sound: " .. (on and "on" .. bad or "off"), function()
      on = not on
      save_value("sound", on and "1" or "0")
      if on then level = 0; sound("badge") elseif audio then audio.stop() end
      if page.rows and page.title == "Paused" then open_pause() else open_menu() end
    end }
  end
  G.extra = row
  open_pause = function()
    local rows = { { "Go on", play } }
    if G.pause then rows[2] = G.pause() end
    rows[#rows + 1] = row()
    if n > 0 then rows[#rows + 1] = { "Sound speed: " .. total // n .. " ms, worst " .. worst, function() level = 0; sound("badge"); open_pause() end } end
    rows[#rows + 1] = { "How to play", function() open_help(open_pause) end }
    rows[#rows + 1] = { "Badges", function() open_badges(open_pause) end }
    rows[#rows + 1] = { "Start again", start }
    rows[#rows + 1] = { "< Title page", open_title }
    show{ title = "Paused", rows = rows }
  end
  local plain_key, plain_tap = on_key, app.on_tap
  on_key = function(ev) room(); plain_key(ev) end
  app.on_input = on_key
  function app.on_tap(ev) room(); plain_tap(ev) end
  local plain_finish, plain_news, plain_start, plain_tick, plain_show = finish, open_news, app.start, app.on_tick, show
  show = function(p)
    for _, r in ipairs(p.rows or {}) do
      local f = r[2]
      if f and not r.room then r.room = true; r[2] = function() room(); f() end end
    end
    plain_show(p)
  end
  finish = function(title, text, result, stars) sound(stars and "win" or "lose"); plain_finish(title, text, result, stars) end
  open_news = function(r, from) if not from then sound("badge") end plain_news(r, from) end
  function app.start()
    G.sounds[#G.sounds + 1] = { "win", 4, { { 523, 523, 90, 80 }, { 659, 659, 90, 80 }, { 784, 784, 90, 80 }, { 1047, 1047, 220, 80 } } }
    if not G.never_lost then G.sounds[#G.sounds + 1] = { "lose", 4, { { 392, 392, 130, 80 }, { 330, 330, 130, 80 }, { 262, 196, 260, 80 } } } end
    G.sounds[#G.sounds + 1] = { "badge", 4, { { 784, 784, 70, 70 }, { 1175, 1175, 70, 70 }, { 1568, 1568, 180, 70 } } }
    for _, s in ipairs(G.sounds) do all[s[1]] = s end
    on = load_value("sound", "1") == "1"
    slow = floor(tonumber(load_value("sslow", "0")) or 0)
    plain_start()
  end
  function app.on_tick()
    room()
    if audio and on then
      local ok, busy = pcall(work)
      if not ok or busy then return end                      -- making a sound takes a tick of its own
    end
    plain_tick()
  end
end

-- 3D KIT, PART 2: scenes that aren't mazes.
local function box(x, y, w, h, c, r)                         -- a rectangle kept on the page, below the title bar; r rounds its corners
  local a, b, p, q = floor(x), floor(y), floor(x + w), floor(y + h)
  if a < 0 then a = 0 end
  if b < HEAD then b = HEAD end
  if p > W then p = W end
  if q > H then q = H end
  if p <= a or q <= b then return end
  if r then cv:rect(a, b, p - a, q - b, c, true, min(floor(r), (p - a) // 2, (q - b) // 2)) else cv:rect(a, b, p - a, q - b, c) end
end
local function lit(c, n) return mix(c, n < 0 and DARK or WHITE, abs(n)) end      -- lighter by n percent, or darker below 0
local calm_ms = -1e9
local function calm(ms)                                      -- true at most once in so many ms: the trackball sends one flick as several presses
  local now = millis()
  if now - calm_ms < ms then return false end
  calm_ms = now
  return true
end

-- ================================ END OF THE KITS =================================

local function game()
-- YOUR GAME

ART.hammer = "7EFFFF7E18181818"
ART.mast = "8142A5995A3C1818"
G.name, G.icon, G.levels, G.helper, G.first_help = "Smack a Node 3D", "hammer", { "Easy", "Normal", "Hard", "Expert" }, { "boost", "mast" }, 1
G.par = { 0, 0, 0, 0 }
local GOALS, STAY, GAP = { 15, 25, 35, 50 }, { 1.9, 1.5, 1.2, 1.0 }, { 1.0, 0.8, 0.62, 0.5 }
local WIDE, STRONG = 3, 8
G.unlocks = { { WIDE, "Quick hands", "The hammer is ready sooner", "bolt" }, { STRONG, "Strong signal", "Start with 2 more bars", "mast" } }
G.help = "Smack the nodes as they pop up. " .. (TOUCH and "Tap them, or press the key in the same place as the hole: Q W E, A S D, Z X C on the left hand, or T Y U, G H J, B N M on the right. Or move with the ball and press OK. " or "Move with the arrows, OK smacks. ")
  .. "Orange repeaters wear a helmet and need two smacks. Gold gateways are quick, and give you a signal bar back. Leave the green ones alone: they're friends."
  .. " A node that gets away, or a smacked friend, costs a signal bar. A boost (P) fills your signal. Three stars for losing no bars, two for losing 1 or 2; a boost costs a star."
G.sounds = {
  { "pop", 1, { { 500, 1100, 50, 40 } } },
  { "smack", 2, { { 900, 180, 90, 85 } } },
  { "clang", 2, { { 1700, 1500, 70, 75 } } },
  { "gold", 3, { { 1047, 1047, 60, 75 }, { 1319, 1319, 60, 75 }, { 1568, 1568, 130, 75 } } },
  { "away", 3, { { 500, 200, 220, 80 } } },
  { "oops", 3, { { 220, 220, 110, 85 }, { 165, 165, 200, 85 } } },
}
G.stats = { "hits", "golds", "helmets", "row", "perfect" }
G.badges = {
  { "Whack!", "Win any game", "tick", 1, "wins" },
  { "Quick", "Win 3 Easy games", "book", 3, "w1" },
  { "Quicker", "Win 3 Normal games", "flag", 3, "w2" },
  { "Quickest", "Win 3 Hard games", "flame", 3, "w3" },
  { "Net manager", "Win an Expert game", "bolt", 1, "w4", expert = true },
  { "First smack", "Smack a node", "hammer", 1, "hits" },
  { "Node smacker", "Smack 300 nodes", "hammer", 300, "hits" },
  { "Golden arm", "Smack 15 gateways", "crown", 15, "golds" },
  { "Helmet off", "Beat 25 repeaters", "shield", 25, "helmets" },
  { "In a row", "Smack 20 without a slip", "slant", 20, "row" },
  { "Full bars", "Win without losing a bar", "mast", 1, "perfect" },
  { "Star collector", "Earn 40 stars", "star", 40, "stars" },
}
local ROWS = { { 0.40, 0.66 }, { 0.65, 0.82 }, { 0.93, 1 } }      -- how far down the view each row of holes is, and its size
local COLORS = { node = 0x3E8BFF, helmet = 0xF08A3C, gold = 0xFFD24A, friend = 0x4CD07A }
local holes, at, hits, signal, full, lost, streak, wait, cool, hammer, last = {}, 5, 0, 5, 5, 0, 0, 1, 0, nil, 0
local PAD = { q = 1, w = 2, e = 3, a = 4, s = 5, d = 6, z = 7, x = 8, c = 9, t = 1, y = 2, u = 3, g = 4, h = 5, j = 6, b = 7, n = 8, m = 9 }

function G.setup()
  VW, VH = W, H - HEAD
  if VH > W then VH = W end
end
local function place(i)                                      -- middle, lip, and size of a hole
  local r = ROWS[(i - 1) // 3 + 1]
  local size = min(VW * 0.17, VH * 0.27) * r[2]
  return VW / 2 + ((i - 1) % 3 - 1) * min(VW * 0.31, VH * 0.62) * r[2], HEAD + VH * r[1], size
end
function G.new()
  holes, at, hits, lost, streak, wait, cool, hammer, last = {}, 5, 0, 0, 0, 1, 0, nil, 0
  full = my_rank() >= STRONG and 7 or 5
  signal = full
  note("Smack " .. GOALS[G.level] .. " nodes")
end
local function draw_node(o, x, y, w)
  local tall = w * 1.15
  local up = tall * o.up * (o.dead and 0.7 or 1)
  local top = y - up
  if up < 2 then return end
  local function part(a, b, pw, ph, c, r)                    -- sizes are shares of the node's width; nothing shows below the lip
    local ya = top + b * w
    local yb = min(y, ya + ph * w)
    if yb - ya >= 1 then box(x + (a - 0.5) * w, ya, pw * w, yb - ya, c, r) end
  end
  local c = o.flash and WHITE or COLORS[o.kind]
  part(0.68, -0.42, 0.07, 0.45, 0xC8D0E0)                    -- aerial
  part(0.64, -0.5, 0.15, 0.1, o.kind == "gold" and WHITE or RED)
  part(0.1, 0.06, 1, 1.2, lit(c, -55), 5)                    -- its side, its front, its lit top edge
  part(0, 0, 1, 1.25, c, 5)
  part(0.06, 0.03, 0.88, 0.07, lit(c, 55))
  part(0.12, 0.2, 0.76, 0.46, 0x0E1624, 3)                   -- the screen, with a face on it
  if o.dead then
    for k = 0, 1 do part(0.24 + k * 0.34, 0.36, 0.18, 0.05, WHITE); part(0.305 + k * 0.34, 0.29, 0.05, 0.19, WHITE) end
  elseif o.kind == "friend" then
    part(0.27, 0.3, 0.1, 0.12, WHITE); part(0.63, 0.3, 0.1, 0.12, WHITE)
    part(0.3, 0.5, 0.4, 0.05, 0xFF8AB0)
  else
    part(0.24, 0.28, 0.16, 0.16, WHITE); part(0.6, 0.28, 0.16, 0.16, WHITE)
    part(0.32, 0.34, 0.07, 0.1, DARK); part(0.62, 0.34, 0.07, 0.1, DARK)
    part(0.35, 0.53, 0.3, 0.06, 0xFF6B6B)
  end
  if o.kind == "helmet" and o.hp > 1 then part(-0.06, -0.14, 1.12, 0.26, 0xD8DEEA, 6); part(-0.02, -0.1, 1.04, 0.06, WHITE); part(-0.1, 0.08, 1.2, 0.06, 0x8A94A8) end
  if o.kind == "friend" and w > 24 then art("heart", floor(x - w * 0.5) - 6, floor(top) - 6, 1, 0xFF6B8B) end
end
local function view()
  cv:rect(0, HEAD, VW, VH, 0x142448)                         -- dusk, hills, masts, and a field that comes towards you
  box(0, HEAD + VH * 0.09, VW, VH * 0.12, 0x233A66)
  for i = 0, 2 do local x = VW * (0.16 + i * 0.33); box(x, HEAD + VH * 0.03, 2, VH * 0.18, 0x5A6A8C); box(x - 5, HEAD + VH * 0.06, 12, 2, 0x5A6A8C) end
  for i = 0, 4 do local a = 0.2 + 0.8 * (i / 5) ^ 1.4; box(0, HEAD + VH * a, VW, VH * (1 - a) + 1, mix(0x1E4A34, 0x3F8A4E, 25 * i)) end
  for i = 1, 9 do
    local x, y, w = place(i)
    local o = holes[i]
    box(x - w * 0.82, y - w * 0.27, w * 1.64, w * 0.5, 0x6B4A2C, w * 0.25)      -- a ring of earth, and the hole in it
    box(x - w * 0.68, y - w * 0.21, w * 1.36, w * 0.36, 0x0C0A0C, w * 0.18)
    if i == at and (not TOUCH or millis() - last < 3000) then
      cv:rect(max(0, floor(x - w * 0.9)), floor(y - w * 0.32), floor(w * 1.8), min(floor(w * 0.6), H - floor(y - w * 0.32)), GOLD, false, max(1, floor(w * 0.25)))
    end
    if o then draw_node(o, x, y, w) end
  end
  if hammer then                                             -- comes down on the node
    local x, y, w = place(hammer.i)
    local k = hammer.t > 0.12 and 0.35 or 0
    local top = y - w * (0.95 + k)
    cv:line(floor(near(x + w * 0.1, 0, VW - 1)), floor(top), floor(near(x + w * 1.05, 0, VW - 1)), floor(min(H - 2, top + w * 0.65)), 0xB07A42, max(3, floor(w * 0.13)))
    box(x - w * 0.5, top - w * 0.26, w * 0.85, w * 0.5, 0x7A2E28, 4)
    box(x - w * 0.5, top - w * 0.26, w * 0.75, w * 0.42, 0xD8574A, 4)
    box(x - w * 0.44, top - w * 0.22, w * 0.62, w * 0.08, 0xFFB0A4)
    if hammer.got and hammer.t < 0.16 then for i = 0, 3 do box(x + (i - 1.5) * w * 0.5, top - w * (i % 2 == 0 and 0.1 or 0.45), 4, 4, GOLD) end end
  end
  box(4, HEAD + 4, full * 7 + 8, 18, DARK, 3)                -- signal bars
  for i = 1, full do local h = 3 + i * 9 // full; box(8 + (i - 1) * 7, HEAD + 19 - h, 5, h, i <= signal and (signal < 3 and RED or GREEN) or 0x2A3444) end
  local t = hits .. "/" .. GOALS[G.level]
  local w = ui.text_w(t, 16)
  box(VW - w - 14, HEAD + 3, w + 10, ui.text_h(16) + 1, DARK, 4)
  cv:text(VW - w - 9, HEAD + 3, t, GOLD, 16)
  over_view()
end
function G.draw()
  if HEAD + VH < H then cv:rect(0, HEAD + VH, W, H - HEAD - VH, PANEL); para("Smack the blue, orange and gold ones. The green ones are friends.", 10, HEAD + VH + 8, W - 20, 14, GREY) end
  view()
end
function G.title() return "Smack a Node: " .. level_name() end

-- PLAYING
local function lose() finish("No signal", "You smacked " .. hits .. " of " .. GOALS[G.level] .. " nodes.") end
local function slip(text)                                    -- a bar gone
  signal, lost, streak = signal - 1, lost + 1, 0
  flash()
  note(text)
  if signal < 1 then last_chance("No signal left", function() signal, holes = full, {} end, lose) end
end
local function smack(i)
  if cool > 0 then return end
  local now = millis()
  at, last, cool = i, now, my_rank() >= WIDE and 0.12 or 0.2
  local o = holes[i]
  hammer = { i = i, t = 0.2 }
  if not o or o.dead or o.up < 0.25 then return end          -- hitting an empty hole costs only time
  hammer.got = true
  if o.kind == "friend" then o.dead, o.t = true, 0.35; sound("oops"); slip("That was a friend!"); return end
  o.hp = o.hp - 1
  if o.hp > 0 then o.flash, o.t = true, o.t + 0.5; sound("clang"); return end
  o.dead, o.t = true, 0.3
  hits, S.hits, streak = hits + 1, S.hits + 1, streak + 1
  S.row = max(S.row, streak)
  if o.kind == "gold" then
    S.golds = S.golds + 1
    if signal < full then signal = signal + 1; note("Signal up!") end
    sound("gold")
  else
    if o.kind == "helmet" then S.helmets = S.helmets + 1 end
    sound("smack")
  end
  if hits >= GOALS[G.level] then
    if lost == 0 then S.perfect = 1 end
    finish("Net under control!", hits .. " nodes in " .. clock(G.secs) .. ", " .. lost .. (lost == 1 and " bar" or " bars") .. " lost.", G.secs, max(1, (lost == 0 and 3 or lost < 3 and 2 or 1) - (G.helped and 1 or 0)))
  end
end
local function pop()
  local free, up = {}, 0
  for i = 1, 9 do if holes[i] then up = up + 1 else free[#free + 1] = i end end
  if up > (G.level > 2 and 3 or 2) - (TOUCH and 0 or 1) then return end
  local r, kind = rnd(100), "node"
  if r <= 8 then kind = "gold" elseif r <= 20 + 2 * G.level then kind = "friend" elseif r <= 26 + 9 * G.level and G.level > 1 then kind = "helmet" end
  local stay = STAY[G.level] * (TOUCH and 1 or 2) * (1 - 0.2 * hits / GOALS[G.level]) * (kind == "gold" and 0.75 or kind == "helmet" and 1.35 or 1)
  holes[free[rnd(#free)]] = { kind = kind, up = 0, t = stay, hp = kind == "helmet" and 2 or 1 }
  sound("pop")
end
local function update(dt)
  local p = page
  cool = max(0, cool - dt)
  if hammer then hammer.t = hammer.t - dt; if hammer.t <= 0 then hammer = nil end end
  wait = wait - dt
  if wait <= 0 then wait = GAP[G.level] * (TOUCH and 1 or 1.3) * (0.7 + rnd(60) / 100); pop() end
  for i = 1, 9 do
    local o = holes[i]
    if o then
      o.flash = nil
      o.t = o.t - dt
      if o.t > 0 then if not o.dead then o.up = min(1, o.up + dt * 6) end
      else
        o.up = o.up - dt * 5
        if o.up <= 0 then
          holes[i] = nil
          if not o.dead and o.kind ~= "friend" and o.kind ~= "gold" then sound("away"); slip("One got away"); if page ~= p then return end end
        end
      end
    end
  end
end
local function move(dx, dy) return function()
  if not calm(110) then return end
  local x, y = (at - 1) % 3, (at - 1) // 3
  at, last = near(y + dy, 0, 2) * 3 + near(x + dx, 0, 2) + 1, millis()
end end
G.use = function()
  if signal >= full then toast("Your signal is full") elseif use_help() then signal = full; sound("gold"); note("Signal boosted!") end
end
G.pause = function() return { "Use a boost (" .. S.help .. ")", function() G.use(); play() end } end
G.tick = frame(update, view)
G.keys = { left = move(-1, 0), right = move(1, 0), up = move(0, -1), down = move(0, 1), ok = function() smack(at) end }
G.typed = function(k)
  k = k:lower()
  if PAD[k] then smack(PAD[k]) elseif k == " " then smack(at) elseif k == "p" then G.use() end
end
G.tap = function(x, y)
  local best, far
  for i = 1, 9 do
    local a, b, w = place(i)
    local d = (x - a) ^ 2 + (y - b + w * 0.45) ^ 2
    if not far or d < far then best, far = i, d end
  end
  if y < HEAD + VH then smack(best) end
end
end
game()

return app
