-- borehud/lib/github.lua
-- Keeps borehud up to date from a public GitHub repo (config/github.cfg).
-- Ported from FactoryOS services/github.lua, but blocking: it runs in its own
-- coroutine next to the app (see /startup.lua), so plain http.get is fine.
--
-- Every checkMinutes (default 15; GitHub allows 60 unauthenticated API calls
-- an hour per IP, shared by every computer on the server):
--   1. GET api.github.com/repos/<o>/<r>/commits/<branch> (Accept: ...sha)
--      -> the latest commit sha. Same as <root>/COMMIT: up to date.
--   2. GET .../git/trees/<sha>?recursive=1 -> every file + its size.
--   3. Download each of our files from raw.githubusercontent.com/<o>/<r>/<sha>/
--      (pinned to the sha, so no stale CDN copies). A file that matches the
--      installed one is skipped; the rest go to <root>/.update/stage/.
--      Any missing or wrong-sized file aborts with nothing touched.
--   4. Swap the staged files in with a backup (lib/ghupdate.lua); the caller
--      reboots.
--   5. /startup.lua rolls the update back if the app then crashes or doesn't
--      start; the update is confirmed after the app has run for a minute.
-- 403 / 429 back off until X-RateLimit-Reset (or Retry-After, or doubling).
-- A dev checkout (/.git exists) only checks and reports, never installs.
-- autoApply = false: only report "update available"; run `update` to install.
--
--   local gh = Github.new({ root = "/borehud" })
--   local sha = gh:run()      -- returns once an update was applied: reboot

local ghupdate = dofile((BOREHUD_LIB or "/borehud/lib") .. "/ghupdate.lua")

local Github = {}
Github.__index = Github

Github.TICK_SECONDS = 5
Github.CONFIRM_SECONDS = 60      -- the app must run this long to confirm an update
Github.MAX_BACKOFF_SECONDS = 6 * 3600
Github.API = "https://api.github.com"
Github.RAW = "https://raw.githubusercontent.com"
Github.USER_AGENT = "borehud-updater"
Github.SPACE_MARGIN = 8 * 1024   -- leave this much disk free while staging
Github.LOG_MAX = 8 * 1024        -- trim logs/update.log past this size
-- An update must contain these, or it is refused.
Github.REQUIRED = { "borehud/bore_tx.lua", "borehud/bore_hud.lua", "borehud/lib/ghupdate.lua",
  "borehud/lib/github.lua", "startup.lua" }

function Github.defaults()
  return {
    enabled = true,          -- check GitHub at all
    owner = "ItsMeBrianD",
    repo = "borehud",
    branch = "main",
    autoApply = true,        -- false = notify only (run `update` to install)
    checkMinutes = 15,
  }
end

local function short(sha) return sha and tostring(sha):sub(1, 7) or "?" end
Github.short = short

--- The default transport: blocking http.get. Returns ok, code, body, headers, err.
function Github.ccFetch(url, headers)
  if not http then return false, nil, nil, nil, "HTTP API is disabled" end
  local h, err, failed = http.get({ url = url, headers = headers, binary = true })
  local handle = h or failed
  if not handle then return false, nil, nil, nil, tostring(err or "no answer") end
  local code = handle.getResponseCode and handle.getResponseCode()
  local hdrs = handle.getResponseHeaders and handle.getResponseHeaders()
  local body = handle.readAll()
  handle.close()
  return h ~= nil, code or (h and 200), body, hdrs, err
end

local function loadCfg(path)
  local cfg = Github.defaults()
  if fs.exists(path) then
    local h = fs.open(path, "r")
    local saved = h and textutils.unserialise(h.readAll() or "")
    if h then h.close() end
    if type(saved) == "table" then for k, v in pairs(saved) do cfg[k] = v end end
  end
  return cfg
end

function Github.saveCfg(path, cfg)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local h = fs.open(path, "w")
  h.write(textutils.serialise(cfg))
  h.close()
