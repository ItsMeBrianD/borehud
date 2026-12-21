-- router.lua : turns the bore's control-panel link signals into speed
-- controller commands, so only the panel needs Redstone Links.
-- Uses Propulsion: Simulated's `links` API (built into the computer).
--
--   router           run it
--   router scan      print link frequencies as you press panel keys (fill CFG.inputs)
--   router assign    find out which speed controller is which: nudges each one
--                    and asks (left track / right track / borehead), then saves it
--   router head on|off   with no drill input: spin the borehead up at start, or not
--
-- Actions (optional panel links, add them under inputs in router.cfg):
--   inputs.head = { a, b }   drill activation: the borehead spins up while this
--                            signal is high, stops when it's low (default: the
--                            industrial belt + crushing wheel link; set it to
--                            false to spin up at start instead)
--   inputs.snap = { a, b }   while high, slowly turn to the nearest 90 deg
--                            (A/D still override it). Heading comes from the
--                            ship API's getEuler yaw, or a navigation table.
--
-- The Avionics bridge names speed controllers ship_Create_RotationSpeedController_<n>
-- by the lowest free number, so adding one can shift which is which. The
-- router won't guess: with more than two controllers and no saved mapping it
-- refuses to drive until you run `router assign`.
--
-- Put your settings in /borehud/config/router.cfg, not in this file: updates
-- from GitHub replace this file. Any key there replaces the one below, e.g.
--   { inputs = { left = { "a", "b" }, right = { ... }, forward = { ... },
--                back = { ... } }, drive = 80 }
-- startup.lua runs it next to bore_tx on the bore's computer.

local BELT = "bits_n_tracks:industrial_belt"

local CFG = {
  inputs = {
    left     = { BELT, "createdeco:zinc_sheet" },      -- Steering Left  (A)
    right    = { BELT, "createdeco:andesite_sheet" },  -- Steering Right (D)
    forward  = { BELT, "minecraft:blaze_rod" },        -- Throttle Press (W)
    back     = { BELT, "minecraft:stick" },            -- Throttle Lift  (S)
    head     = { BELT, "create:crushing_wheel" },      -- Drill activation: head spins while on
  },
  tracks = {
    left  = { name = "ship_Create_RotationSpeedController_0", invert = false },
    right = { name = "ship_Create_RotationSpeedController_1", invert = false },
  },
  head = nil,        -- { name = "ship_Create_RotationSpeedController_2", invert = false }
  headRpm = 256,     -- borehead target speed
  headRamp = 64,     -- rpm per second while spinning up
  headOn = true,     -- spin it up when the router starts (`router head on|off`)
  drive = 64, turn = 48, maxRpm = 256, poll = 0.1,
  snapTurn = 10,     -- most rpm the snap may add to steer (keep it slow)
  snapGain = 1,      -- rpm per degree off
  snapDeadband = 0.5, -- degrees: close enough
  snapInvert = false, -- flips the turn direction (it also learns this by itself)
}
local SPEED_TYPE = "Create_RotationSpeedController"

local CFG_PATH = "/borehud/config/router.cfg"
local saved = {}
if fs.exists(CFG_PATH) then
  local h = fs.open(CFG_PATH, "r")
  saved = h and textutils.unserialise(h.readAll() or "")
  if h then h.close() end
  if type(saved) ~= "table" then error(CFG_PATH .. " isn't a valid table", 0) end
  for k, v in pairs(saved) do
    if k == "inputs" and type(v) == "table" then
      for ik, iv in pairs(v) do CFG.inputs[ik] = iv or nil end   -- per input; false removes one
    else
      CFG[k] = v
    end
  end
end

local function save()
  if not fs.exists(fs.getDir(CFG_PATH)) then fs.makeDir(fs.getDir(CFG_PATH)) end
  local h = fs.open(CFG_PATH, "w")
  h.write(textutils.serialise(saved))
  h.close()
end

