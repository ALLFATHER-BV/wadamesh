-- Copyright (C) 2026 Ryan Easte
-- SPDX-License-Identifier: GPL-3.0-only
-- MeshReach 1.2 | WADAMESH beta_102+ | LilyGO T-Deck Plus
-- No transmission on open. Mesh uses the contact's current path.
-- Direct is a separate, explicitly selected zero-hop repeater sweep.
local app = {}
local ui, sys, mesh, store, fs = wada.ui, wada.sys, wada.mesh, wada.store, wada.fs
local C, fmt, floor, max = ui.colors, string.format, math.floor, math.max
local amber = C.warn or 0xE8A33D
local gaps, moves = {0,30,60,120,300,600,900}, {0,100,250,500}
local cfg, caps, W, H, page, fields, map, scan
local target, origin, gps, advert, trip, samples, lastGood
local active, pending, direct, lastTx, lastFix, deferAt, notice
local file, size, buffered, logError, lastWrite, started
local drawHome, refresh, setup, pick, summary, history, logs, plot, detail, routeHelp
local function now() return sys.millis() end
-- WADAMESH uses signed 32-bit Lua integers. All measured intervals are short.
local function age(t) return (now()-t) & 0x7fffffff end
local function secs(t) return floor(age(t)/1000) end
local function duration(s)
  if s < 60 then return s.."s" end
  if s < 3600 then return fmt("%dm %02ds",s//60,s%60) end
  return fmt("%dh %02dm",s//3600,s//60%60)
end
local function range(d)
  if not d then return "--" end
  if d < 1000 then return fmt("%.0f m",d) end
  return fmt(d<10000 and "%.2f km" or "%.1f km",d/1000)
end
local function snr(v) return v and fmt("%+.1f",v) or "--" end
local function rtt(ms) return ms and (ms<1000 and ms.." ms" or fmt("%.2f s",ms/1000)) or "--" end
local function rate(n,t) return t>0 and fmt("%.0f%%",n*100.0/t) or "--" end
local function toggle(b) return b and "On" or "Off" end
local function interval()
  local g=gaps[cfg.gap]
  return g==0 and "Manual" or (g<60 and g.." sec" or (g//60).." min")
end
local function getnum(k,d,m)
  local n=tonumber(store.get(k,d))
  return n and n>=1 and n<=m and n%1==0 and n or d
end
-- Reporting uses a separate permission from tracing. Destination, automatic
-- sending and coordinate consent last for this trip in this app session only.
local R={}
local minutes={5,10,15,30,60}
local rep,job
local function resetReport()
  rep={every=getnum("every",4,#minutes),auto=false,location=false,
    changes=tonumber(store.get("changes",1))==1,
    final=tonumber(store.get("final",1))==1,
    battery=tonumber(store.get("battery",1))==1}
  job=nil
end
local function reset()
  resetReport()
  trip={n=0,ok=0,dir=0,via=0,unknown=0,miss=0,streak=0,peak=0,
        trace={n=0,ok=0},localrf={n=0,ok=0},points={}}
  samples, lastGood, lastFix, deferAt, notice, advert = {},nil,nil,nil,nil,nil
  file,size,started=nil,0,now()
end
local function valid(p)
  return p and p.lat and p.lon and math.abs(p.lat)<=90 and math.abs(p.lon)<=180
    and (p.lat~=0 or p.lon~=0)
end
local function fix()
  local g=sys.gps()
  if valid(g) then return g end
end
local function dist(a,b)
  if valid(a) and valid(b) then return wada.geo.distance(a.lat,a.lon,b.lat,b.lon) end
end
local function choose(c)
  if not target or c.pubkey~=target.pubkey then reset() end
  target=c
  origin=valid(c) and c or nil
  if store.get("pin","")=="k"..c.pubkey then
    local a,b=tonumber(store.get("lat",0)),tonumber(store.get("lon",0))
    if a and b then
      local p={lat=a/1e6,lon=b/1e6}
      if valid(p) then origin=p end
    end
  end
  if store.get("target","")~="k"..c.pubkey then store.set("target","k"..c.pubkey) end
  drawHome()
end

-- CSV rows describe the send position, including on a timeout. Only numeric
-- data and application-defined tokens go into CSV (no on-air contact names).
local header="seq,epoch,elapsed_s,target,mode,trigger,result,relays,trace_hops,rtt_ms,rx_snr_db,target_snr_db,lat_e6,lon_e6,alt_m,distance_m,hop_snr_db\n"
-- Internal flash and SD are both exposed through wada.fs. A card slot in
-- caps() doesn't say where the firmware currently keeps this app's data.
local retry, writing, manualSave, lastFile, lastSize
local function csvname(name)
  return name:match("^m%d+%.csv$") or name:match("^mr%d+%.csv$")
end
local function nextfile()
  local n=tonumber(store.get("serial",0)) or 0
  local used={}
  for _,e in ipairs(fs.list() or {}) do used[e.name:lower()]=true end
  for _=1,40 do
    n=n+1
    local f=fmt("m%d.csv",n)
    if not used[f] and fs.read(f,0,1)==nil then
      store.set("serial",tostring(n))
      file,size=f,0
      return true
    end
  end
  store.set("serial",tostring(n))
  return false
end
local function failLog(reason)
  logError=tostring(reason or "write failed")
  buffered,writing,manualSave,file=nil,nil,nil,nil
  sys.toast("RAM only - "..logError)
end
local function flush()
  if not buffered then return end
  local ok,err
  if size==0 then
    -- Only create a new, unused file. Never truncate a previous trip.
    if fs.read(file,0,1)~=nil then failLog("name in use") return end
    ok,err=fs.write(file,buffered)
  else
    ok,err=fs.append(file,buffered)
  end
  lastWrite=now()
  if not ok then
    if err=="too fast" and not retry then retry=true return end
    failLog(err)
    return
  end
  local expected=size+#buffered
  local tail,total=fs.read(file,expected-1,1)
  if total~=expected or tail~="\n" then failLog("verify failed") return end
  size,lastSize,lastFile=expected,expected,file
  for _,s in ipairs(writing) do s.saved=true end
  if manualSave then sys.toast("Saved "..#writing.." to "..file) end
  logError,buffered,writing,manualSave=nil,nil,nil,nil
end
local function csvrow(s)
  local p=s.pos or {}
  return table.concat({s.seq,s.epoch or "",s.elapsed,"k"..target.pubkey,s.mode,s.trigger,
    s.result,s.relays or "",s.hops or "",s.ms or "",s.rx or "",s.tx or "",
    p.lat_e6 or "",p.lon_e6 or "",p.alt_m or "",s.d and fmt("%.0f",s.d) or "",
    s.path or ""},",").."\n"
end
local function writeRows(rows,manual)
  local parts={}
  for i,s in ipairs(rows) do parts[i]=csvrow(s) end
  local chunk=table.concat(parts)
  if not file or size+#chunk>31000 then
    if not nextfile() then failLog("file conflict") return end
  end
  writing,retry,manualSave=rows,false,manual
  buffered=(size==0 and header or "")..chunk
  flush()
end
local function record(s)
  if cfg.csv and not logError then writeRows({s},false) end
end
local function saveRecent()
  if active or pending or buffered then sys.toast("Stop and wait for the test") return end
  if not fs then sys.toast("Storage unavailable") return end
  local rows={}
  for i=#samples,1,-1 do
    if not samples[i].saved then rows[#rows+1]=samples[i] end
  end
  if #rows==0 then sys.toast("No unsaved tests") return end
  -- An explicit save includes any remaining RAM-only rows, in time order.
  file=nil
  writeRows(rows,true)
  logs()
end
local function awake()
  if sys.keep_awake then sys.keep_awake(active or pending~=nil or job~=nil) end
end
local function allowed(name)
  if not name or name=="" or name:find("%c") or name:match("^%s") or name:match("%s$") then return false end
  return name:sub(1,1)~="#" and name:lower()~="public"
end
function R.channels()
  local names=mesh.channels and mesh.channels() or {}
  local seen={}
  for _,name in ipairs(names) do
    local k=name:lower()
    seen[k]=(seen[k] or 0)+1
  end
  local choices={}
  for _,name in ipairs(names) do
    if allowed(name) and seen[name:lower()]==1 then choices[#choices+1]=name end
  end
  return choices
end
function R.destination()
  if not rep.name then return "Choose a destination" end
  return (rep.key and "DM   " or "Channel   ")..rep.name
end
-- Keep the transmitted text compact. Only the last *tested* location is
-- eligible, never the live GPS position. Each field is added intact.
function R.message(kind)
  local s=rep.latest
  if not s then return end
  local name=target.name:gsub("%c"," "):gsub("%s+"," ")
  if #name>18 then name=name:sub(1,18):gsub("[\194-\244][\128-\191]*$","") end
  if name=="" then name=target.pubkey end
  local line="MeshReach "..kind.." | "..name.." "..s.time
  local function add(v) if #line+#v+1<=160 then line=line.." "..v end end
  local status=({direct="Direct",no_reply="No reply x"..trip.streak,unknown="Reply (path ?)"})[s.result]
  if s.result=="relayed" then status="Via "..s.relays..(s.relays==1 and " relay" or " relays") end
  add("| "..status)
  add(fmt("%d/%d (%s)",trip.ok,trip.n,rate(trip.ok,trip.n)))
  if s.d then add(fmt("%.1fkm",s.d/1000)) end
  if rep.location and s.pos then add(fmt("GPS %.5f,%.5f",s.pos.lat,s.pos.lon)) end
  if rep.battery and sys.battery then
    local b=sys.battery()
    if b and b.pct and b.pct>=0 and b.pct<=100 then add("Bat "..floor(b.pct).."%") end
  end
  if kind=="Trip" then
    add(fmt("D%d R%d Miss%d",trip.dir,trip.via,trip.miss))
    add("Max "..trip.peak.."R")
    if trip.farM then add(fmt("Via %.1fkm",trip.farM/1000)) end
    if trip.farD then add(fmt("Direct %.1fkm",trip.farD/1000)) end
  else
    if s.ms then add("RTT "..s.ms.."ms") end
    if s.rx then add("SNR "..snr(s.rx).."dB") end
    if s.result=="no_reply" and lastGood then add("Last OK "..duration(secs(lastGood)).." ago") end
  end
  return line
end
local function hint(t)
  rep.note=t
  sys.toast(t)
end
local function completeJob()
  job=nil
  awake()
  if page=="reports" then R.screen() end
end
local function failed(reason)
  rep.auto=false
  rep.problem=true
  rep.event=nil
  hint(reason)
  completeJob()
end
-- Send only after rechecking the exact destination. SDK success is local
-- acceptance, not evidence that a person or a gateway received the message.
local function submit()
  local j=job
  local ok,err,wait
  if rep.key then ok,err,wait=mesh.send_dm(rep.name,j.line)
  else ok,err,wait=mesh.send(rep.name,j.line) end
  if not ok then
    if err=="permission requested" then failed("Allow, then preview and resend")
    elseif err=="permission denied" then failed("Send permission denied")
    elseif err=="rate limited" then
      rep.block=now()
      rep.wait=math.max(5,tonumber(wait) or 60)
      failed("Rate limited / wait "..rep.wait.."s")
    else failed("Not sent / "..tostring(err or "failed")) end
    return
  end
  rep.problem=false
  rep.last,rep.base,rep.sent,rep.event=now(),now(),j.seq,nil
  hint("Queued "..j.kind.." / unconfirmed")
  completeJob()
end
function R.advance()
  if not job then return end
  local j=job
  if j.wait then
    if secs(rep.last)<5 then return end
    j.wait=nil
  end
  if not rep.key then
    for _,name in ipairs(R.channels()) do if name==rep.name then submit() return end end
    failed("Check channel / auto off")
    return
  end
  -- WADAMESH sends DMs by name, including rooms. Reject name collisions,
  -- replacement contacts and other contact types. Scan in bounded slices.
  if j.total~=mesh.contact_count() then failed("Contacts changed / retry") return end
  local chunk=mesh.contacts(j.offset,80)
  if #chunk==0 and j.offset<j.total then failed("Check contacts") return end
  for _,c in ipairs(chunk) do
    if c.name==rep.name then
      if j.found or c.type~=mesh.NODE_CHAT or (c.pubkey or ""):lower()~=rep.key then
        failed("DM changed or ambiguous") return
      end
      j.found=j.offset
    end
    j.offset=j.offset+1
  end
  if j.offset<j.total then return end
  local c=j.found and mesh.contacts(j.found,1)[1]
  if not c or c.name~=rep.name or c.type~=mesh.NODE_CHAT or (c.pubkey or ""):lower()~=rep.key then
    failed("Check DM recipient") return
  end
  submit()
end
function R.queue(kind,line,seq)
  if job or pending then sys.toast("Wait for radio") return end
  if not rep.name or not rep.latest then sys.toast("Choose destination and test") return end
  local short=rep.last and secs(rep.last)<5
  if short and kind~="Trip" then hint("Wait 5s / not sent") return end
  if rep.block and secs(rep.block)<rep.wait then
    hint("Wait "..(rep.wait-secs(rep.block)).."s / not sent") return
  end
  local budget=mesh.stats().tx_budget_ms
  if budget and budget>=0 and budget<300 then failed("Low airtime / auto off") return end
  job={wait=short,kind=kind,line=line or R.message(kind),seq=seq or rep.latest.seq,offset=0,
    total=rep.key and mesh.contact_count() or 0}
  awake()
  R.advance()
end
function R.observe(s)
  rep.latest=s
  if not active or not rep.auto then return end
  local state=s.result
  if state=="no_reply" then
    if trip.streak<3 then rep.event=nil return end
    if rep.state~="no_reply" then rep.event="Missed" end
  elseif rep.state=="no_reply" then rep.event="Restored"
  elseif rep.state and rep.state~=state then rep.event="Change" end
  rep.state=state
end
function R.start()
  rep.base,rep.first,rep.state,rep.event=now(),trip.n,nil,nil
  rep.stop=false
end
function R.stop()
  rep.event=nil
  if job then job=nil awake() end
  rep.stop=rep.auto and rep.final
  if not pending then R.wrap() end
end
function R.wrap()
  if rep.stop then
    rep.stop=false
    if trip.n>rep.first then R.queue("Trip") end
  end
end
function R.tick()
  if job then R.advance() return end
  if not active or pending or not rep.auto or not rep.latest or trip.n<=rep.first then return end
  if rep.sent==rep.latest.seq or (rep.last and secs(rep.last)<300) then return end
  if rep.changes and rep.event then R.queue(rep.event)
  elseif secs(rep.base)>=minutes[rep.every]*60 then R.queue("Update") end
end
local function labelFor(s)
  if s.result=="direct" then return "Direct",C.good end
  if s.result=="relayed" then
    return fmt("Via %d relay%s",s.relays,s.relays==1 and "" or "s"),amber
  end
  if s.result=="unknown" then return "Reply / hops ?",C.accent end
  if s.result=="no_reply" then return "No reply",C.bad end
  return "Test incomplete",C.sub
end
local function finish(r,err)
  local s=pending
  pending=nil
  s.at=now()
  local ok=r and r.ok
  if ok then
    s.ms,s.rx,s.tx=r.rtt_ms,r.snr,r.their_snr
    if s.mode=="localrf" then s.relays=0
    else
      s.hops=r.hops
      -- The target is the centre reading. A 5-reading trace is A,B,T,B,A.
      if s.hops and s.hops>=1 and s.hops%2==1 then s.relays=(s.hops-1)//2 end
      if r.hop_snr then s.path=table.concat(r.hop_snr,"|") end
    end
    s.result=not s.relays and "unknown" or (s.relays==0 and "direct" or "relayed")
  else
    s.result=err or "no_reply"
  end
  local counted=ok or s.result=="no_reply"
  trip.seq=(trip.seq or 0)+1
  s.seq=trip.seq
  if counted then
    local mode=trip[s.mode]
    mode.n=mode.n+1
    trip.n=trip.n+1
    if ok then
      mode.ok=mode.ok+1
      trip.ok=trip.ok+1
      if s.relays==0 then
        trip.dir=trip.dir+1
        if s.d then trip.farD=max(trip.farD or 0,s.d) end
      elseif s.relays then
        trip.via=trip.via+1
        trip.peak=max(trip.peak,s.relays)
        if s.d then trip.farM=max(trip.farM or 0,s.d) end
      else trip.unknown=trip.unknown+1 end
      if trip.streak>0 and cfg.sound then sys.beep() end
      trip.streak,lastGood=0,s.at
    else
      if lastGood and trip.streak==0 and cfg.sound then sys.beep() end
      trip.streak,trip.miss=trip.streak+1,trip.miss+1
    end
    if s.pos then
      local pts=trip.points
      if #pts>=240 then table.remove(pts,1) end
      local _,color=labelFor(s)
      pts[#pts+1]={s.pos.lat,s.pos.lon,color}
    end
  end
  table.insert(samples,1,s)
  if #samples>40 then table.remove(samples) end
  record(s)
  if counted then R.observe(s) end
  if err~='closed' then R.wrap() end
  if page=="logs" and err~="closed" then logs() end
  awake()
  if err~="closed" then refresh() end
end
function app.on_ping(r)
  if not pending or pending.mode~="trace" or r.tag~=pending.tag then return end
  if not r.ok and r.err~="no reply" then
    active=false
    notice="Trace error / stopped"
    finish(nil,"error")
  else finish(r) end
end
-- Adverts are one-way observations only. They never increase success counts.
function app.on_packet(p)
  if target and p.pubkey and p.pubkey:lower()==target.pubkey then
    advert={at=now()-(p.ago_ms or 0),hops=p.hops,path=p.path and table.concat(p.path," ") or ""}
  end
end
local function hit()
  for _,h in ipairs(mesh.discovered()) do
    if h.pubkey:lower()==target.pubkey and h.type==mesh.NODE_REPEATER then return h end
  end
end
local function poll()
  local s=pending
  if s.mode=="localrf" then
    local h=hit()
    local dt=age(s.sent)
    -- Do not clear the device's shared Discover list. Reject cached entries.
    if h and h.direct and h.hops==0 and h.last_ms_ago and h.last_ms_ago<=dt
      and dt-h.last_ms_ago<=12000 and h.heard~=s.before then
      finish({ok=true,snr=h.snr,their_snr=h.their_snr})
    elseif dt>=12000 then finish(nil) end
  elseif age(s.sent)>=25000 then
    -- Firmware normally delivers a tagged result after at most 20 s.
    active=false
    notice="No callback / stopped"
    finish(nil,"error")
  end
end
local function delay()
  local g=gaps[cfg.gap]
  if cfg.back and trip.streak>=3 then return max(g,300) end
  return g
end
local function waitReason()
  local left=lastTx and delay()-secs(lastTx) or 0
  if left>0 then
    return (delay()>gaps[cfg.gap] and "Backoff  " or "Next  ")..duration(left)
  end
  if deferAt and secs(deferAt)<30 then return "Radio wait  "..duration(30-secs(deferAt)) end
  local m=moves[cfg.move]
  if m>0 then
    if not gps then return "Waiting for GPS" end
    if lastFix then
      if gps.speed_kmh and gps.speed_kmh<3 then return "Stationary" end
      local d=dist(lastFix,gps)
      if d and d<m then return fmt("Moved %.0f / %d m",d,m) end
    end
  end
end
local function send(manual)
  if pending or job or not target then return end
  if buffered then sys.toast("Waiting for CSV") return end
  if lastTx and secs(lastTx)<30 then
    sys.toast("Wait "..(30-secs(lastTx)).."s")
    return
  end
  local s={pos=gps,d=dist(gps,origin),sent=now(),elapsed=secs(started),epoch=sys.epoch(),
    mode=direct and "localrf" or "trace",trigger=manual and "manual" or "auto"}
  local dt=s.epoch and sys.datetime()
  s.time=dt and fmt("%02d:%02d:%02d",dt.hour,dt.min,dt.sec) or "+"..duration(s.elapsed)
  local tag,err
  local budget=mesh.stats().tx_budget_ms
  if budget and budget>=0 and budget<300 then err="airtime low"
  elseif direct then
    local h=hit()
    s.before=h and h.heard
    tag,err=mesh.discover(1 << mesh.NODE_REPEATER)
  else tag,err=mesh.ping(target.pubkey) end
  if not tag then
    if err=="radio busy" or err=="too fast" or err=="airtime low" then
      deferAt=now()
      notice=nil
      if not active then notice=err end
    else
      active=false
      notice=err=="permission requested" and "Allow probes, then try again" or err or "Request failed"
    end
    sys.toast(notice or err)
  else
    s.tag=tag
    pending,lastTx,lastFix,deferAt,notice=s,s.sent,gps,nil,nil
  end
  awake()
end
local function run()
  if active then
    active=false
    notice=nil
    R.stop()
  elseif not pending and not job and target then
    R.start()
    if gaps[cfg.gap]==0 then sys.toast("Manual mode: tap Test") return end
    active,notice=true,nil
    gps=fix()
    if not waitReason() then send(false) end
  end
  awake()
  refresh()
end

-- Screens share native widgets, leaving touch and keyboard focus to WADAMESH.
local function open(name)
  if map then map:close() map=nil end
  ui.clear()
  page,fields,scan=name,{},nil
end
local function clip(t,w,sz)
  local v=t
  while #t>0 and ui.text_w(v,sz)>w do
    local old=t
    t=t:gsub("[^\128-\191][\128-\191]*$","")
    v=t.."..."
    if t==old or ui.text_w("...",sz)>w then return "" end
  end
  return v
end
local function txt(t,x,y,sz,c,b)
  return ui.label(t,x,y,sz or 12,c or C.text,b or false)
end
local function field(key,x,y,sz,w,c,b)
  fields[key]={obj=txt("",x,y,sz,c,b),w=w,sz=sz}
end
local function put(key,t,c)
  local f=fields[key]
  if f.val~=t then f.obj:set(clip(t,f.w,f.sz)) f.val=t end
  if c and f.color~=c then f.obj:color(c) f.color=c end
end
local function btn(t,x,y,w,h,fn)
  return ui.button(t,x,y,w,h,fn)
end
local function row(names,fn,y,h)
  local n=#names
  for i,name in ipairs(names) do
    local x=(i-1)*W//n
    local b=btn(name,x+3,y or H-35,i*W//n-x-6,h or 32,fn[i])
    if not y then fields["b"..i]=b end
  end
end
local function head(t) txt(clip(t,W-18,16),6,2,16,C.accent,true) end
local function pane(x,y,w,h)
  if ui.panel then ui.panel(x,y,w,h,C.panel,7) end
end
local function check(t,lines,fn,cancel)
  open("check")
  head(t)
  for i,v in ipairs(lines) do txt(v,7,16+i*23,12) end
  row({"Cancel","Confirm"},{cancel,fn})
end
-- Reports are configured independently of the repeater being tested.
function R.select(name,key)
  if active or job then sys.toast("Stop and wait first") return end
  if name:find("%c") or name:match("^%s*$") or
    (key and not key:match("^%x%x%x%x%x%x%x%x$")) then sys.toast("Invalid name or key") return end
  open("confirm")
  head(key and "Confirm DM contact" or "Confirm private channel")
  local dest=txt(name,6,29,14,C.text,true)
  dest:width(W-12)
  if key then
    txt("Contact key   "..key,6,76,14,C.accent)
    txt("Check the key on the receiving radio.",6,103)
    txt("Reports go to this contact only.",6,126,12,C.sub)
  else
    txt("Only continue if this channel is private.",6,76,12,amber)
    txt("Lua cannot verify the channel key.",6,99)
    txt("Channel posts flood the mesh.",6,122,12,C.sub)
  end
  row({"Cancel",key and "Use contact" or "It is private"},{R.screen,function()
    rep.name,rep.key,rep.auto,rep.location=name,key,false,false
    rep.problem=false
    rep.note="Selected / auto off"
    R.screen()
  end})
end
local function channelMenu()
  if not mesh.channels or not mesh.send then sys.toast("Channel API unavailable") return end
  open("channels")
  head("Choose a private channel")
  local list=ui.list(3,25,W-6,H-65)
  local names=R.channels()
  if #names==0 then list:add("No eligible channels. Add one first.") end
  for _,name in ipairs(names) do list:add(name,function() R.select(name) end) end
  row({"Back"},{R.screen})
end
local function preview(final)
  if not rep.name then sys.toast("Choose Channel or DM first") return end
  if not rep.latest then sys.toast("Run a test first") return end
  if job or pending then sys.toast("Wait for radio") return end
  local kind=final and "Trip" or "Manual"
  local seq=rep.latest.seq
  local msg=R.message(kind)
  open("preview")
  txt(clip(R.destination(),W-12,14),6,2,14,C.accent,true)
  local body=txt(msg,6,27,12,C.text)
  body:width(W-14)
  txt(rep.location and "GPS enabled / check before sending" or "Coordinates off / distance may appear",
    6,H-58,12,rep.location and amber or C.sub)
  row({"Back",final and "Latest" or "Summary","Send now"},{R.screen,function() preview(not final) end,
    function()
      if seq~=rep.latest.seq then sys.toast("New result / review again") preview(final) return end
      if pending or job then sys.toast("Wait for radio") return end
      R.queue(kind,msg,seq)
      R.screen()
    end})
end
local function autoToggle()
  if rep.auto then
    rep.auto,rep.event,rep.stop,job=false,nil,false,nil
    awake()
    rep.note="Auto reports off"
    R.screen()
    return
  end
  if not rep.name then sys.toast("Choose Channel or DM first") return end
  if active or pending or job then sys.toast("Stop and wait first") return end
  open("auto")
  head("Enable automatic reports?")
  txt(clip(R.destination(),W-12,14),6,29,14,C.text,true)
  txt(fmt("Every %d min   /   Changes %s   /   End %s",minutes[rep.every],toggle(rep.changes),toggle(rep.final)),6,56)
  txt("Coordinates "..toggle(rep.location).."   /   Battery "..toggle(rep.battery),6,78,12,rep.location and amber or C.text)
  txt("Includes repeater, range and test result.",6,100,12,C.sub)
  txt(rep.key and "Only while running and on Stop." or "Posts can flood the mesh.",6,124,12,amber)
  row({"Cancel","Enable"},{R.screen,function()
    rep.auto=true
    rep.problem=false
    rep.note="Armed / Start to monitor"
    R.screen()
  end})
end
function R.screen()
  open("reports")
  txt(clip(R.destination(),W-12,14),6,1,14,C.accent,true)
  local sub=job and (job.wait and "Waiting to send summary" or "Checking DM recipient...") or rep.note or "Auto off / GPS off"
  txt(clip(sub,W-12,12),6,20,12,C.sub)
  local h=(H-76)//4
  local function setting(k)
    local v=not rep[k]
    if k=="every" then v=rep.every%#minutes+1 end
    rep[k]=v
    store.set(k,k=="every" and tostring(v) or (v and "1" or "0"))
    rep.auto=false
    rep.note="Updated / auto off"
    R.screen()
  end
  local function editable(fn)
    return function()
      if active or pending or job then sys.toast("Stop and wait first") else fn() end
    end
  end
  local function line(i,a,b,f,g)
    row({a,b},{editable(f),i==1 and g or editable(g)},38+i*h,h-3)
  end
  line(0,"Channel","DM",channelMenu,function()
    if not mesh.send_dm or not mesh.NODE_CHAT then sys.toast("DM API unavailable") return end
    pick("",0,true)
  end)
  line(1,"Every "..minutes[rep.every].." min","Auto: "..toggle(rep.auto),function() setting("every") end,autoToggle)
  line(2,"Changes: "..toggle(rep.changes),"On Stop: "..toggle(rep.final),
    function() setting("changes") end,function() setting("final") end)
  line(3,"GPS: "..toggle(rep.location),"Battery: "..toggle(rep.battery),function()
    if not rep.name then sys.toast("Select destination first") return end
    local function change()
      rep.location=not rep.location
      rep.auto=false
      rep.note="Updated / auto off"
      R.screen()
    end
    if rep.location then change() else
      check("Share coordinates?",{"Reports will include the test location",
        "when a GPS fix was available.","Check the recipient before sending."},change,R.screen)
    end
  end,function() setting("battery") end)
  row({"Home","Preview"},{drawHome,function() preview(false) end})
end
local function manual()
  if pending then sys.toast("Waiting for reply") return end
  gps=fix()
  send(true)
  refresh()
end
local function liveStatus()
  if job then return job.wait and "Waiting to send summary" or "Checking DM recipient...",C.accent end
  if notice then return notice,C.bad end
  if pending then return "Waiting for reply  "..secs(pending.sent).."s",C.accent end
  if not active then
    local m=moves[cfg.move]
    return "Idle   /   "..interval()..(m>0 and "   /   "..m.." m" or "   /   Timer only"),C.sub
  end
  return waitReason() or "Active",C.accent
end
local function advertLine()
  if not advert then return "No matching advert this trip" end
  local n=advert.hops
  local via=n and (n==0 and "direct" or n.." hops") or "hops ?"
  return "Advert   "..via.."   /   "..duration(secs(advert.at)).." ago"
end
local function breakdown(mode)
  return fmt("%d/%d   %s",mode.ok,mode.n,rate(mode.ok,mode.n))
end
refresh=function()
  if page=="summary" then
    put("counts",fmt("%d direct    %d via mesh    %d missed",trip.dir,trip.via,trip.miss))
    put("max","Farthest direct   "..range(trip.farD).."     Via   "..range(trip.farM))
    put("trace","Mesh tests      "..breakdown(trip.trace))
    put("local","Direct tests     "..breakdown(trip.localrf))
    put("peak",fmt("Most relays   %d     Unknown paths   %d",trip.peak,trip.unknown))
    put("advert",advertLine())
    return
  end
  if page~="home" then return end
  local s=samples[1]
  local title,color="Ready",C.text
  if s then title,color=labelFor(s) end
  put("title",title,color)
  put("age",s and duration(secs(s.at)).." ago" or "No tests")
  local sig="Waiting for first test"
  if s and s.result=="no_reply" then
    sig=lastGood and "Last reply  "..duration(secs(lastGood)).." ago" or "No successful test yet"
  elseif s and s.result=="error" then sig="Excluded from totals"
  elseif s then sig="SNR   Here "..snr(s.rx).."   Target "..snr(s.tx).." dB" end
  put("sig",sig)
  put("distance",range(dist(gps,origin)))
  put("rtt",s and rtt(s.ms) or "--")
  put("rate",rate(trip.ok,trip.n))
  put("gps",not gps and "No GPS" or (origin and "GPS fix" or "No pin"),gps and C.good or amber)
  put("ratio",fmt("%d/%d replies",trip.ok,trip.n))
  local status=buffered and "Saving" or (logError or not cfg.csv) and "RAM only"
    or (file and size>0 and "CSV saved" or "CSV on")
  put("csv",status,logError and amber or C.sub)
  local message,tint=liveStatus()
  if rep.auto then message=message.."  /  Auto reports"
  elseif rep.problem then message=message.." / Check Reports" tint=amber end
  put("next",message,tint)
  local a=active and "Stop" or (gaps[cfg.gap]==0 and "Timer" or "Start")
  if fields.action~=a then
    fields.b1:set(a)
    fields.b2:set(active and "Route" or "Test")
    fields.b4:set(active and "History" or "Setup")
    if fields.b1.bg then fields.b1:bg(active and C.bad or C.accent) fields.b1:color(C.bg) end
    fields.action=a
  end
end
drawHome=function()
  open("home")
  if not target then
    page="empty"
    head("MeshReach")
    txt("Choose your home repeater",6,39,16,C.text,true)
    txt("Use a repeater saved in Contacts.",6,71)
    txt("Nothing transmits until you start a test.",6,92,12,C.sub)
    row({"Choose repeater","Logs"},{function() pick("") end,logs})
    return
  end
  txt(clip(target.name,W-112,14),6,1,14,C.text,true)
  txt(direct and "DIRECT TEST" or "MESH TEST",W-96,2,12,direct and amber or C.accent,true)
  pane(3,21,W-6,51)
  field("title",11,22,24,W-114,C.text,true)
  field("age",W-94,29,12,87,C.sub)
  field("sig",11,53,12,W-21,C.sub)
  for i,k in ipairs({"distance","rtt","rate"}) do
    local x=(i-1)*W//3
    pane(x+3,76,W//3-6,42)
    txt(({"Range now","Last RTT","Success"})[i],x+10,79,12,C.sub)
    field(k,x+10,94,16,W//3-20,C.text,true)
  end
  field("gps",7,120,12,W//4)
  field("ratio",W//4+10,120,12,W//2-12,C.sub)
  field("csv",W*3//4,120,12,W//4-3)
  field("next",7,139,12,W-12)
  row({"Start","Test","Trip","Setup"},{function()
    if gaps[cfg.gap]==0 then setup() else run() end
  end,function()
    if active then routeHelp() else manual() end
  end,summary,function()
    if active then history() else setup() end
  end})
  refresh()
end

-- Read contacts in bounded pages. No global auto-add or contact edits.
local function scanStep()
  local q=scan
  local rows=mesh.contacts(q.offset,60)
  for _,c in ipairs(rows) do
    q.offset=q.offset+1
    if c.type==(q.dm and mesh.NODE_CHAT or mesh.NODE_REPEATER) and c.pubkey then
      local key=c.pubkey:lower()
      local name=(c.name or ""):gsub("%c"," ")
      if name=="" then name="Unnamed" end
      if q.restore and "k"..key==q.restore then
        c.pubkey,c.name=key,name
        choose(c) return
      end
      if not q.restore and (not q.dm or name==c.name) and (name:lower():find(q.term,1,true) or key:find(q.term,1,true)) then
        local entry={pubkey=key,name=name,lat=c.lat,lon=c.lon}
        q.list:add(key.."   "..name,function()
          if q.dm then R.select(entry.name,entry.pubkey) else choose(entry) end
        end)
        q.n=q.n+1
        if q.n>=18 then break end
      end
    end
  end
  if q.offset>=q.total or #rows==0 or q.n>=18 then
    scan=nil
    if q.restore then
      drawHome()
      if not target then sys.toast("Select a saved repeater") end
    else
      q.more=q.offset<q.total
      put("search",q.n==0 and "No match. Check Contacts or search." or
        (q.dm and "Choose receiving contact" or (q.more and "More repeaters available" or "Select a repeater by name or key")))
      fields.b3:set(q.more and "More" or "First")
    end
  end
end
pick=function(term,offset,dm)
  open("pick")
  local q={dm=dm,term=term:lower(),n=0,offset=offset or 0,total=mesh.contact_count()}
  field("search",6,3,14,W-14,C.accent)
  put("search","Reading contacts...")
  q.list=ui.list(3,25,W-6,H-65)
  row({"Back","Search","More"},{dm and R.screen or drawHome,function()
    ui.input("Name or key",term,function(t) if t then pick(t,0,dm) end end,32)
  end,function()
    if not scan then pick(term,q.more and q.offset or 0,dm) end
  end})
  scan=q
  scanStep()
end
local function save(k,v)
  cfg[k]=v
  store.set(k,type(v)=="boolean" and (v and "1" or "0") or tostring(v))
  setup()
end
local function changeMode()
  if direct then direct=false setup() return end
  if not caps.discover or not mesh.discover then sys.toast("Discovery unavailable") return end
  check("Direct test",{"Sends a zero-hop request.",
    "All nearby repeaters may reply.",
    "Only your target is counted.",
    "Mesh mode uses less local airtime."},
    function() direct=true setup() end,setup)
end
local function pin()
  local clear=origin and origin~=target
  local f=fix()
  if not clear and not f then sys.toast("GPS fix needed here") return end
  check(clear and "Use contact position?" or "At your repeater?",
    {clear and "Remove the saved GPS override." or "Use this GPS fix as the repeater site.",
    "Stored locally on this radio only.","This resets the trip. CSV files stay."},
    function()
      if clear then store.set("pin","none")
      else
        store.set("pin","k"..target.pubkey)
        store.set("lat",tostring(f.lat_e6))
        store.set("lon",tostring(f.lon_e6))
      end
      reset()
      choose(target)
    end,setup)
end
setup=function()
  if active or pending or buffered or job then sys.toast("Stop and wait for current test") return end
  open("setup")
  txt(clip(target.pubkey.."   "..target.name,W-16,14),6,2,14,C.accent,true)
  local m=moves[cfg.move]
  local h=(H-60)//4
  local function line(i,a,b,x,y)
    row({a,b},{x,y},23+i*h,h-4)
  end
  line(0,"Every: "..interval(),"Move: "..(m==0 and "Off" or m.." m"),
    function() save("gap",cfg.gap%#gaps+1) end,function() save("move",cfg.move%#moves+1) end)
  line(1,direct and "Mode: Direct" or "Mode: Mesh","Backoff: "..toggle(cfg.back),changeMode,
    function() save("back",not cfg.back) end)
  line(2,"Beep: "..toggle(cfg.sound),"GPS CSV: "..toggle(cfg.csv),
    function() save("sound",not cfg.sound) end,function()
      if not fs then sys.toast("Storage unavailable") return end
      logError=nil
      save("csv",not cfg.csv)
    end)
  line(3,"Repeater",origin and origin~=target and "Clear pin" or "Pin here",
    function() pick("") end,pin)
  row({"Done","Reports","New trip"},{drawHome,R.screen,function()
    check("Start a new trip?",{"Clear the on-screen statistics and map.",
      "Existing CSV files stay on the device."},function() reset() drawHome() end,setup)
  end})
end

summary=function()
  open("summary")
  head(active and "Trip  /  Running" or "Trip  /  Idle")
  btn("Reports",W-99,0,96,25,R.screen)
  field("counts",6,27,14,W-10,C.text,true)
  field("max",6,50,12,W-10,C.text)
  field("peak",6,71,12,W-10,C.sub)
  field("trace",6,92,12,W-10,C.accent)
  field("local",6,113,12,W-10,amber)
  field("advert",6,135,12,W-10,C.sub)
  row({"Back","History","Map","Logs"},{drawHome,history,plot,logs})
  refresh()
end
routeHelp=function()
  open("route")
  head("Checking a route")
  txt("Mesh tests follow the saved path.",6,27)
  txt("If none is saved, they try direct only.",6,46)
  txt("Park first. Stop and close MeshReach.",6,69,12,C.accent)
  txt("Contacts > your repeater > Ping",6,88,14,C.text,true)
  txt("This can flood the mesh to learn a path.",6,112,12,amber)
  txt("Wait for it to finish. Reopen and Test.",6,132)
  row({"Home","Trip"},{drawHome,summary})
end
local function heard()
  open("heard")
  head("One-way adverts")
  txt(advertLine(),6,32,12,C.text)
  txt("Last path prefixes, in receive order",6,56,12,C.sub)
  txt(clip(advert and advert.path~="" and advert.path or "--",W-18,14),6,76,14,C.accent)
  txt("An advert only proves reception here.",6,104)
  txt("Use Test for a two-way check.",6,125)
  row({"Back","Route help","Home"},{history,routeHelp,drawHome})
end
detail=function(s)
  open("detail")
  local status,color=labelFor(s)
  head(status.."   /   "..s.time)
  txt((s.mode=="trace" and "Mesh" or "Direct").." test    "..range(s.d).."    RTT  "..rtt(s.ms),6,29,14,color)
  txt("SNR   Here "..snr(s.rx).."    Target "..snr(s.tx).." dB",6,53)
  txt(s.pos and fmt("GPS   %.5f, %.5f",s.pos.lat,s.pos.lon) or "No GPS at send time",6,74,12,C.sub)
  if s.hops then
    txt("Trace readings   "..s.hops.."    /    SNR in dB",6,98,12,C.sub)
    txt(clip((s.path or "--"):gsub("|","  "),W-16,12),6,120,12,C.text)
  elseif s.result=="no_reply" then
    txt(s.mode=="trace" and "The saved route may be stale." or "No fresh direct reply in 12 seconds.",6,98,12,amber)
    txt("Another route may still work.",6,120)
  end
  row({"Back","Route help","Home"},{history,routeHelp,drawHome})
end
history=function()
  open("history")
  head("Recent tests   /   "..#samples)
  local list=ui.list(3,26,W-6,H-66)
  if #samples==0 then list:add("No tests yet") end
  for _,s in ipairs(samples) do
    local name,col=labelFor(s)
    local i=list:add(s.time.."   "..name.."   "..range(s.d),function() detail(s) end)
    list:color(i,col)
  end
  row({"Back","Adverts","Update"},{summary,heard,history})
end
logs=function()
  open("logs")
  local can=caps.export and fs and fs.export
  local t=can and "CSV files   /   Tap to export" or "CSV files   /   meshreach.d"
  if logError then t="CSV error: "..logError end
  head(t)
  local unsaved=0
  for _,s in ipairs(samples) do if not s.saved then unsaved=unsaved+1 end end
  txt("Unsaved tests in RAM   "..unsaved.."  /  40",6,26,12,unsaved>0 and amber or C.sub)
  local list=ui.list(3,46,W-6,H-86)
  local all,found={},false
  for _,e in ipairs(fs and fs.list() or {}) do
    if csvname(e.name) then all[#all+1]=e end
    if e.name==lastFile then found=true end
  end
  if lastFile and not found and fs.read(lastFile,0,1) then
    all[#all+1]={name=lastFile,size=lastSize}
  end
  table.sort(all,function(a,b) return tonumber(a.name:match("%d+"))>tonumber(b.name:match("%d+")) end)
  if #all==0 then list:add("No CSV files yet") end
  for i=1,math.min(24,#all) do
    local f=all[i]
    list:add(f.name.."    "..f.size.." bytes",function()
      if not can then sys.toast("USB Files: apps/meshreach.d") return end
      if active or pending or buffered then sys.toast("Stop monitoring before export") return end
      local dest,err=fs.export(f.name)
      sys.toast(dest and ("Transfer: "..dest) or (err or "Export failed"))
    end)
  end
  row({"Home","Save","Update"},{drawHome,saveRecent,logs})
end
plot=function()
  local pts=trip.points
  if #pts==0 then sys.toast("No GPS samples yet") return end
  if not caps.map or not wada.map then sys.toast("Map unavailable") return end
  open("plot")
  local mh=H-62
  local ok,v=pcall(wada.map.view,2,21,W-4,mh)
  if not ok or not v then summary() sys.toast("Map allocation failed") return end
  map=v
  field("tiles",5,2,12,W-10,C.sub)
  local a,b,c,d=pts[1][1],pts[1][1],pts[1][2],pts[1][2]
  for _,p in ipairs(pts) do
    a,b=math.min(a,p[1]),max(b,p[1])
    c,d=math.min(c,p[2]),max(d,p[2])
  end
  local lat,lon=(a+b)/2,(c+d)/2
  local extent=max((d-c)/(W-24),(b-a)/max(0.01,math.cos(math.rad(lat)))/(mh-20))
  local z=15
  while z>1 and extent*(256*2^z)>360 do z=z-1 end
  local function redraw()
    map:clear()
    map:center(lat,lon,z)
    for _,p in ipairs(pts) do map:marker(p[1],p[2],p[3],3) end
    local noTiles=map:tiles()==0
    put("tiles",noTiles and "No tiles / dots only" or "Direct: green   Relay: gold   Miss: red",noTiles and amber or C.sub)
  end
  row({"Back","Fit","-","+"},{summary,plot,
    function() z=max(1,z-1) redraw() end,
    function() lat,lon=pts[#pts][1],pts[#pts][2] z=math.min(19,z+1) redraw() end})
  redraw()
end
function app.on_open(w,h)
  W,H=w,max(192,h)
  caps=sys.caps and sys.caps() or {}
  if not caps.ping or not mesh.ping or not ui.list or not ui.clear or not wada.geo then
    txt("MeshReach needs WADAMESH",6,10,14,C.bad,true)
    txt("beta_102+ with Lua ping support.",6,36)
    txt("No tests have been started.",6,62)
    return
  end
  ui.scroll(h<H)
  cfg={gap=getnum("gap",4,#gaps),move=getnum("move",3,#moves),
    sound=tonumber(store.get("sound",1))==1,back=tonumber(store.get("back",1))==1,
    csv=fs~=nil and tonumber(store.get("csv",1))==1}
  active,direct=false,false
  reset()
  gps=fix()
  local k=store.get("target","")
  if type(k)=="string" and #k==9 then
    open("restore")
    head("Finding saved repeater...")
    scan={restore=k,offset=0,n=0,total=mesh.contact_count()}
    scanStep()
  else pick("") end
  wada.timer.every(1000)
end
function app.on_tick()
  if scan then scanStep() return end
  if buffered and age(lastWrite)>=1100 then
    flush()
    if page=="logs" then logs() end
  end
  gps=fix()
  if pending then poll()
  elseif job then R.advance()
  else
    R.tick()
    if active and not job and not waitReason() and (not rep.last or secs(rep.last)>=5) then send(false) end
  end
  refresh()
end
function app.on_close()
  active=false
  job=nil
  if rep then rep.stop,rep.auto=false,false end
  if pending then finish(nil,"closed") end
  if buffered then flush() end
  if map then map:close() end
  awake()
end
return app
