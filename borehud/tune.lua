-- borehud/tune.lua : the suspension tuning report.
--
--   tune          print the report from the drive so far
--   tune reset    start a new test drive (reboots)
--
-- bore_tx collects the numbers all the time (lib/tune.lua) and saves the
-- report to /borehud/logs/tune.txt every 15 s; each boot starts a new drive.
-- For a test: `tune reset`, drive a loop over the ground you care about for
-- a minute or two, then Ctrl+T and `tune`. The HUD shows the top tip live.

local FILE, RESET = "/borehud/logs/tune.txt", "/borehud/logs/tune.reset"
local args = { ... }

if args[1] == "reset" then
  -- Every boot starts a new drive; the flag covers a bore_tx that is still
  -- running (e.g. in another multishell tab).
  if not fs.exists("/borehud/logs") then fs.makeDir("/borehud/logs") end
  local h = fs.open(RESET, "w")
  h.write("reset\n")
  h.close()
  if fs.exists(FILE) then fs.delete(FILE) end
  print("New test drive: rebooting. Drive a loop for a minute or two, then Ctrl+T and `tune`.")
  sleep(2)
  os.reboot()
end

if not fs.exists(FILE) then
  print("No report yet. bore_tx writes one after 15 s of samples, and only if it can see wheel mounts (the HUD summary shows a Tracks line when it can).")
  return
end
local h = fs.open(FILE, "r")
local text = h.readAll()
h.close()
textutils.pagedPrint(text)
