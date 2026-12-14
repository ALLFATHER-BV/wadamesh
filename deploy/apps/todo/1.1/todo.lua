-- ToDo+: A simple customizable To Do manager.
-- Contributor: Hernán Moraga-Müller (www.ecosol.ca/meshcore)
-- Version: 1.1, December 13th, 2026
-- CHANGE LOG:
-- 1.1:
--   * Moved storage from wada.store to wada.fs, file "todo.dat"
--     (the 255-byte store line limit no longer applies; the fs file
--     has no such per-line cap).
--   * Budget raised: PAYLOAD_MAX = 1024 bytes, reserve = 69 bytes,
--     so the usable budget is 955 bytes for all tasks and groups.
--   * Group names can be 5 char max.
--   * Added backup file "todo.dat.bak": on exit, the current todo.dat
--     is copied to todo.dat.bak before the new todo.dat is written;
--     on load, if todo.dat is missing or unreadable, the app recovers
--     from todo.dat.bak.
-- 1.0:
--   * Stores Tasks entries within the 175 bytes budget in todo.sav.
--   * Budget readout for free space; lower limit 69 bytes.

local ui, sys, fs = wada.ui, wada.sys, wada.fs
local C = ui.colors
local C_WARN = C.warn or C.accent   -- yellow if available, else accent

local app = {}
local cv
local W, H
local has_pkbd = false
local KEY_DIAG = false

-- ---------------------------------------------------------------- state
local categories = {}
local todos      = {}
local next_id    = 1
local filter     = "All"
local mode       = "list"
local edit_ctx   = nil
local confirm_ctx= nil

local selected_task_id = nil
local selected_cat     = nil

local group_scroll = 0
local task_scroll  = 0
local drag_col = nil
local drag_start_y = 0
local drag_last_y  = 0

local TOP = 4
local HEADER_H = 22
local LEFT_W = 0
local ROW_H = 26
local GAP = 4
local BOTTOM_H = 44
local LIST_TOP = 0
local LIST_BOTTOM = 0
local VISIBLE_ROWS = 0
local SCROLL_W = 12
local SCROLL_PAD = 2

local CH_W_LEFT_NAME  = 7
local CH_W_LEFT_COUNT = 7
local CH_W_RIGHT      = 7
local LEFT_MIN = 70
local LEFT_MAX = 180

-- Shared right margin for right-aligned decorations (group counters and
-- per-task group tags), so both columns share the same visual gutter.
local TEXT_PAD = 6

local EDIT_BOX_X, EDIT_BOX_Y, EDIT_BOX_W, EDIT_BOX_H = 8, 30, 0, 36
local EDIT_FONT = 14
local EDIT_CHAR_W = 8

local KEY_W, KEY_H = 0, 0
local keys = {}

local edit_visible_start
local edit_hit_caret
local snapshot_or_recompute
local clear_snapshot
local pin_visible_list
local bottom_metrics
local draw_bottom_bar
local confirm_metrics
local open_edit
local commit_edit
local cancel_edit
local clear_done
local delete_selected_task
local delete_selected_cat
local handle_edit_key
local bottom_hit
local left_hit
local right_hit
local scrollbar_hit
local scroll_page
local selected_task
local do_action
local draw
local draw_edit

-- ---------------------------------------------------------------- storage
-- Single-file, versioned, compact payload stored with wada.fs in "todo.dat".
-- Backup file "todo.dat.bak" holds a copy of the previous todo.dat (the last
-- known-good file) so a missing or corrupt todo.dat can be recovered.
--
-- Wire format:
--
--   <VER><HEADER>|<RECORDS>
--
--   VER     : 1 byte.
--             0x02 = current format (5-byte group labels).
--             0x01 / 0x03 = legacy (3-byte group labels, read-only).
--             Missing/unknown with a comma header = pre-versioned layout.
--   HEADER  : category labels, each exactly LABEL_W bytes, ended by "|".
--             LABEL_W is determined by VER (5 current, 3 legacy).
--             (Legacy comma-separated headers are still decoded.)
--   RECORDS : <state><groupID><text>, no separator between records.
--             state   : one of "=" (urgent pending), "*" (urgent done),
--                       "_" (pending), "\" (done)
--             groupID : "A".."Z", index into the header labels (1-based)
--             text    : any bytes except state markers, "," and "|"
--
-- save() enforces PAYLOAD_MAX (1024) bytes. It refuses to write anything
-- larger, keeping the previous todo.dat intact.
--
-- save() writes the new payload directly to "todo.dat". Only after a
-- successful commit is "todo.dat.bak" refreshed with the *previous* good
-- bytes. The new state therefore never lives only in ".bak": it is either
-- in "todo.dat" (success) or was rolled back in memory (failure).
--
-- load() automatically recovers from "todo.dat.bak" when "todo.dat" is
-- missing, empty, oversized, undecodable, or (for the historical bug
-- where the newer payload was left in ".bak") when ".bak" clearly holds
-- more content than "todo.dat".

local DATA_FILE    = "todo.dat"
local BAK_FILE     = "todo.dat.bak"
local LEGACY_FILE  = "todo.sav"    -- v1.0 filename; read-only fallback

local PAYLOAD_KEY  = nil          -- unused in 1.1; kept for reference only
local PAYLOAD_VER_LEGACY = 0x01
local PAYLOAD_VER        = 0x02   -- current: 5-byte group labels
local PAYLOAD_MAX  = 1024
local PAYLOAD_FLOOR = 69
local PAYLOAD_LIMIT = PAYLOAD_MAX - PAYLOAD_FLOOR   -- 955

local LABEL_W_CURRENT = 5
local LABEL_W_LEGACY  = 3

-- Default groups for a fresh install (and for undecodable data).
local DEFAULT_CATEGORIES = { "Work", "Home", "Hobby", "Buy" }

-- Set on load when an unversioned, comma-less file was detected. The next
-- explicit save rewrites it in the current format.
local legacy_unversioned = false

-- One-shot diagnostic: report the first write failure so we can tell a
-- size rejection from a storage-layer failure.
local write_fail_diag_done = false

local S_UP = "="
local S_UD = "*"
local S_P  = "_"
local S_D  = "\\"
local STATE_SET = { [61]=true, [42]=true, [95]=true, [92]=true }

local function state_char(urgent, done)
  if urgent then return done and S_UD or S_UP end
  return done and S_D or S_P
end

