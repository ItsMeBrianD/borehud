-- bore_tx.lua : runs on the bore's onboard computer.
-- Reads every peripheral the avionics controller bridges (plus the ship
-- itself via CC: Sable) and broadcasts a compact metrics packet over a
-- wireless/ender modem for bore_hud.lua on the smart glasses.
--
--   bore_tx          run the transmitter
--   bore_tx dump     write every peripheral, type and method to bore_dump.txt

local CFG = {
  channel  = 4242,   -- must match bore_hud.lua
  interval = 0.5,    -- seconds between packets
  name     = os.getComputerLabel() or ("bore-" .. os.getComputerID()),
  maxGeneric = 5,    -- rows shown for peripherals this script doesn't know
  hide     = {       -- peripheral names OR types to skip, e.g. ["minecraft:chest"]=true
  },
  rollWarn = 15, rollBad = 30,     -- degrees: tipping warnings
  pitchWarn = 25, pitchBad = 40,
  stressWarn = 0.80, stressBad = 0.95,
}

local PROTO = "borehud"
local args = { ... }

---------------------------------------------------------------- helpers
local function call(p, m, ...)
  local f = p and p[m]
  if type(f) ~= "function" then return nil end
  local ok, a, b, c = pcall(f, ...)
  if ok then return a, b, c end
  return nil
end

local function num(n, d, unit)
  if type(n) ~= "number" then return n == nil and "-" or tostring(n) end
  local s = string.format("%." .. (d or 1) .. "f", n)
  if unit then s = s .. " " .. unit end
  return s
end

local function yesno(b, y, n) if b == nil then return "-" end return b and (y or "yes") or (n or "no") end

-- accept {x=,y=,z=} or {1,2,3}
local function vec(t)
  if type(t) ~= "table" then return nil end
  local x, y, z = t.x or t[1], t.y or t[2], t.z or t[3]
  if type(x) == "number" and type(y) == "number" and type(z) == "number" then return x, y, z end
end

local function quat(t)
  if type(t) ~= "table" then return nil end
  local x, y, z, w = t.x or t[1], t.y or t[2], t.z or t[3], t.w or t[4]
  if type(w) == "number" and type(x) == "number" then return x, y, z, w end
end

-- rotate vector v by quaternion q (x,y,z,w)
local function qrot(qx, qy, qz, qw, vx, vy, vz)
  local tx = 2 * (qy * vz - qz * vy)
  local ty = 2 * (qz * vx - qx * vz)
  local tz = 2 * (qx * vy - qy * vx)
  return vx + qw * tx + (qy * tz - qz * ty),
         vy + qw * ty + (qz * tx - qx * tz),
         vz + qw * tz + (qx * ty - qy * tx)
end

-- heading/pitch/roll in degrees from an orientation quaternion
-- (ship +Z = forward, same convention as the Avionics nav table)
local function attitude(qx, qy, qz, qw)
  local fx, fy, fz = qrot(qx, qy, qz, qw, 0, 0, 1)
  local rx, ry, rz = qrot(qx, qy, qz, qw, 1, 0, 0)
  local hdg = math.deg(math.atan2(fx, fz)) % 360
  local pitch = math.deg(math.asin(math.max(-1, math.min(1, fy))))
  local roll = math.deg(math.asin(math.max(-1, math.min(1, ry))))
  return hdg, pitch, roll
end

local function lvl(v, warn, bad)
  if type(v) ~= "number" then return nil end
  v = math.abs(v)
  if v >= bad then return "bad" elseif v >= warn then return "warn" end
end

