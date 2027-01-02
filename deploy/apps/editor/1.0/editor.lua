-- Editor+: simple customizable file editor rooted at editor.d/.
-- Contributor: Hernán Moraga (www.ecosol.ca/meshcore)
-- Version: 1.0, December 20th, 2026
--
-- FEATURES
--   * Browse/open files in SD:/meshcomod/apps/editor.d/
--   * Edit with tap/drag caret, Lua highlighting, wrapped long-line
--     window ("Done" button closes it).
--   * Search in both modes: selector filters files, edit jumps hits.
--   * Header: total size (bytes / Kb), Hit List, Ln/Col (edit) or
--     total size (selector), font size 12/14 (edit only).
--   * Selector rows: name, size (aligned under total), hit list (far
--     right when a search is active).
--   * Bottom bar: Open/Delete/New (selector) or Save/SaveAs/Close
--     (edit), plus Search box.
--   * Delete and SaveAs prompts are opaque modal dialogs.
--   * Dirty Close opens Save & Close / Don't Save / Cancel dialog.
--   * Enter/Return in selector mode opens the selected file.
--   * Files live in the app's own folder (editor.d/), addressed by bare
--     name; the list comes from wada.fs.list.
--   * Without a touchscreen (ThinkNode M9) the D-pad moves the selection
--     and the caret, and Enter opens the selected file.

local ui, sys, fs = wada.ui, wada.sys, wada.fs
local C = ui.colors
local C_WARN = C.warn or C.accent
local C_HIT = C_WARN or C.accent

local app = {}
local cv
local W, H
local no_touch = false   -- keys-only board: "down"/"up" are only the select key

-- ---------------------------------------------------------------- storage
-- wada.fs is scoped to this app's folder and takes bare names only: no '/',
-- no leading dot, [A-Za-z0-9._-], at most 32 characters.
local DIR         = "editor.d/"
local PAYLOAD_MAX = 8192
local NAME_MAX    = 32

-- The file's text, "" for an empty file, nil when it does not exist.
local function read_any(name)
  return fs.read(name, 0, PAYLOAD_MAX + 1)
end

-- Lowercased file contents for the file search and the size column, read once
-- and kept until a file is written or removed. Bounded so a big folder cannot
-- fill the app heap; past the bound files are read again each time.
local CACHE_MAX = 96 * 1024
local lower_cache, cache_bytes = {}, 0

local function cache_clear() lower_cache, cache_bytes = {}, 0 end

