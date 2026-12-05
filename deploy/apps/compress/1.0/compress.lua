----------------------------------------------------------------------------------
--
-- Compress.lua
-- A Wadamesh app to compress/decompress base64-encoded SMAZ compressed messages,
-- like those sent by the Meshcore Open Android app
--
-- Not all code was written by me. Such code is clearly separated, and the authors
-- and licenses are specified.
-- 
----------------------------------------------------------------------------------


----------------------------------------------------------------------------------
--
-- smaz.lua
-- simple compression library suitable for compressing
-- very short strings
-- https://github.com/oik741/lua-smaz
--
-- Modifications: Modified by Starfruit in order to accomodate encoding/decoding in
-- steps, which is required to meet Wadamesh's performance limitations for apps
--
-- @author Vladimir Shaykovskiy <oik741@gmail.com>
-- @license MIT
----------------------------------------------------------------------------------
local smaz_codebook = {
  " ", "the", "e", "t", "a", "of", "o", "and", "i", "n", "s", "e ", "r",
  " th", " t", "in", "he", "th", "h", "he ", "to", "\r\n", "l", "s ", "d",
  " a", "an", "er", "c", " o", "d ", "on", " of", "re", "of ", "t ", ", ",
  "is", "u", "at", "   ", "n ", "or", "which", "f", "m", "as", "it", "that",
  "\n", "was", "en", "  ", " w", "es", " an", " i", "\r", "f ", "g", "p",
  "nd", " s", "nd ", "ed ", "w", "ed", "http://", "for", "te", "ing", "y ",
  "The", " c", "ti", "r ", "his", "st", " in", "ar", "nt", ",", " to", "y",
  "ng", " h", "with", "le", "al", "to ", "b", "ou", "be", "were", " b",
  "se", "o ", "ent", "ha", "ng ", "their", "\"", "hi", "from", " f", "in ",
  "de", "ion", "me", "v", ".", "ve", "all", "re ", "ri", "ro", "is ", "co",
  "f t", "are", "ea", ". ", "her", " m", "er ", " p", "es ", "by", "they",
  "di", "ra", "ic", "not", "s, ", "d t", "at ", "ce", "la", "h ", "ne",
  "as ", "tio", "on ", "n t", "io", "we", " a ", "om", ", a", "s o", "ur",
  "li", "ll", "ch", "had", "this", "e t", "g ", "e\r\n", " wh", "ere", " co",
  "e o", "a ", "us", " d", "ss", "\n\r\n", "\r\n\r", "=\"", " be", " e",
  "s a", "ma", "one", "t t", "or ", "but", "el", "so", "l ", "e s", "s,",
  "no", "ter", " wa", "iv", "ho", "e a", " r", "hat", "s t", "ns", "ch ",
  "wh", "tr", "ut", "/", "have", "ly ", "ta", " ha", " on", "tha", "-", " l",
  "ati", "en ", "pe", " re", "there", "ass", "si", " fo", "wa", "ec", "our",
  "who", "its", "z", "fo", "rs", ">", "ot", "un", "<", "im", "th ", "nc",
  "ate", "><", "ver", "ad", " we", "ly", "ee", " n", "id", " cl", "ac", "il",
  "</", "rt", " wi", "div", "e, ", " it", "whi", " ma", "ge", "x", "e c",
  "men", ".com"
}

local smaz_reverse_codebook = {}
for i, v in ipairs(smaz_codebook) do
  smaz_reverse_codebook[i - 1] = v
end

local MAX_CODE_LEN = 7


local function find_code(needle)
  for i = 1, #smaz_codebook do
    if smaz_codebook[i] == needle then
      return i - 1
    end
  end

  return nil
end


local function compose_verbatim(verbatim)
  local output = ""
  if string.len(verbatim) > 1 then
    output = output .. string.char(255)
    output = output .. string.char(string.len(verbatim) - 1)
  else
    output = output .. string.char(254)
  end

  return output .. verbatim
end


--- Compresses the given uncompressed string
local function compress_step(data, idx, output)
  if not output then
    output = ""
  end

  if not idx then
    idx = 0
  end

  local verbatim = ""

  if not data then
    return output
  end

  local data_len = string.len(data)

  local encoded = false
  local j = MAX_CODE_LEN
  if data_len - idx < MAX_CODE_LEN then
    j = data_len - idx
  end

  while j > 0 do
    local code = find_code(string.sub(data, idx + 1, idx + j))
    if code then
      if verbatim ~= "" then
        output = output .. compose_verbatim(verbatim)
        verbatim = ""
      end

      output = output .. string.char(code)
      idx = idx + j
      encoded = true
      break
    end
    j = j - 1
  end

  if not encoded then
    verbatim = verbatim .. data:sub(idx + 1, idx + 1)
    idx = idx + 1

    if string.len(verbatim) == 256 then
      output = output .. compose_verbatim(verbatim)
      verbatim = ""
    end
  end

  if verbatim ~= "" then
    output = output .. compose_verbatim(verbatim)
  end

  return output, idx