---------------------------------------------------------------- sections
-- a section is { title=, rows={ {label, value, status}, ... }, order= }
local function newSec(ctx, title, order)
  local s = { title = title, rows = {}, order = order or 50 }
  ctx.secs[#ctx.secs + 1] = s
  return s
end
local function row(sec, k, v, s) sec.rows[#sec.rows + 1] = { k, v, s } end

local function axisName(name)
  return name:match("_(forward)_") or name:match("_(vertical)_") or name:match("_(lateral)_")
      or name:match("_(fore)_") or name:match("_(aft)_") or name:match("_(port)_")
      or name:match("_(starboard)_") or name:match("_(up)_") or name:match("_(down)_")
end

-- "ship_createdieselgenerators:canister_block_entity_0" -> "canister 0"
local function short(name)
  local n = name:gsub("^ship_", ""):gsub("^[%w_]+:", "")
  n = n:gsub("_block_entity", ""):gsub("_tile_entity", ""):gsub("_entity", "")
  return (n:gsub("_", " "))
end

---------------------------------------------------------------- per-type readers
-- each reader: function(p, name, ctx) ; add sections or feed ctx.agg / ctx.head
local R = {}

R.altitude_sensor = function(p, name, ctx)
  local h, vs, pr = call(p, "getHeight"), call(p, "getVerticalSpeed"), call(p, "getAirPressure")
  ctx.head.alt = ctx.head.alt or h
  ctx.head.vs = ctx.head.vs or vs
  local s = newSec(ctx, "Altitude", 12)
  row(s, "Y", num(h, 1))
  row(s, "V/S", num(vs, 2, "m/s"))
  if pr then row(s, "Air", num(pr * 100, 0, "%")) end
end

R.velocity_sensor = function(p, name, ctx)
  local v = call(p, "getVelocity")
  local ax = axisName(name) or call(p, "getAxis") or "?"
  if ax == "forward" then ctx.head.fwd = v end
  ctx.agg.vel = ctx.agg.vel or {}
  ctx.agg.vel[#ctx.agg.vel + 1] = { ax, v }
end

R.gimbal_sensor = function(p, name, ctx)
  local a = call(p, "getAngles")
  if type(a) == "table" then
    ctx.head.pitch, ctx.head.roll = a[1], a[2]
    ctx.head.attSrc = "gimbal"
  end
  local rates = call(p, "getAngularRates")
  if type(rates) == "table" then ctx.head.yawRate = rates[2] end
end

R.navigation_table = function(p, name, ctx)
  local h = call(p, "getHeading")
  if h then ctx.head.hdg = h % 360 end
  if call(p, "hasTarget") then
    local s = newSec(ctx, "Nav", 15)
    row(s, "Target", tostring(call(p, "getTargetDisplayName") or call(p, "getTargetName") or "?"))
    row(s, "Dist", num(call(p, "getDistanceToTarget"), 0, "m"))
    row(s, "Bearing", num(call(p, "getRelativeAngle"), 0, "deg"))
    row(s, "dY", num(call(p, "getVerticalOffsetToTarget"), 0))
  end
end

R.physics_assembler = function(p, name, ctx)
  ctx.head.mass = ctx.head.mass or call(p, "getMass")
  local a = call(p, "isAssembled")
  if a == false then
    local s = newSec(ctx, "Assembler", 5)
    row(s, "State", "NOT ASSEMBLED", "bad")
  end
end

R.Create_Stressometer = function(p, name, ctx)
  local st, cap = call(p, "getStress"), call(p, "getStressCapacity")
  local s = newSec(ctx, "Stress " .. (name:match("_(%d+)$") or ""), 20)
  if st and cap and cap > 0 then
    local f = st / cap
    ctx.head.stress = math.max(ctx.head.stress or 0, f)
    row(s, "Load", string.format("%d / %d su", st, cap))
    row(s, "Use", num(f * 100, 0, "%"), (f >= CFG.stressBad and "bad") or (f >= CFG.stressWarn and "warn") or nil)
  else
    row(s, "Load", "no network", "warn")
  end
  if call(p, "isOverstressed") then row(s, "!", "OVERSTRESSED", "bad") end
end

R.Create_Speedometer = function(p, name, ctx)
  local s = newSec(ctx, short(name), 22)
  row(s, "Speed", num(call(p, "getSpeed"), 0, "rpm"))
end

R.Create_GantryShaft = function(p, name, ctx)
  local state = call(p, "getState")
  if state == nil and not call(p, "hasCarriage") then return end -- inner shaft parts
  local s = newSec(ctx, "Gantry " .. (name:match("_(%d+)$") or ""), 25)
  local pos, len = call(p, "getCarriagePosition"), call(p, "getRailLength")
  row(s, "State", tostring(state or "-"), (state == "stalled" or state == "failed") and "bad" or nil)
  if pos then row(s, "Pos", num(pos, 1) .. (len and (" / " .. (len - 1)) or "")) end
  local rem = call(p, "getRemainingMovement")
  if rem then row(s, "To go", num(rem, 1)) end
end

R.Create_MechanicalBearing = function(p, name, ctx)
  local s = newSec(ctx, "Bearing " .. (name:match("_(%d+)$") or ""), 25)
  row(s, "Angle", num(call(p, "getAngle"), 1, "deg"))
  row(s, "Assembled", yesno(call(p, "isAssembled")))
end

R.swivel_bearing = function(p, name, ctx)
  local s = newSec(ctx, "Swivel " .. (name:match("_(%d+)$") or ""), 25)
  row(s, "Target", num(call(p, "getTargetAngle"), 1, "deg"))
  row(s, "Locked", yesno(call(p, "isLocked")))
end

R.Create_MechanicalPiston = function(p, name, ctx)
  local s = newSec(ctx, "Piston " .. (name:match("_(%d+)$") or ""), 26)
  row(s, "Extend", num(call(p, "getOffset"), 1))
  row(s, "State", tostring(call(p, "getState") or "-"))
end

R.Create_RopePulley = function(p, name, ctx)
  local s = newSec(ctx, "Pulley " .. (name:match("_(%d+)$") or ""), 26)
  row(s, "Offset", num(call(p, "getOffset"), 1) .. " / " .. num(call(p, "getMaxLength"), 0))
end

R.rope_winch = function(p, name, ctx)
  local s = newSec(ctx, "Winch " .. (name:match("_(%d+)$") or ""), 26)
  row(s, "Rope", num(call(p, "getLength"), 1) .. " / " .. num(call(p, "getMaxLength"), 0))
end

R.portable_engine = function(p, name, ctx)
  local s = newSec(ctx, "Engine " .. short(name):gsub("portable engine ?", ""), 18)
  local lit, burn = call(p, "isLit"), call(p, "getBurnTime")
  local inf = call(p, "isTotalFuelInfinite")
  row(s, "Lit", yesno(lit, "on", "OFF"), lit == false and "bad" or nil)
  if inf then row(s, "Fuel", "infinite")
  elseif burn then
    local sec = burn / 20
    row(s, "Fuel", num(sec, 0, "s"), (sec < 10 and "bad") or (sec < 60 and "warn") or nil)
  end
  row(s, "Out", num(call(p, "getGeneratedSpeed"), 0, "rpm"))
  if call(p, "isSuperHeated") then row(s, "Heat", "superheated") end
end

R.analog_transmission = function(p, name, ctx)
  local s = newSec(ctx, "Trans " .. (name:match("_(%d+)$") or ""), 30)
  row(s, "Signal", tostring(call(p, "getSignal") or "-"))
  row(s, "Out", num(call(p, "getOutputSpeed"), 0, "rpm"))
  if call(p, "isOversaturated") then row(s, "!", "oversaturated", "warn") end
end

R.Create_RotationSpeedController = function(p, name, ctx)
  local s = newSec(ctx, "Speed ctl " .. (name:match("_(%d+)$") or ""), 30)
  row(s, "Target", num(call(p, "getTargetSpeed"), 0, "rpm"))
end

R.throttle_lever = function(p, name, ctx)
  local st = call(p, "getState")
  ctx.head.throttle = st
end

R.steering_wheel = function(p, name, ctx)
  local s = newSec(ctx, "Steering", 16)
  row(s, "Angle", num(call(p, "getAngle"), 0, "deg"))
  row(s, "Held", yesno(call(p, "isHeld")))
end

R.laser_sensor = function(p, name, ctx)
  local s = newSec(ctx, short(name), 40)
  local d = call(p, "getClosestHitDistance")
  row(s, "Hit", d and num(d, 1, "m") or "none")
end

R.wheel_mount = function(p, name, ctx)
  local a = ctx.agg.wheels or { n = 0, lifted = 0, ext = 0, minF = nil, brake = 0, spin = 0 }
  ctx.agg.wheels = a
  a.n = a.n + 1
  local lifted, ext = call(p, "isLiftedUp"), call(p, "getExtension")
  if lifted then a.lifted = a.lifted + 1 end
  a.ext = a.ext + (ext or 0)
  local f = call(p, "getTouchingFriction")
  ctx.agg.wheelList = ctx.agg.wheelList or {}
  table.insert(ctx.agg.wheelList, { name = name, ext = ext, lifted = lifted and true or false, grip = f })
  if f then a.minF = math.min(a.minF or f, f) end
  a.brake = math.max(a.brake, call(p, "getBrake") or 0)
  a.spin = math.max(a.spin, math.abs(call(p, "getAngularVelocity") or 0))
end

-- Avionics' fallback for plain kinetic blocks (drills, motors, ...): summarise
R.kinetic_provider = function(p, name, ctx)
  local a = ctx.agg.kin or { n = 0, over = 0, maxRpm = 0, src = 0 }
  ctx.agg.kin = a
  a.n = a.n + 1
  if call(p, "isOverstressed") then a.over = a.over + 1 end
  local sp = call(p, "getSpeed")
  if sp then a.maxRpm = math.max(a.maxRpm, math.abs(sp)) end
  if call(p, "hasSource") == false then a.src = a.src + 1 end
end

-- weather instruments
local function instrument(p, name, ctx)
  ctx.agg.inst = ctx.agg.inst or {}
  local v, u = call(p, "getValue"), call(p, "getUnit")
  local t = name:gsub("^ship_", ""):gsub("_%d+$", "")
  ctx.agg.inst[#ctx.agg.inst + 1] = { t, num(v, 1, u) }
end
R.thermometer, R.hygrometer, R.barometer, R.rain_gauge = instrument, instrument, instrument, instrument

-- things we never want on the HUD
local SKIP = { modem = true, computer = true, turtle = true, pocket = true, monitor = true,
  speaker = true, printer = true, drive = true, avionics_controller = true }

---------------------------------------------------------------- capability readers
local function readInventory(p, name, ctx)
  local size = call(p, "size")
  local list = call(p, "list")
  if not size or not list then return end
  local used, items = 0, 0
  for _, it in pairs(list) do used = used + 1; items = items + (it.count or 0) end
  ctx.agg.inv = ctx.agg.inv or {}
  ctx.agg.inv[#ctx.agg.inv + 1] = { short(name), used, size, items }
end

local function readFluid(p, name, ctx)
  local tanks = call(p, "tanks")
  if type(tanks) ~= "table" then return end
  local s = newSec(ctx, short(name), 35)
  local any = false
  for _, t in pairs(tanks) do
    if t.name then
      any = true
      local fluid = t.name:gsub("^.-:", "")
      row(s, fluid:sub(1, 12), num(t.amount or 0, 0, "mB"))
      ctx.agg.fluid = ctx.agg.fluid or {}
      table.insert(ctx.agg.fluid, { fluid, t.amount or 0 })
    end
  end
  if not any then row(s, "Tank", "empty", "warn") end
end

local function readEnergy(p, name, ctx)
  local e, c = call(p, "getEnergy"), call(p, "getEnergyCapacity")
  if not e then return end
  local s = newSec(ctx, short(name), 34)
  local f = (c and c > 0) and e / c or nil
  row(s, "FE", string.format("%d / %d", e, c or 0), f and f < 0.1 and "warn" or nil)
end

---------------------------------------------------------------- generic fallback
local BLACK = { "Error", "Exception", "Tensor", "Instruction", "Detail", "Id$", "Metadata",
  "Contraption", "Points", "Raw", "Default", "Normal", "Vector", "Rad$", "Item" }
local function readGeneric(p, name, ctx)
  local methods = peripheral.getMethods(name) or {}
  table.sort(methods)
  local s
  local shown = 0
  for _, m in ipairs(methods) do
    if shown >= CFG.maxGeneric then break end
    local ok = m:match("^get") or m:match("^is") or m:match("^has")
    if ok then
      for _, b in ipairs(BLACK) do if m:match(b) then ok = false break end end
    end
    if ok then
      local v = call(p, m)
      local tv = type(v)
      if tv == "number" or tv == "boolean" or (tv == "string" and #v <= 18) then
        s = s or newSec(ctx, short(name), 60)
        local label = m:gsub("^get", ""):gsub("^is", ""):gsub("^has", "has ")
        row(s, label:sub(1, 12), tv == "number" and num(v, 2) or tostring(v))
        shown = shown + 1
      end
    end
  end
end

---------------------------------------------------------------- ship-level APIs
-- CC: Sable adds `sublevel`; Propulsion: Simulated adds a ship API (global
-- name guessed as `ship`). Neither is required: Avionics sensors cover the
-- same headline numbers (gimbal = pitch/roll, nav table = heading, ...).
local function shipApi()
  if type(sublevel) == "table" then return sublevel, "sublevel" end
  if type(ship) == "table" and type(ship.getVelocity) == "function" then return ship, "ship" end
end

local function readShip(ctx)
  local api, which = shipApi()
  if not api then return end
  ctx.head.src = which
  if which == "ship" and call(api, "isOnShip") == false then return end
  local vel, pose, pos, ori, mass, sname, eyaw
  parallel.waitForAll(
    function() eyaw = call(api, "getEuler") end,
    function() vel = call(api, "getLinearVelocity") or call(api, "getVelocity") end,
    function() pose = call(api, "getLogicalPose") end,
    function() pos = call(api, "getPosition") end,
    function() ori = call(api, "getOrientation") end,
    function() mass = call(api, "getMass") end,
    function() sname = call(api, "getName") end
  )
  if type(sname) == "string" then ctx.shipName = sname end
  if which == "ship" then
    local sec = newSec(ctx, "Ship", 10)
    if type(mass) == "number" then row(sec, "Mass", num(mass, 0)) end
  end
  if type(mass) == "number" then ctx.head.mass = mass end
  local vx, vy, vz = vec(vel)
  if vx then
    ctx.head.speed = math.sqrt(vx * vx + vy * vy + vz * vz)
    ctx.head.vs = ctx.head.vs or vy
  end
  if type(pose) == "table" then
    pos = pos or pose.position or pose.pos or pose.translation
    ori = ori or pose.orientation or pose.rotation or pose.rot or pose.quaternion
  end
  local px, py, pz = vec(type(pos) == "table" and (pos.position or pos) or nil)
  if px then ctx.head.pos = { px, py, pz }; ctx.head.alt = ctx.head.alt or py end
  local qx, qy, qz, qw = quat(type(ori) == "table" and (ori.quaternion or ori.orientation or ori) or nil)
  -- Propulsion getEuler(): first value is yaw in degrees (confirmed in-game)
  if type(eyaw) == "number" then ctx.head.hdg = ctx.head.hdg or (eyaw % 360) end
  if qx then
    local h, pi, ro = attitude(qx, qy, qz, qw)
    ctx.head.hdg = ctx.head.hdg or h
    if ctx.head.attSrc == nil then ctx.head.pitch, ctx.head.roll, ctx.head.attSrc = pi, ro, which end
  end
end

---------------------------------------------------------------- one sample
local function sample()
  local ctx = { secs = {}, agg = {}, head = {} }
  local jobs = {}

  for _, name in ipairs(peripheral.getNames()) do
    local ptype = peripheral.getType(name)
    if not SKIP[ptype] and not CFG.hide[name] and not CFG.hide[ptype] then
      local p = peripheral.wrap(name)
      jobs[#jobs + 1] = function()
        local reader = R[ptype]
        if reader then
          reader(p, name, ctx)
        elseif peripheral.hasType(name, "inventory") then
          readInventory(p, name, ctx)
        elseif peripheral.hasType(name, "fluid_storage") then
          readFluid(p, name, ctx)
        elseif peripheral.hasType(name, "energy_storage") then
          readEnergy(p, name, ctx)
        else
          readGeneric(p, name, ctx)
        end
      end
    end
  end
  jobs[#jobs + 1] = function() readShip(ctx) end

  local bridged = 0
  for _, name in ipairs(peripheral.getNames()) do
    if name:match("^ship_") then bridged = bridged + 1 end
  end
  if bridged == 0 then
    local s = newSec(ctx, "Ship bridge", 1)
    row(s, "Bridged", "none", "bad")
    row(s, "Fix", "wired modem+cable")
  end

  -- batches all mainThread calls into as few ticks as possible
  parallel.waitForAll(table.unpack(jobs))

  -- aggregate sections
  local a = ctx.agg
  if a.vel then
    local s = newSec(ctx, "Velocity", 11)
    table.sort(a.vel, function(x, y) return x[1] < y[1] end)
    for _, v in ipairs(a.vel) do row(s, v[1], num(v[2], 2, "m/s")) end
  end
  if a.wheels then
    local w = a.wheels
    local s = newSec(ctx, "Tracks/Wheels (" .. w.n .. ")", 14)
    row(s, "Grounded", (w.n - w.lifted) .. " / " .. w.n, w.lifted > 0 and (w.lifted * 2 >= w.n and "bad" or "warn") or nil)
    row(s, "Susp avg", num(w.ext / w.n, 2))
    if w.minF then row(s, "Grip min", num(w.minF, 2), w.minF < 0.6 and "warn" or nil) end
    if w.brake > 0 then row(s, "Brake", num(w.brake * 100, 0, "%"), "warn") end
    ctx.head.grounded = { w.n - w.lifted, w.n }
    ctx.head.grip = w.minF
  end
  if a.fluid then
    -- one entry per fluid, summed over tanks
    local by, order = {}, {}
    for _, f in ipairs(a.fluid) do
      if not by[f[1]] then by[f[1]] = 0; order[#order + 1] = f[1] end
      by[f[1]] = by[f[1]] + f[2]
    end
    ctx.head.fluids = {}
    for _, n in ipairs(order) do ctx.head.fluids[#ctx.head.fluids + 1] = { n, by[n] } end
  end
  if a.kin then
    local k = a.kin
    local s = newSec(ctx, "Kinetics (" .. k.n .. ")", 21)
    row(s, "Max", num(k.maxRpm, 0, "rpm"))
    if k.over > 0 then row(s, "Overstr.", tostring(k.over), "bad") end
  end
  if a.inv then
    local s = newSec(ctx, "Storage", 36)
    local tu, ts = 0, 0
    for _, i in ipairs(a.inv) do tu, ts = tu + i[2], ts + i[3] end
    local f = ts > 0 and tu / ts or 0
    ctx.head.cargo = f
    row(s, "Slots", tu .. " / " .. ts, (f > 0.95 and "bad") or (f > 0.8 and "warn") or nil)
    if #a.inv > 1 then
      for _, i in ipairs(a.inv) do row(s, i[1]:sub(1, 12), i[2] .. "/" .. i[3]) end
    end
  end
  if a.inst then
    local s = newSec(ctx, "Weather", 45)
    for _, i in ipairs(a.inst) do row(s, i[1], i[2]) end
  end

  -- warnings on attitude
  local h = ctx.head
  h.rollS = lvl(h.roll, CFG.rollWarn, CFG.rollBad)
  h.pitchS = lvl(h.pitch, CFG.pitchWarn, CFG.pitchBad)

  table.sort(ctx.secs, function(x, y)
    if x.order ~= y.order then return x.order < y.order end
    return x.title < y.title
  end)
  for _, s in ipairs(ctx.secs) do s.order = nil end

  return {
    proto = PROTO, v = 1,
    id = os.getComputerID(),
    name = ctx.shipName or CFG.name,
    t = os.epoch("utc"),
    head = h,
    secs = ctx.secs,
    wheels = ctx.agg.wheelList,
  }
end

---------------------------------------------------------------- dump mode
if args[1] == "dump" then
  local f = fs.open("bore_dump.txt", "w")
  local function out(s) print(s); f.writeLine(s) end
  for _, name in ipairs(peripheral.getNames()) do
    out(name .. "  [" .. table.concat({ peripheral.getType(name) }, ", ") .. "]")
    local m = peripheral.getMethods(name) or {}
    table.sort(m)
    f.writeLine("    " .. table.concat(m, ", "))
  end
  -- any non-standard global tables (mod-added APIs)
  local std = { _G=1, _ENV=1, bit32=1, colors=1, colours=1, commands=1, coroutine=1, debug=1, disk=1,
    fs=1, gps=1, help=1, http=1, io=1, keys=1, math=1, multishell=1, os=1, package=1, paintutils=1,
    parallel=1, peripheral=1, pocket=1, rednet=1, redstone=1, rs=1, settings=1, shell=1, string=1,
    table=1, term=1, textutils=1, turtle=1, utf8=1, vector=1, window=1, _HOST=1, _CC_DEFAULT_SETTINGS=1 }
  for k, v in pairs(_G) do
    if type(v) == "table" and not std[k] then
      local fns = {}
      for fk, fv in pairs(v) do if type(fv) == "function" then fns[#fns + 1] = fk end end
      table.sort(fns)
      out("global API '" .. k .. "': " .. #fns .. " functions")
      f.writeLine("    " .. table.concat(fns, ", "))
    end
  end
  local api, which = shipApi()
  out("ship API used: " .. tostring(which or "none (headline uses Avionics sensors)"))
  if api then
    for _, m in ipairs({ "isOnShip", "getName", "getMass", "getVelocity", "getLinearVelocity",
        "getPosition", "getOrientation", "getLogicalPose", "getEuler" }) do
      if api[m] then
        local r = { pcall(api[m]) }
        f.writeLine(m .. " = " .. textutils.serialise(r))
      end
    end
  end
  f.writeLine("sample = " .. textutils.serialise(sample()))
  f.close()
  print("Wrote bore_dump.txt")
  return
end

---------------------------------------------------------------- main loop
local modem = peripheral.find("modem", function(_, m) return m.isWireless and m.isWireless() end)
if not modem then error("No wireless or ender modem attached to this computer", 0) end

term.clear(); term.setCursorPos(1, 1)
print(("bore_tx: '%s' on channel %d"):format(CFG.name, CFG.channel))
print("Ctrl+T to stop. 'bore_tx dump' lists peripherals.")

-- Suspension tuning (lib/tune.lua): always on. `tune` prints the report,
-- `tune reset` starts a new test drive.
local TUNE_FILE, TUNE_RESET = "/borehud/logs/tune.txt", "/borehud/logs/tune.reset"
local okTune, Tune = pcall(dofile, "/borehud/lib/tune.lua")
local tune = okTune and type(Tune) == "table" and Tune.new() or nil
local tuneSavedAt = 0
local function saveTune()
  pcall(function()
    if not fs.exists("/borehud/logs") then fs.makeDir("/borehud/logs") end
    local f = fs.open(TUNE_FILE, "w")
    f.write(table.concat(tune:lines(), "\n") .. "\n")
    f.close()
  end)
end

local sent = 0
while true do
  local started = os.clock()
  local ok, pkt = pcall(sample)
  if ok then
    local wheels = pkt.wheels
    pkt.wheels = nil
    if tune then
      if fs.exists(TUNE_RESET) then fs.delete(TUNE_RESET); tune = Tune.new() end
      local h = pkt.head
      local spd = h.speed or (h.fwd and math.abs(h.fwd)) or 0
      tune:add(wheels, h.roll, h.pitch, os.epoch("utc") / 1000, spd > 0.2)
      h.tune, h.tuneS = tune:hint()
      if os.clock() - tuneSavedAt >= 15 and tune.n > 0 then tuneSavedAt = os.clock(); saveTune() end
    end
    modem.transmit(CFG.channel, CFG.channel, pkt)
    sent = sent + 1
    term.setCursorPos(1, 4); term.clearLine()
    write(("sent %d  sections %d  (%.2fs)"):format(sent, #pkt.secs, os.clock() - started))
  else
    term.setCursorPos(1, 5); term.clearLine()
    write("sample error: " .. tostring(pkt))
  end
  sleep(math.max(0.05, CFG.interval - (os.clock() - started)))
end