end

function Github.new(opts)
  opts = opts or {}
  local self = setmetatable({
    root = opts.root or "/borehud",
    fetch = opts.fetch or Github.ccFetch,
    decode = opts.decodeJSON or (textutils and (textutils.unserialiseJSON or textutils.unserializeJSON)),
    now = opts.now or function() return os.epoch("utc") / 1000 end,
    devCheckout = opts.devCheckout,
    quiet = opts.quiet,
    text = "not checked yet",
    ok = true,
    latest = nil,
    lastError = nil,
    nextCheckAt = 0,
    failures = 0,
    rate = nil,              -- { remaining, limit, resetAt }
  }, Github)
  self.cfgPath = opts.cfgPath or fs.combine(self.root, "config/github.cfg")
  self.cfg = opts.cfg or loadCfg(self.cfgPath)
  if self.devCheckout == nil then self.devCheckout = fs.exists("/.git") end
  self.startedAt = self.now()
  self.nextCheckAt = self.startedAt + (opts.firstCheckSeconds or 20)
  return self
end

function Github:installed() return ghupdate.installed(self.root) end

function Github:log(fmt, ...)
  local line = ("[%s] " .. fmt):format(os.date and os.date("%m-%d %H:%M:%S") or "?", ...)
  local path = fs.combine(self.root, "logs/update.log")
  pcall(function()
    local dir = fs.getDir(path)
    if not fs.exists(dir) then fs.makeDir(dir) end
    if fs.exists(path) and fs.getSize(path) > Github.LOG_MAX then
      local old = ghupdate.read(path) or ""
      ghupdate.write(path, old:sub(-math.floor(Github.LOG_MAX / 2)))
    end
    local h = fs.open(path, "a")
    h.writeLine(line)
    h.close()
  end)
  if not self.quiet then print(line) end
end

function Github:setStatus(text, ok)
  self.text, self.ok = text, ok ~= false
end

--- Short status line + ok flag.
function Github:status() return self.text, self.ok end

function Github:configured()
  local c = self.cfg
  return c.enabled and type(c.owner) == "string" and c.owner ~= ""
    and type(c.repo) == "string" and c.repo ~= ""
end

function Github:repoName()
  return ("%s/%s@%s"):format(tostring(self.cfg.owner), tostring(self.cfg.repo), tostring(self.cfg.branch or "main"))
end

---------------------------------------------------------------------------
-- HTTP helpers
---------------------------------------------------------------------------

local function header(headers, name)
  if type(headers) ~= "table" then return nil end
  name = name:lower()
  for k, v in pairs(headers) do
    if tostring(k):lower() == name then return v end
  end
  return nil
end

function Github:noteRate(headers)
  local remaining = tonumber(header(headers, "X-RateLimit-Remaining"))
  if remaining then
    self.rate = { remaining = remaining, limit = tonumber(header(headers, "X-RateLimit-Limit")),
      resetAt = tonumber(header(headers, "X-RateLimit-Reset")) }
  end
end

function Github:interval()
  return math.max(1, tonumber(self.cfg.checkMinutes) or 15) * 60
end

--- Schedule the next check after a failure: doubling, capped.
function Github:backoff()
  self.failures = self.failures + 1
  local wait = math.min(self:interval() * 2 ^ (self.failures - 1), Github.MAX_BACKOFF_SECONDS)
  self.nextCheckAt = self.now() + wait
  return wait
end

function Github:fail(text)
  self.lastError = text
  local stage = ghupdate.dir(self.root, "stage")
  if fs.exists(stage) then fs.delete(stage) end
  local wait = self:backoff()
  self:log("%s (next try in %ds)", text, math.floor(wait))
  self:setStatus(text, false)
  return "error", text
end

