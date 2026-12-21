-- borehud/lib/tune.lua : suspension tuning advice from a test drive.
-- bore_tx feeds it every sample (each wheel mount's extension, lifted flag
-- and grip, plus roll / pitch). It keeps running totals and turns them into
-- plain suggestions. The computer can't change the suspension: you do.
--
--   local Tune = dofile("/borehud/lib/tune.lua")
--   local t = Tune.new()
--   t:add(wheels, roll, pitch, now, moving)   -- wheels = { { name, ext, lifted, grip }, ... }
--   t:lines()   -> report lines        t:hint() -> one short line or nil
--
-- Wheel mount (Create: Avionics): getExtension() is the live suspension
-- extension, bigger = hanging lower, small = compressed against the chassis.
-- isLiftedUp() = suspension travel exceeded, no contact. getTouchingFriction()
-- is 1.0 on normal blocks, lower on ice and the like.

local Tune = {}
Tune.__index = Tune

Tune.MIN_SAMPLES = 40         -- ~20 s of driving before giving advice
Tune.LIFT_WARN = 0.05         -- lifted more than 5% of the time
Tune.STOP_WARN = 0.20         -- at the compression stop more than 20% of the time
Tune.STOP_BAND = 0.05         -- blocks above the lowest extension seen = "at the stop"
Tune.STIFF_TRAVEL = 0.03      -- blocks of travel used: less = barely moves
Tune.ROCK_PER_MIN = 20        -- roll / pitch direction changes a minute = rocking
Tune.ROCK_DEG = 1.5           -- ignore wobbles smaller than this
Tune.TILT_DEG = 5             -- a lift counts as "while tilted" past this roll

function Tune.new()
  return setmetatable({
    n = 0, moving = 0, wheels = {}, order = {},
    minExt = nil, maxExt = nil,
    rock = { roll = { flips = 0 }, pitch = { flips = 0 } },
    seconds = 0, lastT = nil,
    maxRoll = 0, maxPitch = 0, minGrip = nil,
  }, Tune)
end