local function lower_text(name)
  local c = lower_cache[name]
  if c ~= nil then return c or nil end
  local raw = read_any(name)
  c = raw and raw:lower() or false
  if cache_bytes + (c and #c or 0) <= CACHE_MAX then
    lower_cache[name] = c
    cache_bytes = cache_bytes + (c and #c or 0)
  end
  return c or nil
end

-- true, or false and a reason. fs.write allows one write per second per app.
local function write_raw(name, data)
  local ok, why = fs.write(name, data)
  cache_clear()
  if ok then return true end
  if why == "too fast" then why = "wait a second and try again" end
  return false, why or "write failed"
end

local function file_size(name)
  local c = lower_text(name)
  return c and #c or 0
end

-- nil when the name is usable, else what is wrong with it
local function name_problem(name)
  if name == "" then return "Name cannot be empty" end
  if #name > NAME_MAX then return "Name too long (max " .. NAME_MAX .. " characters)" end
  if name:sub(1, 1) == "." then return "Name cannot start with a dot" end
  if not name:match("^[%w._-]+$") then return "Use only letters, digits, . _ and -" end
  return nil
end

local function format_size(n)
  if type(n) ~= "number" then n = tonumber(n) or 0 end
  if n >= 9999 then
    return string.format("%.2f Kb", n / 1024)
  end
  local s = tostring(math.floor(n))
  local formatted, count = "", 0
  for i = #s, 1, -1 do
    formatted = s:sub(i, i) .. formatted
    count = count + 1
    if count % 3 == 0 and i > 1 then
      formatted = "," .. formatted
    end
  end
  return formatted .. " bytes"
end

-- ---------------------------------------------------------------- state
local mode = "browse"
local entries = {}
local visible_entries = {}
local selected_entry = nil
local dir_scroll = 0
local file_sizes = {}
local total_bytes = 0

local file_name = nil
local file_lines = {}
local caret_line = 1
local caret_col  = 1
local edit_scroll = 0
local dirty = false

local rename_buf = ""
local rename_caret = 1
local rename_purpose = nil

local long_line = nil
local long_wrap_rows = {}
local long_wrap_spans = nil

local search_buf = ""
local search_hits = {}
local search_hit_idx = 0
local search_active = false
local search_typing = false
local file_hits = {}
local file_hit_list = {}
local selector_hit_idx = 0

local goto_line_buf = ""
local goto_col_buf = ""
local goto_focus = "line"
local goto_line_caret = 1
local goto_col_caret = 1

local confirm_name = nil
local confirm_box_x, confirm_box_y = 0, 0
local confirm_box_w, confirm_box_h = 0, 0

local saveas_box_x, saveas_box_y = 0, 0
local saveas_box_w, saveas_box_h = 0, 0

local close_box_x, close_box_y = 0, 0
local close_box_w, close_box_h = 0, 0

local last_tap_idx = nil
local last_tap_time = 0
local DOUBLE_TAP_MS = 350

local FONT_SIZES = { 12, 14 }
local font_size = 12
local FONT_H = { [12]=15, [14]=17 }
local FONT_W = { [12]=7,  [14]=8  }

local TOP = 0
local HEADER_H = 20
local ROW_H = 17
local BOTTOM_H = 37
local LIST_TOP, LIST_BOTTOM, VISIBLE_ROWS = 0, 0, 0
local SCROLL_W = 14
local SIZE_GAP = 0
local SIZE_PAD = 0
local MARK_W = 14
local BTN_W = 48

local GOTO_BOX_X, GOTO_BOX_Y = 20, 80
local GOTO_BOX_W, GOTO_BOX_H = 0, 130

local SYN = {
  keyword  = C.accent,
  string   = C.good,
  comment  = C.sub,
  number   = C_WARN,
  operator = C.text,
  default  = C.text,
}

local LUA_KEYWORDS = {
  ["and"]=1,["break"]=1,["do"]=1,["else"]=1,["elseif"]=1,["end"]=1,
  ["false"]=1,["for"]=1,["function"]=1,["if"]=1,["in"]=1,["local"]=1,
  ["nil"]=1,["not"]=1,["or"]=1,["repeat"]=1,["return"]=1,["then"]=1,
  ["true"]=1,["until"]=1,["while"]=1,
}

-- ---------------------------------------------------------------- forward decls
local toast
local ensure_caret_visible
local draw
local commit_rename, cancel_rename
local goto_commit, goto_cancel
local edit_search_recompute
local selector_search_recompute
local open_rename
local open_goto
local open_confirm_delete
local cancel_confirm
local do_delete_confirmed
local do_save, do_saveas, do_new, do_open, do_close
local draw_bottom_bar
local edit_search_next, edit_search_prev
local selector_hit_next, selector_hit_prev
local clear_search
local open_edit_search_box
local open_close_confirm
local close_confirm_save
local close_confirm_discard
local close_confirm_cancel
local close_do
local longview_rebuild
local longview_caret_hit
local recompute_file_sizes

-- ---------------------------------------------------------------- helpers
toast = function(m) sys.toast(m, 1400) end

local function text_px(s, font, fallback)
  local ok, fn = pcall(function() return wada.ui.text_w or wada.ui.text_width end)
  if ok and type(fn) == "function" then
    local w_ok, w = pcall(fn, s, font)
    if w_ok and type(w) == "number" then return w end
  end
  return #s * (fallback or 7)
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- Normalize a keyboard key event to: "enter", "esc", "backspace",
-- "left", "right", "up", "down", "home", "end", a printable char
-- string, or nil.
local function normalize_key(k)
  if type(k) == "number" then
    if k == 13 or k == 10 then return "enter" end
    if k == 27 then return "esc" end
    if k == 8 or k == 127 then return "backspace" end
    return nil
  end
  if type(k) ~= "string" then return nil end
  local lk = k:lower()
  if k == "\r" or k == "\n" or lk == "enter" or lk == "return" then return "enter" end
  if k == "\27" or lk == "esc" or lk == "escape" then return "esc" end
  if k == "\8" or k == "\127" or lk == "backspace" or lk == "del" or lk == "delete" then
    return "backspace"
  end
  if lk == "left"  or k == "\27[D" then return "left" end
  if lk == "right" or k == "\27[C" then return "right" end
  if lk == "up"    or k == "\27[A" then return "up" end
  if lk == "down"  or k == "\27[B" then return "down" end
  if lk == "home" then return "home" end
  if lk == "end"  then return "end" end
  if #k == 1 then
    local b = k:byte()
    if b and b >= 32 and b < 127 then return k end
  end
  return nil
end

local function recalc_layout()
  LIST_TOP = TOP + HEADER_H + 2
  LIST_BOTTOM = H - BOTTOM_H - 2
  VISIBLE_ROWS = math.max(1,
    math.floor((LIST_BOTTOM - (LIST_TOP + 2) + 1) / ROW_H))
  GOTO_BOX_W = math.min(W - 40, 280)
  GOTO_BOX_X = math.floor((W - GOTO_BOX_W) / 2)
  GOTO_BOX_Y = math.floor((H - GOTO_BOX_H) / 2)
  confirm_box_w = math.min(W - 40, 300)
  confirm_box_h = 120
  confirm_box_x = math.floor((W - confirm_box_w) / 2)
  confirm_box_y = math.floor((H - confirm_box_h) / 2)
  saveas_box_w = math.min(W - 40, 320)
  saveas_box_h = 120
  saveas_box_x = math.floor((W - saveas_box_w) / 2)
  saveas_box_y = math.floor((H - saveas_box_h) / 2)
  close_box_w = math.min(W - 40, 360)
  close_box_h = 140
  close_box_x = math.floor((W - close_box_w) / 2)
  close_box_y = math.floor((H - close_box_h) / 2)
end

local function gutter_width()
  return #tostring(math.max(1, #file_lines)) * 7 + 8
end

local function text_area_width()
  local gw = gutter_width()
  local right = W - SCROLL_W - 8 - MARK_W
  return math.max(20, right - gw)
end

local function line_px(line)
  local fsz = font_size
  return text_px(line or "", fsz, FONT_W[fsz] or 7)
end

local function line_overflows(line)
  return line_px(line or "") > text_area_width()
end

local function size_strip_layout()
  local total = 0
  for i, sz in ipairs(FONT_SIZES) do
    total = total + #tostring(sz) * 7 + SIZE_PAD
    if i > 1 then total = total + SIZE_GAP end
  end
  local x = W - 8 - total
  local xs, ws = {}, {}
  for i, sz in ipairs(FONT_SIZES) do
    local label = tostring(sz)
    ws[i] = #label * 7 + SIZE_PAD
    xs[i] = x
    x = x + ws[i] + SIZE_GAP
  end
  return xs, ws, xs[1]
end

local function lncol_anchor()
  local _, _, first_x = size_strip_layout()
  local base = (first_x or (W - 100)) - 120
  return math.max(90, base - 14)
end

local function hit_anchor()
  return lncol_anchor() + #("Ln 00 Col 00") * 7 + 8 - 14
end

-- ---------------------------------------------------------------- listing
local function normalize_names(raw_list)
  local out = {}
  local function add(entry)
    local name
    if type(entry) == "string" then name = entry
    elseif type(entry) == "table" then
      name = entry.name or entry.path or entry.file
    end
    if name and name ~= "" then
      local base = name:match("([^/\\]+)$") or name
      if base ~= "" then
        out[#out + 1] = base
      end
    end
  end
  local count = 0
  for _, entry in ipairs(raw_list) do add(entry); count = count + 1 end
  if count == 0 then
    for k, entry in pairs(raw_list) do
      if type(k) == "string" then add(k) end
      if type(entry) == "table" or type(entry) == "string" then add(entry) end
    end
  end
  local seen, uniq = {}, {}
  for _, n in ipairs(out) do
    if not seen[n] then seen[n] = true; uniq[#uniq + 1] = n end
  end
  table.sort(uniq)
  return uniq
end

local function load_index()
  cache_clear()
  local out = {}
  for _, n in ipairs(normalize_names(fs.list() or {})) do out[#out + 1] = { name = n } end
  return out
end

local function load_file(name)
  local raw = read_any(name)
  if not raw then return nil end
  local lines = {}
  for line in (raw .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  if #lines == 0 then lines[1] = "" end
  return lines
end

local function save_file(name, lines)
  local content = table.concat(lines, "\n")
  if #content > PAYLOAD_MAX then
    return false, "too large (" .. #content .. " B, max " .. PAYLOAD_MAX .. ")"
  end
  return write_raw(name, content)
end

function recompute_file_sizes()
  file_sizes = {}
  total_bytes = 0
  local list = visible_entries or entries
  for _, e in ipairs(list) do
    local sz = file_size(e.name)
    file_sizes[e.name] = sz
    total_bytes = total_bytes + sz
  end
end

-- ---------------------------------------------------------------- syntax
local function highlight_line(line)
  local spans = {}
  local i, n = 1, #line
  while i <= n do
    local c = line:sub(i, i)
    if c == "-" and line:sub(i, i+1) == "--" then
      spans[#spans + 1] = { text = line:sub(i), color = SYN.comment }; break
    end
    if c == '"' or c == "'" then
      local q, j = c, i + 1
      while j <= n do
        local cj = line:sub(j, j)
        if cj == "\\" then j = j + 2
        elseif cj == q then j = j + 1; break
        else j = j + 1 end
      end
      spans[#spans + 1] = { text = line:sub(i, j-1), color = SYN.string }
      i = j
    elseif c:match("%d") then
      local j = i
      while j <= n and line:sub(j, j):match("[%d%.xXa-fA-F]") do j = j + 1 end
      spans[#spans + 1] = { text = line:sub(i, j-1), color = SYN.number }
      i = j
    elseif c:match("[%a_]") then
      local j = i
      while j <= n and line:sub(j, j):match("[%w_]") do j = j + 1 end
      local word = line:sub(i, j-1)
      local col = LUA_KEYWORDS[word] and SYN.keyword or SYN.default
      spans[#spans + 1] = { text = word, color = col }
      i = j
    elseif c:match("[%+%-%*/%%=~<>%.#%[%]%(%){}:,;]") then
      spans[#spans + 1] = { text = c, color = SYN.operator }; i = i + 1
    else
      local j = i
      while j <= n and not line:sub(j, j):match("[%a_%d\"'%-%+%*/%%=~<>%.#%[%]%(%){}:,;]") do
        j = j + 1
      end
      spans[#spans + 1] = { text = line:sub(i, j-1), color = SYN.default }
      i = j
    end
  end
  return spans
end

-- ---------------------------------------------------------------- editing primitives
function ensure_caret_visible()
  if caret_line < edit_scroll + 1 then
    edit_scroll = caret_line - 1
  elseif caret_line > edit_scroll + VISIBLE_ROWS then
    edit_scroll = caret_line - VISIBLE_ROWS
  end
  edit_scroll = clamp(edit_scroll, 0, math.max(0, #file_lines - VISIBLE_ROWS))
end

local function after_edit_refresh_hits(edited_line)
  if not search_active then return end
  edit_search_recompute()
  local line_had_hit = false
  for _, h in ipairs(search_hits) do
    if h.line == edited_line then line_had_hit = true; break end
  end
  if not line_had_hit and #search_hits > 0 then
    search_hit_idx = 1
    caret_line = search_hits[1].line
    caret_col  = search_hits[1].col
    ensure_caret_visible()
  end
end

local function edit_insert_char(ch)
  local line = file_lines[caret_line] or ""
  file_lines[caret_line] =
    line:sub(1, caret_col - 1) .. ch .. line:sub(caret_col)
  caret_col = caret_col + #ch
  dirty = true
  after_edit_refresh_hits(caret_line)
  longview_rebuild()
end

local function edit_newline()
  local line = file_lines[caret_line] or ""
  local before = line:sub(1, caret_col - 1)
  local after = line:sub(caret_col)
  file_lines[caret_line] = before
  table.insert(file_lines, caret_line + 1, after)
  caret_line = caret_line + 1; caret_col = 1; dirty = true
  after_edit_refresh_hits(caret_line)
  longview_rebuild()
end

local function edit_backspace()
  local edited_line = caret_line
  if caret_col > 1 then
    local line = file_lines[caret_line] or ""
    file_lines[caret_line] =
      line:sub(1, caret_col - 2) .. line:sub(caret_col)
    caret_col = caret_col - 1; dirty = true
  elseif caret_line > 1 then
    local prev = file_lines[caret_line - 1] or ""
    local cur = file_lines[caret_line] or ""
    file_lines[caret_line - 1] = prev .. cur
    table.remove(file_lines, caret_line)
    caret_line = caret_line - 1; caret_col = #prev + 1; dirty = true
    edited_line = caret_line
  end
  after_edit_refresh_hits(edited_line)
  longview_rebuild()
end

-- Shared caret movement (single_line=true restricts vertical moves
-- to a no-op, used by the long-line editor).
local function move_caret(nk, single_line)
  if nk == "left" then
    if caret_col > 1 then caret_col = caret_col - 1
    elseif not single_line and caret_line > 1 then
      caret_line = caret_line - 1
      caret_col = #(file_lines[caret_line] or "") + 1
    end
    return true
  elseif nk == "right" then
    local line = file_lines[caret_line] or ""
    if caret_col <= #line then caret_col = caret_col + 1
    elseif not single_line and caret_line < #file_lines then
      caret_line = caret_line + 1; caret_col = 1
    end
    return true
  elseif nk == "up" and not single_line then
    if caret_line > 1 then
      caret_line = caret_line - 1
      caret_col = math.min(caret_col, #(file_lines[caret_line] or "") + 1)
    end
    return true
  elseif nk == "down" and not single_line then
    if caret_line < #file_lines then
      caret_line = caret_line + 1
      caret_col = math.min(caret_col, #(file_lines[caret_line] or "") + 1)
    end
    return true
  elseif nk == "home" then
    caret_col = 1; return true
  elseif nk == "end" then
    caret_col = #(file_lines[caret_line] or "") + 1; return true
  end
  return false
end

-- ---------------------------------------------------------------- long view
function longview_rebuild()
  long_wrap_rows = {}
  long_wrap_spans = nil
  if not long_line then return end
  local line = file_lines[long_line] or ""
  local fsz = font_size
  local fw = FONT_W[fsz] or 7
  local box_x = 8
  local box_w = W - 16
  local row_chars = math.max(1, math.floor(box_w / fw))
  long_wrap_spans = highlight_line(line)
  if #line == 0 then
    long_wrap_rows[1] = { text = "", start_col = 1, end_col = 1 }
    return
  end
  local col = 1
  while col <= #line do
    local take = math.min(row_chars, #line - col + 1)
    local chunk = line:sub(col, col + take - 1)
    long_wrap_rows[#long_wrap_rows + 1] =
      { text = chunk, start_col = col, end_col = col + take }
    col = col + take
  end
  local last = long_wrap_rows[#long_wrap_rows]
  if last and last.end_col <= #line then
    long_wrap_rows[#long_wrap_rows + 1] =
      { text = "", start_col = #line + 1, end_col = #line + 1 }
  end
end

function longview_caret_hit(x, y)
  if not long_line then return end
  local box_x = 8
  local box_y = TOP + HEADER_H + 4
  local fsz = font_size
  local fw = FONT_W[fsz] or 7
  local fh = FONT_H[fsz] or 15
  local row_h = fh + 4
  if y < box_y then return end
  local row_idx = math.floor((y - box_y) / row_h) + 1
  if row_idx < 1 or row_idx > #long_wrap_rows then
    row_idx = clamp(row_idx, 1, math.max(1, #long_wrap_rows))
  end
  local row = long_wrap_rows[row_idx]
  if not row then return end
  local rel = x - box_x
  if rel < 0 then rel = 0 end
  local best, bestd = 1, math.huge
  local ok, fn = pcall(function() return wada.ui.text_w or wada.ui.text_width end)
  local use_ui = ok and type(fn) == "function"
  for i = 1, #row.text + 1 do
    local w
    if use_ui then
      local w_ok, val = pcall(fn, row.text:sub(1, i - 1), fsz)
      if w_ok and type(val) == "number" then w = val end
    end
    if not w then w = (i - 1) * fw end
    local d = math.abs(w - rel)
    if d < bestd then best, bestd = i, d end
  end
  caret_line = long_line
  caret_col = clamp(row.start_col + best - 1, 1, #(file_lines[long_line] or "") + 1)
end

local function draw_longview()
  cv:rect(4, TOP, W - 8, HEADER_H, C.panel, true, 4)
  cv:text(12, TOP + 4, "Line " .. tostring(long_line), C.text, 12)

  local box_x = 8
  local box_y = TOP + HEADER_H + 4
  local box_w = W - 16
  local fsz = font_size
  local fw = FONT_W[fsz] or 7
  local fh = FONT_H[fsz] or 15
  local row_h = fh + 4
  local box_h = math.max(row_h * math.max(1, #long_wrap_rows) + 8, 32)
  cv:rect(box_x - 2, box_y - 2, box_w + 4, box_h + 4, C.panel, true, 4)

  local spans_all = long_wrap_spans or {}
  local caret_x_global, caret_y_global
  local y = box_y + 4
  for ri, row in ipairs(long_wrap_rows) do
    local s_col = row.start_col
    local e_col = row.end_col
    local x = box_x
    local col_cursor = 1
    for _, sp in ipairs(spans_all) do
      local sp_start = col_cursor
      local sp_end = col_cursor + #sp.text
      col_cursor = sp_end
      if sp_end <= s_col then
        -- span ends before this row
      elseif sp_start >= e_col then
        break
      else
        local a = math.max(sp_start, s_col)
        local b = math.min(sp_end, e_col)
        local piece = sp.text:sub(a - sp_start + 1, b - sp_start)
        if piece ~= "" then
          cv:text(x, y, piece, sp.color, fsz)
          x = x + text_px(piece, fsz, fw)
        end
      end
    end
    if caret_line == long_line then
      local ccol = caret_col
      if ccol >= row.start_col and ccol <= row.end_col then
        local offset_in_row = ccol - row.start_col
        local prefix = row.text:sub(1, offset_in_row)
        local cx = box_x + text_px(prefix, fsz, fw)
        if cx <= box_x + box_w then
          caret_x_global = cx
          caret_y_global = y - 1
        end
      end
    end
    y = y + row_h
  end
  if caret_x_global then
    cv:rect(caret_x_global, caret_y_global, 2, fh, C.bad, true, 0)
  end

  local label = "Done"
  local bw = #label * 7 + 24
  local bh = 30
  local by = H - BOTTOM_H + 6 + (32 - bh) / 2
  cv:rect(8, by, bw, bh, C.accent, true, 5)
  cv:text(16, by + 8, label, C.bg, 12)
end

-- ---------------------------------------------------------------- search
function edit_search_recompute()
  search_hits = {}
  search_hit_idx = 0
  local needle = search_buf or ""
  search_active = (#needle > 0) and (mode == "edit")
  if not search_active then return end
  local lower = needle:lower()
  for li, raw_line in ipairs(file_lines) do
    local line = raw_line or ""
    local ll = line:lower()
    local pos = 1
    while true do
      local s = ll:find(lower, pos, true)
      if not s then break end
      search_hits[#search_hits + 1] = { line = li, col = s }
      pos = s + #lower
    end
  end
  if #search_hits > 0 then
    search_hit_idx = 1
    caret_line = search_hits[1].line
    caret_col  = search_hits[1].col
    ensure_caret_visible()
  end
end

function selector_search_recompute()
  file_hits = {}
  file_hit_list = {}
  selector_hit_idx = 0
  local needle = search_buf or ""
  search_active = (#needle > 0) and (mode == "browse")
  if not search_active then
    visible_entries = entries
    recompute_file_sizes()
    return
  end
  local lower = needle:lower()
  local pat = lower:gsub("%p", "%%%0")      -- the needle as a literal pattern
  for _, e in ipairs(entries) do
    local text = lower_text(e.name)
    -- one plain find per file, then gsub counts the hits in C: a loop per line or
    -- per hit here ran past the 100k instruction budget on a full folder
    if text and text:find(lower, 1, true) then
      local _, count = text:gsub(pat, "")
      if count > 0 then
        file_hits[e.name] = count
        file_hit_list[#file_hit_list + 1] = e.name
      end
    end
  end
  table.sort(file_hit_list, function(a, b)
    local ca, cb = file_hits[a] or 0, file_hits[b] or 0
    if ca ~= cb then return ca > cb end
    return a < b
  end)
  visible_entries = {}
  for _, name in ipairs(file_hit_list) do
    visible_entries[#visible_entries + 1] = { name = name }
  end
  if #visible_entries > 0 then
    selected_entry = visible_entries[1]
    selector_hit_idx = 1
  else
    selected_entry = nil
  end
  recompute_file_sizes()
end

function edit_search_next()
  if #search_hits == 0 then return end
  search_hit_idx = search_hit_idx % #search_hits + 1
  local h = search_hits[search_hit_idx]
  caret_line = h.line; caret_col = h.col
  ensure_caret_visible(); draw()
end

function edit_search_prev()
  if #search_hits == 0 then return end
  search_hit_idx = (search_hit_idx - 2) % #search_hits + 1
  local h = search_hits[search_hit_idx]
  caret_line = h.line; caret_col = h.col
  ensure_caret_visible(); draw()
end

function selector_hit_next()
  if #visible_entries == 0 then return end
  selector_hit_idx = selector_hit_idx % #visible_entries + 1
  selected_entry = visible_entries[selector_hit_idx]
  draw()
end

function selector_hit_prev()
  if #visible_entries == 0 then return end
  selector_hit_idx = (selector_hit_idx - 2) % #visible_entries + 1
  selected_entry = visible_entries[selector_hit_idx]
  draw()
end

function clear_search()
  search_buf = ""
  search_hits = {}
  search_hit_idx = 0
  search_active = false
  search_typing = false
  file_hits = {}
  file_hit_list = {}
  selector_hit_idx = 0
  visible_entries = entries
  recompute_file_sizes()
end

-- ---------------------------------------------------------------- drawing
local function draw_header()
  local y = TOP
  cv:rect(4, y, W - 8, HEADER_H, C.panel, true, 4)

  local xs, ws = size_strip_layout()
  local anchor = lncol_anchor()

  if mode == "browse" then
    cv:text(12, y + 4, "Files: " .. DIR .. "*", C.text, 13)
    local tstr = format_size(total_bytes)
    cv:text(anchor, y + 5, tstr, C.sub, 10)
    local hit_str, hit_color
    if search_active then
      local total = #file_hit_list
      hit_str = "Hit List: " .. (total > 0 and (selector_hit_idx .. "/" .. total) or "0/0")
      hit_color = (total > 0) and C_HIT or C.sub
    else
      hit_str = "Hit List: 0/0"
      hit_color = C.sub
    end
    local hw = text_px(hit_str, 10, 7)
    cv:text(W - 8 - hw - 4, y + 5, hit_str, hit_color, 10)
  else
    local mark = dirty and " *" or ""
    cv:text(12, y + 4, (file_name or "(none)") .. mark, C.text, 13)
    local lncol = "Ln " .. caret_line .. " Col " .. caret_col
    cv:text(anchor, y + 5, lncol, C.sub, 10)
    local hit_x = hit_anchor()
    local hit_str, hit_color
    local total = #search_hits
    if search_active and total > 0 then
      hit_str = "Hit: " .. search_hit_idx .. "/" .. total
      hit_color = C_HIT
    else
      hit_str = "Hit: 0/" .. total
      hit_color = C.sub
    end
    cv:text(hit_x, y + 5, hit_str, hit_color, 10)
    for i, sz in ipairs(FONT_SIZES) do
      local selected = (sz == font_size)
      cv:rect(xs[i], y + 3, ws[i], HEADER_H - 6,
              selected and C.accent or C.bg, true, 3)
      cv:text(xs[i] + 3, y + 5, tostring(sz),
              selected and C.bg or C.text, 11)
    end
  end
end

local function draw_scrollbar(x, y, h, total, visible, offset, hit_lines)
  if total <= visible or total == 0 then return end
  cv:rect(x, y, SCROLL_W, h, C.panel, true, 3)
  local thumb_h = math.max(14, math.floor(h * visible / total))
  local maxoff = total - visible
  local ratio = maxoff > 0 and (offset / maxoff) or 0
  local thumb_y = y + math.floor((h - thumb_h) * ratio)
  cv:rect(x + 2, thumb_y, SCROLL_W - 4, thumb_h, C.accent, true, 3)
  if hit_lines and #hit_lines > 0 then
    for _, hl in ipairs(hit_lines) do
      local frac = (hl - 1) / math.max(1, total - 1)
      local ty = y + math.floor(h * frac)
      cv:rect(x + 1, ty, SCROLL_W - 2, 2, C_HIT, true, 0)
    end
  end
end

local function collect_hit_lines()
  if not search_active or #search_hits == 0 then return nil end
  local lines, seen = {}, {}
  for _, h in ipairs(search_hits) do
    if not seen[h.line] then
      seen[h.line] = true
      lines[#lines + 1] = h.line
    end
  end
  return lines
end

local function draw_browse()
  local y = LIST_TOP + 2
  local list = visible_entries or entries
  local first = dir_scroll + 1
  local last = math.min(#list, dir_scroll + VISIBLE_ROWS)
  if #list == 0 then
    local msg = search_active and "(no files with hits)"
                         or "(no files: press New)"
    cv:text(12, LIST_TOP + 6, msg, C.sub, 12)
  end

  local total_label_w = text_px(format_size(total_bytes), 10, 7)
  local size_right_edge = lncol_anchor() + total_label_w
  local row_w = W - SCROLL_W - 12

  for i = first, last do
    local e = list[i]
    local selected = (selected_entry and selected_entry.name == e.name)
    cv:rect(6, y, row_w, ROW_H - 2,
            selected and C.accent or C.panel, true, 4)
    cv:text(12, y, e.name, selected and C.bg or C.text, 12)

    local sz = file_sizes[e.name] or 0
    local s = format_size(sz)
    local sw = text_px(s, 10, 7)
    local sx = size_right_edge - sw
    if sx < 100 then sx = 100 end
    local sz_color = selected and C.bg or C.sub
    cv:text(sx, y, s, sz_color, 10)

    if search_active then
      local cnt = file_hits and file_hits[e.name] or 0
      if cnt > 0 then
        local hs = cnt .. " hit" .. (cnt == 1 and "" or "s")
        local hw = text_px(hs, 11, 7)
        local hx = 6 + row_w - hw - 6
        local color = selected and C.bg or C_HIT
        cv:text(hx, y, hs, color, 11)
      end
    end
    y = y + ROW_H
  end
  draw_scrollbar(W - SCROLL_W - 4, LIST_TOP + 2,
                 LIST_BOTTOM - LIST_TOP - 4,
                 #list, VISIBLE_ROWS, dir_scroll, nil)
end

local function draw_edit()
  local y = LIST_TOP + 2
  local first = edit_scroll + 1
  local last = math.min(#file_lines, edit_scroll + VISIBLE_ROWS)
  local gw = gutter_width()
  local fsz = font_size
  local fh = FONT_H[fsz] or 15
  local fw = FONT_W[fsz] or 7
  local area_w = text_area_width()

  for i = first, last do
    local line = file_lines[i] or ""
    cv:text(6, y + 2, tostring(i), C.sub, 9)

    local over = line_px(line) > area_w
    local spans = highlight_line(line)
    local x = gw
    local clip_x_end = W - SCROLL_W - 8 - MARK_W

    for _, sp in ipairs(spans) do
      local sp_w = text_px(sp.text, fsz, fw)
      if x + sp_w <= clip_x_end then
        cv:text(x, y + 1, sp.text, sp.color, fsz)
      else
        local avail = clip_x_end - x
        if avail > fw then
          local chars = math.floor(avail / fw)
          local visible_part = sp.text:sub(1, math.max(0, chars - 1))
          if visible_part ~= "" then
            cv:text(x, y + 2, visible_part .. "…", sp.color, fsz)
          end
        end
        break
      end
      x = x + sp_w
    end

    if over then
      cv:text(W - SCROLL_W - 8 - MARK_W + 2, y + 2, ">", C_HIT, 13)
    end

    if i == caret_line then
      local prefix = line:sub(1, caret_col - 1)
      local cx = gw + text_px(prefix, fsz, fw)
      if cx < clip_x_end then
        cv:rect(cx, y + 1, 2, fh, C.bad, true, 0)
      end
    end
    y = y + ROW_H
  end
  draw_scrollbar(W - SCROLL_W - 4, LIST_TOP + 2,
                 LIST_BOTTOM - LIST_TOP - 4,
                 #file_lines, VISIBLE_ROWS, edit_scroll,
                 collect_hit_lines())
end

local function draw_saveas_modal()
  cv:fill(C.bg)
  draw_header()
  if file_name then draw_edit() else draw_browse() end
  draw_bottom_bar()

  cv:rect(saveas_box_x, saveas_box_y, saveas_box_w, saveas_box_h,
          C.panel, true, 6)
  local title = (rename_purpose == "new") and "New file name"
             or "Save as"
  cv:text(saveas_box_x + 12, saveas_box_y + 12, title, C.text, 13)

  local field_x = saveas_box_x + 12
  local field_y = saveas_box_y + 34
  local field_w = saveas_box_w - 24
  local field_h = 28
  cv:rect(field_x, field_y, field_w, field_h, C.bg, true, 4)
  cv:text(field_x + 6, field_y + 6, rename_buf, C.text, 13)
  local prefix = rename_buf:sub(1, rename_caret - 1)
  local cx = field_x + 6 + text_px(prefix, 13, 7)
  cv:rect(cx, field_y + 5, 2, 18, C.bad, true, 0)

  local bw = math.floor((saveas_box_w - 30) / 2)
  local by = saveas_box_y + saveas_box_h - 40
  local ok_label = (rename_purpose == "new") and "OK" or "Save"
  cv:rect(saveas_box_x + 8, by, bw, 30, C.accent, true, 5)
  cv:text(saveas_box_x + 16, by + 8, "Cancel", C.bg, 12)
  cv:rect(saveas_box_x + 16 + bw, by, bw, 30, C.good, true, 5)
  cv:text(saveas_box_x + 24 + bw, by + 8, ok_label, C.bg, 12)
end

local function draw_goto()
  cv:fill(C.bg)
  draw_header()
  draw_edit()
  draw_bottom_bar()

  cv:rect(GOTO_BOX_X, GOTO_BOX_Y, GOTO_BOX_W, GOTO_BOX_H,
          C.panel, true, 6)
  cv:text(GOTO_BOX_X + 12, GOTO_BOX_Y + 10, "Go to line / column",
          C.text, 13)

  local row_y1 = GOTO_BOX_Y + 40
  local row_y2 = GOTO_BOX_Y + 70
  local field_x = GOTO_BOX_X + 68
  local field_w = GOTO_BOX_W - 84

  cv:text(GOTO_BOX_X + 12, row_y1 + 6, "Line:", C.sub, 12)
  cv:rect(field_x, row_y1, field_w, 26,
          goto_focus == "line" and C.accent or C.bg, true, 4)
  cv:text(field_x + 6, row_y1 + 6, goto_line_buf, C.text, 13)
  if goto_focus == "line" then
    local cx = field_x + 6 + text_px(goto_line_buf, 13, 7)
    cv:rect(cx, row_y1 + 5, 2, 16, C.bad, true, 0)
  end

  cv:text(GOTO_BOX_X + 12, row_y2 + 6, "Col:", C.sub, 12)
  cv:rect(field_x, row_y2, field_w, 26,
          goto_focus == "col" and C.accent or C.bg, true, 4)
  cv:text(field_x + 6, row_y2 + 6, goto_col_buf, C.text, 13)
  if goto_focus == "col" then
    local cx = field_x + 6 + text_px(goto_col_buf, 13, 7)
    cv:rect(cx, row_y2 + 5, 2, 16, C.bad, true, 0)
  end

  local bw = math.floor((GOTO_BOX_W - 30) / 2)
  local by = GOTO_BOX_Y + GOTO_BOX_H - 40
  cv:rect(GOTO_BOX_X + 8, by, bw, 30, C.bad, true, 5)
  cv:text(GOTO_BOX_X + 16, by + 8, "Cancel", C.bg, 12)
  cv:rect(GOTO_BOX_X + 16 + bw, by, bw, 30, C.good, true, 5)
  cv:text(GOTO_BOX_X + 24 + bw, by + 8, "OK", C.bg, 12)
end

local function draw_confirm()
  cv:fill(C.bg)
  draw_header()
  draw_browse()
  draw_bottom_bar()

  cv:rect(confirm_box_x, confirm_box_y, confirm_box_w, confirm_box_h,
          C.panel, true, 6)
  cv:text(confirm_box_x + 12, confirm_box_y + 12,
          "Delete file?", C.text, 13)
  cv:text(confirm_box_x + 12, confirm_box_y + 34,
          confirm_name or "(none)", C_HIT, 12)

  local bw = math.floor((confirm_box_w - 30) / 2)
  local by = confirm_box_y + confirm_box_h - 40
  cv:rect(confirm_box_x + 8, by, bw, 30, C.accent, true, 5)
  cv:text(confirm_box_x + 16, by + 8, "Cancel", C.bg, 12)
  cv:rect(confirm_box_x + 16 + bw, by, bw, 30, C.bad, true, 5)
  cv:text(confirm_box_x + 24 + bw, by + 8, "Delete", C.bg, 12)
end

local function draw_close_confirm()
  cv:fill(C.bg)
  draw_header()
  draw_edit()
  draw_bottom_bar()

  cv:rect(close_box_x, close_box_y, close_box_w, close_box_h,
          C.panel, true, 6)
  cv:text(close_box_x + 12, close_box_y + 12,
          "Unsaved changes", C.text, 13)
  cv:text(close_box_x + 12, close_box_y + 34,
          (file_name or "(none)"), C_HIT, 12)

  local bw = math.floor((close_box_w - 32) / 3)
  local by = close_box_y + close_box_h - 40
  cv:rect(close_box_x + 8, by, bw, 30, C.good, true, 5)
  cv:text(close_box_x + 12, by + 8, "Save & Close", C.bg, 10)
  cv:rect(close_box_x + 12 + bw, by, bw, 30, C.bad, true, 5)
  cv:text(close_box_x + 16 + bw, by + 8, "Don't Save", C.bg, 10)
  cv:rect(close_box_x + 16 + 2 * bw, by, bw, 30, C.accent, true, 5)
  cv:text(close_box_x + 20 + 2 * bw, by + 8, "Cancel", C.bg, 10)
end

local function bottom_layout()
  local y = H - BOTTOM_H + 6
  local bh = 32
  local gap = 4
  local x = 4
  local labels
  if mode == "browse" then
    labels = { "Open", "Delete", " New" }
  else
    labels = { " Save", "SaveAs", "Close" }
  end
  local items = {}
  for _, label in ipairs(labels) do
    items[#items + 1] = { label = label, x = x, w = BTN_W }
    x = x + BTN_W + gap
  end
  local search_x = x
  local search_w = W - search_x - 4
  return items, y, bh, { x = search_x, w = search_w }
end

local function search_nav_layout(sw)
  local nav_w = 70
  local nx = sw - nav_w
  return {
    lt  = { x = nx,       w = 18 },
    gt  = { x = nx + 18,  w = 22 },
    esc = { x = nx + 40,  w = 30 },
  }, nx
end

local function draw_search_box(y, bh, search)
  local sx, sw = search.x, search.w
  cv:rect(sx, y, sw, bh, C.panel, true, 5)
  local fg = search_active and C_HIT or C.sub

  local nav = search_nav_layout(sw)
  local label = "Find: "
  cv:text(sx + 6, y + 9, label, fg, 10)
  local lw = text_px(label, 10, 7)
  local text_x = sx + 6 + lw

  local visible = search_buf or ""
  if #visible > 0 then
    cv:text(text_x, y + 9, visible, fg, 12)
  else
    cv:text(text_x, y + 9, "…", fg, 12)
  end
  if search_typing then
    local cx = text_x + text_px(visible, 12, 7)
    cv:rect(cx, y + 9, 2, 20, C.bad, true, 0)
  end

  local lt_x  = sx + nav.lt.x
  local gt_x  = sx + nav.gt.x
  local esc_x = sx + nav.esc.x
  cv:text(lt_x + 5,  y + 9, "<", fg, 14)
  cv:text(gt_x + 5,  y + 9, ">", fg, 14)
  cv:text(esc_x + 2, y + 9, "Esc", fg, 11)
end

function draw_bottom_bar()
  local items, y, bh, search = bottom_layout()
  for _, it in ipairs(items) do
    cv:rect(it.x, y, it.w, bh, C.accent, true, 5)
    local label = it.label
    local tx = it.x + 6
    if label == "SaveAs" or label == "Delete" then
      cv:text(tx - 2, y + 9, label, C.bg, 10)
    else
      cv:text(tx, y + 9, label, C.bg, 12)
    end
  end
  if search then draw_search_box(y, bh, search) end
end

function draw()
  if mode == "rename" then draw_saveas_modal(); return end
  if mode == "longview" then cv:fill(C.bg); draw_longview(); return end
  if mode == "goto" then draw_goto(); return end
  if mode == "confirm" then draw_confirm(); return end
  if mode == "closeconfirm" then draw_close_confirm(); return end
  cv:fill(C.bg)
  draw_header()
  if mode == "browse" then draw_browse() else draw_edit() end
  draw_bottom_bar()
end

-- ---------------------------------------------------------------- key handlers
local function handle_search_key(k)
  local nk = normalize_key(k)
  local function after_change()
    if mode == "browse" then selector_search_recompute() else edit_search_recompute() end
    draw()
  end
  if nk == "enter" then search_typing = false; draw(); return end
  if nk == "esc" then clear_search(); after_change(); return end
  if nk == "backspace" then
    if #search_buf > 0 then search_buf = search_buf:sub(1, -2) end
    after_change(); return
  end
  if type(nk) == "string" and #nk == 1 then
    search_buf = (search_buf or "") .. nk
    after_change()
  end
end

local function handle_longview_key(k)
  local nk = normalize_key(k)
  if not nk then return end
  local function after() longview_rebuild(); draw() end
  if nk == "esc" then mode = "edit"; draw(); return end
  if nk == "enter" then
    edit_newline(); mode = "edit"; after(); return
  end
  if nk == "backspace" then edit_backspace(); after(); return end
  if move_caret(nk, true) then after(); return end
  if type(nk) == "string" and #nk == 1 then edit_insert_char(nk); after() end
end

local function handle_goto_key(k)
  local nk = normalize_key(k)
  if not nk then return end
  if nk == "enter" then goto_commit(); return end
  if nk == "esc" then goto_cancel(); return end
  local is_line = (goto_focus == "line")
  local s = is_line and goto_line_buf or goto_col_buf
  local c = is_line and goto_line_caret or goto_col_caret
  local function apply(new_s, new_c)
    if is_line then goto_line_buf = new_s; goto_line_caret = new_c
    else goto_col_buf = new_s; goto_col_caret = new_c end
  end
  if nk == "backspace" then
    if c > 1 then apply(s:sub(1, c - 2) .. s:sub(c), c - 1); draw() end
    return
  end
  if type(nk) == "string" and #nk == 1 then
    local b = nk:byte()
    if b and b >= 48 and b <= 57 then
      apply(s:sub(1, c - 1) .. nk .. s:sub(c), c + 1); draw()
    end
  end
end

local function handle_rename_key(k)
  local nk = normalize_key(k)
  if not nk then return end
  if nk == "enter" then commit_rename(); return end
  if nk == "esc" then cancel_rename(); return end
  if nk == "backspace" then
    if rename_caret > 1 then
      rename_buf = rename_buf:sub(1, rename_caret - 2) ..
                   rename_buf:sub(rename_caret)
      rename_caret = rename_caret - 1; draw()
    end
    return
  end
  if nk == "left" then rename_caret = math.max(1, rename_caret - 1); draw(); return end
  if nk == "right" then rename_caret = math.min(#rename_buf + 1, rename_caret + 1); draw(); return end
  if nk == "home" then rename_caret = 1; draw(); return end
  if nk == "end" then rename_caret = #rename_buf + 1; draw(); return end
  if type(nk) == "string" and #nk == 1 then
    rename_buf = rename_buf:sub(1, rename_caret - 1) .. nk ..
                 rename_buf:sub(rename_caret)
    rename_caret = rename_caret + 1; draw()
  end
end

local function handle_edit_key(k)
  if search_typing then handle_search_key(k); return end
  local nk = normalize_key(k)
  if not nk then return end
  if nk == "enter" then edit_newline(); ensure_caret_visible(); draw(); return end
  if nk == "backspace" then edit_backspace(); ensure_caret_visible(); draw(); return end
  if move_caret(nk, false) then ensure_caret_visible(); draw(); return end
  if type(nk) == "string" and #nk == 1 then
    edit_insert_char(nk); ensure_caret_visible(); draw()
  end
end

-- ---------------------------------------------------------------- hit tests
local function caret_hit(x, y)
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return end
  local vis_idx = math.floor((y - (LIST_TOP + 2)) / ROW_H) + 1
  local line = edit_scroll + vis_idx
  if line < 1 or line > #file_lines then return end
  caret_line = line
  local text = file_lines[line] or ""
  local gw = gutter_width()
  local rel = x - gw
  if rel < 0 then rel = 0 end
  local fsz = font_size
  local fw = FONT_W[fsz] or 7
  local best, bestd = 1, math.huge
  local ok, fn = pcall(function() return wada.ui.text_w or wada.ui.text_width end)
  local use_ui = ok and type(fn) == "function"
  for i = 1, #text + 1 do
    local w
    if use_ui then
      local w_ok, val = pcall(fn, text:sub(1, i - 1), fsz)
      if w_ok and type(val) == "number" then w = val end
    end
    if not w then w = (i - 1) * fw end
    local d = math.abs(w - rel)
    if d < bestd then best, bestd = i, d end
  end
  caret_col = clamp(best, 1, #text + 1)
end

local function scrollbar_hit(x, y)
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return nil end
  local bar_x = W - SCROLL_W - 4
  if x < bar_x or x >= bar_x + SCROLL_W then return nil end
  local total, offset
  if mode == "browse" then
    total, offset = #(visible_entries or entries), dir_scroll
  else
    total, offset = #file_lines, edit_scroll
  end
  if total <= VISIBLE_ROWS or total == 0 then return nil end
  local bar_y = LIST_TOP + 2
  local bar_h = LIST_BOTTOM - LIST_TOP - 4
  local thumb_h = math.max(14, math.floor(bar_h * VISIBLE_ROWS / total))
  local maxoff = total - VISIBLE_ROWS
  local ratio = maxoff > 0 and (offset / maxoff) or 0
  local thumb_y = bar_y + math.floor((bar_h - thumb_h) * ratio)
  if y >= thumb_y and y < thumb_y + thumb_h then return "thumb" end
  if y < thumb_y then return "up" end
  return "down"
end

local function scroll_to_y(y)
  local bar_y = LIST_TOP + 2
  local bar_h = LIST_BOTTOM - LIST_TOP - 4
  local total, visible
  if mode == "browse" then
    total, visible = #(visible_entries or entries), VISIBLE_ROWS
  else
    total, visible = #file_lines, VISIBLE_ROWS
  end
  if total <= visible or total == 0 then return end
  local thumb_h = math.max(14, math.floor(bar_h * visible / total))
  local rel = clamp(y - bar_y - thumb_h / 2, 0, bar_h - thumb_h)
  local maxoff = total - visible
  local ratio = (bar_h - thumb_h) > 0 and (rel / (bar_h - thumb_h)) or 0
  local new_off = math.floor(ratio * maxoff + 0.5)
  if mode == "browse" then dir_scroll = new_off else edit_scroll = new_off end
end

local function over_marker_hit(x, y)
  if y < LIST_TOP + 2 or y >= LIST_BOTTOM then return nil end
  local mark_x = W - SCROLL_W - 8 - MARK_W + 2
  if x < mark_x or x > mark_x + MARK_W then return nil end
  local vis_idx = math.floor((y - (LIST_TOP + 2)) / ROW_H) + 1
  local line = edit_scroll + vis_idx
  if line < 1 or line > #file_lines then return nil end
  if line_overflows(file_lines[line] or "") then return line end
  return nil
end

-- ---------------------------------------------------------------- rename
local function name_taken(name)
  for _, e in ipairs(entries) do if e.name == name then return true end end
  return false
end

function open_rename(purpose, initial)
  rename_purpose = purpose
  rename_buf = initial or ""
  rename_caret = #rename_buf + 1
  mode = "rename"; draw()
end

function commit_rename()
  local name = (rename_buf or ""):match("^%s*(.-)%s*$")
  local bad = name_problem(name)
  if bad then toast(bad); return end
  local purpose = rename_purpose
  if purpose == "new" then
    if name_taken(name) then toast("Name already exists"); return end
    file_name = name; file_lines = { "" }
    caret_line, caret_col = 1, 1
    edit_scroll = 0; dirty = false; mode = "edit"
  elseif purpose == "saveas" then
    if name_taken(name) then toast("Name already exists"); return end
    local ok, why = save_file(name, file_lines)
    if not ok then toast("Not saved: " .. why); return end
    file_name = name; dirty = false
    entries = load_index()
    mode = "edit"
  else
    local old = file_name
    if old == name then mode = "edit"; draw(); return end
    if name_taken(name) then toast("Name already exists"); return end
    local ok, why = save_file(name, file_lines)
    if not ok then toast("Not renamed: " .. why); return end
    file_name = name; dirty = false
    fs.remove(old)
    if read_any(old) then toast("Saved as " .. name .. ", but " .. old .. " is still there") end
    entries = load_index()
    mode = "edit"
  end
  draw()
end

function cancel_rename()
  mode = (file_name and #file_lines > 0) and "edit" or "browse"
  draw()
end

-- ---------------------------------------------------------------- goto
function goto_commit()
  local l = tonumber(goto_line_buf) or caret_line
  local c = tonumber(goto_col_buf) or 1
  l = clamp(l, 1, math.max(1, #file_lines))
  local line = file_lines[l] or ""
  c = clamp(c, 1, #line + 1)
  caret_line = l; caret_col = c
  mode = "edit"; ensure_caret_visible(); draw()
end

function goto_cancel()
  mode = "edit"; draw()
end

function open_goto()
  goto_line_buf = tostring(caret_line)
  goto_col_buf = tostring(caret_col)
  goto_focus = "line"
  goto_line_caret = #goto_line_buf + 1
  goto_col_caret = #goto_col_buf + 1
  mode = "goto"; draw()
end

-- ---------------------------------------------------------------- delete confirm
function open_confirm_delete(name)
  confirm_name = name
  mode = "confirm"; draw()
end

function cancel_confirm()
  confirm_name = nil
  mode = "browse"; draw()
end

-- ---------------------------------------------------------------- close confirm
function open_close_confirm()
  mode = "closeconfirm"; draw()
end

function close_confirm_cancel()
  mode = "edit"; draw()
end

function close_do()
  mode = "browse"; file_lines = {}; file_name = nil; dirty = false
  selector_search_recompute()
  draw()
end

function close_confirm_save()
  if file_name then
    local ok, why = save_file(file_name, file_lines)
    if not ok then
      toast("Not saved: " .. why .. ". Not closed")
      mode = "edit"; draw(); return
    end
    dirty = false
  end
  close_do()
end

function close_confirm_discard()
  dirty = false
  close_do()
end

-- ---------------------------------------------------------------- actions
function do_save()
  if not file_name then return end
  local ok, why = save_file(file_name, file_lines)
  if ok then
    dirty = false
    entries = load_index()
    toast("Saved")
  else
    toast("Not saved: " .. why)
  end
  draw()
end

function do_saveas()
  open_rename("saveas", file_name or "untitled.lua")
end

function do_new()
  local name = "untitled.lua"
  local n = 1
  while name_taken(name) do n = n + 1; name = "untitled" .. n .. ".lua" end
  open_rename("new", name)
end

function do_open()
  if not selected_entry then toast("Select a file first"); return end
  local lines = load_file(selected_entry.name)
  if not lines then toast("Cannot read file"); return end
  file_name = selected_entry.name
  file_lines = lines
  caret_line, caret_col = 1, 1
  edit_scroll = 0; dirty = false; mode = "edit"
  search_typing = false
  edit_search_recompute()
  draw()
end

function do_close()
  if dirty then
    open_close_confirm()
    return
  end
  close_do()
end

function do_delete_confirmed()
  local name = confirm_name
  confirm_name = nil
  mode = "browse"
  if not name then draw(); return end

  fs.remove(name)
  local deleted = read_any(name) == nil

  selected_entry = nil
  entries = load_index()
  selector_search_recompute()
  if #visible_entries > 0 then selected_entry = visible_entries[1] end

  if deleted then
    toast("Deleted " .. tostring(name))
  else
    toast("Could not delete " .. tostring(name))
  end
  draw()
end

function open_edit_search_box()
  search_typing = true
  draw()
end

-- Move the browse selection by d rows (D-pad, arrow keys) and keep it on screen.
local function browse_move(d)
  local list = visible_entries or entries
  if #list == 0 then return end
  local idx = 0
  if selected_entry then
    for i, e in ipairs(list) do
      if e.name == selected_entry.name then idx = i; break end
    end
  end
  idx = clamp(idx + d, 1, #list)
  selected_entry = list[idx]
  if search_active then selector_hit_idx = idx end
  if idx <= dir_scroll then dir_scroll = idx - 1
  elseif idx > dir_scroll + VISIBLE_ROWS then dir_scroll = idx - VISIBLE_ROWS end
  draw()
end

-- ---------------------------------------------------------------- input
function app.on_input(ev)
  -- Key routing: any keyboard, built in, Bluetooth or CardKB
  if ev.type == "key" then
    if ev.key == nil then return end
    local nk = normalize_key(ev.key)
    if mode == "browse" and nk == "enter" then
      if selected_entry then do_open()
      else toast("Select a file first") end
      return
    end
    if mode == "browse" and not search_typing and (nk == "up" or nk == "down") then
      browse_move(nk == "up" and -1 or 1); return
    end
    if mode == "rename" then handle_rename_key(ev.key); return end
    if mode == "goto"   then handle_goto_key(ev.key);   return end
    if mode == "longview" then handle_longview_key(ev.key); return end
    if mode == "edit"   then handle_edit_key(ev.key);   return end
    if mode == "browse" and search_typing then handle_search_key(ev.key); return end
    if mode == "confirm" then
      if nk == "esc" then cancel_confirm()
      elseif nk == "enter" then do_delete_confirmed() end
      return
    end
    if mode == "closeconfirm" then
      if nk == "esc" then close_confirm_cancel()
      elseif nk == "enter" then close_confirm_save() end
      return
    end
    return
  end

  -- Without a touchscreen "down"/"up" only stand for the select key at the middle
  -- of the page, which also arrives as an "enter" key: ignore them, and let the
  -- D-pad move the selection and the caret instead of scrolling pages.
  if no_touch then
    if ev.type ~= "swipe" then return end
    if mode == "browse" and (ev.dir == "up" or ev.dir == "down") then
      browse_move(ev.dir == "up" and -1 or 1); return
    end
    if mode == "edit" and not search_typing then
      if move_caret(ev.dir, false) then ensure_caret_visible(); draw() end
      return
    end
    if mode == "longview" then
      if move_caret(ev.dir, true) then longview_rebuild(); draw() end
      return
    end
  end

  -- Swipes
  if ev.type == "swipe" then
    if mode == "edit" then
      if ev.dir == "up" then
        edit_scroll = clamp(edit_scroll + math.max(1, VISIBLE_ROWS - 1),
                            0, math.max(0, #file_lines - VISIBLE_ROWS))
      elseif ev.dir == "down" then
        edit_scroll = clamp(edit_scroll - math.max(1, VISIBLE_ROWS - 1),
                            0, math.max(0, #file_lines - VISIBLE_ROWS))
      end
      draw(); return
    elseif mode == "browse" then
      local list = visible_entries or entries
      if ev.dir == "up" then
        dir_scroll = clamp(dir_scroll + math.max(1, VISIBLE_ROWS - 1),
                           0, math.max(0, #list - VISIBLE_ROWS))
      elseif ev.dir == "down" then
        dir_scroll = clamp(dir_scroll - math.max(1, VISIBLE_ROWS - 1),
                           0, math.max(0, #list - VISIBLE_ROWS))
      end
      draw(); return
    end
  end

  -- Close confirmation dialog
  if mode == "closeconfirm" then
    if ev.type == "down" and ev.x and ev.y then
      local bw = math.floor((close_box_w - 32) / 3)
      local by = close_box_y + close_box_h - 40
      if ev.y >= by and ev.y < by + 30 then
        if ev.x >= close_box_x + 8 and ev.x < close_box_x + 8 + bw then
          close_confirm_save(); return
        elseif ev.x >= close_box_x + 12 + bw and ev.x < close_box_x + 12 + 2 * bw then
          close_confirm_discard(); return
        elseif ev.x >= close_box_x + 16 + 2 * bw and ev.x < close_box_x + 16 + 3 * bw then
          close_confirm_cancel(); return
        end
      end
    end
    return
  end

  -- Delete confirmation dialog
  if mode == "confirm" then
    if ev.type == "down" and ev.x and ev.y then
      local bw = math.floor((confirm_box_w - 30) / 2)
      local by = confirm_box_y + confirm_box_h - 40
      if ev.y >= by and ev.y < by + 30 then
        if ev.x >= confirm_box_x + 8 and ev.x < confirm_box_x + 8 + bw then
          cancel_confirm(); return
        elseif ev.x >= confirm_box_x + 16 + bw and ev.x < confirm_box_x + 16 + 2 * bw then
          do_delete_confirmed(); return
        end
      end
    end
    return
  end

  -- SaveAs / New / Rename modal dialog
  if mode == "rename" then
    if ev.type == "down" and ev.x and ev.y then
      local bw = math.floor((saveas_box_w - 30) / 2)
      local by = saveas_box_y + saveas_box_h - 40
      if ev.y >= by and ev.y < by + 30 then
        if ev.x >= saveas_box_x + 8 and ev.x < saveas_box_x + 8 + bw then
          cancel_rename(); return
        elseif ev.x >= saveas_box_x + 16 + bw and ev.x < saveas_box_x + 16 + 2 * bw then
          commit_rename(); return
        end
      end
      local field_x = saveas_box_x + 12
      local field_y = saveas_box_y + 34
      local field_w = saveas_box_w - 24
      local field_h = 28
      if ev.y >= field_y and ev.y < field_y + field_h
         and ev.x >= field_x and ev.x < field_x + field_w then
        local rel = ev.x - (field_x + 6)
        if rel < 0 then rel = 0 end
        rename_caret = clamp(math.floor(rel / 7 + 0.5) + 1, 1, #rename_buf + 1)
        draw(); return
      end
    end
    return
  end

  -- Long-view
  if mode == "longview" then
    if ev.type == "down" and ev.x and ev.y then
      local label = "Done"
      local bw = #label * 7 + 24
      local bh = 30
      local by = H - BOTTOM_H + 6 + (32 - bh) / 2
      if ev.y >= by and ev.y < by + bh
         and ev.x >= 8 and ev.x < 8 + bw then
        mode = "edit"; draw(); return
      end
      local box_y = TOP + HEADER_H + 4
      local row_h = (FONT_H[font_size] or 15) + 4
      local box_bottom = box_y + 4 + row_h * math.max(1, #long_wrap_rows) + 8
      if ev.y >= box_y and ev.y < box_bottom then
        longview_caret_hit(ev.x, ev.y)
        draw(); return
      end
    end
    return
  end

  -- Go-To dialog
  if mode == "goto" then
    if ev.type == "down" and ev.x and ev.y then
      local row_y1 = GOTO_BOX_Y + 40
      local row_y2 = GOTO_BOX_Y + 70
      local field_x = GOTO_BOX_X + 68
      local field_w = GOTO_BOX_W - 84
      if ev.y >= row_y1 and ev.y < row_y1 + 26
         and ev.x >= field_x and ev.x < field_x + field_w then
        goto_focus = "line"; draw(); return
      elseif ev.y >= row_y2 and ev.y < row_y2 + 26
         and ev.x >= field_x and ev.x < field_x + field_w then
        goto_focus = "col"; draw(); return
      end
      local bw = math.floor((GOTO_BOX_W - 30) / 2)
      local by = GOTO_BOX_Y + GOTO_BOX_H - 40
      if ev.y >= by and ev.y < by + 30 then
        if ev.x >= GOTO_BOX_X + 8 and ev.x < GOTO_BOX_X + 8 + bw then
          goto_cancel(); return
        elseif ev.x >= GOTO_BOX_X + 16 + bw and ev.x < GOTO_BOX_X + 16 + 2 * bw then
          goto_commit(); return
        end
      end
    end
    return
  end

  -- Non-down events: drag
  if ev.type ~= "down" or not ev.x or not ev.y then
    if ev.type == "drag" and ev.x and ev.y then
      local sb = scrollbar_hit(ev.x, ev.y)
      if sb then scroll_to_y(ev.y); draw(); return end
      if mode == "edit" and ev.y >= LIST_TOP + 2 and ev.y < LIST_BOTTOM then
        caret_hit(ev.x, ev.y); ensure_caret_visible(); draw()
      end
    end
    return
  end

  -- Font-size strip (edit mode only)
  if mode == "edit" then
    local xs, ws = size_strip_layout()
    if ev.y >= TOP + 3 and ev.y < TOP + HEADER_H - 3 then
      for i, sz in ipairs(FONT_SIZES) do
        if ev.x >= xs[i] and ev.x < xs[i] + ws[i] then
          if sz ~= font_size then
            font_size = sz
            edit_scroll = clamp(edit_scroll, 0,
                                math.max(0, #file_lines - VISIBLE_ROWS))
            dir_scroll = clamp(dir_scroll, 0,
                               math.max(0, #(visible_entries or entries) - VISIBLE_ROWS))
            draw()
          end
          return
        end
      end
    end
  end

  -- Header Ln/Col tap in edit mode: Go-To
  if mode == "edit" and ev.y >= TOP and ev.y < TOP + HEADER_H then
    local anchor = lncol_anchor()
    local lncol = "Ln " .. caret_line .. " Col " .. caret_col
    local w = #lncol * 7
    if ev.x >= anchor - 4 and ev.x < anchor + w + 4 then
      open_goto(); return
    elseif ev.x < anchor - 4 then
      if file_name then open_rename("rename", file_name) end
      return
    end
  end

  -- Long-line ">" marker tap
  local ml = over_marker_hit(ev.x, ev.y)
  if ml then
    long_line = ml
    caret_line = ml
    longview_rebuild()
    mode = "longview"; draw(); return
  end

  -- Scrollbar touch
  local sb = scrollbar_hit(ev.x, ev.y)
  if sb then
    if sb == "up" then
      local step = math.max(1, VISIBLE_ROWS - 1)
      if mode == "browse" then
        dir_scroll = clamp(dir_scroll - step, 0,
                           math.max(0, #(visible_entries or entries) - VISIBLE_ROWS))
      else
        edit_scroll = clamp(edit_scroll - step, 0,
                            math.max(0, #file_lines - VISIBLE_ROWS))
      end
    elseif sb == "down" then
      local step = math.max(1, VISIBLE_ROWS - 1)
      if mode == "browse" then
        dir_scroll = clamp(dir_scroll + step, 0,
                           math.max(0, #(visible_entries or entries) - VISIBLE_ROWS))
      else
        edit_scroll = clamp(edit_scroll + step, 0,
                            math.max(0, #file_lines - VISIBLE_ROWS))
      end
    else
      scroll_to_y(ev.y)
    end
    draw(); return
  end

  -- Bottom bar
  local items, by, bh, search = bottom_layout()
  if ev.y >= by and ev.y < by + bh then
    if search and ev.x >= search.x and ev.x < search.x + search.w then
      local sx, sw = search.x, search.w
      local nav = search_nav_layout(sw)
      local lt_x  = sx + nav.lt.x
      local gt_x  = sx + nav.gt.x
      local esc_x = sx + nav.esc.x
      if ev.x >= lt_x and ev.x < lt_x + nav.lt.w then
        if mode == "browse" then selector_hit_prev() else edit_search_prev() end
        return
      elseif ev.x >= gt_x and ev.x < gt_x + nav.gt.w then
        if mode == "browse" then selector_hit_next() else edit_search_next() end
        return
      elseif ev.x >= esc_x and ev.x < esc_x + nav.esc.w then
        clear_search()
        if mode == "browse" then selector_search_recompute() end
        draw(); return
      else
        open_edit_search_box(); return
      end
    end
    for _, it in ipairs(items) do
      if ev.x >= it.x and ev.x < it.x + it.w then
        local name = it.label:match("^%s*(.-)%s*$")
        if name == "Open" then do_open()
        elseif name == "Delete" then
          if selected_entry then
            open_confirm_delete(selected_entry.name)
          else
            toast("Select a file first")
          end
        elseif name == "New" then do_new()
        elseif name == "Save" then do_save()
        elseif name == "SaveAs" then do_saveas()
        elseif name == "Close" then do_close()
        end
        return
      end
    end
    return
  end

  -- Edit area tap
  if mode == "edit" and ev.y >= LIST_TOP + 2 and ev.y < LIST_BOTTOM then
    search_typing = false
    caret_hit(ev.x, ev.y); ensure_caret_visible(); draw(); return
  end

  -- Browse area tap + double-tap
  if mode == "browse" and ev.y >= LIST_TOP + 2 and ev.y < LIST_BOTTOM then
    local list = visible_entries or entries
    local vis_idx = math.floor((ev.y - (LIST_TOP + 2)) / ROW_H) + 1
    local idx = dir_scroll + vis_idx
    if idx >= 1 and idx <= #list then
      local now = (sys.millis and sys.millis()) or
                  (os and os.time and os.time() * 1000) or 0
      if last_tap_idx == idx and (now - last_tap_time) <= DOUBLE_TAP_MS then
        selected_entry = list[idx]
        last_tap_idx = nil; last_tap_time = 0
        do_open(); return
      end
      last_tap_idx = idx
      last_tap_time = now
      selected_entry = list[idx]
      if visible_entries and #visible_entries > 0 then
        for k, ve in ipairs(visible_entries) do
          if ve.name == selected_entry.name then selector_hit_idx = k; break end
        end
      end
      draw()
    end
  end
end

function app.on_open(w, h)
  W, H = w, h
  local ok, caps = pcall(sys.caps)
  no_touch = ok and type(caps) == "table" and caps.touch == false
  recalc_layout()
  entries = load_index()
  visible_entries = entries
  if #entries > 0 then selected_entry = entries[1] end
  recompute_file_sizes()
  cv = ui.canvas(W, H)
  cv:pos(0, 0)
  draw()
end

function app.on_close()
  if dirty and file_name then save_file(file_name, file_lines) end
end

return app
