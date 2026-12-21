-- test/updater_test.lua
-- The GitHub updater (borehud/lib/github.lua + ghupdate.lua) against an
-- in-memory fs and a fake GitHub: install, update, boot-guard rollback,
-- refusing a rolled-back commit, bad downloads, rate limits. Also checks
-- every Lua file in the repo compiles.
-- Run from the repo root with Lua 5.2+:  lua test/updater_test.lua

---------------------------------------------------------------- CC shims
local files, dirs = {}, { [""] = true }
local function norm(p)
  local parts = {}
  for part in tostring(p):gmatch("[^/]+") do
    if part == ".." then parts[#parts] = nil elseif part ~= "." then parts[#parts + 1] = part end
  end
  return table.concat(parts, "/")
end
fs = {}
function fs.combine(a, b) return norm(a .. "/" .. b) end
function fs.getDir(p) p = norm(p); return p:match("^(.*)/[^/]*$") or "" end
function fs.exists(p) p = norm(p); return files[p] ~= nil or dirs[p] ~= nil end
function fs.isDir(p) return dirs[norm(p)] ~= nil end
function fs.makeDir(p)
  p = norm(p)
  while p ~= "" do dirs[p] = true; p = fs.getDir(p) end
end
function fs.delete(p)
  p = norm(p)
  files[p], dirs[p] = nil, nil
  for k in pairs(files) do if k:sub(1, #p + 1) == p .. "/" then files[k] = nil end end
  for k in pairs(dirs) do if k:sub(1, #p + 1) == p .. "/" then dirs[k] = nil end end
end
function fs.move(a, b)
  a, b = norm(a), norm(b)
  assert(files[a], "move: no file " .. a)
  assert(not fs.exists(b), "move: target exists " .. b)
  assert(dirs[fs.getDir(b)], "move: no dir for " .. b)
  files[b], files[a] = files[a], nil
end
function fs.getSize(p) return #(files[norm(p)] or "") end
function fs.getFreeSpace() return 1000000 end
function fs.open(p, mode)
  p = norm(p)
  if mode:sub(1, 1) == "r" then
    if not files[p] then return nil end
    local data = files[p]
    return { readAll = function() return data end, close = function() end }
  end
  if not dirs[fs.getDir(p)] then return nil end
  local buf = mode:sub(1, 1) == "a" and (files[p] or "") or ""
  return {
    write = function(s) buf = buf .. s end,
    writeLine = function(s) buf = buf .. s .. "\n" end,
    close = function() files[p] = buf end,
  }
end

textutils = {
  serialise = function(t)
    local out = {}
    for k, v in pairs(t) do out[#out + 1] = ("[%q]=%s"):format(k, type(v) == "string" and ("%q"):format(v) or tostring(v)) end
    return "{" .. table.concat(out, ",") .. "}"
  end,
  unserialise = function(s) local f = load("return " .. s); return f and f() end,
}
local clock = 1000
os.epoch = function() return clock * 1000 end
sleep = function() end
table.unpack = table.unpack or unpack

---------------------------------------------------------------- fake GitHub
local repo = { sha = nil, files = {} }   -- path -> content
local calls, override = 0, nil
local function sha(n) return (("%x"):format(n)):rep(40):sub(1, 40) end

local real
local function fetch(url, headers)
  calls = calls + 1
  if override then return override(url, headers) end
  return real(url, headers)
end
function real(url, headers)
  if url:find("/commits/main", 1, true) then return true, 200, repo.sha .. "\n", {} end
  if url:find("/git/trees/", 1, true) then
    local tree = {}
    for path, body in pairs(repo.files) do tree[#tree + 1] = { path = path, type = "blob", size = #body } end
    tree[#tree + 1] = { path = "borehud", type = "tree" }
    return true, 200, tree, {}
  end
  local path = url:match("/" .. repo.sha .. "/(.+)$")
  if path and repo.files[path] then return true, 200, repo.files[path], {} end
  return false, 404, "", {}, "not found"
end

local function publish(n, changes)
  repo.sha = sha(n)
  for k, v in pairs(changes) do repo.files[k] = v end
end

BOREHUD_LIB = "borehud/lib"
local function readRepoFile(path)
  local f = assert(io.open(path, "rb")); local s = f:read("*a"); f:close(); return s
end
-- the real libs go onto the fake disk so github.lua can dofile them
local realDofile = dofile
dofile = function(path) return assert(load(readRepoFile(path), "=" .. path))() end

local Github = dofile("borehud/lib/github.lua")
local ghupdate = Github.ghupdate
local ROOT = "/borehud"

local function newGh()
  return Github.new({ root = ROOT, fetch = fetch, decodeJSON = function(t) return { tree = t } end,
    now = function() return clock end, devCheckout = false, quiet = true })
end
local function disk(p) return files[norm(p)] end

---------------------------------------------------------------- tests
local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(a, b, msg)
  if a ~= b then error((msg or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end

local BASE = {
  ["startup.lua"] = "-- borehud startup v1",
  ["borehud/bore_tx.lua"] = "tx v1",
  ["borehud/bore_hud.lua"] = "hud v1",
  ["borehud/lib/ghupdate.lua"] = "gh v1",
  ["borehud/lib/github.lua"] = "github v1",
  ["install.lua"] = "installer",
  ["README.md"] = "readme",
  ["borehud/config/github.cfg"] = "should never install",
  ["borehud/.hidden"] = "no",
}

test("target maps repo paths", function()
  eq(ghupdate.target(ROOT, "startup.lua"), "startup.lua")
  eq(ghupdate.target(ROOT, "borehud/bore_tx.lua"), "borehud/bore_tx.lua")
  eq(ghupdate.target(ROOT, "borehud/lib/github.lua"), "borehud/lib/github.lua")
  eq(ghupdate.target(ROOT, "install.lua"), nil)
  eq(ghupdate.target(ROOT, "README.md"), nil)
  eq(ghupdate.target(ROOT, "test/updater_test.lua"), nil)
  eq(ghupdate.target(ROOT, "borehud/config/github.cfg"), nil)
  eq(ghupdate.target(ROOT, "borehud/ROLE"), nil)
  eq(ghupdate.target(ROOT, "borehud/COMMIT"), nil)
  eq(ghupdate.target(ROOT, "borehud/.update/x"), nil)
  eq(ghupdate.target(ROOT, "borehud/../startup.lua"), nil)
end)

test("first install from nothing", function()
  publish(1, BASE)
  local gh = newGh()
  local r, s = gh:check()
  eq(r, "updated"); eq(s, sha(1))
  eq(disk("/borehud/bore_tx.lua"), "tx v1")
  eq(disk("/startup.lua"), "-- borehud startup v1")
  eq(disk("/install.lua"), nil, "installer not copied")
  eq(disk("/borehud/config/github.cfg"), nil, "config not copied")
  eq(gh:installed(), sha(1))
  ghupdate.confirm(ROOT)
end)

test("same commit is up to date, one API call", function()
  calls = 0
  local r = newGh():check()
  eq(r, "uptodate"); eq(calls, 1)
end)

test("update swaps only changed files and is pending", function()
  publish(2, { ["borehud/bore_tx.lua"] = "tx v2", ["borehud/lib/new.lua"] = "new" })
  local r = newGh():check()
  eq(r, "updated")
  eq(disk("/borehud/bore_tx.lua"), "tx v2")
  eq(disk("/borehud/lib/new.lua"), "new")
  eq(disk("/borehud/.update/backup/borehud/bore_tx.lua"), "tx v1")
  eq(disk("/borehud/.update/backup/borehud/bore_hud.lua"), nil, "unchanged file not backed up")
  eq(ghupdate.pending(ROOT).commit, sha(2))
  eq(ghupdate.installed(ROOT), sha(2))
end)

test("boot guard rolls back after 3 unconfirmed boots", function()
  eq(ghupdate.boot(ROOT), nil)
  eq(ghupdate.boot(ROOT), nil)
  eq(ghupdate.boot(ROOT), nil)
  local result, commit = ghupdate.boot(ROOT)
  eq(result, "rolledback"); eq(commit, sha(2))
  eq(disk("/borehud/bore_tx.lua"), "tx v1")
  eq(disk("/borehud/lib/new.lua"), nil, "added file removed")
  eq(ghupdate.installed(ROOT), sha(1))
  eq(ghupdate.failedCommit(ROOT), sha(2))
  eq(ghupdate.pending(ROOT), nil)
end)

test("a rolled-back commit is not installed again on its own", function()
  local r = newGh():check()
  eq(r, "error")
  eq(disk("/borehud/bore_tx.lua"), "tx v1")
end)

test("but `update` (apply=true) installs it", function()
  local r = newGh():check(true)
  eq(r, "updated")
  eq(disk("/borehud/bore_tx.lua"), "tx v2")
end)

test("crash while pending rolls back", function()
  local ok, commit = ghupdate.failed(ROOT)
  eq(ok, true); eq(commit, sha(2))
  eq(disk("/borehud/bore_tx.lua"), "tx v1")
end)

test("a fixed commit installs and confirms", function()
  publish(3, { ["borehud/bore_tx.lua"] = "tx v3" })
  local gh = newGh()
  eq(gh:check(), "updated")
  eq(ghupdate.confirm(ROOT), sha(3))
  eq(ghupdate.pending(ROOT), nil)
  eq(ghupdate.failed(ROOT), false, "confirmed update is not rolled back")
end)

test("wrong-sized download changes nothing", function()
  publish(4, { ["borehud/bore_hud.lua"] = "hud v4" })
  override = function(url, h)
    if url:find("raw.githubusercontent", 1, true) and url:find("bore_hud", 1, true) then
      return true, 200, "hud v", {}
    end
    return real(url, h)
  end
  local r, text = newGh():check()
  override = nil
  eq(r, "error"); assert(text:find("expected"), text)
  eq(disk("/borehud/bore_hud.lua"), "hud v1")
  eq(ghupdate.installed(ROOT), sha(3))
  eq(fs.exists("/borehud/.update/stage"), false, "stage cleaned")
end)

test("missing required file refuses the update", function()
  publish(5, {})
  repo.files["borehud/bore_hud.lua"] = nil
  local r, text = newGh():check()
  eq(r, "error"); assert(text:find("bore_hud"), text)
  repo.files["borehud/bore_hud.lua"] = "hud v1"
end)

test("rate limit waits for the reset", function()
  override = function() return false, 403, "", { ["X-RateLimit-Remaining"] = "0", ["X-RateLimit-Reset"] = tostring(clock + 600) } end
  local gh = newGh()
  local r = gh:check()
  override = nil
  eq(r, "error"); eq(gh.nextCheckAt, clock + 605)
end)

test("notify-only mode reports, doesn't install", function()
  publish(6, { ["borehud/bore_hud.lua"] = "hud v6" })
  local gh = newGh(); gh.cfg.autoApply = false
  eq(gh:check(), "available")
  eq(disk("/borehud/bore_hud.lua"), "hud v1")
end)

test("manual rollback", function()
  local gh = newGh()
  eq(gh:check(), "updated")
  local ok = gh:rollback()
  eq(ok, true)
  eq(disk("/borehud/bore_hud.lua"), "hud v1")
end)

local Tune = dofile("borehud/lib/tune.lua")
local function drive(t, n, f)
  for i = 1, n do
    local wheels, roll, pitch = f(i)
    t:add(wheels, roll, pitch, i * 0.5, true)
  end
end
local function tips(t) local out = {} for _, x in ipairs(t:analyse().tips) do out[#out + 1] = x.text end return table.concat(out, " | ") end

test("tune: quiet drive gives no hint", function()
  local t = Tune.new()
  drive(t, 60, function() return { { name = "a", ext = 0.5, lifted = false, grip = 1 }, { name = "b", ext = 0.5, lifted = false, grip = 1 } }, 0, 0 end)
  eq(t:hint(), nil)
  assert(tips(t):find("barely moves"), tips(t))
end)

test("tune: a wheel lifting while tilted", function()
  local t = Tune.new()
  drive(t, 60, function(i)
    local tilt = i % 4 == 0
    return { { name = "ship_wheel_mount_0", ext = 0.6, lifted = tilt, grip = 1 },
             { name = "ship_wheel_mount_1", ext = 0.4 + (i % 3) * 0.05, lifted = false, grip = 1 } }, tilt and 8 or 1, 0
  end)
  local hint, lvl = t:hint()
  assert(hint and hint:find("wheel mount 0 lifts 25%%") and hint:find("tilted"), tostring(hint))
  eq(lvl, "bad")
end)

test("tune: bottoming out and rocking", function()
  local t = Tune.new()
  drive(t, 240, function(i)
    local e = (i % 2 == 0) and 0.30 or 0.30 + (i % 5) * 0.05
    return { { name = "a", ext = e, lifted = false, grip = 0.4 }, { name = "b", ext = 0.30 + (i % 5) * 0.05, lifted = false, grip = 1 } },
      (i % 2 == 0) and 3 or -3, 0
  end)
  local all = tips(t)
  assert(all:find("compression stop"), all)
  assert(all:find("rocks"), all)
  assert(all:find("Grip dropped"), all)
  assert(#t:lines() > 4)
end)

test("every Lua file compiles", function()
  for _, path in ipairs({ "startup.lua", "install.lua", "borehud/bore_tx.lua", "borehud/bore_hud.lua",
      "borehud/update.lua", "borehud/router.lua", "borehud/tune.lua", "borehud/lib/tune.lua", "borehud/lib/github.lua", "borehud/lib/ghupdate.lua" }) do
    local fn, err = load(readRepoFile(path), "=" .. path)
    if not fn then error(err) end
  end
end)

dofile = realDofile
print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