end


--- Decompresses the given string
local function decompress_step(data, idx, output)
  if not output then
    output = ""
  end

  if not idx then
    idx = 1
  end

  local i = idx
  local code = string.byte(string.sub(data, i, i))

  -- only one byte encoded
  if code == 254 then
    if i + 1 > #data then
      return nil, nil, "Malformed data"
    end

    output = output .. string.sub(data, i + 1, i + 1)

    -- move index to next chunk
    i = i + 2

    -- more than one byte encoded
  elseif code == 255 then
    local verb_len = string.byte(string.sub(data, i + 1, i + 1))

    if i + verb_len > #data then
      return nil, nil, "Malformed data"
    end

    -- move index to first data byte(after verbatim data)
    i = i + 2
    output = output .. string.sub(data, i, i + verb_len)

    -- move index to next chunk
    i = i + verb_len + 1

    -- not encoded
  else
    output = output .. smaz_reverse_codebook[code]
    i = i + 1
  end

  return output, i, nil
end
------------------------------------------------------------------
--[[

 base64 -- v1.5.3 public domain Lua base64 encoder/decoder
 no warranty implied; use at your own risk

 Needs bit32.extract function. If not present it's implemented using BitOp
 or Lua 5.3 native bit operators. For Lua 5.1 fallbacks to pure Lua
 implementation inspired by Rici Lake's post:
   http://ricilake.blogspot.co.uk/2007/10/iterating-bits-in-lua.html

 author: Ilya Kolbin (iskolbin@gmail.com)
 url: github.com/iskolbin/lbase64

 COMPATIBILITY

 Lua 5.1+, LuaJIT

 LICENSE: MIT

--]]
local base64 = {}

local function extract(v, from, width)
  return (v >> from) & ((1 << width) - 1)
end

function base64.makeencoder(s62, s63, spad)
  local encoder = {}
  for b64code, char in pairs { [0] = 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J',
    'K', 'L', 'M', 'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y',
    'Z', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n',
    'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', '0', '1', '2',
    '3', '4', '5', '6', '7', '8', '9', s62 or '+', s63 or '/', spad or '=' } do
    encoder[b64code] = char:byte()
  end
  return encoder
end

function base64.makedecoder(s62, s63, spad)
  local decoder = {}
  for b64code, charcode in pairs(base64.makeencoder(s62, s63, spad)) do
    decoder[charcode] = b64code
  end
  return decoder
end

local DEFAULT_ENCODER = base64.makeencoder()
local DEFAULT_DECODER = base64.makedecoder()

local char, concat = string.char, table.concat

function base64.encode(str, encoder, usecaching)
  encoder = encoder or DEFAULT_ENCODER
  local t, k, n = {}, 1, #str
  local lastn = n % 3
  local cache = {}
  for i = 1, n - lastn, 3 do
    local a, b, c = str:byte(i, i + 2)
    local v = a * 0x10000 + b * 0x100 + c
    local s
    if usecaching then
      s = cache[v]
      if not s then
        s = char(encoder[extract(v, 18, 6)], encoder[extract(v, 12, 6)], encoder[extract(v, 6, 6)],
          encoder[extract(v, 0, 6)])
        cache[v] = s
      end
    else
      s = char(encoder[extract(v, 18, 6)], encoder[extract(v, 12, 6)], encoder[extract(v, 6, 6)], encoder
      [extract(v, 0, 6)])
    end
    t[k] = s
    k = k + 1
  end
  if lastn == 2 then
    local a, b = str:byte(n - 1, n)
    local v = a * 0x10000 + b * 0x100
    t[k] = char(encoder[extract(v, 18, 6)], encoder[extract(v, 12, 6)], encoder[extract(v, 6, 6)], encoder[64])
  elseif lastn == 1 then
    local v = str:byte(n) * 0x10000
    t[k] = char(encoder[extract(v, 18, 6)], encoder[extract(v, 12, 6)], encoder[64], encoder[64])
  end
  return concat(t)
end