--- 403 / 429: wait until the rate limit resets.
function Github:rateLimited(code, headers)
  local now = self.now()
  local resetAt = tonumber(header(headers, "X-RateLimit-Reset"))
  local retry = tonumber(header(headers, "Retry-After"))
  local remaining = tonumber(header(headers, "X-RateLimit-Remaining"))
  if retry then
    self.nextCheckAt = now + retry
  elseif resetAt and (remaining == 0 or remaining == nil) and resetAt > now then
    self.nextCheckAt = resetAt + 5
  else
    self:backoff()
  end
  self.failures = math.max(self.failures, 1)
  self.lastError = ("rate limited (HTTP %d)"):format(code)
  local mins = math.ceil((self.nextCheckAt - now) / 60)
  local text = ("rate limited, retry in %d min"):format(mins)
  self:log("%s", text)
  self:setStatus(text, false)
  return "error", text
end

function Github:get(url, headers)
  headers = headers or {}
  headers["User-Agent"] = headers["User-Agent"] or Github.USER_AGENT
  local res = { pcall(self.fetch, url, headers) }
  if not res[1] then return false, nil, nil, nil, tostring(res[2]) end
  return table.unpack(res, 2)
end

---------------------------------------------------------------------------
-- Check, download, apply
---------------------------------------------------------------------------

--- Check GitHub now. apply = true installs even in notify-only mode or a
--- commit that was rolled back (the `update` command).
--- Returns one of:
---   "updated", sha       new files are in place: reboot
---   "uptodate", sha
---   "available", sha     notify-only mode, or a dev checkout
---   "error", text
function Github:check(apply)
  if not self:configured() then
    self:setStatus("off (config/github.cfg)", true)
    return "error", "GitHub updates are off (config/github.cfg)"
  end
  self:setStatus("checking " .. self:repoName(), true)
  local c = self.cfg
  local url = ("%s/repos/%s/%s/commits/%s"):format(Github.API, c.owner, c.repo, c.branch or "main")
  local ok, code, body, headers, err = self:get(url, { Accept = "application/vnd.github.sha" })
  self:noteRate(headers)
  if code == 403 or code == 429 then return self:rateLimited(code, headers) end
  if not ok or code ~= 200 then
    return self:fail(("check failed: %s"):format(code and ("HTTP " .. code) or tostring(err or "no answer")))
  end
  local sha = tostring(body or ""):match("^%s*(%x+)%s*$")
  if not sha or #sha ~= 40 then return self:fail("check failed: odd answer from GitHub") end
  sha = sha:lower()

  self.latest = sha
  self.failures, self.lastError = 0, nil
  self.nextCheckAt = self.now() + self:interval()
  if sha == self:installed() then
    self:setStatus("up to date (" .. short(sha) .. ")", true)
    return "uptodate", sha
  end
  if self.devCheckout then
    self:setStatus(("dev checkout, updates off (latest %s)"):format(short(sha)), true)
    return "available", sha
  end
  if sha == ghupdate.failedCommit(self.root) and not apply then
    self:setStatus(("%s failed to start, rolled back"):format(short(sha)), false)
    return "error", self.text
  end
  if not self.cfg.autoApply and not apply then
    self:setStatus(("update available: %s"):format(short(sha)), true)
    return "available", sha
  end
  return self:download(sha)
end

