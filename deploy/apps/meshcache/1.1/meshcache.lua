-- Mesh Cache v1.1 - WADAMESH Lua app (API v1, Lua 5.4, GPL-3.0)
-- Offline GPX/LOC/CSV geocaching, radar compass, offline map, ROT13 hints,
-- multi-stages, GPS averaging, projection, geocache_visits.txt, LoRa MGC:
-- sharing, GPS-locked virtual dead drops, and RF foxhunt signal meter.
-- 1.1: on boards without touch (ThinkNode M9, T-LoRa Pager) the cursor walks the buttons
-- and lists; on the Map tab the D-pad pans and 1 to 5 open the other tabs.

local ui, sys, store, mesh = wada.ui, wada.sys, wada.store, wada.mesh
local geo, fs, timer, crypto = wada.geo, wada.fs, wada.timer, wada.crypto
local fl, abs, min, max, sqrt = math.floor, math.abs, math.min, math.max, math.sqrt
local sin, cos, rad, deg, atan = math.sin, math.cos, math.rad, math.deg, math.atan
local fmt, cat, ton, tos = string.format, table.concat, tonumber, tostring
local lbl = ui.label
local function rnd(x) return fl(x + 0.5) end

-- Theme palette (follows active WADAMESH theme, incl. e-paper)
local C = ui.colors or {}
local BG, PN, P2, BR = C.bg or 0x0B0E11, C.panel or 0x15181B, C.card or 0x1C232D, C.border or 0x2F3844
local TX, SB, AC = C.text or 0xF1F5F9, C.sub or 0x94A3B8, C.accent or 0x4F9DF7
local GD, WN, BD = C.good or 0x53C06B, C.warn or 0xE8A33D, C.bad or 0xE55353
local PU, CY, RBG, RLN = 0xB388FF, 0x39D0D8, 0x09161E, 0x1E3B4D

local E6 = 1000000
local PFX, DBF, VSF = "MGC:", "caches.txt", "geocache_visits.txt"
local TINFO = {
	T = { "Trad", GD }, M = { "Multi", WN }, U = { "Myst", AC },
	V = { "Virt", PU }, L = { "Mesh", CY },
}
local SNAME = { N = "Nano", M = "Micro", S = "Small", R = "Reg", L = "Large", O = "Other", V = "Virt" }
local TABS = { { "list", "List" }, { "hunt", "Hunt" }, { "map", "Map" }, { "info", "Info" }, { "tools", "Tools" } }
local CARDS = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }

local app = {}
local W, H, caps = 320, 204, {}
local caches, act_id, stg_i = {}, nil, 0
local opt = { imp = false, beep = false, awake = false, rla = 51477928, rlo = -1495, rset = false }
local tab, sub, flt = "list", nil, "all"
local hint_on, swiped, dirty = false, false, false
local save_ms, beep_ms, d_tmr, p_tmr = -5000, 0, nil, nil
local gps, hdg, hsrc = nil, nil, "NORTH"
local ptx, perm_err = nil, ""
local mview, mbox, mtap = nil, nil, "sel"
local mlat, mlon, mzm = 51.4779, -0.0015, 14
local rcv, rbox, fcv = nil, nil, nil
local hlbl, flbl, imp, dft = {}, {}, nil, nil
local avg = { on = false, n = 0, sl = 0, so = 0, sa = 0, nla = 0, xla = 0, nlo = 0, xlo = 0, bla = 0, blo = 0 }
local prj = { from = "gps", brg = 45, dist = 100, la = 0, lo = 0 }
local cnv = { txt = "", la = nil, lo = nil, ri = "", ro = "" }
local fox = { tgt = "", rssi = nil, snr = nil, hist = {}, n = 0 }

