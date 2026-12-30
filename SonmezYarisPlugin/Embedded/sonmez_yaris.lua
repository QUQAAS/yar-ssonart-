local sim = ac.getSim()

-- Pist çizgisi sunucudan gelir (SPLINE_DATA); gelmezse oyundaki fast_lane.ai kullanılır
local pts, dist, grid, total = {}, {}, {}, 0
local function key(x, z) return math.floor(x / 100) .. ':' .. math.floor(z / 100) end
for x, y, z in (SPLINE_DATA or ''):gmatch('(%S+) (%S+) (%S+);') do
  local v = vec3(tonumber(x), tonumber(y), tonumber(z))
  local n = #pts
  if n > 0 then total = total + v:distance(pts[n]) end
  pts[n + 1], dist[n + 1] = v, total
  local k = key(v.x, v.z)
  grid[k] = grid[k] or {}
  table.insert(grid[k], n + 1)
end
if #pts > 1 then total = total + pts[1]:distance(pts[#pts]) end

local function trackLen()
  if total > 0 then return total end
  return ac.getSim().trackLengthM
end

local function toWorld(p)
  if total == 0 then return ac.trackProgressToWorldCoordinate(p) end
  local d, lo, hi = (p % 1) * total, 1, #pts
  while lo < hi do
    local m = math.floor((lo + hi + 1) / 2)
    if dist[m] <= d then lo = m else hi = m - 1 end
  end
  local a, b = pts[lo], pts[lo % #pts + 1]
  local seg = a:distance(b)
  return a + (b - a) * (seg > 0 and (d - dist[lo]) / seg or 0)
end

local function toProgress(pos)
  if total == 0 then return ac.worldCoordinateToTrackProgress(pos) end
  local best, bi = math.huge, nil
  local function try(i)
    local d = pos:distance(pts[i])
    if d < best then best, bi = d, i end
  end
  for dx = -1, 1 do
    for dz = -1, 1 do
      for _, i in ipairs(grid[key(pos.x + dx * 100, pos.z + dz * 100)] or {}) do try(i) end
    end
  end
  if not bi then for i = 1, #pts, 8 do try(i) end end
  -- en yakın noktanın iki yanındaki parçaya izdüşüm
  local result, near = dist[bi], math.huge
  for _, i in ipairs({ (bi - 2) % #pts + 1, bi }) do
    local a, ab = pts[i], pts[i % #pts + 1] - pts[i]
    local l2 = ab:dot(ab)
    local t = l2 > 0 and math.max(0, math.min(1, (pos - a):dot(ab) / l2)) or 0
    local d = pos:distance(a + ab * t)
    if d < near then near, result = d, dist[i] + math.sqrt(l2) * t end
  end
  return (result / total) % 1
end
local INVITE, ACCEPT, REJECT, FINISH, CANCEL, FALSESTART = 1, 2, 3, 4, 5, 6
local DRAG, SPRINT, ROLL, POLICE, DRIFT, TOP, GAP, TRAP = 1, 2, 3, 4, 5, 6, 7, 8
local OVER = 7
local NAMES = { 'DRAG', 'SPRINT', 'ROLL YARIŞI', 'POLİS - HIRSIZ', 'DRIFT KAPIŞMASI', 'MAKSİMUM HIZ', 'FARK YARIŞI', 'HIZ KAPANI' }
local LIMIT = { [DRIFT] = 60, [TOP] = 30 }

local menuOpen, mode = false, nil
local dragM, normalM = 400, 2000
local gapM, escM = 300, 600 -- fark yarışı hedefi, polisten kaçış mesafesi
local ROLLGO, ROLL_KMH = 8, 80
local driftPts = 2000 -- drift puan sınırı, 0 = sınırsız (60 sn)
local REACHED = 10000000 -- sınıra ulaşanın sonucu: ne kadar erkense o kadar büyük
local iAmCop = true
local incoming, outgoing, race = nil, nil, nil
local msg, msgUntil = '', 0
local flashUntil = 0
local rematch = nil

local function toast(t) msg, msgUntil = t, os.clock() + 4 end
local function wrap(d) return (d + 0.5) % 1 - 0.5 end
local function isTraffic(c) return c.isHidingLabels end

local function carBySession(id)
  for i = 0, sim.carsCount - 1 do
    local c = ac.getCar(i)
    if c and c.isConnected and c.sessionID == id then return c end
  end
end

-- Hız kapanı yarışı: her 500 m'ye bir kapan (en az 2, en çok 12), sonuncusu bitişte
local function trapsFor(meters) return math.max(2, math.min(12, math.floor(meters / 500))) end

local send, begin, finish
local result = ac.OnlineEvent({ ac.StructItem.key('sonmezResult'),
  mode = ac.StructItem.int32(), value = ac.StructItem.int32(), meters = ac.StructItem.int32() }, function() end)
local event = ac.OnlineEvent({
  key = ac.StructItem.key('sonmez_yaris_v2'),
  to = ac.StructItem.int16(), kind = ac.StructItem.int16(),
  mode = ac.StructItem.int16(), meters = ac.StructItem.int32(),
  start = ac.StructItem.float(), dir = ac.StructItem.int16(),
  traffic = ac.StructItem.boolean(), cop = ac.StructItem.boolean(), time = ac.StructItem.double()
}, function(sender, d)
  if not sender or sender.index == 0 or d.to ~= ac.getCar(0).sessionID then return end
  local from = sender.sessionID
  if d.kind == INVITE then
    if race or grp or incoming then return send(from, REJECT) end
    incoming = { from = from, name = ac.getDriverName(sender.index), mode = d.mode,
      meters = d.meters, start = d.start, dir = d.dir, traffic = d.traffic, cop = d.cop, till = os.clock() + 15 }
  elseif d.kind == ACCEPT and outgoing and outgoing.to == from then
    begin(outgoing, from, d.time, true)
    outgoing = nil
  elseif d.kind == REJECT and outgoing and outgoing.to == from then
    outgoing = nil; toast('İstek reddedildi')
  elseif d.kind == ROLLGO and race and race.other == from and race.waiting then
    race.waiting, race.startAt, race.start = false, d.time, d.start
  elseif d.kind == FINISH and race and race.other == from then
    race.otherTime = d.time
  elseif d.kind == OVER and race and race.other == from then
    finish(d.time == 1, 0, d.time == 1 and 'KAZANDIN!' or 'KAYBETTİN')
  elseif d.kind == FALSESTART and race and race.other == from then
    finish(true, 0, 'Rakip erken kalktı, KAZANDIN!')
  elseif d.kind == CANCEL then
    if race and race.other == from then race = nil; toast('Rakip yarıştan çıktı') end
    if incoming and incoming.from == from then incoming = nil end
  end
end)

send = function(to, kind, data)
  local d = data or {}
  event({ to = to, kind = kind, mode = d.mode or 0, meters = d.meters or 0,
    start = d.start or 0, dir = d.dir or 1, traffic = d.traffic ~= false, cop = d.cop == true, time = d.time or 0 })
end

-- isteği gönderen solda, kabul eden sağda
local function lineUp(info, isSender)
  if not physics or (physics.allowed and not physics.allowed()) then return toast('Işınlama izni yok: elle yan yana gelin') end
  local a = toWorld(info.start)
  local f = toWorld((info.start + info.dir * 2 / trackLen()) % 1) - a
  f.y = 0; f:normalize()
  local side = vec3(f.z, 0, -f.x) * (isSender and 2.5 or -2.5)
  -- setCarPosition yönü ters ister
  if not pcall(physics.setCarPosition, 0, a + side + vec3(0, 0.2, 0), -f) then
    toast('Işınlanamadı: elle yan yana gelin')
  end
end

begin = function(info, other, startAt, isSender)
  race = { mode = info.mode, meters = info.meters, start = info.start, dir = info.dir,
    traffic = info.traffic, other = other, startAt = startAt, chaser = isSender == info.cop, isSender = isSender,
    driven = 0, last = info.start, caught = 0, score = 0,
    traps = info.mode == TRAP and trapsFor(info.meters) or 0, passed = 0 }
  if info.mode == DRAG or info.mode == SPRINT or info.mode == TRAP or info.mode == ROLL then lineUp(info, isSender) end
  -- roll yarışında sayım, iki araç da hıza ulaşınca başlar
  if info.mode == ROLL then race.waiting, race.startAt, race.waited = true, math.huge, 0 end
end

local function invite(target)
  local me = ac.getCar(0)
  local len = trackLen()
  if mode ~= POLICE and mode ~= DRIFT and mode ~= TOP and len < 100 then return toast(SPLINE_DATA and 'Bu pistte AI çizgisi (fast_lane.ai) yok' or 'Sunucu pist çizgisini göndermedi (fast_lane.ai)') end
  local p = toProgress(me.position)
  local ahead = toWorld((p + 0.001) % 1)
  local dir = (ahead - toWorld(p)):dot(me.look) >= 0 and 1 or -1
  local m = mode == DRAG and dragM or (mode == SPRINT or mode == ROLL or mode == TRAP) and math.min(normalM, math.floor(len * 0.9))
    or mode == GAP and gapM or mode == POLICE and escM or mode == DRIFT and driftPts or 0
  outgoing = { to = target, mode = mode, meters = m, start = p, dir = dir,
    traffic = true, cop = iAmCop, till = os.clock() + 15 }
  send(target, INVITE, outgoing)
  toast('İstek gönderildi')
end

local function accept()
  local startAt = sim.currentSessionTime + 5000
  outgoing, rematch = nil, nil
  send(incoming.from, ACCEPT, { time = startAt })
  begin(incoming, incoming.from, startAt, false)
  incoming = nil
end

local function doRematch()
  local r = rematch
  rematch = nil
  if not carBySession(r.to) then return toast('Rakip oyunda değil') end
  mode = r.mode
  if r.mode == DRAG then dragM = r.meters
  elseif r.mode == DRIFT then driftPts = r.meters
  elseif r.mode == GAP then gapM = r.meters
  elseif r.mode == POLICE then escM = r.meters
  elseif r.meters > 0 then normalM = r.meters end
  invite(r.to)
end

local lobby, grp = nil, nil
local gev = ac.OnlineEvent({ ac.StructItem.key('sonmezGrup'), kind = ac.StructItem.int32(),
  meters = ac.StructItem.int32(), value = ac.StructItem.int32(), dir = ac.StructItem.int32(),
  start = ac.StructItem.float() }, function(sender, d)
  if sender then return end -- sadece sunucu
  if d.kind == 10 then
    lobby = { meters = d.meters, tour = d.value == 1, till = os.clock() + 15, joined = false }
  elseif d.kind == 11 then -- value = grid sırası
    lobby, race, incoming, outgoing, rematch = nil, nil, nil, nil, nil
    grp = { meters = d.meters, start = d.start, dir = d.dir, startAt = sim.currentSessionTime + 6000, driven = 0 }
    if physics and (not physics.allowed or physics.allowed()) then
      local a = toWorld(d.start)
      local f = toWorld((d.start + d.dir * 2 / trackLen()) % 1) - a
      f.y = 0; f:normalize()
      local pos = a + vec3(f.z, 0, -f.x) * ((d.value % 3 - 1) * 3.2) - f * (math.floor(d.value / 3) * 7)
      pcall(physics.setCarPosition, 0, pos + vec3(0, 0.2, 0), -f)
    else toast('Işınlama izni yok: başlangıca elle gelin') end
  end
end)
local function gsend(kind, meters, value, start, dir)
  gev({ kind = kind, meters = meters or 0, value = value or 0, start = start or 0, dir = dir or 1 })
end

local function createGroup(tour)
  if trackLen() < 100 then return toast(SPLINE_DATA and 'Bu pistte AI çizgisi yok' or 'Sunucu pist çizgisini göndermedi (fast_lane.ai)') end
  local me = ac.getCar(0)
  local p = toProgress(me.position)
  local ahead = toWorld((p + 0.001) % 1) - toWorld(p)
  local m = mode == DRAG and dragM or math.min(normalM, math.floor(trackLen() * 0.9))
  gsend(1, m, tour and 1 or 0, p, ahead:dot(me.look) >= 0 and 1 or -1)
end

local function join() lobby.joined = true; gsend(2) end

local function updateGroup()
  if lobby and os.clock() > lobby.till then lobby = nil end
  if lobby and not lobby.joined and not incoming and ac.isKeyDown(89) then join() end
  if not grp then return end
  local me = ac.getCar(0)
  local p = toProgress(me.position)
  local t = sim.currentSessionTime - grp.startAt
  if t < 0 then
    if t > -3500 then
      grp.hold = grp.hold or me.position:clone()
      if me.position:distance(grp.hold) > 1.5 then
        gsend(4); grp = nil; return toast('ERKEN KALKIŞ! Elendin')
      end
    end
  else
    grp.driven = grp.driven + wrap(p - grp.last) * grp.dir * trackLen()
    if grp.driven >= grp.meters then
      gsend(3, 0, math.floor(t)); toast(string.format('Bitirdin: %.2f sn', t / 1000)); grp = nil
      return
    elseif t > 180000 then grp = nil return
    end
  end
  grp.last = p
end

finish = function(won, value, text)
  if won and race then result({ mode = race.mode, value = math.floor(value), meters = race.meters }) end
  if race then rematch = { to = race.other, mode = race.mode, meters = race.meters, till = os.clock() + 15 } end
  race = nil; toast(text)
end

-- Polis-Hırsız rolü Sönmez Modifiye'ye bildirilir: neonlar buna göre yanar
local roles = {} -- [araç no] = { role = 1 polis / 2 hırsız, till }
local roleEvent = ac.OnlineEvent({ ac.StructItem.key('sonmezRol'), role = ac.StructItem.int32() }, function(sender, d)
  if not sender or sender.index == 0 then return end
  roles[sender.index] = d.role > 0 and { role = d.role, till = os.clock() + 3.5 } or nil
end)
local sentRole, roleT = 0, 0
local function shareRole(dt)
  local role = 0
  if race and race.mode == POLICE then role = race.chaser and 1 or 2 end
  ac.store('sonmez_rol', role)
  roleT = roleT + dt
  if role ~= sentRole or (role ~= 0 and roleT > 1) then
    sentRole, roleT = role, 0
    roleEvent({ role = role })
  end
end

-- roll kalkışı: hızı sınırın üstüne çıkarmaz
local function capSpeed(car, kmh)
  if car.speedKmh <= kmh or not physics or (physics.allowed and not physics.allowed()) then return end
  pcall(function() physics.setCarVelocity(0, car.velocity * (kmh / car.speedKmh)) end)
end

function script.update(dt)
  shareRole(dt)
  if incoming and os.clock() > incoming.till then incoming = nil end
  if outgoing and os.clock() > outgoing.till then outgoing = nil; toast('Cevap gelmedi') end
  if incoming and ac.isKeyDown(89) then accept() -- Y
  elseif incoming and ac.isKeyDown(78) then send(incoming.from, REJECT); incoming = nil end -- N
  if rematch and (os.clock() > rematch.till or race or outgoing) then rematch = nil end
  if rematch and not incoming and ac.isKeyDown(89) then doRematch() end
  updateGroup()
  if not race then return end

  local me, other = ac.getCar(0), carBySession(race.other)
  if not other then race = nil return toast('Rakip oyundan çıktı') end
  local p = toProgress(me.position)
  local t = sim.currentSessionTime - race.startAt

  if race.myTime and not race.otherTime then
    race.wait = (race.wait or 0) + dt
    if race.wait > 60 then return finish(true, race.myTime, 'Rakip bitiremedi, KAZANDIN!') end
  end
  if t > 600000 then race = nil return toast('Süre doldu, yarış iptal') end
  if race.mode == ROLL and (race.waiting or t < 0) then
    local gap = wrap(p - toProgress(other.position)) * race.dir * trackLen()
    -- öndeki araç biraz kısılır ki arkadaki yanına yetişsin
    capSpeed(me, gap > 6 and (race.waiting and ROLL_KMH - 10 or ROLL_KMH - 5) or ROLL_KMH)
    if race.waiting then
      race.waited = race.waited + dt
      if race.waited > 90 then
        send(race.other, CANCEL)
        race = nil return toast('Roll yarışı başlamadı, iptal')
      end
      if race.isSender and me.speedKmh >= ROLL_KMH - 12 and other.speedKmh >= ROLL_KMH - 12 and math.abs(gap) < 12 then
        -- bitiş mesafesi, sayım bittiğinde bulunulacak yerden ölçülür
        local start = (p + race.dir * (ROLL_KMH / 3.6 * 3) / trackLen()) % 1
        race.waiting, race.startAt, race.start = false, sim.currentSessionTime + 3000, start
        send(race.other, ROLLGO, { time = race.startAt, start = start })
      end
      race.last = p
      return
    end
  end

  -- polis ve fark yarışında kararı yalnızca isteği gönderen verir
  local function decide(iWon)
    send(race.other, OVER, { time = iWon and 0 or 1 })
    finish(iWon, 0, iWon and 'KAZANDIN!' or 'KAYBETTİN')
  end

  if race.mode == GAP then
    if t < 0 then return end
    race.dist = wrap(p - toProgress(other.position)) * race.dir * trackLen()
    if race.isSender and math.abs(race.dist) > race.meters then decide(race.dist > 0) end
    return
  end

  if race.mode == DRIFT or race.mode == TOP then
    if t < 0 then
      if t > -3500 and race.mode == TOP then race.score = 0 end
      return
    end
    local target = race.mode == DRIFT and race.meters or 0
    local rivalDone = target > 0 and (race.otherTime or 0) > REACHED / 2
    if not race.myTime then
      if race.mode == TOP then race.score = math.max(race.score, me.speedKmh)
      else
        -- kayma açısı: yan yan giderken
        local slide, spin = 0, 0
        if me.speedKmh > 15 then
          local a = math.deg(math.acos(math.clamp(me.velocity:clone():normalize():dot(me.look), -1, 1)))
          if a > 10 and a < 150 then slide = a * me.speedKmh * 0.01 end
        end
        -- sıfır çizme: hız düşük olsa da araç kendi etrafında dönerken
        if race.lastLook and dt > 0 and me.gas > 0.3 then
          local yaw = math.deg((me.look - race.lastLook):length()) / dt
          if yaw > 40 and yaw < 400 then spin = yaw * 0.2 end
        end
        race.lastLook = me.look:clone()
        race.score = race.score + math.max(slide, spin) * dt
      end
      local reached = target > 0 and race.score >= target
      if reached or rivalDone or t >= (target > 0 and 180 or LIMIT[race.mode]) * 1000 then
        race.myTime = reached and math.floor(REACHED - t) or math.floor(race.score)
        send(race.other, FINISH, { time = race.myTime })
      end
    end
    if race.myTime and race.otherTime then
      local won = race.myTime > race.otherTime or (race.myTime == race.otherTime and race.isSender)
      local mine = race.myTime > REACHED / 2 and target or race.myTime
      local his = race.otherTime > REACHED / 2 and target or race.otherTime
      finish(won, mine, string.format('%s  %d / rakip %d', won and 'KAZANDIN!' or 'KAYBETTİN', mine, his))
    end
    return
  end

  if race.mode == POLICE then
    local dist = me.position:distance(other.position)
    race.dist = dist
    if t < 5000 or not race.isSender then return end
    local runner = race.chaser and other or me
    race.caught = (dist < 12 and runner.speedKmh < 15) and race.caught + dt or 0
    if race.caught > 3 then return decide(race.chaser) end
    if dist > race.meters then return decide(not race.chaser) end
    return
  end

  if t < 0 then
    -- ışınlanma otursun diye ilk 1.5 sn beklenir, sonra 1.5 m kıpırdayan erken kalkmış sayılır
    if t > -3500 and race.mode ~= ROLL then
      race.hold = race.hold or me.position:clone()
      if me.position:distance(race.hold) > 1.5 then
        send(race.other, FALSESTART)
        race = nil return toast('ERKEN KALKIŞ! Kaybettin')
      end
    end
    race.driven = wrap(p - race.start) * race.dir * trackLen()
  elseif not race.myTime then
    race.driven = race.driven + wrap(p - race.last) * race.dir * trackLen()
    -- hız kapanında her kapandan geçiş hızı puana eklenir
    while race.passed < race.traps and race.driven >= (race.passed + 1) * race.meters / race.traps do
      race.passed = race.passed + 1
      race.score = race.score + math.floor(me.speedKmh)
      flashUntil = os.clock() + 0.25
      toast(string.format('KAPAN %d/%d: %d km/s', race.passed, race.traps, me.speedKmh))
    end
    if race.driven >= race.meters then
      race.myTime = race.mode == TRAP and race.score or t
      send(race.other, FINISH, { time = race.myTime })
    end
  end
  race.last = p
  if race.mode == TRAP and race.myTime and race.otherTime then
    local won = race.myTime > race.otherTime or (race.myTime == race.otherTime and race.isSender)
    return finish(won, race.myTime, string.format('%s  %d puan / rakip %d puan',
      won and 'KAZANDIN!' or 'KAYBETTİN', race.myTime, race.otherTime))
  end
  if race.myTime and race.otherTime then
    local won = race.myTime < race.otherTime or (race.myTime == race.otherTime and race.isSender)
    finish(won, race.myTime, string.format('%s  %.2f sn / rakip %.2f sn',
      won and 'KAZANDIN!' or 'KAYBETTİN', race.myTime / 1000, race.otherTime / 1000))
  end
end

-- NFS tarzı bitiş işareti: damalı zemin + iki direk + üst bant
local function gate(fp, isTrap)
  local len = trackLen()
  local c = toWorld(fp)
  local f = toWorld((fp + 2 / len) % 1) - c
  f.y = 0; f:normalize()
  local s, up = vec3(f.z, 0, -f.x), vec3(0, 1, 0)
  render.setBlendMode(render.BlendMode.AlphaBlend)
  render.setCullMode(render.CullMode.None)
  render.setDepthMode(render.DepthMode.ReadOnlyLessEqual)
  local white, black, yellow = rgbm(2, 2, 2, 0.9), rgbm(0, 0, 0, 0.9), rgbm(3, 1.8, 0, 0.9)
  local function quad(o, a, b, col) render.quad(o, o + a, o + a + b, o + b, col) end
  for x = 0, 11 do
    for z = 0, 2 do
      quad(c + s * (x - 6) + f * (z - 1.5) + up * 0.1, s, f, (x + z) % 2 == 0 and white or black)
      if z < 2 then quad(c + s * (x - 6) + up * (5 + z * 0.5), s, up * 0.5, (x + z) % 2 == 0 and white or black) end
    end
  end
  if isTrap then yellow = rgbm(4, 0.1, 0.1, 0.9) end -- kapan direkleri kırmızı
  if isTrap then
    -- NFS tarzı nabız gibi parlayan kapan
    local k = 0.65 + 0.35 * math.sin(os.clock() * 6)
    render.setBlendMode(render.BlendMode.BlendAdd)
    local function glow(a) return rgbm(8 * k, 0.3 * k, 0.1 * k, a) end
    for n = 1, 3 do -- yerde yumuşak hale
      quad(c + s * -7 + f * (-n * 1.5) + up * (0.12 + n * 0.01), s * 14, f * (n * 3), glow(0.18))
    end
    for _, x in ipairs({ -6.3, 6 }) do
      quad(c + s * (x - 0.3) , s * 0.9, up * 6.3, glow(0.35))
    end
    quad(c + s * -6.3 + up * 4.8, s * 12.6, up * 1.4, glow(0.3))
    render.setBlendMode(render.BlendMode.AlphaBlend)
  end
  local beam = rgbm(yellow.r, yellow.g, yellow.b, 0.35)
  quad(c + s * -0.6 + up * 8, s * 1.2, up * 80, beam)
  quad(c + f * -0.6 + up * 8, f * 1.2, up * 80, beam)
  quad(c + s * -6.3, s * 0.3, up * 6, yellow)
  quad(c + s * 6, s * 0.3, up * 6, yellow)
end

-- Polis-Hırsız neonu: polis kırmızı-mavi çakar, hırsız sabit kırmızı
local function neon(car, role)
  local size = car.aabbSize
  local hl = ((size and size.z > 1) and size.z or 4.2) * 0.5 - 0.35
  local hw = ((size and size.x > 0.8) and size.x or 1.8) * 0.5 - 0.12
  local up, f, s = vec3(0, 1, 0), car.look, car.side
  local base = car.position + up * 0.09
  local step = math.floor(os.clock() * 12) % 8
  local red, blue, off = rgbm(12, 0, 0, 1), rgbm(0, 2, 12, 1), rgbm(0, 0, 0, 0)
  local left, right = red, red
  if role == 1 then
    left = (step == 0 or step == 2) and red or off
    right = (step == 4 or step == 6) and blue or off
  end
  local function quad(o, a, b, col) render.quad(o, o + a, o + a + b, o + b, col) end
  local function half(sign, col)
    if col.mult == 0 then return end
    local out = s * sign
    local glow = rgbm(col.r, col.g, col.b, 0.22)
    for _, v in ipairs({ { 0.14, col }, { 0.6, glow } }) do
      local w, c = v[1], v[2]
      quad(base + out * (hw - w / 2) - f * hl, out * w, f * (hl * 2), c)            -- yan
      quad(base + f * (hl - w / 2), out * hw, f * w, c)                              -- ön
      quad(base - f * (hl + w / 2), out * hw, f * w, c)                              -- arka
    end
    -- tavan çakarı: uzaktan da belli olsun
    if role == 1 then
      quad(car.position + up * (((size and size.y > 0.8) and size.y or 1.4) + 0.08) - f * 0.15, out * 0.45, f * 0.3, col)
    end
  end
  half(-1, left)
  half(1, right)
end

local function drawRoles()
  render.setBlendMode(render.BlendMode.BlendAdd)
  render.setCullMode(render.CullMode.None)
  render.setDepthMode(render.DepthMode.ReadOnlyLessEqual)
  for i = 0, sim.carsCount - 1 do
    local role = 0
    if i == 0 then role = sentRole
    elseif roles[i] and os.clock() < roles[i].till then role = roles[i].role end
    local car = role > 0 and ac.getCar(i)
    if car and car.isConnected and car.distanceToCamera < 300 then neon(car, role) end
  end
  render.setBlendMode(render.BlendMode.AlphaBlend)
end

function script.draw3D()
  drawRoles()
  local len = trackLen()
  if len < 100 then return end
  local pos = ac.getCar(0).position
  if grp then gate((grp.start + grp.dir * grp.meters / len) % 1, false) end
  if race and race.mode == TRAP then -- geçilmemiş kapanlar
    for k = race.passed + 1, race.traps do
      local fp = (race.start + race.dir * (k * race.meters / race.traps) / len) % 1
      if toWorld(fp):distance(pos) < 800 then gate(fp, true) end
    end
  elseif race and race.meters > 0 and race.mode ~= GAP and race.mode ~= POLICE and race.mode ~= DRIFT and not race.waiting then
    gate((race.start + race.dir * race.meters / len) % 1, false)
  end
end

-- ============================================================ arayüz (Sönmez Modifiye teması)
local C = {
  red = rgbm(0.80, 0.07, 0.08, 1), redHot = rgbm(1.00, 0.24, 0.16, 1),
  white = rgbm(0.96, 0.96, 0.96, 1), muted = rgbm(0.64, 0.60, 0.61, 1), amber = rgbm(1.00, 0.75, 0.20, 1),
}

local italicFont
local function italicF()
  if italicFont == nil then
    local ok, f = pcall(function()
      return ui.DWriteFont('Segoe UI', ''):weight(ui.DWriteFont.Weight.Black):style(ui.DWriteFont.Style.Italic)
    end)
    italicFont = (ok and f) or false
  end
  return italicFont
end

local K = 1.2 -- yazı büyütme
local function dwidth(s, size)
  size = size * K
  local ok, v = pcall(ui.measureDWriteText, s, size)
  return (ok and v) and v.x or #s * size * 0.55
end

local function dtext(s, size, x, y, col, italic)
  size = size * K
  local f = italic and italicF()
  local pushed = f and pcall(ui.pushDWriteFont, f)
  local ok = pcall(function()
    if not pushed then ui.dwriteDrawText(s, size, vec2(x + 0.6, y), col) end
    ui.dwriteDrawText(s, size, vec2(x, y), col)
  end)
  if pushed then pcall(ui.popDWriteFont) end
  if not ok then ui.drawText(s, vec2(x, y), col) end
end

-- Seçiliyse kırmızı parlayan, değilse siyah düğme
local function chip(label, selected, w, h, id)
  local p = ui.getCursor()
  local clicked = ui.invisibleButton('syc' .. (id or label), vec2(w, h))
  local hov = ui.itemHovered()
  local p2 = vec2(p.x + w, p.y + h)
  local rr = math.min(10, h * 0.32)
  if selected then
    ui.drawRectFilled(vec2(p.x - 3, p.y - 3), vec2(p2.x + 3, p2.y + 3), rgbm(1, 0.12, 0.08, 0.12), rr + 3)
    ui.drawRectFilled(p, p2, hov and rgbm(0.78, 0.07, 0.08, 1) or rgbm(0.66, 0.05, 0.06, 1), rr)
    ui.drawRectFilled(vec2(p.x + 2, p.y + 2), vec2(p2.x - 2, p.y + h * 0.45), rgbm(1, 0.35, 0.28, 0.12), rr - 2)
    ui.drawRect(p, p2, C.redHot, rr, ui.CornerFlags.All, 1.6)
  else
    ui.drawRectFilled(p, p2, hov and rgbm(0.17, 0.07, 0.08, 1) or rgbm(0.06, 0.06, 0.07, 1), rr)
    ui.drawRect(p, p2, hov and rgbm(0.80, 0.14, 0.14, 1) or rgbm(0.30, 0.28, 0.30, 1), rr, ui.CornerFlags.All, 1.2)
  end
  local size = 14
  local tw = dwidth(label, size)
  if tw > w - 12 then size = math.max(9, size * (w - 12) / tw) end
  dtext(label, size, p.x + (w - dwidth(label, size)) * 0.5, p.y + (h - size * K * 1.3) * 0.5, C.white)
  return clicked
end

-- Ortalı ya da sola yaslı tek satır yazı
local function line(s, size, col, w, center, italic)
  local p = ui.getCursor()
  local tw = dwidth(s, size)
  if tw > w then size = size * w / tw; tw = w end
  dtext(s, size, center and p.x + (w - tw) * 0.5 or p.x, p.y, col, italic)
  ui.dummy(vec2(w, size * K * 1.35))
end

-- Bölüm başlığı: çift eğik kırmızı çizgi
local function section(title)
  ui.offsetCursorY(4)
  local p = ui.getCursor()
  ui.drawQuadFilled(vec2(p.x + 6, p.y + 1), vec2(p.x + 10, p.y + 1), vec2(p.x + 5, p.y + 17), vec2(p.x + 1, p.y + 17), C.redHot)
  ui.drawQuadFilled(vec2(p.x + 13, p.y + 1), vec2(p.x + 17, p.y + 1), vec2(p.x + 12, p.y + 17), vec2(p.x + 8, p.y + 17), C.red)
  dtext(title, 13, p.x + 24, p.y, C.white)
  ui.dummy(vec2(100, 25))
end

-- Menü üst başlığı: eğik kırmızı şeritler + parlayan yazı
local function header(w)
  local p = ui.getCursor()
  for k = 0, 3 do
    local x, a = p.x + w - 84 + k * 18, 0.14 + 0.12 * k
    ui.drawQuadFilled(vec2(x + 32, p.y), vec2(x + 22, p.y), vec2(x, p.y + 50), vec2(x + 10, p.y + 50), rgbm(0.95, 0.08, 0.06, a))
  end
  dtext('SÖNMEZ GAME WORLD', 14, p.x, p.y, C.white, true)
  for _, o in ipairs({ { 2, 0 }, { -2, 0 }, { 0, 2 }, { 0, -2 } }) do
    dtext('OYUN MODU', 25, p.x + o[1], p.y + 22 + o[2], rgbm(1, 0.1, 0.06, 0.16), true)
  end
  dtext('OYUN MODU', 25, p.x, p.y + 22, C.redHot, true)
  ui.dummy(vec2(w, 66))
end

-- Mod kutusu: solda renk çizgisi, altında kısa açıklama
local HINTS = { 'Düz yolda kapışma', 'Mesafeyi ilk bitir', 'Hareketli kalkış', 'Yakala ya da kaç',
  'Puan sınırına ilk ulaş', '30 sn içinde en hızlı', 'Ayarladığın farkı aç', 'Kapanlardan hızlı geç' }
local function tile(i, w)
  local p = ui.getCursor()
  local clicked = ui.invisibleButton('sytile' .. i, vec2(w, 56))
  local hov, on = ui.itemHovered(), mode == i
  local p2 = vec2(p.x + w, p.y + 56)
  ui.drawRectFilled(p, p2, on and rgbm(0.62, 0.05, 0.06, 1) or (hov and rgbm(0.17, 0.08, 0.09, 1) or rgbm(0.10, 0.08, 0.09, 1)), 8)
  ui.drawRectFilled(vec2(p.x, p.y + 8), vec2(p.x + 3, p.y + 48), on and C.white or C.red, 2)
  local size, tw = 13, dwidth(NAMES[i], 13)
  if tw > w - 16 then size = size * (w - 16) / tw end
  dtext(NAMES[i], size, p.x + 10, p.y + 8, C.white)
  local hs, hw = 11, dwidth(HINTS[i], 11)
  if hw > w - 16 then hs = hs * (w - 16) / hw end
  dtext(HINTS[i], hs, p.x + 10, p.y + 33, on and C.white or C.muted)
  return clicked
end

-- İlerleme çubuğu
local function bar(frac, w, col)
  local p = ui.getCursor()
  ui.drawRectFilled(p, vec2(p.x + w, p.y + 8), rgbm(1, 1, 1, 0.09), 4)
  local f = math.max(0, math.min(1, frac))
  if f > 0 then ui.drawRectFilled(p, vec2(p.x + math.max(8, w * f), p.y + 8), col, 4) end
  ui.dummy(vec2(w, 14))
end

-- Yarış düğmesi: sürüklenebilir, yeri kaydedilir
local BTN_W, BTN_H = 218, 52
local btnStore = { x = -1, y = -1 }
pcall(function() btnStore = ac.storage({ x = -1, y = -1 }, 'sonmezYarisBtn2') end)
local drag = nil
local function launcher(scr)
  local x, y = btnStore.x, btnStore.y
  if x < 0 then x, y = 0, math.floor(scr.y * 0.30) - BTN_H - 8 end
  x = math.max(0, math.min(x, scr.x - BTN_W))
  y = math.max(0, math.min(y, scr.y - BTN_H))
  ui.transparentWindow('syBtn', vec2(x, y), vec2(BTN_W, BTN_H), true, true, function()
    local p = ui.getCursor()
    local p2 = vec2(p.x + BTN_W, p.y + BTN_H)
    ui.invisibleButton('sylaunch', vec2(BTN_W, BTN_H))
    local hov, held = ui.itemHovered(), ui.itemActive()
    local mouse = ac.getUI().mousePos
    if held then
      if not drag then drag = { mx = mouse.x, my = mouse.y, x = x, y = y, moved = false } end
      local dx, dy = mouse.x - drag.mx, mouse.y - drag.my
      if math.abs(dx) + math.abs(dy) > 6 then drag.moved = true end
      if drag.moved then btnStore.x, btnStore.y = math.max(0, drag.x + dx), math.max(0, drag.y + dy) end
    elseif drag then
      if not drag.moved then menuOpen = not menuOpen end
      drag = nil
    end
    ui.drawRectFilled(p, p2, menuOpen and rgbm(0.62, 0.05, 0.06, 0.97) or (hov and rgbm(0.22, 0.06, 0.07, 0.97) or rgbm(0.07, 0.04, 0.045, 0.95)), 12)
    ui.drawRect(p, p2, C.redHot, 12, ui.CornerFlags.All, 2)
    for cx = 0, 3 do -- damalı bayrak
      for cy = 0, 3 do
        local q = vec2(p.x + 14 + cx * 7, p.y + 12 + cy * 7)
        ui.drawRectFilled(q, vec2(q.x + 7, q.y + 7), (cx + cy) % 2 == 0 and C.white or rgbm(0, 0, 0, 1))
      end
    end
    dtext('OYUN MODU', 16, p.x + 54, p.y + 6, C.white, true)
    dtext(mode and NAMES[mode] or 'Yarış seç', 10, p.x + 54, p.y + 31, C.muted)
    for k = 0, 2 do -- sürükleme tutamağı
      for c = 0, 1 do
        local q = vec2(p2.x - 16 + c * 6, p.y + 18 + k * 7)
        ui.drawRectFilled(q, vec2(q.x + 3, q.y + 3), rgbm(1, 1, 1, 0.45), 1)
      end
    end
  end)
  return x, y
end

-- Panel yüksekliği içeriğe göre kendiliğinden ayarlanır. bottom verilirse alttan hizalanır.
local heights = {}
local function panel(id, x, y, w, fn, bottom, edge)
  local h = heights[id] or 60
  local scrY = ac.getUI().windowSize.y
  if bottom then y = scrY - bottom - h else y = math.max(8, math.min(y, scrY - h - 8)) end
  ui.transparentWindow(id, vec2(x, y), vec2(w, h), true, true, function()
    ui.drawRectFilled(vec2(), vec2(w, h), rgbm(0.055, 0.03, 0.035, 0.96), 14)
    ui.drawRect(vec2(1, 1), vec2(w - 1, h - 1), edge or rgbm(0.90, 0.12, 0.10, 0.55), 14, ui.CornerFlags.All, edge and 3 or 1.5)
    ui.drawRectFilled(vec2(w * 0.3, 0), vec2(w * 0.7, 4), edge or C.redHot, 2)
    ui.setCursor(vec2(14, 12))
    ui.beginGroup()
    fn(w - 28)
    ui.endGroup()
    heights[id] = ui.getCursor().y + 10
  end)
end

function script.drawUI()
  local scr = ac.getUI().windowSize
  local cx = scr.x / 2
  local flash = flashUntil - os.clock()
  if flash > 0 then
    ui.transparentWindow('syFlash', vec2(), scr, true, false, function()
      ui.drawRectFilled(vec2(), scr, rgbm(1, 1, 1, flash * 2))
    end)
  end

  local bx, by = launcher(scr)

  if menuOpen then
    local mx = bx + BTN_W + 70 + math.floor(scr.x * 0.14)
    if mx + 390 > scr.x then mx = math.max(0, bx - 400) end
    panel('syMenu', mx, by, 390, function(w)
      local half = (w - 8) / 2
      header(w)
      section('YARIŞ MODU')
      for i = 1, #NAMES do
        if i % 2 == 0 then ui.sameLine(0, 8) end
        if tile(i, half) then mode = i end
      end
      if mode == DRAG then
        section('MESAFE')
        for k, m in ipairs({ 400, 800, 1000 }) do
          if k > 1 then ui.sameLine(0, 8) end
          if chip(m .. ' m', dragM == m, (w - 16) / 3, 44) then dragM = m end
        end
      elseif mode == POLICE then
        section('ROLÜN')
        if chip('POLİS', iAmCop, half, 38) then iAmCop = true end
        ui.sameLine(0, 8)
        if chip('HIRSIZ', not iAmCop, half, 38) then iAmCop = false end
        section('KAÇIŞ MESAFESİ  ' .. escM .. ' m')
        if chip('-100', false, half, 44) then escM = math.max(200, escM - 100) end
        ui.sameLine(0, 8)
        if chip('+100', false, half, 44) then escM = math.min(3000, escM + 100) end
      elseif mode == DRIFT then
        section('PUAN SINIRI  ' .. (driftPts > 0 and driftPts or 'YOK (60 sn)'))
        if chip('-500', false, half, 44) then driftPts = math.max(0, driftPts - 500) end
        ui.sameLine(0, 8)
        if chip('+500', false, half, 44) then driftPts = math.min(20000, driftPts + 500) end
      elseif mode == GAP then
        section('FARK MESAFESİ  ' .. gapM .. ' m')
        if chip('-50', false, half, 44) then gapM = math.max(50, gapM - 50) end
        ui.sameLine(0, 8)
        if chip('+50', false, half, 44) then gapM = math.min(2000, gapM + 50) end
      elseif mode == SPRINT or mode == ROLL or mode == TRAP then
        section('MESAFE  ' .. normalM .. ' m')
        if chip('-500', false, half, 44) then normalM = math.max(500, normalM - 500) end
        ui.sameLine(0, 8)
        if chip('+500', false, half, 44) then normalM = math.min(20000, normalM + 500) end
        if mode == TRAP then
          line(trapsFor(normalM) .. ' hız kapanı (otomatik)', 14, C.amber, w, true)
          line('Kapanlardaki hız toplamı yüksek olan kazanır', 12, C.muted, w, true)
        end
      end
      if mode == DRAG or mode == SPRINT then
        section('GRUP')
        if chip('GRUP YARIŞI KUR', false, w, 44) then createGroup(false) end
        if chip('ELEME TURNUVASI KUR', false, w, 44) then createGroup(true) end
      end
      if mode and chip('MODU KAPAT', false, w, 38) then mode, menuOpen = nil, false end
    end)
  end

  if mode and not race and not incoming then
    local list = {}
    for i = 1, sim.carsCount - 1 do
      local c = ac.getCar(i)
      if c and c.isConnected and not isTraffic(c) then list[#list + 1] = c end
    end
    local listY = (scr.y - (heights.syList or 60)) * 0.5
    if by < scr.y * 0.5 then listY = math.max(listY, by + BTN_H + 8) end -- yarış düğmesini örtmesin
    panel('syList', 20, listY, 460, function(w)
      section(NAMES[mode] .. '  -  OYUNCULAR')
      if #list == 0 then line('Başka oyuncu yok', 13, C.muted, w) end
      for _, c in ipairs(list) do
        if chip('İSTEK GÖNDER', false, 170, 44, 'inv' .. c.index) and not outgoing then invite(c.sessionID) end
        ui.sameLine(0, 10)
        ui.offsetCursorY(5)
        line(ac.getDriverName(c.index) .. '  |  ' .. ac.getCarName(c.index), 14, C.white, w - 180)
      end
    end)
  end

  if lobby and not incoming then
    panel('syLobby', cx - 245, 0, 490, function(w)
      line((lobby.tour and 'ELEME TURNUVASI' or 'GRUP YARIŞI') .. '  ' .. lobby.meters .. ' m', 18, C.redHot, w, true, true)
      if lobby.joined then line('Katıldın, diğerleri bekleniyor...', 14, C.muted, w, true)
      elseif chip('KATIL (Y)', true, w, 42) then join() end
    end, 260)
  end

  if grp then
    local left = (grp.startAt - sim.currentSessionTime) / 1000
    panel('syGrp', cx - 160, 170, 320, function(w)
      line(left > 0 and tostring(math.ceil(left)) or string.format('%d m kaldı', math.max(0, grp.meters - grp.driven)), 28, C.white, w, true, true)
    end)
  end

  if rematch and not incoming and not lobby then
    panel('syRe', cx - 150, 490, 300, function(w)
      if chip('RÖVANŞ (Y)', true, w, 44) then doRematch() end
    end)
  end

  if incoming then
    panel('syAsk', cx - 270, 0, 540, function(w)
      line('YARIŞ İSTEĞİ VAR', 24, C.redHot, w, true, true)
      line('Kabul etmek ister misiniz?', 14, C.white, w, true)
      line(incoming.name .. ' - ' .. NAMES[incoming.mode] ..
        (incoming.meters > 0 and ' ' .. incoming.meters .. (incoming.mode == DRIFT and ' puan' or ' m') or '') ..
        (incoming.mode == TRAP and '  |  ' .. trapsFor(incoming.meters) .. ' kapan' or ''), 15, C.amber, w, true)
      if incoming.mode == POLICE then line(incoming.cop and 'Sen HIRSIZ olacaksın' or 'Sen POLİS olacaksın', 14, C.muted, w, true) end
      ui.offsetCursorY(4)
      if chip('KABUL ET (Y)', true, (w - 10) / 2, 44) then accept() end
      ui.sameLine(0, 10)
      if chip('REDDET (N)', false, (w - 10) / 2, 44) and incoming then send(incoming.from, REJECT); incoming = nil end
    end, 30)
  end

  if race then
    local left = (race.startAt - sim.currentSessionTime) / 1000
    local edge, barCol = nil, C.redHot
    if race.mode == POLICE then -- çerçeve kırmızı-mavi çakar
      edge = math.floor(os.clock() * 6) % 2 == 0 and rgbm(1, 0.08, 0.08, 1) or rgbm(0.1, 0.35, 1, 1)
      barCol = edge
    end
    panel('syRace', cx - 225, 170, 450, function(w)
      local big, small, frac = '', '', nil
      if race.waiting then
        big = string.format('%d km/s', ac.getCar(0).speedKmh)
        small = ROLL_KMH .. " km/s'e çıkın, sayım başlayacak"
      elseif left > 0 then big, small = tostring(math.ceil(left)), 'Hazır ol'
      elseif race.mode == POLICE then
        big = string.format('%d m', race.dist or 0)
        small = race.chaser and 'KOVALA' or 'KAÇ'
        frac = (race.dist or 0) / race.meters
      elseif race.myTime then big, small = 'Bitti', 'Rakip bekleniyor...'
      elseif race.mode == GAP then
        big, small = string.format('%d m', race.dist or 0), string.format('fark (hedef %d m)', race.meters)
        frac = math.abs(race.dist or 0) / race.meters
      elseif race.mode == DRIFT and race.meters > 0 then
        big = string.format('%d', race.score)
        small = string.format('hedef %d puan  |  %d sn kaldı', race.meters, math.max(0, 180 + left))
        frac = race.score / race.meters
      elseif LIMIT[race.mode] then
        local rem = math.max(0, LIMIT[race.mode] + left)
        big, small = string.format('%d', race.score), string.format('%d sn kaldı', rem)
        frac = 1 - rem / LIMIT[race.mode]
      else
        big = string.format('%d m', math.max(0, race.meters - race.driven))
        small = 'kaldı'
        frac = race.driven / race.meters
        if race.mode == TRAP then
          big = string.format('%d m', math.max(0, (race.passed + 1) * race.meters / race.traps - race.driven))
          small = string.format('Kapan %d/%d  |  %d km/s  |  puan %d', math.min(race.passed + 1, race.traps),
            race.traps, ac.getCar(0).speedKmh, race.score)
        end
      end
      line(NAMES[race.mode], 13, C.muted, w, true)
      line(big, 38, C.white, w, true, true)
      line(small, 14, C.amber, w, true)
      if frac then bar(frac, w, barCol) end
      -- accept() / cancel aynı karede race'i değiştirebilir
      if chip('YARIŞI İPTAL ET', false, w, 44) and race then send(race.other, CANCEL); race = nil end
    end, nil, edge)
  end

  if os.clock() < msgUntil then
    panel('syMsg', cx - 280, 410, 560, function(w) line(msg, 20, C.white, w, true, true) end)
  end
end

ac.onRelease(function() ac.store('sonmez_rol', 0) end)