local function speedControllers()
  local out = {}
  for _, n in ipairs(peripheral.getNames()) do
    if peripheral.getType(n) == SPEED_TYPE or peripheral.hasType(n, SPEED_TYPE) then out[#out + 1] = n end
  end
  table.sort(out)
  return out
end

local args = { ... }

if args[1] == "head" and (args[2] == "on" or args[2] == "off") then
  saved.headOn = args[2] == "on"
  save()
  print("Borehead " .. args[2] .. " at start. Reboot to apply.")
  return
end

if args[1] == "assign" then
  local names = speedControllers()
  if #names == 0 then print("No speed controllers bridged.") return end
  print(("Found %d speed controller(s). Each one spins at 32 rpm for 2 s;"):format(#names))
  print("watch what moves, then answer. Keep clear of the borehead.")
  local map = {}
  for _, n in ipairs(names) do
    local p = peripheral.wrap(n)
    local before = (pcall(p.getTargetSpeed) and p.getTargetSpeed()) or 0
    local answer
    repeat
      print()
      print(n .. ": spinning...")
      pcall(p.setTargetSpeed, 32)
      sleep(2)
      pcall(p.setTargetSpeed, 0)
      write("[l]eft track, [r]ight track, [h]ead, [n]othing, [a]gain? ")
      answer = (read() or ""):lower():sub(1, 1)
    until answer == "l" or answer == "r" or answer == "h" or answer == "n"
    pcall(p.setTargetSpeed, answer == "n" and before or 0)
    if answer ~= "n" then
      local role = ({ l = "left", r = "right", h = "head" })[answer]
      local invert = false
      if role ~= "head" then
        write("Did that track push the bore forward? [y/n] ")
        invert = (read() or ""):lower():sub(1, 1) == "n"
      else
        write("Did the head spin the right way? [y/n] ")
        invert = (read() or ""):lower():sub(1, 1) == "n"
      end
      if map[role] then print("(replacing " .. map[role].name .. " as " .. role .. ")") end
      map[role] = { name = n, invert = invert }
    end
  end
  if not map.left or not map.right then
    print()
    print("Need both a left and a right track; nothing saved. Run `router assign` again.")
    return
  end
  saved.tracks = { left = map.left, right = map.right }
  saved.head = map.head or false
  save()
  print()
  print("Saved to " .. CFG_PATH .. ":")
  print("  left  " .. map.left.name .. (map.left.invert and " (inverted)" or ""))
  print("  right " .. map.right.name .. (map.right.invert and " (inverted)" or ""))
  print("  head  " .. (map.head and map.head.name or "none"))
  print("Reboot to drive with it.")
  return
end

if type(links) ~= "table" then error("No `links` API (Create Propulsion: Simulated)", 0) end
local function call(f, ...)
  if type(f) ~= "function" then return nil end
  local ok, a = pcall(f, ...)
  if ok then return a end
end

if args[1] == "scan" then
  print("Press panel keys. Ctrl+T to stop.")
  local lastA, lastS
  while true do
    local a = textutils.serialise(call(links.getActiveSignals) or {}, { compact = true })
    local s = textutils.serialise(call(links.scan) or {}, { compact = true })
    if a ~= lastA then print("active: " .. a); lastA = a end
    if s ~= lastS then print("scan:   " .. s); lastS = s end
    sleep(0.2)
  end
end

for k, f in pairs(CFG.inputs) do
  if f[1] == "FILL_ME" then error("Set inputs." .. k .. " in " .. CFG_PATH .. " (run `router scan`)", 0) end
  call(links.listen, f[1], f[2])
  local ok, e = pcall(links.getLinkSignal, f[1], f[2])
  if not ok then print("WARN " .. k .. ": " .. tostring(e)) end
end

-- Which controller is which: refuse rather than guess.
if not saved.tracks and #speedControllers() > 2 then
  error(("%d speed controllers and no saved mapping: run `router assign`"):format(#speedControllers()), 0)
end
local used = {}
local tracks = {}
for _, side in ipairs({ "left", "right" }) do
  local t = CFG.tracks[side]
  if type(t) ~= "table" or not t.name then error("No " .. side .. " track: run `router assign`", 0) end
  if used[t.name] then error(t.name .. " is mapped twice: run `router assign`", 0) end
  used[t.name] = true
  local p = peripheral.wrap(t.name)
  if not p then error("Speed controller '" .. t.name .. "' (" .. side .. " track) is missing: run `router assign`", 0) end
  tracks[side] = { p = p, invert = t.invert, last = nil }
end
local head
if type(CFG.head) == "table" and CFG.head.name then
  if used[CFG.head.name] then error(CFG.head.name .. " is both a track and the head: run `router assign`", 0) end
  local p = peripheral.wrap(CFG.head.name)
  if not p then error("Borehead controller '" .. CFG.head.name .. "' is missing: run `router assign`", 0) end
  head = { p = p, invert = CFG.head.invert, rpm = 0, last = nil }
end

local function clamp(v) return math.max(-CFG.maxRpm, math.min(CFG.maxRpm, v)) end

local function read()
  local v, jobs = {}, {}
  for k, f in pairs(CFG.inputs) do
    jobs[#jobs + 1] = function() v[k] = (call(links.getLinkSignal, f[1], f[2]) or 0) / 15 end
  end
  parallel.waitForAll(table.unpack(jobs))
  return v
end

local function apply(targets)
  local jobs = {}
  for side, rpm in pairs(targets) do
    local t = tracks[side]
    local want = math.floor(clamp(t.invert and -rpm or rpm) + 0.5)
    if want ~= t.last then
      t.last = want
      jobs[#jobs + 1] = function() call(t.p.setTargetSpeed, want) end
    end
  end
  if #jobs > 0 then parallel.waitForAll(table.unpack(jobs)) end
end

-- Borehead: ramp toward headRpm while it's on (headOn, or the optional
-- inputs.head link while its signal is high), straight to 0 when it's off.
local function setHead(rpm)
  if not head then return end
  local want = math.floor(math.max(-256, math.min(256, head.invert and -rpm or rpm)) + 0.5)
  if want ~= head.last then
    head.last = want
    call(head.p.setTargetSpeed, want)
  end
end

local function stepHead(on, dt)
  if not head then return end
  if on then
    head.rpm = math.min(CFG.headRpm, head.rpm + CFG.headRamp * dt)
  else
    head.rpm = 0
  end
  setHead(head.rpm)
end

term.clear(); term.setCursorPos(1, 1)
print("router running. Ctrl+T stops the tracks and the head.")

-- Heading in degrees, or nil.
local nav = peripheral.find and peripheral.find("navigation_table")
local function heading()
  local api = (type(ship) == "table" and ship) or (type(sublevel) == "table" and sublevel) or nil
  if api and type(api.getEuler) == "function" then
    local ok, yaw = pcall(api.getEuler)
    if ok and type(yaw) == "table" then yaw = yaw.yaw or yaw[1] end
    if ok and type(yaw) == "number" then return yaw % 360 end
  end
  if nav then
    local ok, h = pcall(nav.getHeading)
    if ok and type(h) == "number" then return h % 360 end
  end
end

-- Snap to grid: steer toward the nearest multiple of 90 deg. If the error
-- keeps growing while it steers, the turn direction is backwards: flip once.
local snap = { invert = CFG.snapInvert, worse = 0, lastErr = nil, flipped = false }
local function snapSteer()
  local h = heading()
  if not h then return 0, "no heading" end
  -- pick the target once per press, so a wrong turn direction shows up as a
  -- growing error instead of settling on the 45 deg line between two targets
  snap.target = snap.target or (math.floor(h / 90 + 0.5) * 90) % 360
  local target = snap.target
  local errDeg = (target - h + 180) % 360 - 180
  if math.abs(errDeg) <= CFG.snapDeadband then
    snap.worse, snap.lastErr = 0, nil
    return 0, ("aligned %d"):format(target % 360)
  end
  if snap.lastErr and not snap.flipped then
    if math.abs(errDeg) > math.abs(snap.lastErr) + 0.05 then snap.worse = snap.worse + 1
    elseif math.abs(errDeg) < math.abs(snap.lastErr) - 0.05 then snap.worse = 0 end
    if snap.worse >= 15 then
      snap.invert, snap.flipped, snap.worse = not snap.invert, true, 0
      saved.snapInvert = snap.invert
      pcall(save)
    end
  end
  snap.lastErr = errDeg
  local rpm = math.max(-CFG.snapTurn, math.min(CFG.snapTurn, errDeg * CFG.snapGain))
  if snap.invert then rpm = -rpm end
  return rpm, ("snap %d (%.1f off)"):format(target % 360, errDeg)
end

local lastStep
local ok, err = pcall(function()
  while true do
    local v = read()
    local fwd = v.forward - v.back
    local steer = v.right - v.left
    local L = fwd * CFG.drive + steer * CFG.turn
    local R = fwd * CFG.drive - steer * CFG.turn
    local snapText = ""
    if CFG.inputs.snap and (v.snap or 0) > 0 and steer == 0 then
      local rpm
      rpm, snapText = snapSteer()
      L, R = L + rpm, R - rpm
    else
      snap.lastErr, snap.worse, snap.target = nil, 0, nil
    end
    apply({ left = L, right = R })
    local headOn = CFG.headOn
    if CFG.inputs.head then headOn = (v.head or 0) > 0 end
    local now = os.epoch("utc") / 1000
    stepHead(headOn, math.min(1, now - (lastStep or now)))
    lastStep = now
    term.setCursorPos(1, 3); term.clearLine()
    write(("L %4d  R %4d"):format(tracks.left.last or 0, tracks.right.last or 0)
      .. (head and ("  head %d"):format(head.last or 0) or "") .. (snapText ~= "" and ("  " .. snapText) or ""))
    sleep(CFG.poll)
  end
end)

for _, t in pairs(tracks) do t.last = nil end
apply({ left = 0, right = 0 })
if head then head.last = nil; setHead(0) end
if not ok and err ~= "Terminated" then error(err, 0) end
print("\nrouter stopped, tracks" .. (head and " and head" or "") .. " zeroed")