local function state_decode(b)
  return (b == 61 or b == 42), (b == 42 or b == 92)
end

local function clean_text(s)
  return (tostring(s or ""):gsub("[%z\1-\31,|=*_\\]", " "))
end

local function clean_label(s)
  local v = tostring(s or ""):gsub("[%z\1-\31,|=*_\\]", " ")
  v = v:sub(1, LABEL_W_CURRENT)
  while #v < LABEL_W_CURRENT do v = v .. " " end
  return v
end

local function group_index(name)
  for i, c in ipairs(categories) do
    if c == name then return i end
  end
  return 1
end

local function index_to_letter(i)
  if i < 1 then i = 1 end
  if i > 26 then i = 26 end
  return string.char(64 + i)
end

local function encode_payload()
  local labels = {}
  for _, c in ipairs(categories) do labels[#labels + 1] = clean_label(c) end
  local header = table.concat(labels) .. "|"
  local parts = {}
  for _, t in ipairs(todos) do
    local gi = group_index(t.cat or "")
    parts[#parts + 1] = state_char(t.urgent, t.done) ..
                        index_to_letter(gi) ..
                        clean_text(t.text)
  end
  return string.char(PAYLOAD_VER) .. header .. table.concat(parts)
end

-- Legacy v1.0 sometimes prepended the literal token "list " (the old app's
-- own header marker) to the category header. Strip it before parsing so it
-- is not mistaken for a label.
local function strip_legacy_prefix(header)
  local h = header:match("^%s*[Ll][Ii][Ss][Tt]%s+(.*)$")
  if h then return h end
  return header
end

-- Parse the header bytes into a list of labels at a given width.
local function split_labels(header, w)
  local out = {}
  local j = 1
  while j + w - 1 <= #header do
    local label = header:sub(j, j + w - 1):gsub("%s+$", "")
    if label ~= "" then out[#out + 1] = label end
    j = j + w
  end
  return out
end

-- Walk the records once, returning the highest group index referenced and
-- the number of records.
local function scan_records(s, i)
  local n = #s
  local max_gid, count = 0, 0
  while i <= n do
    local b = s:byte(i)
    if not STATE_SET[b] then
      repeat i = i + 1 until i > n or STATE_SET[s:byte(i)]
    else
      local gid = 1
      if i + 1 <= n then
        local gl = s:byte(i + 1)
        if gl and gl >= 65 and gl <= 90 then gid = gl - 64 end
      end
      if gid > max_gid then max_gid = gid end
      count = count + 1
      i = i + 2
      while i <= n do
        local nb = s:byte(i)
        if STATE_SET[nb] then break end
        i = i + 1
      end
    end
  end
  return max_gid, count
end

-- Ensure the category list has at least `n` entries, synthesizing stable
-- placeholders so no group letter is lost.
local function ensure_cats_up_to(cats, n)
  local used = {}
  for _, c in ipairs(cats) do used[c] = true end
  local k = #cats
  while k < n do
    k = k + 1
    local base = "Grp" .. string.char(64 + k)
    local name, t = base, 1
    while used[name] do
      t = t + 1
      name = base .. t
    end
    used[name] = true
    cats[k] = name
  end
  return cats
end

local function decode_payload(s)
  local cats, tasks = {}, {}
  if type(s) ~= "string" or #s == 0 then return cats, tasks end

  s = s:gsub("[\230\231\232\233]", function(c)
    local b = c:byte()
    if b == 230 then return "=" end
    if b == 231 then return "*" end
    if b == 232 then return "_" end
    if b == 233 then return "\\" end
    return c
  end)

  local i = 1
  local vb = s:byte(1)
  local label_w = nil
  if vb == PAYLOAD_VER then
    label_w = LABEL_W_CURRENT
    i = 2
  elseif vb == PAYLOAD_VER_LEGACY or vb == 0x03 then
    label_w = nil
    i = 2
  end

  local bar = s:find("|", i, true)
  if not bar then return cats, tasks end
  local header = s:sub(i, bar - 1)

  if header:find(",", 1, true) then
    for piece in (header .. ","):gmatch("(.-),") do
      if piece ~= "" then cats[#cats + 1] = piece end
    end
  elseif label_w == nil then
    -- Ambiguous version byte (0x01/0x03) or none: v1.0 layout.
    -- Strip the legacy "list " marker, then parse as 3-byte labels.
    local h3 = strip_legacy_prefix(header)
    cats = split_labels(h3, LABEL_W_LEGACY)

    -- v1.0 could reference group letters whose labels were empty (and thus
    -- dropped by split_labels). Extend the list so every referenced group
    -- index still has a slot instead of collapsing into group 1.
    local max_gid = scan_records(s, bar + 1)
    if max_gid > #cats then
      ensure_cats_up_to(cats, max_gid)
    end
  else
    cats = split_labels(header, label_w)
  end

  i = bar + 1
  local n = #s
  while i <= n do
    local b = s:byte(i)
    if not STATE_SET[b] then
      repeat i = i + 1 until i > n or STATE_SET[s:byte(i)]
    else
      local gid = 1
      if i + 1 <= n then
        local gl = s:byte(i + 1)
        if gl and gl >= 65 and gl <= 90 then gid = gl - 64 end
      end
      i = i + 2
      local start = i
      while i <= n do
        local nb = s:byte(i)
        if STATE_SET[nb] then break end
        i = i + 1
      end
      local txt = s:sub(start, i - 1)
      local urgent, done = state_decode(b)
      local cat = cats[gid] or cats[1] or "Gen"
      tasks[#tasks + 1] = {
        id = #tasks + 1,
        cat = cat,
        done = done,
        urgent = urgent,
        text = txt,
      }
    end
  end
  return cats, tasks
end

-- Persist the current state.
--
--   1. Commit the new payload directly to todo.dat.
--   2. On success, refresh todo.dat.bak with the *previous* good bytes so
--      it is always a valid recovery point.
--   3. On failure, todo.dat is either the previous good state or partial;
--      load() recovers it from todo.dat.bak on the next start. Callers
--      must roll back their in-memory mutation when this returns false.
local function save(opts)
  opts = opts or {}
  local payload = encode_payload()
  if #payload > PAYLOAD_MAX then
    if not opts.quiet then
      sys.toast("Too large to save (" .. #payload .. "B)", 2000)
    end
    return false
  end

  local function attempt()
    local prev = fs.read(DATA_FILE, 0, PAYLOAD_MAX + 1)
    if not fs.write(DATA_FILE, payload) then return false, "commit" end
    if prev and prev ~= "" then
      pcall(function() fs.write(BAK_FILE, prev) end)
    end
    return true
  end

  local ok, why = attempt()
  if not ok then
    if sys.sleep then pcall(sys.sleep, 30) end
    ok, why = attempt()
  end

  if not ok then
    if not opts.quiet then
      if not write_fail_diag_done then
        write_fail_diag_done = true
        sys.toast("Write failed at " .. tostring(why) .. " (" .. #payload .. "B)", 4000)
      else
        sys.toast("Write failed (" .. #payload .. "B)", 2000)
      end
    end
    return false
  end

  legacy_unversioned = false
  return true
end

local function ensure_general()
  if #categories == 0 then categories[1] = DEFAULT_CATEGORIES[1] end
end

local function install_defaults()
  categories = {}
  for i, c in ipairs(DEFAULT_CATEGORIES) do categories[i] = c end
  todos = {}
  next_id = 1
end

-- Automatic recovery from todo.dat.bak. No user action required.
local function load()
  local raw = fs.read(DATA_FILE, 0, PAYLOAD_MAX + 1)

  local need_recovery = (raw == nil or raw == "")
  if not need_recovery and #raw > PAYLOAD_MAX then
    need_recovery = true
  end
  if not need_recovery then
    local c1, t1 = decode_payload(raw)
    if #c1 == 0 and #t1 == 0 and not raw:find(",", 1, true) then
      need_recovery = true
    else
      -- Recover when .bak demonstrably holds the newer state (the historical
      -- case where a failed commit left the new payload in .bak).
      local bak = fs.read(BAK_FILE, 0, PAYLOAD_MAX + 1)
      if bak and bak ~= "" and #bak <= PAYLOAD_MAX then
        local c2, t2 = decode_payload(bak)
        if (#c2 > 0 or #t2 > 0) and (#c2 > #c1 or #t2 > #t1) then
          need_recovery = true
        end
      end
    end
  end

  if need_recovery then
    local bak = fs.read(BAK_FILE, 0, PAYLOAD_MAX + 1)
    if bak and bak ~= "" and #bak <= PAYLOAD_MAX then
      sys.toast("Recovered from backup", 2000)
      raw = bak
    end
  end

  if raw == nil or raw == "" then
    local legacy = fs.read(LEGACY_FILE, 0, PAYLOAD_MAX + 1)
    if legacy and legacy ~= "" then
      sys.toast("Recovered from todo.sav", 2000)
      raw = legacy
    end
  end
  if raw == nil or raw == "" then
    install_defaults()
    save()
    return
  end
  if #raw > PAYLOAD_MAX then
    sys.toast("Data file too large; not loading", 2500)
    install_defaults()
    return
  end

  local vb = raw:byte(1)
  legacy_unversioned = (vb ~= PAYLOAD_VER and vb ~= PAYLOAD_VER_LEGACY
                        and vb ~= 0x03 and not raw:find(",", 1, true))
  if legacy_unversioned then
    sys.toast("Legacy file detected — Save to upgrade", 2000)
  end

  local cats, tasks = decode_payload(raw)
  if #cats == 0 then
    cats = {}
    for i, c in ipairs(DEFAULT_CATEGORIES) do cats[i] = c end
  end
  categories = cats
  todos = tasks
  ensure_general()

  for i, t in ipairs(todos) do t.id = i end
  next_id = #todos + 1

  local fb = categories[1]
  for _, t in ipairs(todos) do
    local ok = false
    for _, c in ipairs(categories) do if t.cat == c then ok = true; break end end
    if not ok then t.cat = fb end
  end

  if filter ~= "All" then
    local ok = false
    for _, c in ipairs(categories) do if c == filter then ok = true; break end end
    if not ok then filter = "All" end
  end
end

-- ---------------------------------------------------------------- helpers
local function toast(m) sys.toast(m, 1400) end

-- Measure the rendered width of a string at a given font size, falling back
-- to a per-character estimate when the UI does not expose a text-width API.
local function text_px(s, font, fallback_char_w)
  local ok, fn = pcall(function() return wada.ui.text_w or wada.ui.text_width end)
  if ok and type(fn) == "function" then
    local w_ok, w = pcall(fn, s, font)
    if w_ok and type(w) == "number" then return w end
  end
  return #s * (fallback_char_w or CH_W_RIGHT)
end

local function sort_tasks(list)
  table.sort(list, function(a, b)
    if a.urgent ~= b.urgent then return a.urgent end
    local la, lb = (a.text or ""):lower(), (b.text or ""):lower()
    if la ~= lb then return la < lb end
    return (a.id or 0) < (b.id or 0)
  end)
  return list
end

local function visible_todos()
  local out = {}
  for _, t in ipairs(todos) do
    if filter == "All" or t.cat == filter then out[#out + 1] = t end
  end
  return sort_tasks(out)
end

local function in_box(x, y, bx, by, bw, bh)
  return x and y and x >= bx and x < bx + bw and y >= by and y < by + bh
end

local function pending_count()
  local n = 0
  for _, t in ipairs(todos) do
    if not t.done and (filter == "All" or t.cat == filter) then n = n + 1 end
  end
  return n
end

local function tasks_in_cat(name)
  local n = 0
  for _, t in ipairs(todos) do if t.cat == name then n = n + 1 end end
  return n
end

local function group_names()
  local names = { "All" }
  for _, c in ipairs(categories) do names[#names + 1] = c end
  return names
end

local function compute_left_width()
  local widest = 0
  local names = group_names()
  for _, name in ipairs(names) do
    local cnt = "(" ..
      (name == "All" and #todos or tasks_in_cat(name)) .. ")"
    local name_px  = text_px(name, 13, CH_W_LEFT_NAME)
    local count_px = text_px(cnt, 11, CH_W_LEFT_COUNT)
    local need = name_px + TEXT_PAD + count_px + TEXT_PAD
    if need > widest then widest = need end
  end
  local total = widest + 16 + SCROLL_W + SCROLL_PAD
  if total < LEFT_MIN then total = LEFT_MIN end
  if total > LEFT_MAX then total = LEFT_MAX end
  local cap = math.floor(W * 0.45)
  if total > cap then total = cap end
  return total
end

local function recalc_layout()
  LIST_TOP = TOP + HEADER_H + 4
  LIST_BOTTOM = H - BOTTOM_H - 4
  VISIBLE_ROWS = math.max(1,
    math.floor((LIST_BOTTOM - (LIST_TOP + 2) + 1) / ROW_H))
  if VISIBLE_ROWS < 5 then
    VISIBLE_ROWS = math.min(5,
      math.max(1, math.floor((LIST_BOTTOM - (LIST_TOP + 2) + 1) / ROW_H)))
  end
  LEFT_W = compute_left_width()
end

local function clamp_scroll(offset, total, visible)
  local maxoff = math.max(0, total - visible)
  if offset > maxoff then offset = maxoff end
  if offset < 0 then offset = 0 end
  return offset
end

local function reclamp_scrolls()
  group_scroll = clamp_scroll(group_scroll, #group_names(), VISIBLE_ROWS)
  task_scroll  = clamp_scroll(task_scroll,  #visible_todos(), VISIBLE_ROWS)
end

local KEYCHARS = {
  "Q","W","E","R","T","Y","U","I","O","P",
  "A","S","D","F","G","H","J","K","L",";",
  "Z","X","C","V","B","N","M",",",".","/",
  "1","2","3","4","5","6","7","8","9","0",
  "-","_","(",")"," ","'","\"","+","&","!",
}

local function layout_keys()
  keys = {}
  if has_pkbd then return end
  local cols, pad = 10, 4
  KEY_W = math.floor((W - pad * (cols + 1)) / cols)
  KEY_H = 26
  local x0, y0 = pad, H - BOTTOM_H - (6 * (KEY_H + pad)) - 8
  for i, ch in ipairs(KEYCHARS) do
    local r = math.floor((i - 1) / cols)
    local c = (i - 1) % cols
    keys[i] = { ch = ch, x = x0 + c * (KEY_W + pad),
                y = y0 + r * (KEY_H + pad), w = KEY_W, h = KEY_H }
  end
end

local function draw_header()
  local y = TOP
  cv:rect(4, y, W - 8, HEADER_H, C.panel, true, 4)

  local n = pending_count()
  local msg = "To Do " .. filter .. ": " .. n ..
              " task" .. (n == 1 and "" or "s")
  cv:text(12, y + 4, msg, C.text, 14)

  local used = #encode_payload()
  local budget = PAYLOAD_MAX - used
  if budget - PAYLOAD_FLOOR < 0 then budget = PAYLOAD_FLOOR end
  local free = budget - PAYLOAD_FLOOR
  local right = "Budget: " .. free .. " bytes"
  local rx = W - 12 - #right * 7
  local color
  if free <= 50 then color = C.bad
  elseif free <= 100 then color = C_WARN
  else color = C.sub end
  cv:text(rx, y + 5, right, color, 12)
end

local function draw_scrollbar(x, y, h, total, visible, offset)
  if total <= visible or total == 0 then return end
  cv:rect(x, y, SCROLL_W, h, C.panel, true, 3)
  local thumb_h = math.max(10, math.floor(h * visible / total))
  local maxoff  = total - visible
  local ratio   = maxoff > 0 and (offset / maxoff) or 0
  local thumb_y = y + math.floor((h - thumb_h) * ratio)
  cv:rect(x + 1, thumb_y, SCROLL_W - 2, thumb_h, C.accent, true, 3)
end

local function draw_left_column()
  local col_x = 4
  local col_w = LEFT_W
  local content_w = col_w - SCROLL_W - SCROLL_PAD
  cv:rect(col_x, LIST_TOP, col_w, LIST_BOTTOM - LIST_TOP, C.bg, true, 4)

  local names = group_names()
  group_scroll = clamp_scroll(group_scroll, #names, VISIBLE_ROWS)

  local y = LIST_TOP + 2
  local first = group_scroll + 1
  local last  = math.min(#names, group_scroll + VISIBLE_ROWS)
  for i = first, last do
    local name = names[i]
    local is_filter = (name == filter)
    local is_sel    = (name ~= "All" and name == selected_cat)
    local bg
    if is_sel then bg = C.good
    elseif is_filter then bg = C.accent
    else bg = C.panel end
    cv:rect(col_x + 2, y, content_w - 2, ROW_H - 2, bg, true, 4)
    cv:text(col_x + 8, y + 5, name, (is_filter or is_sel) and C.bg or C.text, 13)
    local cnt = "(" ..
      (name == "All" and #todos or tasks_in_cat(name)) .. ")"
    local cw = text_px(cnt, 11, CH_W_LEFT_COUNT)
    cv:text(col_x + content_w - cw - TEXT_PAD, y + 6, cnt,
            (is_filter or is_sel) and C.bg or C.sub, 11)
    y = y + ROW_H
  end

  draw_scrollbar(col_x + col_w - SCROLL_W - 1, LIST_TOP + 2,
                 LIST_BOTTOM - LIST_TOP - 4, #names, VISIBLE_ROWS, group_scroll)
end

local function draw_right_column()
  local rx = 4 + LEFT_W + GAP
  local rw = W - rx - 4
  local content_w = rw - SCROLL_W - SCROLL_PAD
  cv:rect(rx, LIST_TOP, rw, LIST_BOTTOM - LIST_TOP, C.bg, true, 4)

  local items = snapshot_or_recompute()
  task_scroll = clamp_scroll(task_scroll, #items, VISIBLE_ROWS)

  if #items == 0 then
    cv:text(rx + 8, LIST_TOP + 6, "(no tasks)", C.sub, 12)
    clear_snapshot()
    return
  end

  local lead_px = 22
  local tag_allow_px = 0
  if filter == "All" then tag_allow_px = 70 end
  local text_px_avail = content_w - lead_px - tag_allow_px - 10
  local max_chars = math.max(4, math.floor(text_px_avail / CH_W_RIGHT))

  local y = LIST_TOP + 2
  local first = task_scroll + 1
  local last  = math.min(#items, task_scroll + VISIBLE_ROWS)
  for i = first, last do
    local t = items[i]
    local selected = (selected_task_id == t.id)
    cv:rect(rx + 2, y, content_w - 2, ROW_H - 2,
            selected and C.accent or C.panel, true, 4)
    local x = rx + 8
    if t.urgent then
      cv:text(x, y + 4, "!", C.bad, 16); x = x + 10
    end
    if t.done then
      cv:text(x, y + 5, "x", C.good, 14); x = x + 12
    else
      cv:text(x, y + 5, "o", selected and C.bg or C.sub, 14); x = x + 12
    end
    local label = t.text
    if #label > max_chars then label = label:sub(1, max_chars - 1) .. "…" end
    cv:text(x, y + 5, label,
            selected and C.bg or (t.done and C.sub or C.text), 13)
    if filter == "All" and t.cat and t.cat ~= "" then
      local tag = "[" .. t.cat .. "]"
      local tw = text_px(tag, 11, CH_W_RIGHT)
      cv:text(rx + content_w - tw - TEXT_PAD, y + 6, tag,
              selected and C.bg or C.sub, 11)
    end
    y = y + ROW_H
  end

  draw_scrollbar(rx + rw - SCROLL_W - 1, LIST_TOP + 2,
                 LIST_BOTTOM - LIST_TOP - 4, #items, VISIBLE_ROWS, task_scroll)

  clear_snapshot()
end

function draw_edit()
  local title = (edit_ctx.kind == "rename") and "Rename group"
             or (edit_ctx.kind == "cat")    and "New group"
             or (edit_ctx.kind == "todo_rename") and "Edit task"
             or "New task"
  cv:text(8, 6, title, C.text, 16)

  EDIT_BOX_X, EDIT_BOX_Y = 8, 30
  EDIT_BOX_W, EDIT_BOX_H = W - 16, 36
  cv:rect(EDIT_BOX_X, EDIT_BOX_Y, EDIT_BOX_W, EDIT_BOX_H, C.panel, true, 5)

  local start = edit_visible_start()
  local caret = edit_ctx.caret or (#edit_ctx.text + 1)
  local visible = edit_ctx.text:sub(start)
  cv:text(EDIT_BOX_X + 8, EDIT_BOX_Y + 9, visible, C.text, EDIT_FONT)

  local vis_col = caret - start
  if vis_col >= 0 then
    local ux = EDIT_BOX_X + 8
    local uy = EDIT_BOX_Y + EDIT_BOX_H - 14
    local prefix = edit_ctx.text:sub(start, caret - 1)
    if #prefix > 0 then
      cv:text(ux, uy, prefix, C.bad, EDIT_FONT)
    end
  end

  if has_pkbd then
    local hint = (edit_ctx.kind == "cat" or edit_ctx.kind == "rename")
               and "Type (max " .. LABEL_W_CURRENT .. ") · Enter=OK · Esc=Back"
               or  "Type · Enter=OK · Esc=Back · Backspace=Del · Tap to move caret"
    cv:text(8, EDIT_BOX_Y + EDIT_BOX_H + 12, hint, C.text, 12)
    return
  end

  for _, k in ipairs(keys) do
    cv:rect(k.x, k.y, k.w, k.h, C.panel, true, 4)
    cv:text(k.x + 6, k.y + 6, k.ch, C.text, 13)
  end
  local cy2 = H - BOTTOM_H + 6
  local bw = math.floor((W - 16) / 3)
  local cmds = { "Space", "Back", "OK" }
  for i, txt in ipairs(cmds) do
    local x = 4 + (i - 1) * (bw + 4)
    cv:rect(x, cy2, bw, 32, i == 3 and C.good or C.accent, true, 5)
    cv:text(x + 8, cy2 + 9, txt, C.bg, 12)
  end
end

local function draw_confirm()
  cv:fill(C.bg)
  draw_header(); draw_left_column(); draw_right_column(); draw_bottom_bar()

  local cw, ch, cx, cyy, bw, by = confirm_metrics()
  cv:rect(cx, cyy, cw, ch, C.panel, true, 6)
  local msg = confirm_ctx.msg
  local lines, line = {}, ""
  for word in (msg .. " "):gmatch("(%S+)%s+") do
    if #line + #word + 1 > 34 then
      lines[#lines + 1] = line
      line = word
    else
      line = (#line == 0) and word or (line .. " " .. word)
    end
  end
  if #line > 0 then lines[#lines + 1] = line end
  local ty = cyy + 10
  for i = 1, math.min(3, #lines) do
    cv:text(cx + 10, ty + (i - 1) * 16, lines[i], C.text, 12)
  end
  cv:rect(cx + 4, by, bw, 30, C.bad, true, 5)
  cv:text(cx + 12, by + 8, "Delete", C.bg, 12)
  cv:rect(cx + 8 + bw, by, bw, 30, C.accent, true, 5)
  cv:text(cx + 8 + bw + 8, by + 8, "Cancel", C.bg, 12)
end

function draw()
  if mode == "confirm" then draw_confirm(); return end
  cv:fill(C.bg)
  if mode == "edit" then draw_edit(); return end
  draw_header(); draw_left_column(); draw_right_column(); draw_bottom_bar()
end

local function edit_set_caret(i)
  if i < 1 then i = 1 end
  if i > #edit_ctx.text + 1 then i = #edit_ctx.text + 1 end
  edit_ctx.caret = i
end

local function edit_insert(ch)
  local cap = math.huge
  if edit_ctx and edit_ctx.kind == "cat"    then cap = LABEL_W_CURRENT end
  if edit_ctx and edit_ctx.kind == "rename" then cap = LABEL_W_CURRENT end

  if #edit_ctx.text >= cap then
    if edit_ctx.kind == "cat" or edit_ctx.kind == "rename" then
      toast("Max " .. LABEL_W_CURRENT .. " chars")
    end
    return
  end

  local caret = edit_ctx.caret or (#edit_ctx.text + 1)
  local before = edit_ctx.text:sub(1, caret - 1)
  local after  = edit_ctx.text:sub(caret)
  edit_ctx.text = before .. ch .. after
  edit_ctx.caret = caret + 1
end

local function edit_backspace()
  local caret = edit_ctx.caret or (#edit_ctx.text + 1)
  if caret <= 1 then return end
  local before = edit_ctx.text:sub(1, caret - 2)
  local after  = edit_ctx.text:sub(caret)
  edit_ctx.text = before .. after
  edit_ctx.caret = caret - 1
end

local function edit_max_chars()
  return math.max(1, math.floor((EDIT_BOX_W - 24) / EDIT_CHAR_W))
end

function edit_visible_start()
  local maxc  = edit_max_chars()
  local caret = edit_ctx.caret or (#edit_ctx.text + 1)
  if caret > maxc then return caret - maxc + 1 end
  return 1
end

function edit_hit_caret(x)
  if edit_ctx and edit_ctx.text and edit_ctx.text ~= "" then
    local ok, fn = pcall(function() return wada.ui.text_w or wada.ui.text_width end)
    if ok and type(fn) == "function" then
      local prefix = edit_ctx.text
      local best, bestd = 1, math.huge
      for i = 1, #edit_ctx.text + 1 do
        local w_ok, w = pcall(fn, prefix:sub(1, i - 1), EDIT_FONT)
        if w_ok and type(w) == "number" then
          local d = math.abs((EDIT_BOX_X + 8 + w) - x)
          if d < bestd then best, bestd = i, d end
        end
      end
      edit_set_caret(best)
      return
    end
  end
  local start = edit_visible_start()
  local rel = x - (EDIT_BOX_X + 8)
  if rel < 0 then rel = 0 end
  local col = math.floor(rel / EDIT_CHAR_W + 0.5)
  edit_set_caret(start + col)
end

local PAD = 4
local CHAR = 7
local BTN_LABEL_PAD = 9
local BTN_TEXT_PAD  = 6

local BOTTOM_BUTTONS = {
  { label = "+Task",      action = "add"    },
  { label = "+Group",     action = "cats"   },
  { label = "Edit",       action = "edit"   },
  { label = "Urgent",     action = "urgent" },
  { label = "Clear Done", action = "clear"  },
  { label = "Del",        action = "del"    },
}

function bottom_metrics()
  local n = #BOTTOM_BUTTONS
  local xs, ws = {}, {}
  local total_w = 0
  for i, b in ipairs(BOTTOM_BUTTONS) do
    ws[i] = #b.label * CHAR + BTN_LABEL_PAD
    total_w = total_w + ws[i]
  end
  local avail = W - PAD * (n + 1)
  local extra = avail - total_w
  if extra > 0 then ws[n] = ws[n] + extra end
  local x = PAD
  for i = 1, n do
    xs[i] = x
    x = x + ws[i] + PAD
  end
  return n, xs, ws
end

function draw_bottom_bar()
  local y = H - BOTTOM_H + 6
  local n, xs, ws = bottom_metrics()
  for i, b in ipairs(BOTTOM_BUTTONS) do
    cv:rect(xs[i], y, ws[i], 32, C.accent, true, 5)
    cv:text(xs[i] + BTN_TEXT_PAD, y + 9, b.label, C.bg, 12)
  end
end

function confirm_metrics()
  local cw = math.min(W - 40, 280)
  local ch = 110
  local cx = math.floor((W - cw) / 2)
  local cyy = math.floor((H - ch) / 2)
  local bw = math.floor((cw - 12) / 2)
  local by = cyy + ch - 38
  return cw, ch, cx, cyy, bw, by
end

local visible_snapshot = nil

function pin_visible_list()
  visible_snapshot = visible_todos()
  return visible_snapshot
end

function snapshot_or_recompute()
  if visible_snapshot then return visible_snapshot end
  return visible_todos()
end

function clear_snapshot()
  visible_snapshot = nil
end

function open_edit(kind, initial, target)
  edit_ctx = { kind = kind, text = initial or "", target = target,
               caret = #(initial or "") + 1 }
  mode = "edit"; draw()
end

function commit_edit()
  local txt = edit_ctx.text:match("^%s*(.-)%s*$")
  if txt == "" then toast("Cannot be empty"); return end

  local function preview_len()
    if edit_ctx.kind == "todo" then
      local cat = (filter ~= "All") and filter or (categories[1] or DEFAULT_CATEGORIES[1])
      local tmp = { id = next_id, text = txt, cat = cat,
                    done = false, urgent = false }
      todos[#todos + 1] = tmp
      local n = #encode_payload()
      todos[#todos] = nil
      return n
    elseif edit_ctx.kind == "todo_rename" then
      local t
      for _, x in ipairs(todos) do
        if x.id == edit_ctx.target then t = x; break end
      end
      if not t then return #encode_payload() end
      local old = t.text
      t.text = txt
      local n = #encode_payload()
      t.text = old
      return n
    elseif edit_ctx.kind == "cat" then
      if #txt > LABEL_W_CURRENT then return nil end
      categories[#categories + 1] = txt
      local n = #encode_payload()
      categories[#categories] = nil
      return n
    elseif edit_ctx.kind == "rename" then
      if #txt > LABEL_W_CURRENT then return nil end
      local idx = edit_ctx.target
      local old = categories[idx]
      categories[idx] = txt
      local n = #encode_payload()
      categories[idx] = old
      return n
    end
    return #encode_payload()
  end

  if (edit_ctx.kind == "cat" or edit_ctx.kind == "rename")
     and #txt > LABEL_W_CURRENT then
    toast("Max " .. LABEL_W_CURRENT .. " chars"); return
  end

  local need = preview_len()
  if need == nil then toast("Max " .. LABEL_W_CURRENT .. " chars"); return end
  if need > PAYLOAD_LIMIT then
    toast("Budget exhausted")
    return
  end

  if edit_ctx.kind == "todo" then
    local cat = (filter ~= "All") and filter or (categories[1] or DEFAULT_CATEGORIES[1])
    local new_task = { id = next_id, text = txt, cat = cat,
                       done = false, urgent = false }
    todos[#todos + 1] = new_task
    local saved_id = next_id
    next_id = next_id + 1
    if not save() then
      if todos[#todos] == new_task then
        todos[#todos] = nil
      else
        for i = #todos, 1, -1 do
          if todos[i] == new_task then table.remove(todos, i); break end
        end
      end
      next_id = saved_id
      toast("Not saved; task not added")
      return
    end
    toast("Added")
  elseif edit_ctx.kind == "todo_rename" then
    local target, old_text
    for _, t in ipairs(todos) do
      if t.id == edit_ctx.target then
        target = t; old_text = t.text; t.text = txt; break
      end
    end
    if not save() then
      if target then target.text = old_text end
      toast("Not saved")
      return
    end
    toast("Updated")
  elseif edit_ctx.kind == "cat" then
    for _, c in ipairs(categories) do
      if c == txt then toast("Already exists"); return end
    end
    categories[#categories + 1] = txt
    if not save() then
      categories[#categories] = nil
      toast("Not saved")
      return
    end
  elseif edit_ctx.kind == "rename" then
    local idx = edit_ctx.target
    for j, c in ipairs(categories) do
      if j ~= idx and c == txt then toast("Already exists"); return end
    end
    local old_label = categories[idx]
    categories[idx] = txt
    for _, t in ipairs(todos) do if t.cat == old_label then t.cat = txt end end
    local old_filter, old_sel = filter, selected_cat
    if filter == old_label then filter = txt end
    if selected_cat == old_label then selected_cat = txt end
    if not save() then
      categories[idx] = old_label
      for _, t in ipairs(todos) do if t.cat == txt then t.cat = old_label end end
      filter, selected_cat = old_filter, old_sel
      toast("Not saved")
      return
    end
  end

  mode = "list"; edit_ctx = nil
  clear_snapshot()
  recalc_layout(); reclamp_scrolls(); draw()
end

function cancel_edit() mode = "list"; edit_ctx = nil; clear_snapshot(); draw() end

function clear_done()
  local old_todos = todos
  local old_sel = selected_task_id
  local kept = {}
  for _, t in ipairs(todos) do if not t.done then kept[#kept + 1] = t end end
  todos = kept
  if selected_task_id then
    local still = false
    for _, t in ipairs(todos) do
      if t.id == selected_task_id then still = true break end
    end
    if not still then selected_task_id = nil end
  end
  if not save() then
    todos = old_todos
    selected_task_id = old_sel
    toast("Not saved; nothing cleared")
    clear_snapshot(); reclamp_scrolls(); draw()
    return
  end
  toast("Cleared completed")
  clear_snapshot(); reclamp_scrolls(); draw()
end

function delete_selected_task()
  if not selected_task_id then return end
  local old_todos = todos
  local old_sel = selected_task_id
  local kept = {}
  for _, t in ipairs(todos) do
    if t.id ~= selected_task_id then kept[#kept + 1] = t end
  end
  todos = kept; selected_task_id = nil
  if not save() then
    todos = old_todos; selected_task_id = old_sel
    toast("Not saved; task not deleted")
    clear_snapshot(); reclamp_scrolls(); draw()
    return
  end
  toast("Task deleted")
  clear_snapshot(); reclamp_scrolls(); draw()
end

function delete_selected_cat()
  if not selected_cat then return end
  if #categories <= 1 then toast("Keep at least one"); return end
  local name = selected_cat
  local idx
  for i, c in ipairs(categories) do if c == name then idx = i break end end
  if not idx then selected_cat = nil; return end
  local old_categories = categories
  local old_todos = todos
  local old_filter = filter
  local old_sel = selected_cat

  table.remove(categories, idx)
  local fb = categories[1] or DEFAULT_CATEGORIES[1]
  for _, t in ipairs(todos) do if t.cat == name then t.cat = fb end end
  if filter == name then filter = "All" end
  selected_cat = nil

  if not save() then
    categories = old_categories; todos = old_todos
    filter = old_filter; selected_cat = old_sel
    toast("Not saved; group not removed")
    clear_snapshot(); recalc_layout(); reclamp_scrolls(); draw()
    return
  end
  toast("Removed " .. name)
  clear_snapshot(); recalc_layout(); reclamp_scrolls(); draw()
end

function handle_edit_key(k)
  if KEY_DIAG then
    local len = type(k) == "string" and #k or "?"
    sys.toast("key='" .. tostring(k) .. "' len=" .. tostring(len), 1500)
  end

  -- Numeric key codes (only when k is really a number)
  if type(k) == "number" then
    if k == 13 or k == 10 then commit_edit(); return end
    if k == 27 then cancel_edit(); return end
    if k == 8 or k == 127 then edit_backspace(); draw(); return end
    return
  end

  if type(k) == "string" then
    local lk = k:lower()

    -- Named / multi-byte control keys first
    if k == "\r" or k == "\n" or lk == "enter" or lk == "return" then
      commit_edit(); return
    end
    if k == "\27" or lk == "esc" or lk == "escape" then
      cancel_edit(); return
    end
    if k == "\8" or k == "\127" or lk == "backspace" or lk == "del" or lk == "delete" then
      edit_backspace(); draw(); return
    end
    if lk == "left"  or k == "\27[D" then edit_set_caret((edit_ctx.caret or 1) - 1); draw(); return end
    if lk == "right" or k == "\27[C" then edit_set_caret((edit_ctx.caret or 1) + 1); draw(); return end
    if lk == "home" then edit_set_caret(1); draw(); return end
    if lk == "end"  then edit_set_caret(#edit_ctx.text + 1); draw(); return end

    -- Single printable character: insert it
    if #k == 1 then
      local b = k:byte()
      if b and b >= 32 and b < 127 then edit_insert(k); draw() end
    end
  end
end

function bottom_hit(x, y)
  local by = H - BOTTOM_H + 6
  if y < by or y >= by + 32 then return nil end
  local n, xs, ws = bottom_metrics()
  for i, b in ipairs(BOTTOM_BUTTONS) do
    if x >= xs[i] and x < xs[i] + ws[i] then return b.action end
  end
  return nil
end

function left_hit(x, y)
  if x < 4 or x >= 4 + LEFT_W then return nil end
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return nil end
  local names = group_names()
  local vis_idx = math.floor((y - (LIST_TOP + 2)) / ROW_H) + 1
  if vis_idx < 1 or vis_idx > VISIBLE_ROWS then return nil end
  local idx = group_scroll + vis_idx
  if idx <= #names then return names[idx] end
  return nil
end

function right_hit(x, y)
  local rx = 4 + LEFT_W + GAP
  if x < rx or x >= W - 4 then return nil end
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return nil end
  local items = pin_visible_list()
  local vis_idx = math.floor((y - (LIST_TOP + 2)) / ROW_H) + 1
  if vis_idx < 1 or vis_idx > VISIBLE_ROWS then return nil end
  local idx = task_scroll + vis_idx
  return items[idx]
end

function scrollbar_hit(x, y)
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return nil end
  local function check(x0, total, offset, kind)
    if total <= VISIBLE_ROWS then return nil end
    if x < x0 or x >= x0 + SCROLL_W then return nil end
    local bar_y = LIST_TOP + 2
    local bar_h = LIST_BOTTOM - LIST_TOP - 4
    local thumb_h = math.max(10, math.floor(bar_h * VISIBLE_ROWS / total))
    local maxoff  = total - VISIBLE_ROWS
    local ratio   = maxoff > 0 and (offset / maxoff) or 0
    local thumb_y = bar_y + math.floor((bar_h - thumb_h) * ratio)
    if y >= thumb_y and y < thumb_y + thumb_h then return kind, "thumb", y end
    if y < thumb_y then return kind, "up", y end
    return kind, "down", y
  end
  local left_bar_x = 4 + LEFT_W - SCROLL_W - 1
  local k, page, py = check(left_bar_x, #group_names(), group_scroll, "group")
  if k then return k, page, py end
  local rx = 4 + LEFT_W + GAP
  local right_bar_x = rx + (W - rx - 4) - SCROLL_W - 1
  k, page, py = check(right_bar_x, #visible_todos(), task_scroll, "task")
  if k then return k, page, py end
  return nil
end

function scroll_page(kind, page)
  local step = math.max(1, VISIBLE_ROWS - 1)
  if kind == "group" then
    if page == "up" then group_scroll = group_scroll - step end
    if page == "down" then group_scroll = group_scroll + step end
    group_scroll = clamp_scroll(group_scroll, #group_names(), VISIBLE_ROWS)
  elseif kind == "task" then
    if page == "up" then task_scroll = task_scroll - step end
    if page == "down" then task_scroll = task_scroll + step end
    task_scroll = clamp_scroll(task_scroll, #visible_todos(), VISIBLE_ROWS)
  end
  clear_snapshot()
  draw()
end

function selected_task()
  if not selected_task_id then return nil end
  for _, t in ipairs(todos) do
    if t.id == selected_task_id then return t end
  end
  return nil
end

function do_action(action)
  if action == "add" then
    open_edit("todo", "")
  elseif action == "clear" then
    clear_done()
  elseif action == "cats" then
    open_edit("cat", "")
  elseif action == "edit" then
    if selected_cat then
      local idx
      for i, c in ipairs(categories) do if c == selected_cat then idx = i break end end
      if idx then open_edit("rename", selected_cat, idx); return end
    end
    local t = selected_task()
    if t then open_edit("todo_rename", t.text, t.id); return end
    toast("Select a group or a task first")
  elseif action == "del" then
    if selected_cat then
      local n = tasks_in_cat(selected_cat)
      if n > 0 then
        confirm_ctx = {
          kind = "cat", target = selected_cat,
          msg = "Delete group '" .. selected_cat .. "'? It has " .. n ..
                " task" .. (n == 1 and "" or "s") ..
                " that will move to the first remaining group.",
        }
        mode = "confirm"; draw()
      else
        delete_selected_cat()
      end
      return
    end
    if selected_task_id then delete_selected_task(); return end
    toast("Select a group or a task first")
  elseif action == "urgent" then
    local t = selected_task()
    if not t then toast("Select a task first"); return end
    t.urgent = not t.urgent
    if not save() then
      t.urgent = not t.urgent
      toast("Not saved; urgent not changed")
      clear_snapshot(); reclamp_scrolls(); draw()
      return
    end
    toast(t.urgent and "Marked urgent" or "Urgent cleared")
    clear_snapshot(); reclamp_scrolls(); draw()
  end
end

function app.on_input(ev)
  if mode == "confirm" then
    if ev.type == "down" and ev.x and ev.y then
      local cw, ch, cx, cyy, bw, by = confirm_metrics()
      if in_box(ev.x, ev.y, cx + 4, by, bw, 30) then
        local kind = confirm_ctx.kind
        confirm_ctx = nil; mode = "list"
        if kind == "cat" then delete_selected_cat() end
        return
      elseif in_box(ev.x, ev.y, cx + 8 + bw, by, bw, 30) then
        confirm_ctx = nil; mode = "list"; draw(); return
      end
    end
    return
  end

  if mode == "edit" and has_pkbd and ev.type == "key" then
    if ev.key ~= nil then handle_edit_key(ev.key) end
    return
  end

  if mode == "edit" then
    if ev.type == "swipe" then
      if ev.dir == "left" then edit_insert(" "); draw()
      elseif ev.dir == "up" then commit_edit()
      elseif ev.dir == "down" then cancel_edit() end
      return
    end
    if ev.type == "down" and ev.x and ev.y then
      if in_box(ev.x, ev.y, EDIT_BOX_X, EDIT_BOX_Y, EDIT_BOX_W, EDIT_BOX_H) then
        edit_hit_caret(ev.x); draw(); return
      end
      if not has_pkbd then
        for _, k in ipairs(keys) do
          if in_box(ev.x, ev.y, k.x, k.y, k.w, k.h) then
            edit_insert(k.ch); draw(); return
          end
        end
        local cy2 = H - BOTTOM_H + 6
        local bw = math.floor((W - 16) / 3)
        if in_box(ev.x, ev.y, 4, cy2, bw, 32) then edit_insert(" "); draw()
        elseif in_box(ev.x, ev.y, 4 + 2 * (bw + 4), cy2, bw, 32) then commit_edit()
        elseif in_box(ev.x, ev.y, 4 + (bw + 4), cy2, bw, 32) then cancel_edit() end
      end
    end
    return
  end

  if ev.type ~= "down" or not ev.x or not ev.y then return end

  local sb_kind, sb_page = scrollbar_hit(ev.x, ev.y)
  if sb_kind then
    if sb_page == "up" or sb_page == "down" then
      scroll_page(sb_kind, sb_page)
    end
    return
  end

  local action = bottom_hit(ev.x, ev.y)
  if action then do_action(action); return end

  local cat = left_hit(ev.x, ev.y)
  if cat then
    clear_snapshot()
    if cat == "All" then
      filter = "All"; selected_cat = nil; selected_task_id = nil
    else
      filter = cat
      if selected_cat == cat then selected_cat = nil
      else selected_cat = cat; selected_task_id = nil end
    end
    reclamp_scrolls(); draw(); return          -- UI state only; no save
  end

  local t = right_hit(ev.x, ev.y)
  if t then
    selected_cat = nil
    if selected_task_id == t.id then
      t.done = not t.done
      if not save() then
        t.done = not t.done
        toast("Not saved")
      end
    else
      selected_task_id = t.id
    end
    clear_snapshot(); draw(); return
  end
end

function app.on_open(w, h)
  W, H = w, h
  local ok, caps = pcall(sys.caps)
  has_pkbd = ok and type(caps) == "table" and caps.keyboard == true

  recalc_layout()
  load()
  recalc_layout()
  reclamp_scrolls()

  cv = ui.canvas(W, H)
  cv:pos(0, 0)
  layout_keys()
  draw()
end

function app.on_close()
  save({ quiet = true })
end

return app
