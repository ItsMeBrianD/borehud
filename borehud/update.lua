-- borehud/update.lua : check GitHub for borehud updates by hand.
--
--   update            install the latest commit now (then reboot)
--   update status     installed / latest commit, settings
--   update rollback   undo the last update (then reboot)
--   update log        show the end of logs/update.log
--   update auto on|off   turn automatic installs on or off
--
-- Settings: /borehud/config/github.cfg (owner, repo, branch, autoApply,
-- checkMinutes, enabled).

local ROOT = "/borehud"
local Github = dofile(ROOT .. "/lib/github.lua")
local ghupdate = Github.ghupdate
local args = { ... }
local cmd = args[1] or "now"

local gh = Github.new({ root = ROOT, firstCheckSeconds = 0 })
local short = Github.short

local function say(colour, text)
  if term.isColour() then term.setTextColour(colour) end
  print(text)
  term.setTextColour(colours.white)
end

if cmd == "now" or cmd == "install" then
  say(colours.yellow, "Checking " .. gh:repoName() .. "...")
  local result, info = gh:check(true)
  if result == "updated" then
    say(colours.lime, "Updated to " .. short(info) .. ". Rebooting...")
    sleep(2)
    os.reboot()
  elseif result == "uptodate" then
    say(colours.lime, "Up to date (" .. short(info) .. ").")
  elseif result == "available" then
    say(colours.orange, gh.text)
  else
    say(colours.red, tostring(info))
  end
  if gh.rate then print(("GitHub API calls left this hour: %d"):format(gh.rate.remaining)) end

elseif cmd == "status" then
  local c = gh.cfg
  print("repo:       " .. gh:repoName())
  print("installed:  " .. short(gh:installed()))
  print("role:       " .. tostring(fs.exists(ROOT .. "/ROLE") and ghupdate.read(ROOT .. "/ROLE"):gsub("%s", "") or "auto"))
  print("auto:       " .. tostring(c.autoApply) .. ", every " .. tostring(c.checkMinutes) .. " min"
    .. (c.enabled and "" or " (updates OFF)"))
  local p = ghupdate.pending(ROOT)
  if p then print("pending:    " .. short(p.commit) .. " (boot " .. p.attempts .. ")") end
  local failed = ghupdate.failedCommit(ROOT)
  if failed then say(colours.orange, "rolled back: " .. short(failed)) end
  if gh.devCheckout then say(colours.orange, "dev checkout (/.git): never installs") end

elseif cmd == "rollback" then
  local ok, text = gh:rollback()
  say(ok and colours.lime or colours.red, text)
  if ok then sleep(2) os.reboot() end

elseif cmd == "log" then
  local raw = ghupdate.read(ROOT .. "/logs/update.log") or "(no log yet)"
  local lines = {}
  for line in raw:gmatch("[^\n]+") do lines[#lines + 1] = line end
  local _, h = term.getSize()
  for i = math.max(1, #lines - h + 2), #lines do print(lines[i]) end

elseif cmd == "auto" and (args[2] == "on" or args[2] == "off") then
  local saved = {}
  for k, v in pairs(gh.cfg) do saved[k] = v end
  saved.autoApply = args[2] == "on"
  Github.saveCfg(gh.cfgPath, saved)
  print("Automatic updates " .. args[2] .. ".")

else
  print("Usage: update [status|rollback|log|auto on|auto off]")
end