function base64.decode(b64, decoder, usecaching)
  decoder = decoder or DEFAULT_DECODER
  local pattern = '[^%w%+%/%=]'
  if decoder then
    local s62, s63
    for charcode, b64code in pairs(decoder) do
      if b64code == 62 then
        s62 = charcode
      elseif b64code == 63 then
        s63 = charcode
      end
    end
    pattern = ('[^%%w%%%s%%%s%%=]'):format(char(s62), char(s63))
  end
  b64 = b64:gsub(pattern, '')
  local cache = usecaching and {}
  local t, k = {}, 1
  local n = #b64
  local padding = b64:sub(-2) == '==' and 2 or b64:sub(-1) == '=' and 1 or 0
  for i = 1, padding > 0 and n - 4 or n, 4 do
    local a, b, c, d = b64:byte(i, i + 3)
    local s
    if usecaching then
      local v0 = a * 0x1000000 + b * 0x10000 + c * 0x100 + d
      s = cache[v0]
      if not s then
        local v = decoder[a] * 0x40000 + decoder[b] * 0x1000 + decoder[c] * 0x40 + decoder[d]
        s = char(extract(v, 16, 8), extract(v, 8, 8), extract(v, 0, 8))
        cache[v0] = s
      end
    else
      local v = decoder[a] * 0x40000 + decoder[b] * 0x1000 + decoder[c] * 0x40 + decoder[d]
      s = char(extract(v, 16, 8), extract(v, 8, 8), extract(v, 0, 8))
    end
    t[k] = s
    k = k + 1
  end
  if padding == 1 then
    local a, b, c = b64:byte(n - 3, n - 1)
    local v = decoder[a] * 0x40000 + decoder[b] * 0x1000 + decoder[c] * 0x40
    t[k] = char(extract(v, 16, 8), extract(v, 8, 8))
  elseif padding == 2 then
    local a, b = b64:byte(n - 3, n - 2)
    local v = decoder[a] * 0x40000 + decoder[b] * 0x1000
    t[k] = char(extract(v, 16, 8))
  end
  return concat(t)
end

------------------------------------------------------------------
local app = {}

local b64encode = base64.encode
local b64decode = base64.decode
local output
local length_text
local output_string = ""

local compress_progress = ""
local to_compress = ""
local compress_idx = 0
local compressing = false

local decompress_progress = ""
local to_decompress = ""
local decompress_idx = 0
local decompressing = false


local function dummy() end

local function update_length_text(og, com, b)
  length_text:set("Original: " .. tostring(og) .. " | Compressed: " .. tostring(com) .. " | b64: " .. tostring(b))
end

local function on_press_output()
  wada.ui.input("Copy the text below", output_string, dummy, 2000)
end

local function on_press_encode()
  local function on_submit(text)
    if not text then return end
    to_compress = text
    compress_idx = 0
    compress_progress = ""
    compressing = true
  end
  wada.ui.input("Input text to compress", "", on_submit, 2000)
end

local function on_press_decode()
  local function on_submit(text)
    if not text then return end
    if string.sub(text, 1, 2) == "s:" then
      text = string.sub(text, 3)
    end
    to_decompress = b64decode(text)
    decompress_idx = 1
    decompress_progress = ""
    decompressing = true
  end
  wada.ui.input("Input text to decompress", "", on_submit, 2000)
end

function app.on_tick()
  if compressing then
    local compress_output, idx = compress_step(to_compress, compress_idx, compress_progress)
    compress_progress = compress_output
    compress_idx = idx or 0
    output:set(compress_progress)

    if compress_idx >= string.len(to_compress) then
      compressing = false
      local b64_out = b64encode(compress_progress)
      output:set(b64_out)
      output_string = "s:" .. b64_out
      update_length_text(string.len(to_compress), string.len(compress_progress), string.len(b64_out))
      on_press_output()
    end
  elseif decompressing then
    local decompress_output, idx = decompress_step(to_decompress, decompress_idx, decompress_progress)
    decompress_progress = decompress_output or ""
    decompress_idx = idx or 1
    output:set(decompress_progress)

    if idx > #to_decompress then
      decompressing = false
      output_string = decompress_progress
      update_length_text(string.len(decompress_progress), string.len(to_decompress), string.len(b64encode(to_decompress)))
      on_press_output()
    end
  end
end

function app.on_open(w, h)
  wada.ui.label("SMAZ Decompressor", 6, 4, 16, wada.ui.colors.text)
  wada.ui.button("Decompress", 6, 25, 100, 25, on_press_decode)
  wada.ui.button("Compress", 116, 25, 100, 25, on_press_encode)
  length_text = wada.ui.label("Original: 0 | Compressed: 0 | b64: 0", 6, 55, 12, wada.ui.colors.sub)
  output = wada.ui.label("Output will appear here", 6, 75, 12, wada.ui.colors.text)
  output:width(w - 3)
  wada.timer.every(33)
end

return app