--- The tree of `sha` -> { { path, size }, ... } of the files we install.
function Github:fileList(tree)
  if type(tree) ~= "table" or type(tree.tree) ~= "table" then return nil, "bad file list" end
  if tree.truncated then return nil, "file list truncated by GitHub" end
  local out, seen = {}, {}
  for _, e in ipairs(tree.tree) do
    if e.type == "blob" and ghupdate.target(self.root, e.path) then
      out[#out + 1] = { path = e.path, size = tonumber(e.size) or -1 }
      seen[e.path] = true
    end
  end
  for _, need in ipairs(Github.REQUIRED) do
    if not seen[need] then return nil, "repo has no " .. need end
  end
  table.sort(out, function(a, b) return a.path < b.path end)
  return out
end

function Github:download(sha)
  local c = self.cfg
  self:setStatus("reading file list " .. short(sha), true)
  local url = ("%s/repos/%s/%s/git/trees/%s?recursive=1"):format(Github.API, c.owner, c.repo, sha)
  local ok, code, body, headers, err = self:get(url, { Accept = "application/vnd.github+json" })
  self:noteRate(headers)
  if code == 403 or code == 429 then return self:rateLimited(code, headers) end
  if not ok or code ~= 200 then
    return self:fail("file list failed: " .. (code and ("HTTP " .. code) or tostring(err or "no answer")))
  end
  local dok, tree = pcall(self.decode, body or "")
  local files, ferr = self:fileList(dok and tree or nil)
  if not files then return self:fail(ferr) end

  local stage = ghupdate.dir(self.root, "stage")
  if fs.exists(stage) then fs.delete(stage) end
  local changes = {}
  for i, f in ipairs(files) do
    self:setStatus(("downloading %s %d/%d"):format(short(sha), i, #files), true)
    local rurl = ("%s/%s/%s/%s/%s"):format(Github.RAW, c.owner, c.repo, sha, f.path)
    local fok, fcode, fbody, _, ferr2 = self:get(rurl, {})
    if not fok or fcode ~= 200 or type(fbody) ~= "string" then
      return self:fail(("%s: %s"):format(f.path, fcode and ("HTTP " .. fcode) or tostring(ferr2 or "no answer")))
    end
    if #fbody ~= f.size then
      return self:fail(("%s: got %d bytes, expected %d"):format(f.path, #fbody, f.size))
    end
    if ghupdate.read(ghupdate.target(self.root, f.path)) ~= fbody then
      local free = fs.getFreeSpace and fs.getFreeSpace(self.root)
      if free and free < #fbody + Github.SPACE_MARGIN then
        return self:fail(("not enough disk space (%d bytes free)"):format(free))
      end
      local staged = fs.combine(stage, f.path)
      if not ghupdate.write(staged, fbody) then return self:fail("could not stage " .. f.path) end
      changes[#changes + 1] = { path = f.path, staged = staged }
    end
  end

  if #changes == 0 then
    ghupdate.setInstalled(self.root, sha)
    self:log("%s has no file changes here", short(sha))
    self:setStatus("up to date (" .. short(sha) .. ")", true)
    return "uptodate", sha
  end

  local previous = self:installed()
  local sok, serr = ghupdate.swap(self.root, changes, sha, previous)
  if not sok then
    self.lastError = serr
    return self:fail("update not applied: " .. tostring(serr))
  end
  self:log("updated %s -> %s (%d file(s))", short(previous), short(sha), #changes)
  self:setStatus(("updated to %s, restarting"):format(short(sha)), true)
  return "updated", sha
end

--- Roll the last update back by hand. Returns ok, text.
function Github:rollback()
  if not ghupdate.canRollback(self.root) then return false, "No update to roll back." end
  local ok, commit = ghupdate.rollback(self.root)
  if not ok then return false, tostring(commit) end
  self:log("rolled back %s by hand", short(commit))
  return true, ("Rolled back %s. It won't be installed again automatically."):format(short(commit))
end

--- Background loop: confirms a fresh update once the app has run for a
--- minute, and checks on schedule. Returns the sha once an update has been
--- applied (the caller reboots). Never returns otherwise.
function Github:run()
  while true do
    if ghupdate.pending(self.root) and self.now() - self.startedAt >= Github.CONFIRM_SECONDS then
      local commit = ghupdate.confirm(self.root)
      if commit then self:log("update %s started fine", short(commit)) end
    end
    if self:configured() and self.now() >= self.nextCheckAt then
      local result, sha = self:check()
      if result == "updated" then return sha end
    end
    sleep(Github.TICK_SECONDS)
  end
end

Github.ghupdate = ghupdate
return Github
