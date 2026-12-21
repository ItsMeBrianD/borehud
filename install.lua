-- borehud installer, for the bore's computer and for the Smart Glasses.
--
--   wget run https://raw.githubusercontent.com/ItsMeBrianD/borehud/main/install.lua
--   wget run https://raw.githubusercontent.com/ItsMeBrianD/borehud/main/install.lua hud
--
-- The role (tx = the bore's computer, hud = the glasses) is guessed from the
-- device; pass "tx" or "hud" to choose. Downloads the latest commit of the
-- repo below, checks every file arrived whole, then writes /borehud and
-- /startup.lua, records the commit in /borehud/COMMIT and points
-- config/github.cfg at the same repo so the computer keeps itself up to date
-- (lib/github.lua). Nothing is written until every file has been downloaded.
-- config/ and logs/ are never touched.

local OWNER = "ItsMeBrianD"
local REPO = "borehud"
local BRANCH = "main"

local API = "https://api.github.com"
local RAW = "https://raw.githubusercontent.com"
local ROOT = "/borehud"
local HEADERS = { ["User-Agent"] = "borehud-installer" }

local args = { ... }

local function say(colour, text)
  if term.isColour() then term.setTextColour(colour) end
  print(text)
  term.setTextColour(colours.white)
end

local function stop(text)
  say(colours.red, text)
  error("install stopped", 0)
end

local function get(url, accept)
  local headers = {}
  for k, v in pairs(HEADERS) do headers[k] = v end
  if accept then headers.Accept = accept end
  local h, err, failed = http.get({ url = url, headers = headers, binary = true })
  if not h then
    local code = failed and failed.getResponseCode and failed.getResponseCode()
    if failed then failed.close() end
    if code == 403 or code == 429 then
      stop("GitHub rate limit reached (60 requests an hour). Try again later.")
    end
    return nil, code and ("HTTP " .. code) or tostring(err)
  end
  local body = h.readAll() or ""
  h.close()
  return body
end

local role = args[1]
if role ~= nil and role ~= "tx" and role ~= "hud" then stop("Role must be tx or hud.") end
role = role or (type(smartglasses) == "table" and "hud" or "tx")

say(colours.yellow, ("borehud installer: %s/%s (%s), role %s"):format(OWNER, REPO, BRANCH, role))
if not http then stop("The HTTP API is disabled on this server.") end
if fs.exists("/.git") then stop("This is a git checkout: not installing over it.") end
if fs.exists(ROOT .. "/COMMIT") then
  say(colours.orange, "borehud is already installed here.")
  print("Replace its code with the latest from GitHub? Settings are kept. [y/N]")
  local answer = read()
  if not answer or not answer:lower():match("^y") then stop("Cancelled, nothing changed.") end
end

print("Finding the latest commit...")
local sha, err = get(("%s/repos/%s/%s/commits/%s"):format(API, OWNER, REPO, BRANCH), "application/vnd.github.sha")
sha = sha and sha:match("^%s*(%x+)%s*$")
if not sha or #sha ~= 40 then stop("Could not read the latest commit: " .. tostring(err or "odd answer")) end
sha = sha:lower()
print("Commit " .. sha:sub(1, 7))

-- The rules for which repo files belong on a computer live in the repo itself.
local rules = get(("%s/%s/%s/%s/borehud/lib/ghupdate.lua"):format(RAW, OWNER, REPO, sha))
local fn = rules and load(rules, "=ghupdate", "t", _ENV)
local okRules, ghupdate = pcall(fn or error)
if not okRules or type(ghupdate) ~= "table" then stop("Could not load borehud/lib/ghupdate.lua from the repo.") end

local treeJson, terr = get(("%s/repos/%s/%s/git/trees/%s?recursive=1"):format(API, OWNER, REPO, sha),
  "application/vnd.github+json")
local tree = treeJson and textutils.unserialiseJSON(treeJson)
if type(tree) ~= "table" or type(tree.tree) ~= "table" then stop("Could not read the file list: " .. tostring(terr)) end
if tree.truncated then stop("GitHub truncated the file list.") end

local files, has = {}, {}
for _, e in ipairs(tree.tree) do
  local target = e.type == "blob" and ghupdate.target(ROOT, e.path)
  if target then
    files[#files + 1] = { path = e.path, target = target, size = e.size }
    has[e.path] = true
  end
end
for _, need in ipairs({ "startup.lua", "borehud/bore_tx.lua", "borehud/bore_hud.lua", "borehud/lib/github.lua" }) do
  if not has[need] then stop("The repo has no " .. need .. ".") end
end

-- Download everything into memory first.
local got, total, _, y = {}, 0, term.getCursorPos()
for i, f in ipairs(files) do
  term.setCursorPos(1, y)
  term.clearLine()
  term.write(("Downloading %d/%d"):format(i, #files))
  local body, ferr = get(("%s/%s/%s/%s/%s"):format(RAW, OWNER, REPO, sha, f.path))
  if not body then print() stop(f.path .. ": " .. tostring(ferr)) end
  if #body ~= f.size then print() stop(("%s: got %d bytes, expected %d"):format(f.path, #body, f.size)) end
  got[i] = body
  total = total + #body
end
print()

local replaced = 0
for _, f in ipairs(files) do
  if fs.exists(f.target) then replaced = replaced + fs.getSize(f.target) end
end
local free = fs.getFreeSpace("/")
if free + replaced < total + 8 * 1024 then
  stop(("Not enough disk space: need %d KB, have %d KB."):format(math.ceil(total / 1024),
    math.floor((free + replaced) / 1024)))
end

-- Keep a startup.lua that isn't ours (e.g. from the pastebin days).
if fs.exists("/startup.lua") then
  local old = ghupdate.read("/startup.lua") or ""
  if not old:find("borehud", 1, true) then
    if fs.exists("/startup.lua.old") then fs.delete("/startup.lua.old") end
    fs.move("/startup.lua", "/startup.lua.old")
    say(colours.orange, "Moved your old startup.lua to startup.lua.old")
  end
end

print(("Writing %d files (%d KB)..."):format(#files, math.ceil(total / 1024)))
for i, f in ipairs(files) do
  if not ghupdate.write(f.target, got[i]) then stop("Could not write " .. f.target) end
end
ghupdate.setInstalled(ROOT, sha)
ghupdate.write(ROOT .. "/ROLE", role .. "\n")

-- Point the updater at this repo (other settings in the file are kept).
local cfgPath = ROOT .. "/config/github.cfg"
local cfg = {}
if fs.exists(cfgPath) then
  local h = fs.open(cfgPath, "r")
  cfg = textutils.unserialise(h.readAll()) or {}
  h.close()
end
cfg.owner, cfg.repo, cfg.branch = OWNER, REPO, BRANCH
if cfg.enabled == nil then cfg.enabled = true end
if cfg.autoApply == nil then cfg.autoApply = true end
if cfg.checkMinutes == nil then cfg.checkMinutes = 15 end
if not fs.exists(ROOT .. "/config") then fs.makeDir(ROOT .. "/config") end
local h = fs.open(cfgPath, "w")
h.write(textutils.serialise(cfg))
h.close()

for _, old in ipairs({ "/bore_tx.lua", "/bore_hud.lua", "/bore_tx", "/bore_hud" }) do
  if fs.exists(old) then say(colours.orange, "Old copy at " .. old .. " can be deleted (not used any more).") end
end

say(colours.lime, "borehud " .. sha:sub(1, 7) .. " installed as " .. role .. ".")
print("It starts on boot and updates itself from GitHub")
print("every 15 min. `update` checks now, `update status`")
print("shows what's installed. Rebooting in 5 seconds...")
sleep(5)
os.reboot()