-- Helpers --
local function ms() return sys.millis and sys.millis() or 0 end
local function toast(s) if sys.toast then sys.toast(s) end end
local function ren() app.render() end
local function beep() if sys.beep then pcall(sys.beep) end end
local function trim(s) return tos(s or ""):match("^%s*(.-)%s*$") end
local function clp(v, a, b) return v < a and a or (v > b and b or v) end
local function san(s) return trim(tos(s or ""):gsub("[\r\n|;]+", " "):gsub("%s+", " ")) end
local function sh(s, n) s = tos(s or ""); return #s <= n and s or (n <= 1 and s:sub(1, n) or s:sub(1, n - 1) .. ".") end
local function denied(e) local l = tos(e or ""):lower(); return l:find("denied", 1, true) or l:find("perm", 1, true) end
local function cyc(arr, cur) for i, v in ipairs(arr) do if v == cur then return arr[(i % #arr) + 1] end end return arr[1] end
local function spipe(ln) local f, i = {}, 1; for s in (ln .. "|"):gmatch("([^|]*)|") do f[i] = s; i = i + 1 end return f end
local function rhex(n)
	local t, sd = {}, ms() + #caches * 131
	for i = 1, n do
		local v = sys.random and sys.random(0, 15)
		if not v then sd = (sd * 1103515245 + 12345) & 0x7FFFFFFF; v = (sd >> 16) & 15 end
		t[i] = fmt("%x", v)
	end
	return cat(t)
end
local function wrap2(s, n)
	if #s <= n then return s, nil end
	local k = s:sub(1, n):match(".*()%s")
	if k and k > n // 2 then return trim(s:sub(1, k - 1)), sh(trim(s:sub(k + 1)), n) end
	return s:sub(1, n), sh(s:sub(n + 1), n)
end

-- ROT13 per Geocaching spec ([brackets] stay literal)
local function rot13(s)
	local o, br = {}, 0
	s = tos(s or "")
	for i = 1, #s do
		local b = s:byte(i)
		if b == 91 then br = br + 1; o[i] = "["
		elseif b == 93 then br = max(0, br - 1); o[i] = "]"
		elseif br == 0 and b >= 65 and b <= 90 then o[i] = string.char(65 + (b - 52) % 26)
		elseif br == 0 and b >= 97 and b <= 122 then o[i] = string.char(97 + (b - 84) % 26)
		else o[i] = string.char(b) end
	end
	return cat(o)
end

-- Salted codeword hash: SHA-256 (12-hex) via wada.crypto, else 32-bit-safe FNV-1a (8-hex)
local function chash(id, word, fnv)
	local w = trim(word):upper()
	if w == "" then return "" end
	local p = "MGC:" .. tos(id or ""):lower() .. ":" .. w
	if not fnv and crypto and crypto.sha256 then
		local ok, d = pcall(crypto.sha256, p)
		if ok and type(d) == "string" then
			if #d == 64 and d:match("^%x+$") then return d:lower():sub(1, 12) end
			if crypto.hex then return crypto.hex(d):lower():sub(1, 12) end
			return (d:gsub(".", function(c) return fmt("%02x", c:byte()) end)):sub(1, 12)
		end
	end
	local h = 216613626
	for i = 1, #p do h = ((h ~ p:byte(i)) * 16777619) & 0x7FFFFFFF end
	return fmt("%08x", h)
end

-- Exact micro-degree (lat_e6 / lon_e6) math (32-bit Lua float safe) --
local function dec6(s)
	s = trim(s)
	local sg = 1
	if s:sub(1, 1) == "-" then sg = -1; s = s:sub(2) elseif s:sub(1, 1) == "+" then s = s:sub(2) end
	local ip, fp = s:match("^(%d+)%.(%d+)$")
	if not ip then ip, fp = s:match("^(%d+)$"), "000000" end
	if not ip then return nil end
	local cry = 0
	if #fp < 6 then fp = fp .. string.rep("0", 6 - #fp)
	elseif #fp > 6 then
		if (ton(fp:sub(7, 7)) or 0) >= 5 then cry = 1 end
		fp = fp:sub(1, 6)
	end
	return sg * (ton(ip) * E6 + ton(fp) + cry)
end

local function p1coord(s, islo)
	s = trim(s):upper():gsub("\194\176", " "):gsub("\226\128\178", " "):gsub("\226\128\179", " "):gsub("['\"]", " "):gsub("%s+", " ")
	local hm = s:match("^([NSEW])%s*") or s:match("%s*([NSEW])$")
	local sg, lim = 1, islo and 180000000 or 90000000
	if hm then if hm == "S" or hm == "W" then sg = -1 end; s = trim(s:gsub("[NSEW]", ""))
	elseif s:sub(1, 1) == "-" then sg = -1; s = trim(s:sub(2))
	elseif s:sub(1, 1) == "+" then s = trim(s:sub(2)) end
	local d, m, sc = s:match("^(%d+)%s+(%d+)%s+(%d+%.?%d*)$")
	if d then
		local dn, mn, s6 = ton(d), ton(m), dec6(sc)
		if not dn or not mn or not s6 or mn >= 60 or s6 >= 60000000 then return nil end
		local e = dn * E6 + (mn * E6 + rnd(s6 / 60)) // 60
		return e <= lim and sg * e or nil
	end
	local dm, mm = s:match("^(%d+)%s+(%d+%.?%d*)$")
	if dm then
		local dn, m6 = ton(dm), dec6(mm)
		if not dn or not m6 or m6 >= 60000000 then return nil end
		local e = dn * E6 + rnd(m6 / 60)
		return e <= lim and sg * e or nil
	end
	local e = dec6(s)
	return (e and abs(e) <= lim) and sg * abs(e) or nil
end

local function parse_ll(s)
	s = trim(s)
	local a, b = s:match("^([^,;/]+)[,;/]+([^,;/]+)$")
	if not a then
		local u = s:upper(); local pe, pn = u:find("[EW]"), u:find("[NS]")
		if pe and pn and pe > 2 then
			if pn == 1 then a, b = s:sub(1, pe - 1), s:sub(pe) else a, b = s:sub(1, pn), s:sub(pn + 1) end
		end
	end
	if not a then a, b = s:match("^([+-]?%d+%.?%d*)%s+([+-]?%d+%.?%d*)$") end
	if not a then return nil end
	local la, lo = p1coord(a, false), p1coord(b, true)
	if la and lo then return la, lo end
end

local function fdec(e) local a = abs(fl(e)); return fmt("%s%d.%06d", e < 0 and "-" or "", a // E6, a % E6) end
local function fddm1(e, p, n, pd)
	local a = abs(fl(e)); local d, mm = a // E6, fl(((a % E6) * 60 + 500) / 1000)
	if mm >= 60000 then d, mm = d + 1, 0 end
	return fmt(pd == 3 and "%s %03d°%02d.%03d'" or "%s %02d°%02d.%03d'", e < 0 and n or p, d, mm // 1000, mm % 1000)
end
local function fddm(la, lo) return fddm1(la, "N", "S", 2) .. " " .. fddm1(lo, "E", "W", 3) end

-- Exact integer-delta distance/bearing inside ~11 km (0.11m step on 32-bit Lua)
local function dbrg(a1, o1, a2, o2)
	local da, do_ = a2 - a1, o2 - o1
	if abs(da) < 100000 and abs(do_) < 150000 then
		local dy, dx = da * 0.1111949266, do_ * 0.1111949266 * cos(rad((a1 + a2) * 5e-7))
		return sqrt(dx * dx + dy * dy), (deg(atan(dx, dy)) + 360) % 360
	end
	if geo and geo.distance then return geo.distance(a1 / 1e6, o1 / 1e6, a2 / 1e6, o2 / 1e6), geo.bearing(a1 / 1e6, o1 / 1e6, a2 / 1e6, o2 / 1e6) end
	local dy, dx = da * 0.1111949266, do_ * 0.1111949266 * cos(rad((a1 + a2) * 5e-7))
	return sqrt(dx * dx + dy * dy), (deg(atan(dx, dy)) + 360) % 360
end
local function card(b) return (geo and geo.cardinal) and geo.cardinal(b) or CARDS[(fl(((b % 360) + 22.5) / 45) % 8) + 1] end
local function proj6(la, lo, brg, dm)
	local br = rad(brg); local dy, dx = dm * cos(br), dm * sin(br)
	local dla = fl(dy / 0.1111949266 + (dy >= 0 and 0.5 or -0.5))
	local dlo = fl(dx / (0.1111949266 * max(0.01, cos(rad(la / 1e6)))) + (dx >= 0 and 0.5 or -0.5))
	local nl = lo + dlo
	if nl > 180000000 then nl = nl - 360000000 elseif nl < -180000000 then nl = nl + 360000000 end
	return clp(la + dla, -90000000, 90000000), nl
end
local function fdist(m, cmp)
	if not m then return "--" end
	if opt.imp then
		local ft = m * 3.28084
		if ft < 1000 then return fmt("%dft", rnd(ft)) end
		local mi = m / 1609.344; return fmt(mi < 10 and "%.2fmi" or "%.1fmi", mi)
	end
	if m < 10 and not cmp then return fmt("%.1f m", m) end
	if m < 1000 then return fmt(cmp and "%dm" or "%d m", rnd(m)) end
	local k = m / 1000
	return k < 10 and fmt(cmp and "%.1fkm" or "%.2f km", k) or fmt(cmp and "%dkm" or "%.1f km", cmp and rnd(k) or k)
end
local function utc_iso()
	if sys.datetime then
		local ok, d = pcall(sys.datetime)
		if ok and type(d) == "table" and d.year then return fmt("%04d-%02d-%02dT%02d:%02dZ", d.year, d.month or 1, d.day or 1, d.hour or 0, d.min or 0)
		elseif ok and type(d) == "string" and #d >= 10 then return d:sub(1, 16):gsub(" ", "T") .. "Z" end
	end
	return (gps and type(gps.time) == "string" and #gps.time >= 10) and gps.time or "2026-12-05T12:00Z"
end

-- Live GPS & Heading --
local function to6(r)
	local la = fl(r.lat_e6 or ((r.lat or 0) * 1e6 + 0.5))
	local lo = fl(r.lon_e6 or ((r.lon or 0) * 1e6 + 0.5))
	if la ~= 0 or lo ~= 0 then return la, lo end
end
local function read_gps()
	local g = nil
	if sys.gps then
		local ok, r = pcall(sys.gps)
		if ok and type(r) == "table" and (r.lat_e6 or r.lat) then
			local la, lo = to6(r)
			if la then g = { la = la, lo = lo, sats = r.sats or 0, alt = r.alt_m or r.alt or 0, spd = r.speed_kmh or 0, crs = r.course, time = r.time } end
		end
	end
	gps, hdg, hsrc = g, nil, "NORTH"
	if caps.compass and sys.compass then
		local ok, cv = pcall(sys.compass)
		if ok and type(cv) == "table" and cv.x and cv.y then hdg, hsrc = (deg(atan(cv.y, cv.x)) + 360) % 360, "MAG" end
	end
	if not hdg and g and g.crs and g.spd >= 1.5 then hdg, hsrc = g.crs % 360, "COG" end
end
local function mypos()
	if gps then return gps.la, gps.lo, true end
	if not opt.rset and mesh and mesh.self then
		local ok, me = pcall(mesh.self)
		if ok and type(me) == "table" then local la, lo = to6(me); if la then opt.rla, opt.rlo = la, lo end end
	end
	return opt.rla, opt.rlo, false
end

-- Cache DB & Persistence (wada.fs + wada.store fallback) --
local function findc(id)
	if not id then return nil end
	local u = tos(id):upper()
	for i, c in ipairs(caches) do if c.id:upper() == u then return c, i end end
end
local function curc()
	local c = findc(act_id)
	if c then return c end
	if #caches > 0 then act_id, stg_i = caches[1].id, 0; return caches[1] end
end
local function tgtpos(c)
	local s = stg_i > 0 and c.st and c.st[stg_i]
	return s and s.la or c.la, s and s.lo or c.lo, s and s.nm or c.nm
end
local function mkc(t)
	return {
		id = san(t.id or ("MC" .. rhex(4))):upper():sub(1, 10),
		nm = san(t.nm or "Unnamed"):sub(1, 36),
		la = fl(t.la or 0), lo = fl(t.lo or 0),
		ct = TINFO[t.ct] and t.ct or "T", sz = SNAME[t.sz] and t.sz or "S",
		df = clp(fl((t.df or 15) + 0.5), 10, 50), tr = clp(fl((t.tr or 15) + 0.5), 10, 50),
		st_ = (t.st_ and t.st_ ~= "") and t.st_ or "todo",
		ht = san(t.ht or ""):sub(1, 90), ds = san(t.ds or ""):sub(1, 140),
		hx = trim(t.hx or ""):lower():sub(1, 12), vf = t.vf == true,
		um = fl(t.um or 0), ul = t.ul == true,
		ow = san(t.ow or ""):sub(1, 18), nt = san(t.nt or ""):sub(1, 80),
		fn = fl(t.fn or 0), st = t.st or {},
	}
end
local function upsert(nc)
	local ex, ix = findc(nc.id)
	if ex then
		nc.st_, nc.nt, nc.vf, nc.ul = ex.st_, ex.nt, ex.vf or nc.vf, ex.ul or nc.ul
		if #nc.st == 0 and #ex.st > 0 then nc.st = ex.st end
		caches[ix] = nc; return false
	end
	if #caches >= 120 then
		local ev = #caches
		for i = #caches, 1, -1 do if caches[i].st_ == "found" then ev = i; break end end
		table.remove(caches, ev)
	end
	caches[#caches + 1] = nc; return true
end
local function save_opt()
	if store and store.set then
		pcall(store.set, "mcs", fmt("%d,%d,%d,%d,%d,%d,%s", opt.imp and 1 or 0, opt.beep and 1 or 0,
			opt.awake and 1 or 0, opt.rset and 1 or 0, fl(opt.rla), fl(opt.rlo), san(act_id or ""):sub(1, 10)))
	end
end
local function flush()
	if not dirty then return end
	save_opt()
	if fs and fs.write then
		local dt = ms() - save_ms
		if dt < 1100 and timer and timer.after then
			if not d_tmr then d_tmr = timer.after(1150 - dt, function() d_tmr = nil; flush() end) end
			return
		end
		local ls = {}
		for _, c in ipairs(caches) do
			local st = {}
			for i = 1, min(6, #c.st) do st[i] = san(c.st[i].nm):gsub("[,~]", ""):sub(1, 12) .. "," .. c.st[i].la .. "," .. c.st[i].lo end
			ls[#ls + 1] = cat({ c.id, c.nm, c.la, c.lo, c.ct, c.sz, c.df, c.tr, c.st_, c.ht, c.ds, c.hx,
				c.vf and 1 or 0, c.um, c.ul and 1 or 0, c.ow, c.nt, c.fn, cat(st, "~") }, "|")
		end
		local d = cat(ls, "\n")
		while #d > 31500 and #ls > 1 do table.remove(ls); d = cat(ls, "\n") end
		local ok, err = fs.write(DBF, d)
		if ok then dirty, save_ms = false, ms()
		elseif err == "too fast" and timer and timer.after and not d_tmr then
			d_tmr = timer.after(1200, function() d_tmr = nil; flush() end)
		end
		return
	end
	if store and store.set then
		local n = min(6, #caches); pcall(store.set, "mcn", tos(n))
		for i = 1, n do
			local c = caches[i]
			pcall(store.set, "mc" .. i, cat({ c.id:sub(1, 8), c.nm:sub(1, 18), c.la, c.lo, c.ct, c.sz,
				c.df, c.tr, c.st_:sub(1, 1), c.ht:sub(1, 30), c.hx, (c.vf and 1 or 0) + (c.ul and 2 or 0), c.um }, "|"):sub(1, 175))
		end
		dirty = false
	end
end
local function mark() dirty = true; flush() end

local function load_db()
	caches = {}
	if store and store.get then
		local a, b, aw, rs, rl, ro, ai = tos(store.get("mcs", "")):match("^(%d),(%d),(%d),(%d),([+-]?%d+),([+-]?%d+),(.*)$")
		if a then
			opt.imp, opt.beep, opt.awake, opt.rset = a == "1", b == "1", aw == "1", rs == "1"
			opt.rla, opt.rlo = ton(rl) or opt.rla, ton(ro) or opt.rlo
			if ai ~= "" then act_id = ai end
		end
	end
	if fs and fs.read then
		local d = fs.read(DBF)
		if type(d) == "string" and #d > 0 then
			for ln in d:gmatch("[^\r\n]+") do
				local f = spipe(ln); local la, lo = ton(f[3]), ton(f[4])
				if f[1] ~= "" and la and lo then
					local st = {}
					for tk in tos(f[19] or ""):gmatch("[^~]+") do
						local nm, sa, so = tk:match("^([^,]+),([+-]?%d+),([+-]?%d+)$")
						if nm then st[#st + 1] = { nm = nm, la = ton(sa), lo = ton(so) } end
					end
					caches[#caches + 1] = mkc({ id = f[1], nm = f[2], la = la, lo = lo, ct = f[5], sz = f[6],
						df = ton(f[7]), tr = ton(f[8]), st_ = f[9], ht = f[10], ds = f[11], hx = f[12],
						vf = f[13] == "1", um = ton(f[14]), ul = f[15] == "1", ow = f[16], nt = f[17], fn = ton(f[18]), st = st })
				end
			end
			return
		end
	end
	if store and store.get then
		local sm = { t = "todo", f = "found", d = "dnf", m = "maint" }
		for i = 1, min(6, ton(store.get("mcn", "0")) or 0) do
			local f = spipe(tos(store.get("mc" .. i, ""))); local la, lo = ton(f[3]), ton(f[4])
			if f[1] ~= "" and la and lo then
				local fl = ton(f[12]) or 0
				caches[#caches + 1] = mkc({ id = f[1], nm = f[2], la = la, lo = lo, ct = f[5], sz = f[6],
					df = ton(f[7]), tr = ton(f[8]), st_ = sm[f[9]] or "todo", ht = f[10], hx = f[11],
					vf = (fl & 1) ~= 0, ul = (fl & 2) ~= 0, um = ton(f[13]) or 0 })
			end
		end
	end
end

local function add_visit(code, lt, note)
	if not fs then return false end
	local row = fmt('%s,%s,%s,"%s"\n', code, utc_iso(), lt, tos(note or ""):gsub('"', "'"):gsub("[\r\n]+", " "))
	if fs.append and fs.append(VSF, row) then return true end
	if fs.read and fs.write then
		local c = fs.read(VSF) or ""; if #c + #row > 31500 then c = c:sub(#c - 28000) end
		return fs.write(VSF, c .. row) == true
	end
end

local function load_demo()
	read_gps(); local la, lo = mypos()
	local a1, o1 = proj6(la, lo, 52, 165); local a2, o2 = proj6(la, lo, 148, 540)
	local a3, o3 = proj6(la, lo, 295, 1180); local sa, so = proj6(a2, o2, 110, 95)
	upsert(mkc({ id = "GC9M1A", nm = "Old Pier Post", la = a1, lo = o1, ct = "T", sz = "S", df = 20, tr = 15,
		ht = rot13("Magnetic under [north] iron bolt"), ds = "Clip-lock box beside the lookout bench. BYOP.", ow = "CoastHiker" }))
	upsert(mkc({ id = "MC4F2B", nm = "Pine Ridge Mesh Box", la = a2, lo = o2, ct = "L", sz = "R", df = 25, tr = 30,
		ht = rot13("Hollow cedar stump behind moss"), ds = "Community LoRa cache. Word in lid (demo: LORA42).",
		hx = chash("MC4F2B", "LORA42"), ow = "G0MSH", st = { { nm = "Parking", la = sa, lo = so } } }))
	upsert(mkc({ id = "MC7D09", nm = "Signal Hill Drop", la = a3, lo = o3, ct = "V", sz = "V", df = 15, tr = 25,
		ht = rot13("Stand beside the trig pillar"), ds = rot13("Congrats! Virtual FTF key: RIDGE-869"), um = 25, ow = "MeshOps" }))
	act_id, stg_i = "GC9M1A", 0; mark(); toast("Loaded 3 demo caches")
end

-- Chunked GPX / LOC / CSV Importer --
local function xtag(b, t)
	local v = b:match("<" .. t .. "[^>]*>(.-)</" .. t .. ">")
	if not v then return nil end
	v = v:gsub("<!%[CDATA%[(.-)%]%]>", "%1"):gsub("<[^>]+>", " ")
			 :gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"')
			 :gsub("&apos;", "'"):gsub("&#39;", "'"):gsub("&nbsp;", " ")
	return san(v)
end
local function mtype(s)
	local l = tos(s or ""):lower()
	if l:find("multi", 1, true) then return "M" end
	if l:find("unknown", 1, true) or l:find("mystery", 1, true) or l:find("puzzle", 1, true) then return "U" end
	if l:find("virtual", 1, true) or l:find("earth", 1, true) then return "V" end
	return l:find("mesh", 1, true) and "L" or "T"
end
local function msize(s)
	local l = tos(s or ""):lower()
	for _, p in ipairs({ { "nano", "N" }, { "micro", "M" }, { "small", "S" }, { "regular", "R" }, { "large", "L" }, { "virtual", "V" } }) do
		if l:find(p[1], 1, true) then return p[2] end
	end
	return "O"
end
local function pgpx(b)
	local la, lo = dec6(b:match('lat=["\']([^"\']+)["\']') or ""), dec6(b:match('lon=["\']([^"\']+)["\']') or "")
	if not la or not lo then return nil end
	local function g(t) return xtag(b, "groundspeak:" .. t) end
	local cd, ds = xtag(b, "name") or ("WP" .. rhex(4)), g("short_description") or ""
	if #ds < 10 then local ld = g("long_description") or xtag(b, "cmt") or xtag(b, "desc") or ""; if #ld > #ds then ds = ld end end
	local hr = g("encoded_hints") or ""
	return mkc({ id = cd, nm = g("name") or xtag(b, "urlname") or xtag(b, "desc") or cd, la = la, lo = lo,
		ct = mtype(g("type") or xtag(b, "type")), sz = msize(g("container") or "Small"),
		df = fl((ton(g("difficulty") or "1.5") or 1.5) * 10 + 0.5),
		tr = fl((ton(g("terrain") or "1.5") or 1.5) * 10 + 0.5),
		st_ = (xtag(b, "sym") or ""):lower():find("found", 1, true) and "found" or "todo",
		ht = hr ~= "" and rot13(hr) or "", ds = ds, ow = g("owner") or g("placed_by") or "" })
end
local function ploc(b)
	local la, lo = dec6(b:match('lat=["\']([^"\']+)["\']') or ""), dec6(b:match('lon=["\']([^"\']+)["\']') or "")
	if not la or not lo then return nil end
	local id = b:match('<name[^>]*id=["\']([^"\']+)["\']') or ("LC" .. rhex(4))
	return mkc({ id = id, nm = (xtag(b, "name") or id):gsub("%s+by%s+.-$", ""), la = la, lo = lo })
end
local function pcsv(ln)
	local cs, cur, iq = {}, {}, false
	for i = 1, #ln do
		local c = ln:sub(i, i)
		if c == '"' then iq = not iq
		elseif c == "," and not iq then cs[#cs + 1] = trim(cat(cur)); cur = {}
		else cur[#cur + 1] = c end
	end
	cs[#cs + 1] = trim(cat(cur))
	local la, lo = #cs >= 4 and dec6(cs[3]), #cs >= 4 and dec6(cs[4])
	if not la or not lo then return nil end
	return mkc({ id = cs[1], nm = cs[2], la = la, lo = lo, ct = mtype(cs[5]), sz = msize(cs[6]),
		df = fl((ton(cs[7]) or 1.5) * 10 + 0.5), tr = fl((ton(cs[8]) or 1.5) * 10 + 0.5),
		ht = (cs[9] or "") ~= "" and rot13(cs[9]) or "", ds = cs[10] or "" })
end
local function step_imp()
	local s = imp; if not s or s.done then return end
	if not fs or not fs.read then s.done = true; ren(); return end
	local ch, tot = fs.read(s.file, s.off, 3072)
	if type(ch) == "string" and #ch > 0 then s.buf, s.off, s.tot = s.buf .. ch, s.off + #ch, tot or s.tot else s.eof = true end
	local function rec(c) if c then if upsert(c) then s.add = s.add + 1 else s.upd = s.upd + 1 end end end
	local n = 0
	if s.fmt ~= "csv" then
		local g = s.fmt == "gpx"
		local pat, fn = g and "<wpt[%s>].-</wpt>" or "<waypoint>.-</waypoint>", g and pgpx or ploc
		while n < 10 do
			local a, b = s.buf:find(pat); if not a then break end
			rec(fn(s.buf:sub(a, b))); s.buf = s.buf:sub(b + 1); n = n + 1
		end
		if #s.buf > 10000 then local k = s.buf:find(g and "<wpt[%s>]" or "<waypoint>"); s.buf = k and s.buf:sub(k) or s.buf:sub(-512) end
	else
		while n < 25 do
			local nl = s.buf:find("\n", 1, true)
			if not nl then if s.eof and #trim(s.buf) > 0 then rec(pcsv(s.buf)); s.buf = "" end; break end
			rec(pcsv(s.buf:sub(1, nl - 1):gsub("\r$", ""))); s.buf = s.buf:sub(nl + 1); n = n + 1
		end
	end
	local endtag = s.fmt == "gpx" and "</wpt>" or (s.fmt == "loc" and "</waypoint>" or "\n")
	if (not s.eof and (s.tot == 0 or s.off < s.tot)) or s.buf:find(endtag, 1, true) then
		if timer and timer.after then timer.after(20, step_imp); if sub == "import" then ren() end else step_imp() end
		return
	end
	s.done = true; mark(); toast(fmt("Imported +%d / upd %d", s.add, s.upd)); ren()
end

-- LoRa MGC: Wire Protocol (<= 180 chars) --
local function mk_wire(c)
	local nm = san(c.nm):sub(1, 24)
	if c.ct == "V" and c.um > 0 then
		local h = fmt("%s%s:VR:%d,%d:%d:", PFX, c.id, c.la, c.lo, c.um)
		return h .. nm .. "|" .. san(c.ds):sub(1, max(0, 178 - #h - #nm - 1))
	end
	local h = fmt("%s%s:ADD:%d,%d:%s:%d/%d:%s:", PFX, c.id, c.la, c.lo, c.ct, c.df, c.tr, c.sz)
	return h .. nm .. "|" .. san(c.ht):sub(1, max(0, 178 - #h - #nm - #c.hx - 2)) .. "|" .. c.hx
end
local function send_w(kind, tgt, w)
	if #w > 180 then w = w:sub(1, 180) end
	local fn = kind == "ch" and (mesh and mesh.send) or (mesh and mesh.send_dm)
	if not fn then toast("LoRa TX unavailable"); return false end
	local ok, err, ws = fn(tgt, w)
	if ok then ptx = nil; toast("Sent -> " .. (kind == "ch" and "#" .. tgt or tgt)); return true end
	ptx = { k = kind, t = tgt, w = w }
	if denied(err) then perm_err, sub = tos(err), "permhelp"; ren(); return false end
	if err == "rate limited" and ws then toast("Rate limit: wait " .. tos(ws) .. "s")
	elseif err == "too fast" then toast("Wait 5s, tap Resend")
	elseif err == "duplicate" then ptx = nil; toast("Already sent recently")
	else toast("TX err: " .. tos(err)) end
	return false
end
local function rx_wire(snd, text, man)
	text = trim(text); if text:sub(1, #PFX) ~= PFX then return false end
	local id, cmd, arg = text:sub(#PFX + 1):match("^([%w_-]+):([A-Z]+):?(.*)$")
	if not id then return false end
	id = id:upper():sub(1, 10)
	if cmd == "ADD" then
		local la, lo, ct, df, tr, sz, r = arg:match("^([+-]?%d+),([+-]?%d+):([A-Z]):(%d+)/(%d+):([A-Z]):(.*)$")
		if not la then return false end
		local f = spipe(r)
		local nc = mkc({ id = id, nm = f[1] ~= "" and f[1] or id, la = ton(la), lo = ton(lo), ct = TINFO[ct] and ct or "L",
			df = ton(df) or 20, tr = ton(tr) or 20, sz = sz, ht = f[2] or "", hx = f[3] or "", ow = snd or "Mesh" })
		local ad = upsert(nc); if not act_id then act_id = nc.id end
		mark(); beep(); toast((ad and "New: " or "Upd: ") .. sh(nc.nm, 16)); ren(); return true
	elseif cmd == "VR" then
		local la, lo, rm, r = arg:match("^([+-]?%d+),([+-]?%d+):(%d+):(.*)$"); if not la then return false end
		local f = spipe(r)
		local nc = mkc({ id = id, nm = f[1] ~= "" and f[1] or id, la = ton(la), lo = ton(lo), ct = "V", sz = "V",
			um = clp(ton(rm) or 20, 5, 500), ds = f[2] or "", ow = snd or "Mesh" })
		upsert(nc); if not act_id then act_id = nc.id end
		mark(); beep(); toast("Dead-drop: " .. sh(nc.nm, 16)); ren(); return true
	elseif cmd == "FND" or cmd == "DNF" then
		local c = findc(id); if not c then return false end
		if cmd == "FND" then
			local pr, nt = arg:match("^([^:]*):?(.*)$")
			local tg = c.hx ~= "" and ((pr and pr:lower() == c.hx) and " [OK]" or " [?]") or ""
			c.fn, c.nt = c.fn + 1, san((snd or "Peer") .. tg .. ": " .. (nt or "Found")):sub(1, 80)
			toast((snd or "Peer") .. " found " .. id .. tg)
		else
			c.nt = san((snd or "Peer") .. " DNF: " .. arg):sub(1, 80); toast((snd or "Peer") .. " DNF " .. id)
		end
		mark(); beep(); if not man then ren() end; return true
	end
	return false
end

-- Unlocks & GPS Averaging --
local function chk_unlock()
	if not gps then return end
	local ch = false
	for _, c in ipairs(caches) do
		if c.ct == "V" and c.um > 0 and not c.ul and dbrg(gps.la, gps.lo, c.la, c.lo) <= c.um then
			c.ul, ch = true, true; beep(); toast("UNLOCKED: " .. sh(c.nm, 15) .. "!")
		end
	end
	if ch then mark() end
end
local function push_avg()
	if not avg.on or not gps or avg.n >= 120 then if avg.n >= 120 then avg.on = false end return end
	local la, lo = gps.la, gps.lo
	if avg.n == 0 then avg.bla, avg.blo, avg.nla, avg.xla, avg.nlo, avg.xlo = la, lo, la, la, lo, lo end
	avg.n, avg.sl, avg.so, avg.sa = avg.n + 1, avg.sl + la - avg.bla, avg.so + lo - avg.blo, avg.sa + gps.alt
	if la < avg.nla then avg.nla = la elseif la > avg.xla then avg.xla = la end
	if lo < avg.nlo then avg.nlo = lo elseif lo > avg.xlo then avg.xlo = lo end
end
local function avg_res()
	if avg.n == 0 then return nil end
	return avg.bla + rnd(avg.sl / avg.n), avg.blo + rnd(avg.so / avg.n),
				 rnd(avg.sa / avg.n), dbrg(avg.nla, avg.nlo, avg.xla, avg.xlo) * 0.5
end

-- UI Helpers (verified WADAMESH SDK v1 signatures) --
local function clmap() if mview then pcall(function() mview:close() end); mview = nil end mbox = nil end
local function pnl(x, y, w, h, c, r) if ui.panel then ui.panel(x, y, w, h, c or PN, r or 4) end end
local function btn(t, x, y, w, h, bg, br, fg, cb)
	local b = ui.button(t, x, y, w, h, cb)
	if b.bg then b:bg(bg or PN, br or BR) end
	if fg and b.color then b:color(fg) end
	return b
end
local function pb(t, x, y, w, h, br, fg, cb) return btn(t, x, y, w, h, PN, br or BR, fg or TX, cb) end
local function hdr(t, c, bcb) lbl(t, 6, 5, 14, c or AC, true); pb("Back", W - 56, 3, 52, 20, BR, TX, bcb or function() sub = nil; ren() end) end
local function ask(t, v, mx, cb) if ui.input then ui.input(t, v or "", cb, mx or 80) else toast("No input") end end
local function paste_mgc() ask("Paste MGC:... message", "", 180, function(t) if t and trim(t) ~= "" and not rx_wire("Manual", t, true) then toast("Invalid MGC:") end end) end
local function mkdft(id, nm, la, lo, ct) return { ed = false, id = id or "MC" .. rhex(4):upper(), nm = nm or "New Cache", la = la, lo = lo, ct = ct or "L", sz = "S", df = 20, tr = 20, hp = "", ds = "", wd = "", um = 0 } end
local function pcol(d) return not d and SB or (d <= 8 and GD or (d <= 25 and 0x7EE787 or (d <= 60 and WN or (d <= 200 and CY or AC)))) end
local function pol(cx, cy, r, a) return rnd(cx + r * sin(a)), rnd(cy - r * cos(a)) end
local function ring(cv, cx, cy, r, c, sg)
	local px, py = cx, cy - r
	for i = 1, sg do
		local nx, ny = pol(cx, cy, r, i / sg * 6.2831853)
		cv:line(px, py, nx, ny, c, 1); px, py = nx, ny
	end
end

-- Canvases: Compass Radar, Foxhunt Sparkline, Map Fallback --
local function draw_radar()
	if not rcv or not rbox then return end
	local cv, rw, rh = rcv, rbox.w, rbox.h
	cv:fill(RBG); cv:rect(0, 0, rw, rh, BR, false)
	local cx, cy, R = rw >> 1, rh >> 1, max(24, (min(rw, rh) >> 1) - 13)
	local ua, uo, fx = mypos(); local c, dm, brg = curc(), nil, 0
	if c then local ta, to = tgtpos(c); dm, brg = dbrg(ua, uo, ta, to) end
	local hd = hdg or 0
	ring(cv, cx, cy, fl(R * 0.35), RLN, 20); ring(cv, cx, cy, fl(R * 0.68), RLN, 28); ring(cv, cx, cy, R, 0x2F556B, 36)
	cv:line(cx - R, cy, cx + R, cy, RLN, 1); cv:line(cx, cy - R, cx, cy + R, RLN, 1)
	if dm then
		local pc, st, ar = pcol(dm), max(2, fl(clp(1 - dm / 250, 0.06, 1) * 36)), R + 3
		local px, py = cx, cy - ar
		for i = 1, st do
			local a = i / 36 * 6.2831853
			local nx, ny = fl(cx + ar * sin(a) + 0.5), fl(cy - ar * cos(a) + 0.5)
			cv:line(px, py, nx, ny, pc, 2); px, py = nx, ny
		end
	end
	for d0 = 0, 330, 30 do
		local a, ic = rad(d0 - hd), d0 % 90 == 0
		local x0, y0 = pol(cx, cy, ic and R - 6 or R - 3, a)
		local x1, y1 = pol(cx, cy, R, a)
		cv:line(x0, y0, x1, y1, d0 == 0 and BD or (ic and SB or RLN), ic and 2 or 1)
	end
	for _, cp in ipairs({ { 0, "N", BD }, { 90, "E", SB }, { 180, "S", SB }, { 270, "W", SB } }) do
		local lx, ly = pol(cx, cy, R + 8, rad(cp[1] - hd))
		cv:text(clp(lx - 3, 1, rw - 8), clp(ly - 5, 0, rh - 11), cp[2], cp[3], 12)
	end
	local sc = dm and clp(dm * 1.4, 50, 2000) or 500
	for _, oc in ipairs(caches) do
		if not c or oc.id ~= c.id then
			local od, ob = dbrg(ua, uo, oc.la, oc.lo)
			if od <= sc then
				local bx, by = pol(cx, cy, od / sc * (R - 6), rad(ob - hd))
				cv:rect(bx - 2, by - 2, 4, 4, oc.st_ == "found" and GD or TINFO[oc.ct][2], true)
			end
		end
	end
	if c and dm then
		local pc = pcol(dm)
		if dm <= 6 then
			ring(cv, cx, cy, 15, GD, 20); ring(cv, cx, cy, 9, 0x7EE787, 16); cv:text(cx - 9, cy - 5, "GZ!", GD, 12)
		else
			local ta, wr = rad(brg - hd), fl(R * 0.3)
			local tx, ty = pol(cx, cy, R - 8, ta)
			local bx, by = pol(cx, cy, -fl(R * 0.34), ta)
			local lx, ly = pol(cx, cy, wr, ta - 2.35)
			local rx, ry = pol(cx, cy, wr, ta + 2.35)
			cv:line(bx, by, tx, ty, pc, 2); cv:line(tx, ty, lx, ly, pc, 2); cv:line(tx, ty, rx, ry, pc, 2)
			cv:line(lx, ly, cx, cy, pc, 2); cv:line(rx, ry, cx, cy, pc, 2)
			local px, py = pol(cx, cy, clp(dm / sc * (R - 8), 10, R - 4), ta)
			cv:rect(px - 3, py - 3, 6, 6, WN, true)
		end
	end
	cv:rect(cx - 2, cy - 2, 5, 5, fx and CY or WN, true)
	cv:text(3, rh - 12, fdist(sc, true), SB, 12)
	local hm = hsrc == "NORTH" and "N-UP" or hsrc
	cv:text(rw - (#hm * 6 + 4), 2, hm, hsrc == "NORTH" and SB or GD, 12)
end

local function ref_hunt()
	if tab ~= "hunt" or sub then return end
	draw_radar(); local c = curc(); if not c then return end
	local ua, uo, fx = mypos(); local ta, to = tgtpos(c); local dm, brg = dbrg(ua, uo, ta, to)
	if hlbl.d then hlbl.d:set(fdist(dm)); if hlbl.d.color then hlbl.d:color(pcol(dm)) end end
	local z = dm <= 8 and " AT GZ!" or (dm <= 25 and " HOT!" or (dm <= 60 and " WARM" or ""))
	if hlbl.b then hlbl.b:set(fmt("%03d° %s%s", rnd(brg) % 360, card(brg), z)) end
	if hlbl.g then hlbl.g:set(fx and fmt("GPS %ds | %dm", gps.sats, fl(gps.alt)) or "NO FIX (ref)"); if hlbl.g.color then hlbl.g:color(fx and GD or WN) end end
end

local function rcol(v) return v >= -70 and GD or (v >= -95 and WN or (v >= -112 and CY or BD)) end
local function draw_fox()
	if not fcv then return end
	local cw, bw = min(480, W - 8), min(480, W - 8) - 8
	fcv:fill(RBG); fcv:rect(0, 0, cw, 64, BR, false)
	fcv:rect(4, 4, bw, 14, PN, true); fcv:rect(4, 4, bw, 14, BR, false)
	if fox.rssi then
		local fc = rcol(fox.rssi)
		local fw = max(2, fl((bw - 2) * clp((fox.rssi + 130) / 90, 0.04, 1)))
		fcv:rect(5, 5, fw, 12, fc, true)
		fcv:text(8, 5, fmt("RSSI %d dBm  SNR %s", fl(fox.rssi), fox.snr and fmt("%.1f", fox.snr) or "--"), (fox.rssi >= -95 and fw > 130) and BG or TX, 12)
	else fcv:text(8, 5, "Waiting for beacon packet...", SB, 12) end
	fcv:line(4, 60, 4 + bw, 60, RLN, 1); fcv:line(4, 41, 4 + bw, 41, RLN, 1)
	local n, stp, x = #fox.hist, max(3, fl(bw / 32)), 5
	for i = max(1, n - 31), n do
		local v = fox.hist[i]; local hh = max(2, fl(38 * clp((v + 130) / 90, 0.06, 1)))
		fcv:rect(x, 60 - hh, max(2, stp - 1), hh, rcol(v), true); x = x + stp
	end
end

local function ref_map()
	if not mview then return end
	mview:center(mlat, mlon, mzm); mview:clear()
	local ua, uo = mypos(); local act = curc()
	if act then local ta, to = tgtpos(act); mview:line(ua / 1e6, uo / 1e6, ta / 1e6, to / 1e6, WN, 2) end
	for _, c in ipairs(caches) do
		local ia = act and act.id == c.id
		mview:marker(c.la / 1e6, c.lo / 1e6, ia and WN or (c.st_ == "found" and GD or (c.st_ == "dnf" and BD or TINFO[c.ct][2])), ia and 11 or 7)
		if ia then for _, s in ipairs(c.st) do mview:line(c.la / 1e6, c.lo / 1e6, s.la / 1e6, s.lo / 1e6, SB, 1); mview:marker(s.la / 1e6, s.lo / 1e6, PU, 6) end end
	end
	mview:marker(ua / 1e6, uo / 1e6, CY, 9)
end
local function fit_map()
	local ua, uo = mypos(); local act = curc()
	if not act then mlat, mlon, mzm = ua / 1e6, uo / 1e6, 14; return end
	local ta, to = tgtpos(act); mlat, mlon = (ua + ta) * 5e-7, (uo + to) * 5e-7
	local d = dbrg(ua, uo, ta, to)
	mzm = d < 180 and 17 or (d < 450 and 16 or (d < 1100 and 15 or (d < 2800 and 14 or (d < 7000 and 13 or (d < 18000 and 11 or 9)))))
end

-- Sub-screens --
local function build_sub()
	local bw, b3 = (W - 10) // 2, (W - 14) // 3
	if sub == "permhelp" then
		pnl(6, 8, W - 12, H - 16, PN, 6); lbl("Mesh Permissions Needed", 14, 16, 14, WN, true)
		lbl("Blocked LoRa TX (" .. sh(perm_err, 18) .. ").", 14, 38, 12, SB)
		local ls = ui.list(12, 56, W - 24, H - 102)
		ls:add("1. Settings > App permissions"); ls:add("2. Select Mesh Cache")
		ls:add("3. ON: Send/read DM or Channel"); ls:add("Offline GPX & GPS need 0 perms"); ls:color(4, GD)
		btn("Back", 14, H - 38, W - 28, 25, AC, AC, BG, function() sub = nil; ren() end)

	elseif sub == "add" then
		if not dft then local la, lo = mypos(); dft = mkdft(nil, "New Cache", la, lo, "L") end
		hdr(dft.ed and ("Edit " .. dft.id) or "Add / Hide Cache", AC, function() dft, sub = nil, nil; ren() end)
		pb("Name: " .. sh(dft.nm, 26), 4, 27, W - 8, 22, BR, TX, function() ask("Cache name", dft.nm, 40, function(t) if t and trim(t) ~= "" then dft.nm = san(t):sub(1, 36) end ren() end) end)
		pb(fddm(dft.la, dft.lo), 4, 52, W - 78, 22, BR, TX, function() ask("Coords (DDM/DMS/DD)", fdec(dft.la) .. ", " .. fdec(dft.lo), 64, function(t) local a, o = parse_ll(t or ""); if a then dft.la, dft.lo = a, o else toast("Bad coords") end ren() end) end)
		pb("Use GPS", W - 72, 52, 68, 22, GD, GD, function() read_gps(); local a, o, f = mypos(); dft.la, dft.lo = a, o; toast(f and "Stamped GPS!" or "No fix: ref"); ren() end)
		pb("Type: " .. TINFO[dft.ct][1], 4, 77, bw, 22, BR, TX, function() dft.ct = cyc({ "T", "M", "U", "L", "V" }, dft.ct); if dft.ct == "V" and dft.um == 0 then dft.um, dft.sz = 25, "V" end ren() end)
		pb("Size: " .. SNAME[dft.sz], 6 + bw, 77, bw, 22, BR, TX, function() dft.sz = cyc({ "N", "M", "S", "R", "L", "O", "V" }, dft.sz); ren() end)
		pb(fmt("Diff: %.1f", dft.df / 10), 4, 102, bw, 22, BR, TX, function() dft.df = dft.df >= 50 and 10 or dft.df + 5; ren() end)
		pb(fmt("Terr: %.1f", dft.tr / 10), 6 + bw, 102, bw, 22, BR, TX, function() dft.tr = dft.tr >= 50 and 10 or dft.tr + 5; ren() end)
		pb("Hint: " .. (dft.hp ~= "" and sh(dft.hp, 11) or "(none)"), 4, 127, bw, 22, BR, TX, function() ask("Hint (auto-ROT13)", dft.hp, 90, function(t) if t then dft.hp = san(t):sub(1, 90) end ren() end) end)
		if dft.ct == "V" then
			pb("Unlock: " .. dft.um .. "m", 6 + bw, 127, bw, 22, PU, TX, function() dft.um = cyc({ 10, 15, 20, 25, 40, 60, 100 }, dft.um); ren() end)
		else
			pb("Word: " .. (dft.wd ~= "" and sh(dft.wd, 10) or "(opt)"), 6 + bw, 127, bw, 22, BR, TX, function() ask("Logbook codeword", dft.wd, 24, function(t) if t then dft.wd = trim(t):sub(1, 24) end ren() end) end)
		end
		pb((dft.ct == "V" and "Secret: " or "Desc: ") .. (dft.ds ~= "" and sh(dft.ds, 16) or "(opt)"), 4, 152, W - 82, 23, BR, TX, function() ask(dft.ct == "V" and "Locked secret" or "Description", dft.ds, 140, function(t) if t then dft.ds = san(t):sub(1, 140) end ren() end) end)
		btn("Save", W - 76, 152, 72, 23, GD, GD, BG, function()
			local nc = mkc({ id = dft.id, nm = dft.nm, la = dft.la, lo = dft.lo, ct = dft.ct, sz = dft.sz, df = dft.df, tr = dft.tr,
				ht = dft.hp ~= "" and rot13(dft.hp) or "", ds = (dft.ct == "V" and not dft.ed and dft.ds ~= "") and rot13(dft.ds) or dft.ds,
				hx = dft.wd ~= "" and chash(dft.id, dft.wd) or (dft.eh or ""), um = dft.ct == "V" and max(5, dft.um) or 0, ow = "Me" })
			upsert(nc); act_id, stg_i = nc.id, 0; mark(); dft, sub, tab = nil, nil, "info"; toast("Saved " .. nc.id); ren()
		end)

	elseif sub == "import" then
		hdr("Import GPX / LOC / CSV", AC, function() imp, sub = nil, nil; ren() end)
		if imp then
			local s = imp; pnl(8, 34, W - 16, 106, PN, 5); lbl("File: " .. sh(s.file, 28), 16, 44, 12, TX, true)
			local pc = s.tot > 0 and clp(fl(s.off * 100 / s.tot), 0, 100) or (s.done and 100 or 0)
			lbl(s.done and "Import complete!" or ("Parsing... " .. pc .. "%"), 16, 64, 14, s.done and GD or WN, true)
			lbl(fmt("Added: %d  Updated: %d  Total: %d", s.add, s.upd, #caches), 16, 88, 12, SB)
			lbl(fmt("Read %d / %d B", s.off, s.tot), 16, 106, 12, SB)
			if s.done then btn("Open Cache List", 8, 152, W - 16, 28, GD, GD, BG, function() imp, sub, tab = nil, nil, "list"; ren() end) end
			return
		end
		local ls, cnt = ui.list(4, 28, W - 8, H - 56), 0
		for _, it in ipairs((fs and fs.list and fs.list()) or {}) do
			local nm, sz = type(it) == "table" and it.name or tos(it), type(it) == "table" and (it.size or 0) or 0
			local nl = nm:lower()
			if nl:match("%.gpx$") or nl:match("%.loc$") or nl:match("%.csv$") then
				cnt = cnt + 1
				ls:add(fmt("%-24s %6s", sh(nm, 24), sz >= 1024 and fmt("%.1fKB", sz / 1024) or (sz .. "B")), function()
					imp = { file = nm, off = 0, tot = 0, buf = "", fmt = nl:match("%.gpx$") and "gpx" or (nl:match("%.loc$") and "loc" or "csv"), add = 0, upd = 0, done = false, eof = false }
					step_imp()
				end)
			end
		end
		if cnt == 0 then
			ls:add("No .gpx/.loc/.csv in app data"); ls:add("Upload via files.wadamesh.com")
			pb("Load 3 Demo Caches", 4, H - 25, W - 8, 22, GD, GD, function() load_demo(); sub, tab = nil, "list"; ren() end)
		else lbl("Tip: 20-150 caches parse fastest", 6, H - 20, 12, SB) end

	elseif sub == "share" then
		local c = curc(); if not c then sub = nil; ren(); return end
		local w = mk_wire(c); hdr("Share " .. c.id .. " (" .. #w .. "B)", CY)
		local ls, cnt = ui.list(4, 28, W - 8, H - 56), 0
		if mesh and mesh.channels then
			local ok, chs = pcall(mesh.channels)
			for _, ch in ipairs(ok and type(chs) == "table" and chs or {}) do
				local cn = type(ch) == "table" and (ch.name or ch[1]) or tos(ch)
				if cn ~= "" then cnt = cnt + 1; ls:add("[CH] #" .. cn, function() if send_w("ch", cn, w) then sub = nil end ren() end); ls:color(cnt, CY) end
			end
		end
		if mesh and mesh.contacts then
			local ok, cts = pcall(mesh.contacts, 0, 80)
			for _, ct in ipairs(ok and type(cts) == "table" and cts or {}) do
				if ct.name and (ct.type == nil or ct.type == 1 or ct.type == 3) then
					local nm = ct.name; cnt = cnt + 1; ls:add("[DM] " .. nm, function() if send_w("dm", nm, w) then sub = nil end ren() end)
				end
			end
		end
		if cnt == 0 then ls:add("No channels or DM contacts") end
		if ptx then pb("Resend queued packet", 4, H - 24, W - 8, 21, WN, WN, function() if send_w(ptx.k, ptx.t, ptx.w) then sub = nil end ren() end)
		else lbl("Hint sent ROT13; codeword hashed", 6, H - 20, 12, SB) end

	elseif sub == "log" then
		local c = curc(); if not c then sub = nil; ren(); return end
		hdr("Log: " .. c.id, GD); lbl(sh(c.nm, 36), 6, 26, 12, SB)
		local function dl(st, gl, pt)
			local function fin(t)
				if t == nil then return end
				c.st_, c.nt = st, san(t):sub(1, 80); if st == "found" then c.fn = c.fn + 1 end
				mark(); toast(gl .. (add_visit(c.id, gl, c.nt) and " (+visits.txt)" or ""))
				if c.ct == "L" and c.ow ~= "" and c.ow ~= "Me" and c.ow ~= "Mesh" and (st == "found" or st == "dnf") then
					local pr = (c.vf and c.hx ~= "") and c.hx or "-"
					send_w("dm", c.ow, st == "found" and (PFX .. c.id .. ":FND:" .. pr .. ":" .. sh(c.nt, 60)) or (PFX .. c.id .. ":DNF:" .. sh(c.nt, 70)))
				end
				sub = nil; ren()
			end
			if ui.input then ask(pt, c.nt, 80, fin) else fin("Logged on T-Deck") end
		end
		btn("Found it!", 4, 46, bw, 35, GD, GD, BG, function() dl("found", "Found it", "Found note (TFTC!)") end)
		pb("DNF (Not Found)", 6 + bw, 46, bw, 35, BD, BD, function() dl("dnf", "Didn't find it", "DNF note") end)
		pb("Write Note", 4, 88, bw, 31, AC, TX, function() dl(c.st_, "Write note", "Field note") end)
		pb("Needs Maint", 6 + bw, 88, bw, 31, WN, WN, function() dl("maint", "Needs Maintenance", "Issue") end)
		pb("Reset to Unfound", 4, 127, W - 8, 24, BR, SB, function() c.st_ = "todo"; mark(); sub = nil; ren() end)
		lbl("Appends geocache_visits.txt on SD", 6, H - 20, 12, SB)

	elseif sub == "avg" then
		hdr("GPS Coordinate Averaging", AC, function() avg.on, sub = false, nil; ren() end)
		pnl(6, 29, W - 12, 92, PN, 5)
		local la, lo, alt, sp = avg_res()
		lbl(fmt("Samples: %d / 120   %s", avg.n, avg.on and "[SAMPLING]" or "[PAUSED]"), 14, 37, 12, avg.on and GD or WN, true)
		if la then
			lbl(fddm(la, lo), 14, 57, 14, TX, true); lbl(fdec(la) .. ", " .. fdec(lo), 14, 77, 12, SB)
			lbl(fmt("Alt: %d m   Spread: +/-%.1f m", alt, sp), 14, 96, 12, sp <= 3 and GD or CY)
		else
			lbl("Hold steady under open sky.", 14, 62, 12, SB)
			lbl(gps and ("Fix: " .. gps.sats .. " sats") or "Waiting for GPS fix...", 14, 82, 12, gps and GD or WN)
		end
		btn(avg.on and "Pause" or "Start", 4, 129, b3, 27, avg.on and WN or GD, avg.on and WN or GD, BG, function() avg.on = not avg.on; if avg.on then read_gps(); push_avg() end ren() end)
		pb("Reset", 7 + b3, 129, b3, 27, BR, TX, function() avg = { on = false, n = 0, sl = 0, so = 0, sa = 0, nla = 0, xla = 0, nlo = 0, xlo = 0, bla = 0, blo = 0 }; ren() end)
		pb("+ Sample", 10 + b3 * 2, 129, b3, 27, AC, AC, function() read_gps(); local w = avg.on; avg.on = true; push_avg(); avg.on = w; if not gps then toast("No GPS fix") end ren() end)
		btn("Save Averaged Point as Cache", 4, 164, W - 8, 28, la and AC or PN, la and AC or BR, la and BG or SB, function()
			local a, o = avg_res(); if not a then toast("Take >=1 sample"); return end
			avg.on, dft, sub = false, mkdft(nil, "Hidden Cache", a, o, "L"), "add"; ren()
		end)

	elseif sub == "proj" then
		hdr("Waypoint Projection", AC)
		local c = curc(); local ua, uo = mypos()
		prj.la, prj.lo = proj6((prj.from == "cache" and c) and c.la or ua, (prj.from == "cache" and c) and c.lo or uo, prj.brg, prj.dist)
		pb("From: " .. (prj.from == "cache" and c and c.id or "Live GPS / Ref"), 4, 29, W - 8, 23, AC, TX, function() prj.from = (prj.from == "gps" and c) and "cache" or "gps"; ren() end)
		pb("Bearing: " .. prj.brg .. "°", 4, 57, bw, 25, BR, TX, function() ask("True bearing (0-359)", tos(prj.brg), 10, function(t) local v = ton(t); if v then prj.brg = v % 360 end ren() end) end)
		pb("Dist: " .. prj.dist .. " m", 6 + bw, 57, bw, 25, BR, TX, function() ask("Distance (m)", tos(prj.dist), 10, function(t) local v = ton(t); if v and v >= 0 and v <= 50000 then prj.dist = v end ren() end) end)
		pnl(4, 90, W - 8, 56, PN, 5); lbl("Projected Target:", 12, 97, 12, GD, true)
		lbl(fddm(prj.la, prj.lo), 12, 113, 14, TX, true); lbl(fdec(prj.la) .. ", " .. fdec(prj.lo), 12, 131, 12, SB)
		btn("+ Add as Stage", 4, 155, bw, 28, GD, GD, BG, function()
			if not c then toast("Pick a cache"); return end
			c.st[#c.st + 1] = { nm = "S" .. (#c.st + 1), la = prj.la, lo = prj.lo }; stg_i = #c.st; mark(); sub, tab = nil, "hunt"; ren()
		end)
		pb("Save New Cache", 6 + bw, 155, bw, 28, AC, AC, function() dft, sub = mkdft("WP" .. rhex(4):upper(), "Projected WP", prj.la, prj.lo, "M"), "add"; ren() end)

	elseif sub == "conv" then
		hdr("Coord Parser & ROT13", AC)
		pb("Enter Coords (DDM/DMS/DD)", 4, 28, W - 8, 23, AC, TX, function()
			ask("e.g. N50 43.200 W001 52.800", cnv.txt, 64, function(t) if t then cnv.txt = t; cnv.la, cnv.lo = parse_ll(t); if not cnv.la then toast("Bad coords") end ren() end end)
		end)
		pnl(4, 55, W - 8, 42, PN, 4)
		if cnv.la then lbl("DDM: " .. fddm(cnv.la, cnv.lo), 10, 61, 12, GD, true); lbl("DD:  " .. fdec(cnv.la) .. ", " .. fdec(cnv.lo), 10, 77, 12, TX)
		else lbl("Supports DDM, DMS, or decimal.", 10, 69, 12, SB) end
		pb("ROT13 Decode / Encode Text", 4, 105, W - 8, 23, WN, TX, function() ask("Text ([brackets] literal)", cnv.ri, 100, function(t) if t then cnv.ri, cnv.ro = t, rot13(t); ren() end end) end)
		pnl(4, 132, W - 8, 40, PN, 4); lbl(cnv.ro ~= "" and sh(cnv.ro, 42) or "Output appears here...", 10, 145, 12, cnv.ro ~= "" and WN or SB)
		if cnv.la then
			pb("Use as Ref Point", 4, H - 24, bw, 21, GD, GD, function() opt.rla, opt.rlo, opt.rset = cnv.la, cnv.lo, true; save_opt(); toast("Ref updated!"); ren() end)
			pb("+ Add Cache", 6 + bw, H - 24, bw, 21, AC, AC, function() dft, sub = mkdft("GC" .. rhex(4):upper(), "Parsed Cache", cnv.la, cnv.lo, "U"), "add"; ren() end)
		end

	elseif sub == "fox" then
		hdr("RF Foxhunt Beacon", CY)
		fcv = ui.canvas(min(480, W - 8), 64); fcv:pos(4, 28); draw_fox()
		flbl.i = lbl("Target: " .. sh(fox.tgt ~= "" and fox.tgt or "Any heard node", 18) .. " | Pkts: " .. fox.n, 6, 96, 12, TX, true)
		pb("Ping", 4, 113, b3, 23, GD, GD, function()
			if fox.tgt == "" then toast("Pick a node"); return end
			if not mesh or not mesh.ping then toast("No ping API"); return end
			local ok, err = mesh.ping(fox.tgt)
			if ok then toast("Pinged " .. sh(fox.tgt, 12)) elseif denied(err) then perm_err, sub = tos(err), "permhelp"; ren() else toast("Ping: " .. tos(err)) end
		end)
		pb("All Nodes", 7 + b3, 113, b3, 23, BR, TX, function() fox = { tgt = "", hist = {}, n = 0 }; ren() end)
		pb("Clear", 10 + b3 * 2, 113, b3, 23, BR, SB, function() fox.hist, fox.rssi, fox.snr, fox.n = {}, nil, nil, 0; ren() end)
		local ls, cnt = ui.list(4, 140, W - 8, H - 143), 0
		if mesh and mesh.contacts then
			local ok, cts = pcall(mesh.contacts, 0, 50)
			for _, ct in ipairs(ok and type(cts) == "table" and cts or {}) do
				if ct.name then
					local nm = ct.name; cnt = cnt + 1
					ls:add((fox.tgt == nm and "* " or "  ") .. nm, function() fox = { tgt = nm, hist = {}, n = 0 }; ren() end)
					if fox.tgt == nm then ls:color(cnt, CY) end
				end
			end
		end
		if cnt == 0 then ls:add("Listening for packet RSSI...") end

	elseif sub == "visits" then
		hdr("Field Notes (visits.txt)", GD)
		local ls, cnt = ui.list(4, 28, W - 8, H - 56), 0
		for ln in ((fs and fs.read and fs.read(VSF)) or ""):gmatch("[^\r\n]+") do cnt = cnt + 1; ls:add(sh(ln, 44)) end
		if cnt == 0 then ls:add("No field notes logged yet.")
		else pb("Clear visits.txt (" .. cnt .. ")", 4, H - 24, W - 8, 21, BD, BD, function() if fs and fs.remove then fs.remove(VSF) end ren() end) end
	end
end

-- Main 5 Tabs --
local function build_list(y0)
	local fw = W >= 300 and 38 or 30
	for i, f in ipairs({ { "all", "All" }, { "todo", "Todo" }, { "found", "Found" }, { "mesh", "Mesh" } }) do
		local a = flt == f[1]
		btn(f[2], 3 + (i - 1) * (fw + 2), y0, fw, 19, a and P2 or BG, a and AC or BR, a and TX or SB, function() flt = f[1]; ren() end)
	end
	pb("+Add", W - 140, y0, 42, 19, GD, GD, function() dft, sub = nil, "add"; ren() end)
	pb("Import", W - 96, y0, 47, 19, AC, TX, function() sub = "import"; ren() end)
	pb("Paste", W - 47, y0, 44, 19, CY, CY, paste_mgc)
	local y, ua, uo, fx = y0 + 22, mypos()
	local its = {}
	for _, c in ipairs(caches) do
		if flt == "all" or (flt == "todo" and c.st_ ~= "found") or (flt == "found" and c.st_ == "found") or (flt == "mesh" and (c.ct == "L" or c.ct == "V")) then
			local d, b = dbrg(ua, uo, c.la, c.lo); its[#its + 1] = { c = c, d = d, b = b }
		end
	end
	table.sort(its, function(a, b) return a.d < b.d end)
	if #its == 0 then
		pnl(8, y + 6, W - 16, H - y - 46, PN, 6)
		lbl(#caches == 0 and "No geocaches loaded yet." or "No caches match filter.", 16, y + 18, 14, TX, true)
		lbl("Import .gpx / .loc / .csv from SD,", 16, y + 40, 12, SB); lbl("tap +Add, or paste an MGC: packet.", 16, y + 56, 12, SB)
		if #caches == 0 then btn("Load 3 Demo Caches Nearby", 8, H - 32, W - 16, 26, GD, GD, BG, function() load_demo(); ren() end) end
		return
	end
	local ls, nl = ui.list(3, y, W - 6, H - y - 18), W >= 300 and 15 or 9
	for i, it in ipairs(its) do
		local c = it.c
		local tg = c.st_ == "found" and "[F]" or (c.st_ == "dnf" and "[X]" or (c.ct == "L" and "[M]" or (c.ct == "V" and "[V]" or "[ ]")))
		local cid = c.id
		ls:add(fmt("%s%s %-6s %-" .. nl .. "s %5s %2s", cid == act_id and "*" or " ", tg, sh(cid, 6), sh(c.nm, nl), fdist(it.d, true), card(it.b)),
			function() act_id, stg_i, hint_on = cid, 0, false; save_opt(); tab = "hunt"; ren() end)
		ls:color(i, c.st_ == "found" and GD or (c.st_ == "dnf" and BD or (c.ct == "L" and CY or (c.ct == "V" and PU or TX))))
	end
	local fc = 0; for _, c in ipairs(caches) do if c.st_ == "found" then fc = fc + 1 end end
	lbl(fmt("%d caches (%d found) | %s", #caches, fc, fx and ("GPS " .. gps.sats .. "s") or "No GPS (ref)"), 5, H - 15, 12, fx and GD or SB)
end

local function build_hunt(y0)
	local c = curc()
	if not c then pnl(10, y0 + 16, W - 20, 82, PN, 6); lbl("No active cache.", 20, y0 + 30, 14, WN, true); btn("Open List", 20, y0 + 58, W - 40, 26, AC, AC, BG, function() tab = "list"; ren() end); return end
	local ua, uo, fx = mypos(); local ta, to, tn = tgtpos(c); local dm, brg = dbrg(ua, uo, ta, to)
	local ti, z = TINFO[c.ct], dm <= 8 and " AT GZ!" or (dm <= 25 and " HOT!" or (dm <= 60 and " WARM" or ""))
	if W >= H then
		local rsz = clp(min(H - y0 - 3, fl(W * 0.53)), 80, 480)
		rcv = ui.canvas(rsz, rsz); rcv:pos(3, y0); rbox = { x = 3, y = y0, w = rsz, h = rsz }; draw_radar()
		local sx, sw = rsz + 7, W - rsz - 10
		pnl(sx, y0, sw, 47, PN, 4); lbl(c.id .. " [" .. ti[1] .. "]", sx + 5, y0 + 3, 12, ti[2], true)
		if c.st_ == "found" then lbl("FND", sx + sw - 30, y0 + 3, 12, GD, true) end
		lbl(sh(tn, 18), sx + 5, y0 + 16, 12, TX, true)
		lbl(fmt("D%.1f/T%.1f %s%s", c.df / 10, c.tr / 10, SNAME[c.sz], stg_i > 0 and (" S" .. stg_i) or ""), sx + 5, y0 + 30, 12, SB)
		pnl(sx, y0 + 50, sw, 51, P2, 4)
		hlbl.d = lbl(fdist(dm), sx + 6, y0 + 53, 18, pcol(dm), true)
		hlbl.b = lbl(fmt("%03d° %s%s", rnd(brg) % 360, card(brg), z), sx + 6, y0 + 75, 12, TX, true)
		hlbl.g = lbl(fx and fmt("GPS %ds | %dm", gps.sats, fl(gps.alt)) or "NO FIX (ref)", sx + 6, y0 + 88, 12, fx and GD or WN)
		local by, bw, hs = y0 + 104, (sw - 2) // 2, #c.st > 0
		pb(opt.beep and "Beep:ON" or "Beep:OFF", sx, by, bw, 21, opt.beep and GD or BR, opt.beep and GD or SB, function() opt.beep = not opt.beep; save_opt(); if opt.beep then beep() end ren() end)
		pb("Hint", sx + bw + 2, by, bw, 21, c.ht ~= "" and WN or BR, c.ht ~= "" and WN or SB, function() if c.ht == "" then toast("No hint") else tab, hint_on = "info", true; ren() end end)
		btn("Log", sx, by + 24, bw, 21, GD, GD, BG, function() sub = "log"; ren() end)
		pb(hs and ("Stg " .. stg_i .. "/" .. #c.st) or "Info", sx + bw + 2, by + 24, bw, 21, AC, TX, function() if hs then stg_i = (stg_i + 1) % (#c.st + 1) else tab = "info" end ren() end)
		pb("Next", sx, by + 48, bw, 21, BR, TX, function() if #caches > 1 then local _, ix = findc(c.id); act_id, stg_i = caches[(ix % #caches) + 1].id, 0; ren() end end)
		pb("Map", sx + bw + 2, by + 48, bw, 21, BR, TX, function() fit_map(); tab = "map"; ren() end)
	else
		local rsz = clp(min(W - 20, H - y0 - 102), 80, 480); local rx = (W - rsz) >> 1
		rcv = ui.canvas(rsz, rsz); rcv:pos(rx, y0); rbox = { x = rx, y = y0, w = rsz, h = rsz }; draw_radar()
		local sy, b3 = y0 + rsz + 4, (W - 14) // 3
		lbl(c.id .. " - " .. sh(tn, 20), 6, sy, 12, ti[2], true)
		hlbl.d = lbl(fdist(dm), 6, sy + 16, 18, pcol(dm), true)
		hlbl.b = lbl(fmt("%03d° %s", rnd(brg) % 360, card(brg)), W - 78, sy + 20, 12, TX, true)
		hlbl.g = lbl(fx and ("GPS " .. gps.sats .. "s") or "NO FIX (ref)", 6, sy + 38, 12, fx and GD or WN)
		btn("Log", 4, H - 28, b3, 24, GD, GD, BG, function() sub = "log"; ren() end)
		pb(opt.beep and "Beep:ON" or "Beep:OFF", 7 + b3, H - 28, b3, 24, opt.beep and GD or BR, TX, function() opt.beep = not opt.beep; save_opt(); ren() end)
		pb("Info", 10 + b3 * 2, H - 28, b3, 24, AC, TX, function() tab = "info"; ren() end)
	end
end

local function build_map(y0)
	local mw, mh, real = clp(W - 6, 50, 480), clp(H - y0 - 25, 50, 480), false
	mbox = { x = 3, y = y0, w = mw, h = mh }
	if caps.map and wada.map and wada.map.view then
		local ok, mv = pcall(wada.map.view, 3, y0, mw, mh)
		if ok and mv then
			mview = mv; ref_map()
			local tok, tc = pcall(function() return mv:tiles() end)
			if tok and (tc or 0) > 0 then real = true else clmap() end
		end
	end
	if not real then
		local cv = ui.canvas(mw, mh); cv:pos(3, y0); cv:fill(RBG); cv:rect(0, 0, mw, mh, BR, false)
		local cx, cy, R = mw >> 1, mh >> 1, max(18, (min(mw, mh) >> 1) - 12)
		ring(cv, cx, cy, R, RLN, 28); ring(cv, cx, cy, R >> 1, RLN, 18)
		cv:line(cx, 6, cx, mh - 6, RLN, 1); cv:line(6, cy, mw - 6, cy, RLN, 1); cv:text(cx - 3, 2, "N", BD, 12)
		local ua, uo = mypos(); local md, act = 120, curc()
		for _, c in ipairs(caches) do local d = dbrg(ua, uo, c.la, c.lo); if d > md and d < 20000 then md = d end end
		for _, c in ipairs(caches) do
			local d, b = dbrg(ua, uo, c.la, c.lo); local rr, a = clp(d / md * R, 3, R), rad(b)
			local px, py, ia = fl(cx + rr * sin(a) + 0.5), fl(cy - rr * cos(a) + 0.5), act and act.id == c.id
			if ia then cv:line(cx, cy, px, py, WN, 1) end
			local sz = ia and 7 or 5
			cv:rect(px - (sz >> 1), py - (sz >> 1), sz, sz, ia and WN or (c.st_ == "found" and GD or TINFO[c.ct][2]), true)
			if ia then cv:text(clp(px + 5, 2, mw - 44), clp(py - 6, 2, mh - 12), c.id, WN, 12) end
		end
		cv:rect(cx - 3, cy - 3, 6, 6, CY, true); cv:text(4, mh - 13, "No tiles | R=" .. fdist(md, true), SB, 12)
	end
	local by = H - 22
	pb(mtap == "sel" and "Tap:Pick" or (mtap == "new" and "Tap:+New" or "Tap:Ref"), 3, by, 70, 20, mtap == "sel" and AC or WN, TX, function() mtap = cyc({ "sel", "new", "ref" }, mtap); ren() end)
	pb("Fit", 76, by, 36, 20, BR, TX, function() fit_map(); ren() end)
	pb("-", 115, by, 24, 20, BR, TX, function() mzm = max(3, mzm - 1); ren() end)
	pb("+", 142, by, 24, 20, BR, TX, function() mzm = min(18, mzm + 1); ren() end)
	local act = curc(); local ua, uo = mypos()
	lbl(act and sh(act.id .. " " .. fdist(dbrg(ua, uo, act.la, act.lo), true), 18) or "No target", 172, by + 3, 12, WN, true)
end

local function build_info(y0)
	local c = curc(); if not c then lbl("Select a cache in List.", 16, y0 + 28, 12, SB); return end
	local ti, ua, uo = TINFO[c.ct], mypos(); local dm, brg = dbrg(ua, uo, c.la, c.lo)
	pnl(3, y0, W - 6, 46, PN, 4); lbl(c.id .. " [" .. ti[1] .. "]", 9, y0 + 3, 12, ti[2], true)
	local ss = (c.st_ == "found" and "FOUND" or (c.st_ == "dnf" and "DNF" or (c.st_ == "maint" and "MAINT" or "UNFOUND"))) .. (c.vf and " [OK]" or "")
	lbl(ss, W - (#ss * 6 + 14), y0 + 3, 12, c.st_ == "found" and GD or (c.st_ == "dnf" and BD or (c.st_ == "maint" and WN or SB)), true)
	lbl(sh(c.nm, 34), 9, y0 + 16, 14, TX, true)
	lbl(fmt("D%.1f | T%.1f | %s | %s %s", c.df / 10, c.tr / 10, SNAME[c.sz], fdist(dm, true), card(brg)), 9, y0 + 32, 12, SB)

	local y = y0 + 49; pnl(3, y, W - 6, 70, P2, 4); lbl(fddm(c.la, c.lo), 9, y + 3, 12, AC, true)
	if c.ct == "V" and c.um > 0 then
		if c.ul then lbl("UNLOCKED SECRET:", 9, y + 18, 12, GD, true); lbl(sh(rot13(c.ds), 42), 9, y + 31, 12, TX)
		else lbl(fmt("LOCKED - Walk within %dm (%s)", c.um, fdist(dm, true)), 9, y + 18, 12, PU, true); lbl("Reveals automatically at Ground Zero.", 9, y + 31, 12, SB) end
	else
		local l1, l2 = wrap2(c.ds ~= "" and c.ds or ("By " .. (c.ow ~= "" and c.ow or "unknown")), 43)
		lbl(l1, 9, y + 18, 12, TX); if l2 then lbl(l2, 9, y + 30, 12, TX) end
	end
	lbl(c.ht == "" and "Hint: (none)" or (hint_on and ("Hint: " .. sh(rot13(c.ht), 37)) or ("ROT13: " .. sh(c.ht, 36))), 9, y + 44, 12, hint_on and WN or SB)
	if c.nt ~= "" then lbl("Log: " .. sh(c.nt, 39), 9, y + 56, 12, GD)
	elseif #c.st > 0 then lbl("Stages: " .. #c.st .. " (cycle in Hunt tab)", 9, y + 56, 12, PU) end

	y = y + 73; local b4, b3 = (W - 12) // 4, (W - 10) // 3
	pb(hint_on and "HideHint" or "ROT13", 3, y, b4, 22, WN, WN, function() if c.ht == "" then toast("No hint") else hint_on = not hint_on; ren() end end)
	btn("Log", 5 + b4, y, b4, 22, GD, GD, BG, function() sub = "log"; ren() end)
	pb("Share", 7 + b4 * 2, y, b4, 22, CY, CY, function() sub = "share"; ren() end)
	if c.hx ~= "" then
		pb(c.vf and "Code[OK]" or "Verify", 9 + b4 * 3, y, b4, 22, c.vf and GD or PU, c.vf and GD or PU, function()
			ask("Enter logbook codeword", "", 32, function(w)
				if not w or trim(w) == "" then return end
				if chash(c.id, w, #c.hx == 8) == c.hx then c.vf = true; mark(); beep(); toast("Codeword VERIFIED [OK]!") else toast("Wrong codeword!") end
				ren()
			end)
		end)
	else
		pb("+ Stage", 9 + b4 * 3, y, b4, 22, PU, TX, function()
			ask("Stage coords", fdec(c.la) .. ", " .. fdec(c.lo), 64, function(t)
				local a, o = parse_ll(t or ""); if not a then toast("Bad coords"); return end
				c.st[#c.st + 1] = { nm = "S" .. (#c.st + 1), la = a, lo = o }; mark(); toast("Added S" .. #c.st); ren()
			end)
		end)
	end
	btn("Hunt Now", 3, y + 25, b3, 22, AC, AC, BG, function() tab = "hunt"; ren() end)
	pb("Edit", 5 + b3, y + 25, b3, 22, BR, TX, function()
		dft = { ed = true, id = c.id, nm = c.nm, la = c.la, lo = c.lo, ct = c.ct, sz = c.sz, df = c.df, tr = c.tr, hp = c.ht ~= "" and rot13(c.ht) or "", ds = c.ds, wd = "", eh = c.hx, um = c.um }
		sub = "add"; ren()
	end)
	pb("Delete", 7 + b3 * 2, y + 25, b3, 22, BD, BD, function()
		local _, ix = findc(c.id); if ix then table.remove(caches, ix) end
		act_id, stg_i = caches[1] and caches[1].id or nil, 0; mark(); tab = "list"; ren()
	end)
end

local function build_tools(y0)
	local bw, b3, y = (W - 10) // 2, (W - 10) // 3, y0 + 2
	local rows = {
		{ "GPS Averaging", GD, "avg", "Project WP", AC, "proj" },
		{ "Coords & ROT13", WN, "conv", "RF Foxhunt", CY, "fox" },
		{ "Import GPX/LOC", AC, "import", "Field Notes", GD, "visits" },
	}
	for _, r in ipairs(rows) do
		pb(r[1], 3, y, bw, 27, r[2], TX, function() sub = r[3]; ren() end)
		pb(r[4], 7 + bw, y, bw, 27, r[5], TX, function() sub = r[6]; ren() end)
		y = y + 32
	end
	pb("Units: " .. (opt.imp and "ft/mi" or "m/km"), 3, y, bw, 27, BR, TX, function() opt.imp = not opt.imp; save_opt(); ren() end)
	pb("Awake: " .. (opt.awake and "ON" or "OFF"), 7 + bw, y, bw, 27, opt.awake and GD or BR, TX, function()
		opt.awake = not opt.awake; if sys.keep_awake then pcall(sys.keep_awake, opt.awake) end save_opt(); ren()
	end)
	y = y + 32
	pb("Paste MGC:", 3, y, b3, 24, CY, CY, paste_mgc)
	pb("Load Demo", 5 + b3, y, b3, 24, BR, TX, function() load_demo(); tab = "list"; ren() end)
	pb("Perms Help", 7 + b3 * 2, y, b3, 24, BR, SB, function() perm_err, sub = "info", "permhelp"; ren() end)
	if ptx then pb("Resend Queued MGC:", 3, y + 28, W - 6, 20, WN, WN, function() send_w(ptx.k, ptx.t, ptx.w); ren() end)
	else lbl("Mesh Cache v1.0 | MGC: protocol | GPL-3.0", 6, H - 15, 12, SB) end
end

-- Lifecycle & Events --
function app.render()
	-- No touch: the firmware's own cursor walks the buttons and lists as long as the app does
	-- not take the keys. Only the map needs them, to pan.
	if caps.touch == false then
		local map = tab == "map" and not sub
		if map and app.on_input == nil then toast("Arrows pan, i / o zoom, 1-5 other tabs") end
		app.on_input = map and app.input or nil
	end
	clmap(); rcv, rbox, fcv, hlbl, flbl = nil, nil, nil, {}, {}; ui.clear()
	if ui.scroll then ui.scroll(false) end
	if sub then build_sub(); return end
	local bw = (W - 14) // #TABS
	for i, t in ipairs(TABS) do
		local a = tab == t[1]
		btn(t[2], 3 + (i - 1) * (bw + 2), 2, bw, 21, a and AC or PN, a and AC or BR, a and BG or SB,
			function() tab, sub, hint_on = t[1], nil, false; if tab == "map" then fit_map() end ren() end)
	end
	if tab == "list" then build_list(26) elseif tab == "hunt" then build_hunt(26)
	elseif tab == "map" then build_map(26) elseif tab == "info" then build_info(26) else build_tools(26) end
end

local function poll()
	read_gps(); chk_unlock()
	if avg.on then push_avg(); if sub == "avg" then ren() end end
	if tab == "hunt" and not sub then
		ref_hunt()
		if opt.beep and gps then
			local c = curc()
			if c then
				local ta, to = tgtpos(c); local d = dbrg(gps.la, gps.lo, ta, to)
				local iv = d <= 8 and 450 or (d <= 18 and 850 or (d <= 40 and 1800 or nil))
				if iv and (ms() - beep_ms) >= iv then beep_ms = ms(); beep() end
			end
		end
	end
end

app.on_input = app.input

function app.on_open(w, h)
	W, H, caps = w or 320, h or 204, (sys.caps and sys.caps()) or {}
	load_db(); read_gps(); fit_map()
	if opt.awake and sys.keep_awake then pcall(sys.keep_awake, true) end
	if timer and timer.every then p_tmr = timer.every(1000, poll) end
	ren()
end
function app.on_tick() if not p_tmr then poll() end end
function app.on_message(m)
	if m and (m.kind == "dm" or m.kind == "channel" or m.kind == "room") then rx_wire(m.sender, tos(m.text or ""), false) end
end
local function rfox(src, rssi, snr)
	if not rssi or (fox.tgt ~= "" and src and tos(src):lower() ~= fox.tgt:lower()) then return end
	fox.rssi, fox.snr, fox.n = rssi, snr, fox.n + 1
	fox.hist[#fox.hist + 1] = rssi; if #fox.hist > 32 then table.remove(fox.hist, 1) end
	if sub == "fox" then
		draw_fox()
		if flbl.i then flbl.i:set("Target: " .. sh(fox.tgt ~= "" and fox.tgt or "Any", 18) .. " | Pkts: " .. fox.n) end
		if opt.beep and rssi >= -85 then beep() end
	end
end
function app.on_packet(p) if type(p) == "table" then rfox(p.sender or p.name or p.from, p.rssi, p.snr) end end
function app.on_ping(r) if type(r) == "table" then rfox(r.name or r.sender or fox.tgt, r.rssi, r.snr) end end

local function ctab(d)
	if d == 0 then return end
	local ix = 1; for i, t in ipairs(TABS) do if t[1] == tab then ix = i end end
	tab, sub, hint_on = TABS[((ix - 1 + d) % #TABS) + 1][1], nil, false
	if tab == "map" then fit_map() end ren()
end
function app.input(ev)
	if not ev then return end
	if ev.type == "swipe" then
		swiped = true
		if tab == "map" and not sub and mview then
			local s = 0.002 * (2 ^ max(0, 15 - mzm))
			if ev.dir == "left" then mlon = mlon + s elseif ev.dir == "right" then mlon = mlon - s
			elseif ev.dir == "up" then mlat = mlat - s elseif ev.dir == "down" then mlat = mlat + s end
			ref_map()
		elseif not sub then ctab(ev.dir == "left" and 1 or (ev.dir == "right" and -1 or 0)) end
	elseif ev.type == "up" then
		if swiped then swiped = false; return end
		if caps.touch == false then return end   -- the select key, always at the middle
		local x, y = ev.x or 0, ev.y or 0
		if tab == "map" and not sub and mview and mbox and x >= mbox.x and x < mbox.x + mbox.w and y >= mbox.y and y < mbox.y + mbox.h then
			local ok, la, lo = pcall(function() return mview:to_latlon(x - mbox.x, y - mbox.y) end)
			if ok and la and lo then
				local a6, o6 = rnd(la * 1e6), rnd(lo * 1e6)
				if mtap == "new" then dft, sub = mkdft(nil, "Map Pin Cache", a6, o6, "L"), "add"; ren()
				elseif mtap == "ref" then opt.rla, opt.rlo, opt.rset = a6, o6, true; save_opt(); toast("Ref moved!"); ren()
				else
					local bt, bd = nil, 1e12
					for _, c in ipairs(caches) do local d = dbrg(a6, o6, c.la, c.lo); if d < bd then bd, bt = d, c end end
					if bt then act_id, stg_i = bt.id, 0; toast("Target: " .. bt.id); ren() end
				end
			end
		end
	elseif ev.type == "key" then
		local k = tos(ev.key or ""):lower()
		if sub then if k == "esc" then avg.on, imp, dft, sub = false, nil, nil, nil; ren() end return end
		local km = { ["1"] = "list", ["2"] = "hunt", ["3"] = "map", ["4"] = "info", ["5"] = "tools" }
		if km[k] then tab = km[k]; if tab == "map" then fit_map() end ren()
		elseif k == "[" then ctab(-1) elseif k == "]" then ctab(1)
		elseif tab == "map" then
			local s = 0.002 * (2 ^ max(0, 15 - mzm))
			if k == "+" or k == "=" or k == "i" then mzm = min(18, mzm + 1); ren()
			elseif k == "-" or k == "o" then mzm = max(3, mzm - 1); ren()
			elseif k == "f" then fit_map(); ren()
			elseif k == "left" then mlon = mlon - s; ref_map() elseif k == "right" then mlon = mlon + s; ref_map()
			elseif k == "up" then mlat = mlat + s; ref_map() elseif k == "down" then mlat = mlat - s; ref_map() end
		elseif tab == "info" and k == "h" then hint_on = not hint_on; ren()
		elseif tab == "hunt" and k == "b" then opt.beep = not opt.beep; save_opt(); ren() end
	end
end
function app.on_close()
	avg.on = false; clmap()
	if opt.awake and sys.keep_awake then pcall(sys.keep_awake, false) end
	if dirty then save_ms = -5000; flush() else save_opt() end
end

return app
