-- Starts borehud when this computer boots: bore_hud on Smart Glasses (or
-- ROLE "hud"), bore_tx everywhere else (or ROLE "tx"). /borehud/ROLE is
-- written by install.lua.
--
-- Next to the app, lib/github.lua checks GitHub for new commits and reboots
-- into them. An update that hasn't proven itself yet is counted here and
-- rolled back if the app crashes or keeps restarting (lib/ghupdate.lua; the
-- backup's copy if the new one is broken). If the app crashes outside an
-- update, the updater keeps running so a fix pushed to GitHub still arrives.

local ROOT = "/borehud"

shell.setAlias("bore_tx", ROOT .. "/bore_tx.lua")
shell.setAlias("bore_hud", ROOT .. "/bore_hud.lua")
shell.setAlias("update", ROOT .. "/update.lua")

local function readToken(path)
  if not fs.exists(path) then return nil end
  local h = fs.open(path, "r")
  local raw = h and h.readAll() or ""
  if h then h.close() end
  raw = raw:match("^%s*(.-)%s*$")
  return raw ~= "" and raw or nil
end

local role = readToken(ROOT .. "/ROLE") or (type(smartglasses) == "table" and "hud" or "tx")
local appPath = ROOT .. (role == "hud" and "/bore_hud.lua" or "/bore_tx.lua")

-- Boot guard for an unconfirmed update.
local guard
if fs.exists(ROOT .. "/.update/pending") or fs.exists(ROOT .. "/.update/journal") then
  for _, path in ipairs({ ROOT .. "/lib/ghupdate.lua", ROOT .. "/.update/backup/borehud/lib/ghupdate.lua" }) do
    local ok, mod = pcall(dofile, path)
    if ok and type(mod) == "table" and mod.boot then guard = mod break end
  end
end

local function rolledBack(commit)
  printError("borehud: update " .. tostring(commit):sub(1, 7) .. " didn't start; rolled back.")
  sleep(3)
  os.reboot()
end

if guard then
  local ok, result, commit = pcall(guard.boot, ROOT)
  if ok and result == "rolledback" then return rolledBack(commit) end
end

local okGh, Github = pcall(dofile, ROOT .. "/lib/github.lua")
if not okGh then
  printError("borehud: updater didn't load: " .. tostring(Github))
  Github = nil
end
local gh = Github and Github.new({ root = ROOT, quiet = true })

-- Run the app in its own environment so we can tell Ctrl+T from a crash.
local appErr
local function runApp()
  local env = setmetatable({ shell = shell, multishell = multishell }, { __index = _G })
  local fn, lerr = loadfile(appPath, nil, env)
  if not fn then appErr = lerr return "crash" end
  local ok, err = pcall(fn)
  if ok then return "exit" end
  if err == "Terminated" then return "terminated" end
  appErr = err
  return "crash"
end

local appResult, updatedSha
parallel.waitForAny(
  function() appResult = runApp() end,
  function()
    if not gh then while true do os.pullEvent("borehud_never") end end
    updatedSha = gh:run()
  end
)

local function rebootForUpdate(sha)
  term.setTextColour(colours.lime)
  print("borehud: updated to " .. tostring(sha):sub(1, 7) .. ", restarting...")
  term.setTextColour(colours.white)
  sleep(2)
  os.reboot()
end

if updatedSha then return rebootForUpdate(updatedSha) end

if appResult == "crash" then
  term.setBackgroundColour(colours.black)
  term.setTextColour(colours.white)
  print()
  printError(tostring(appErr))
  if guard then
    local rok, done, commit = pcall(guard.failed, ROOT)
    if rok and done then return rolledBack(commit) end
  end
  if not gh then return end
  -- Wait for a fix from GitHub. Check sooner and more often than usual.
  print("borehud: " .. role .. " crashed. Waiting for a fix from GitHub")
  print("(Ctrl+T for the shell, `update` to check by hand).")
  gh.quiet = false
  gh.cfg.checkMinutes = math.min(tonumber(gh.cfg.checkMinutes) or 15, 5)
  gh.nextCheckAt = math.min(gh.nextCheckAt, gh.now() + 30)
  local ok, sha = pcall(gh.run, gh)
  if ok and sha then return rebootForUpdate(sha) end
  return
end

print("borehud stopped. `reboot` to start it again, `update` to update.")
