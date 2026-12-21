-- router.lua : turns the bore's control-panel link signals into speed
-- controller commands, so only the panel needs Redstone Links.
-- Uses Propulsion: Simulated's `links` API (built into the computer).
--
--   router        run it
--   router scan   print link frequencies as you press panel keys (fill CFG.inputs)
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
  },
  tracks = {
    left  = { name = "ship_Create_RotationSpeedController_0", invert = false },
    right = { name = "ship_Create_RotationSpeedController_1", invert = false },
  },
  drive = 64, turn = 48, maxRpm = 256, poll = 0.1,
}

local CFG_PATH = "/borehud/config/router.cfg"
if fs.exists(CFG_PATH) then
  local h = fs.open(CFG_PATH, "r")
  local saved = h and textutils.unserialise(h.readAll() or "")
  if h then h.close() end
  if type(saved) ~= "table" then error(CFG_PATH .. " isn't a valid table", 0) end
  for k, v in pairs(saved) do CFG[k] = v end
end

local args = { ... }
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

local tracks = {}
for side, t in pairs(CFG.tracks) do
  local p = peripheral.wrap(t.name)
  if not p then error("Speed controller '" .. t.name .. "' not found (run `bore_tx dump`)", 0) end
  tracks[side] = { p = p, invert = t.invert, last = nil }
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

term.clear(); term.setCursorPos(1, 1)
print("router running. Ctrl+T stops and zeroes the tracks.")

local ok, err = pcall(function()
  while true do
    local v = read()
    local fwd = v.forward - v.back
    local steer = v.right - v.left
    local L = fwd * CFG.drive + steer * CFG.turn
    local R = fwd * CFG.drive - steer * CFG.turn
    apply({ left = L, right = R })
    term.setCursorPos(1, 3); term.clearLine()
    write(("L %4d  R %4d"):format(tracks.left.last or 0, tracks.right.last or 0))
    sleep(CFG.poll)
  end
end)

for _, t in pairs(tracks) do t.last = nil end
apply({ left = 0, right = 0 })
if not ok and err ~= "Terminated" then error(err, 0) end
print("\nrouter stopped, tracks zeroed")
