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
shell.setAlias("router", ROOT .. "/router.lua")
shell.setAlias("tune", ROOT .. "/tune.lua")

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

-- The control-panel router (tx role only) runs in its own coroutine with
-- its own window under bore_tx's lines. If it stops (config not filled in
-- yet, a missing speed controller) the error stays in its window and in
-- logs/router.log, and bore_tx keeps going.
local routerPath = ROOT .. "/router.lua"
local runRouter = role ~= "hud" and fs.exists(routerPath)
local routerDone = not runRouter

local function routerLog(text)
  pcall(function()
    if not fs.exists(ROOT .. "/logs") then fs.makeDir(ROOT .. "/logs") end
    local h = fs.open(ROOT .. "/logs/router.log", "a")
    h.writeLine(("[%s] %s"):format(os.date and os.date("%m-%d %H:%M:%S") or "?", text))
    h.close()
  end)
end

local function router()
  local w, h = term.getSize()
  local top = 7
  local win = window.create(term.current(), 1, top, w, math.max(3, h - top + 1))
  local env = setmetatable({ shell = shell, multishell = multishell }, { __index = _G })
  local fn, lerr = loadfile(routerPath, nil, env)
  local co = fn and coroutine.create(fn)
  local err = lerr
  -- Resume it with the terminal pointed at its window, so its output
  -- doesn't land on bore_tx's lines.
  local filter, ev = nil, { n = 0 }
  while co do
    if filter == nil or ev[1] == filter or ev[1] == "terminate" then
      local old = term.redirect(win)
      local ok, res = coroutine.resume(co, table.unpack(ev, 1, ev.n))
      term.redirect(old)
      if not ok then err = res break end
      if coroutine.status(co) == "dead" then break end
      filter = res
    end
    ev = table.pack(os.pullEventRaw())
  end
  routerDone = true
  if err then
    routerLog("stopped: " .. tostring(err))
    local old = term.redirect(win)
    if term.isColour() then term.setTextColour(colours.red) end
    print("router: " .. tostring(err))
    term.setTextColour(colours.white)
    term.redirect(old)
  end
  while true do os.pullEventRaw("borehud_never") end
end

-- After Ctrl+T, give the router a moment to zero the tracks.
local function waitForRouter()
  local timer = os.startTimer(3)
  while not routerDone do
    local e, id = os.pullEventRaw()
    if e == "timer" and id == timer then break end
  end
end

-- Show the app's error; roll back (and reboot) if it was a fresh update.
local function reportCrash()
  term.setBackgroundColour(colours.black)
  term.setTextColour(colours.white)
  term.setCursorPos(1, 6)
  printError(tostring(appErr))
  if guard then
    local rok, done, commit = pcall(guard.failed, ROOT)
    if rok and done then return rolledBack(commit) end
  end
end

local function fasterChecks()
  if not gh then return end
  gh.cfg.checkMinutes = math.min(tonumber(gh.cfg.checkMinutes) or 15, 5)
  gh.nextCheckAt = math.min(gh.nextCheckAt, gh.now() + 30)
end

local appResult, updatedSha
parallel.waitForAny(
  function()
    appResult = runApp()
    if appResult == "crash" and not routerDone then
      -- Keep the router (and the updater) going: the tracks stay controlled
      -- while a fix for bore_tx comes in from GitHub.
      reportCrash()
      fasterChecks()
      while true do
        if os.pullEventRaw() == "terminate" then appResult = "terminated" break end
      end
    end
    if appResult == "terminated" then waitForRouter() end
  end,
  function()
    -- pcall: Ctrl+T reaches this sleep too while the router stops.
    local ok, sha = pcall(function() return gh and gh:run() end)
    if ok and sha then updatedSha = sha return end
    while true do os.pullEventRaw("borehud_never") end
  end,
  function()
    if runRouter then router() end
    while true do os.pullEventRaw("borehud_never") end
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
  print()
  reportCrash()
  if not gh then return end
  -- Wait for a fix from GitHub. Check sooner and more often than usual.
  print("borehud: " .. role .. " crashed. Waiting for a fix from GitHub")
  print("(Ctrl+T for the shell, `update` to check by hand).")
  gh.quiet = false
  fasterChecks()
  local ok, sha = pcall(gh.run, gh)
  if ok and sha then return rebootForUpdate(sha) end
  return
end

print("borehud stopped. `reboot` to start it again, `update` to update.")