local function wheel(self, name)
  local w = self.wheels[name]
  if not w then
    w = { name = name, n = 0, lifted = 0, liftedTilt = 0, stop = 0, sum = 0, min = nil, max = nil, exts = {} }
    self.wheels[name] = w
    self.order[#self.order + 1] = name
    table.sort(self.order)
  end
  return w
end

-- Count direction changes of an angle (rocking back and forth).
local function track(r, v)
  if type(v) ~= "number" then return end
  if r.last then
    local d = v - r.last
    if math.abs(d) >= Tune.ROCK_DEG then
      local dir = d > 0 and 1 or -1
      if r.dir and dir ~= r.dir then r.flips = r.flips + 1 end
      r.dir = dir
      r.last = v
    end
  else
    r.last = v
  end
end

function Tune:add(wheels, roll, pitch, now, moving)
  if type(wheels) ~= "table" or #wheels == 0 then return end
  self.n = self.n + 1
  if moving then self.moving = self.moving + 1 end
  if self.lastT and now then
    local dt = now - self.lastT
    if dt > 0 and dt < 5 then self.seconds = self.seconds + dt end
  end
  self.lastT = now
  local tilted = type(roll) == "number" and math.abs(roll) >= Tune.TILT_DEG
  if type(roll) == "number" then self.maxRoll = math.max(self.maxRoll, math.abs(roll)) end
  if type(pitch) == "number" then self.maxPitch = math.max(self.maxPitch, math.abs(pitch)) end
  track(self.rock.roll, roll)
  track(self.rock.pitch, pitch)
  for _, s in ipairs(wheels) do
    local w = wheel(self, s.name)
    w.n = w.n + 1
    if s.lifted then
      w.lifted = w.lifted + 1
      if tilted then w.liftedTilt = w.liftedTilt + 1 end
    elseif type(s.ext) == "number" then
      w.sum = w.sum + s.ext
      w.min = math.min(w.min or s.ext, s.ext)
      w.max = math.max(w.max or s.ext, s.ext)
      w.exts[#w.exts + 1] = s.ext
      if #w.exts > 600 then table.remove(w.exts, 1) end
      self.minExt = math.min(self.minExt or s.ext, s.ext)
      self.maxExt = math.max(self.maxExt or s.ext, s.ext)
    end
    if type(s.grip) == "number" then self.minGrip = math.min(self.minGrip or s.grip, s.grip) end
  end
end

local function pct(a, b) return b > 0 and math.floor(a / b * 100 + 0.5) or 0 end

local function nice(name)
  local n = name:gsub("^ship_", ""):gsub("^[%w_]+:", ""):gsub("_", " ")
  return n
end

--- Per-wheel numbers + the list of suggestions (most important first).
function Tune:analyse()
  local out = { wheels = {}, tips = {} }
  local function tip(level, text) out.tips[#out.tips + 1] = { level = level, text = text } end
  if self.n == 0 then return out end
  local liftSides, stopWheels, stiffWheels = {}, {}, {}
  for _, name in ipairs(self.order) do
    local w = self.wheels[name]
    local grounded = w.n - w.lifted
    local atStop = 0
    if self.minExt then
      for _, e in ipairs(w.exts) do
        if e <= self.minExt + Tune.STOP_BAND then atStop = atStop + 1 end
      end
    end
    local r = {
      name = nice(name), lift = pct(w.lifted, w.n), liftTilt = pct(w.liftedTilt, math.max(1, w.lifted)),
      avg = grounded > 0 and w.sum / grounded or nil, travel = w.min and (w.max - w.min) or 0,
      stop = pct(atStop, #w.exts),
    }
    out.wheels[#out.wheels + 1] = r
    if r.lift >= Tune.LIFT_WARN * 100 then liftSides[#liftSides + 1] = r end
    if r.stop >= Tune.STOP_WARN * 100 and (self.maxExt or 0) - (self.minExt or 0) > Tune.STIFF_TRAVEL then
      stopWheels[#stopWheels + 1] = r
    end
    if w.min and r.travel < Tune.STIFF_TRAVEL then stiffWheels[#stiffWheels + 1] = r end
  end

  for _, r in ipairs(liftSides) do
    if r.liftTilt >= 60 then
      tip("bad", ("%s lifts %d%% of the time, mostly while tilted: soften it a little or widen the track."):format(r.name, r.lift))
    else
      tip("bad", ("%s lifts %d%% of the time on bumps: soften it or give it more travel so it stays down."):format(r.name, r.lift))
    end
  end
  for _, r in ipairs(stopWheels) do
    tip("warn", ("%s sits on its compression stop %d%% of the time: stiffen it or add travel."):format(r.name, r.stop))
  end
  if #stopWheels == #out.wheels and #out.wheels > 0 and self.maxRoll < Tune.TILT_DEG then
    tip("warn", "Every wheel is compressed with the bore level: it sits too heavy. Raise the ride height.")
  end
  local mins = self.seconds / 60
  if mins > 0.25 then
    local rollRate = self.rock.roll.flips / mins
    local pitchRate = self.rock.pitch.flips / mins
    if rollRate >= Tune.ROCK_PER_MIN or pitchRate >= Tune.ROCK_PER_MIN then
      tip("warn", ("The body rocks (%d roll / %d pitch swings a minute): more damping, less spring."):format(
        math.floor(rollRate + 0.5), math.floor(pitchRate + 0.5)))
    end
  end
  if #stiffWheels == #out.wheels and #out.wheels > 0 and #liftSides == 0 then
    tip("ok", "The suspension barely moves. That's fine for a bore; soften it only if it loses grip on rough ground.")
  end
  if self.minGrip and self.minGrip < 0.6 then
    tip("warn", ("Grip dropped to %.2f (ice or similar under a wheel)."):format(self.minGrip))
  end
  if #out.tips == 0 then tip("ok", "No problems seen. Keep it fairly stiff, short travel, low ride height.") end
  return out
end

function Tune:ready() return self.n >= Tune.MIN_SAMPLES end

--- One short line for the HUD, or nil when there's nothing to say yet.
function Tune:hint()
  if not self:ready() then return nil end
  local a = self:analyse()
  local t = a.tips[1]
  if not t or t.level == "ok" then return nil end
  return t.text, t.level
end

--- The full report, as lines.
function Tune:lines()
  local L = {}
  L[#L + 1] = ("Suspension report: %d samples, %.0f s, %d%% moving"):format(self.n, self.seconds, pct(self.moving, self.n))
  if not self:ready() then
    L[#L + 1] = "Not enough driving yet: drive a test loop for 20 s or more."
  end
  local a = self:analyse()
  L[#L + 1] = ("max roll %.0f deg, max pitch %.0f deg"):format(self.maxRoll, self.maxPitch)
  L[#L + 1] = "wheel            lifted  at stop  travel  avg ext"
  for _, r in ipairs(a.wheels) do
    L[#L + 1] = ("%-16s %5d%%  %6d%%  %6.2f  %7s"):format(r.name:sub(1, 16), r.lift, r.stop, r.travel,
      r.avg and ("%.2f"):format(r.avg) or "-")
  end
  L[#L + 1] = ""
  for _, t in ipairs(a.tips) do L[#L + 1] = "- " .. t.text end
  return L
end

return Tune
