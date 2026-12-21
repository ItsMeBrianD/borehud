-- borehud/lib/ghupdate.lua
-- The file side of updates from GitHub (lib/github.lua): which repo files
-- belong on this computer, swapping staged files in with a backup, and
-- rolling back when the new code doesn't start.
-- Ported from FactoryOS core/ghupdate.lua.
--
-- Self-contained (no require): /startup.lua loads it with dofile before the
-- app starts, to count boots of an unconfirmed update and roll it back.
--
-- Everything lives in <root>/.update/ (never part of an update):
--   stage/<repo path>    downloaded files that differ from the installed ones
--   backup/<repo path>   the files they replaced
--   journal              "state applying|applied|rolledback", "commit <sha>",
--                        "previous <sha|->", then "R <path>" (replaced, has a
--                        backup) / "A <path>" (added, deleted on rollback)
--   pending              "commit <sha>", "attempts <n>": until the app has
--                        run for a minute on the new code
--   failed               a commit that was rolled back (not applied again)
-- <root>/COMMIT holds the installed commit sha.
--
-- Repo layout: the repo root is a computer's root, so "borehud/..." maps onto
-- <root>/... and "startup.lua" onto the computer's /startup.lua.

local ghupdate = {}

ghupdate.DIR = ".update"
ghupdate.COMMIT_FILE = "COMMIT"
ghupdate.MAX_ATTEMPTS = 3        -- boots without a confirmation before rolling back
ghupdate.REPO_DIR = "borehud"    -- the folder in the repo that goes onto computers

-- Repo files outside borehud/ that go onto the computer.
ghupdate.TOP_FILES = { ["startup.lua"] = true }
-- Per-install state under borehud/: never downloaded, never replaced.
ghupdate.SKIP_DIRS = { config = true, logs = true, [".update"] = true }
ghupdate.SKIP_FILES = { ROLE = true, COMMIT = true }

local function safe(path)
  return type(path) == "string" and path ~= "" and not path:find("..", 1, true)
    and not path:find("^/") and not path:find("\\", 1, true)
end

--- The path on this computer for a repo path, or nil if the file is not
--- ours to install (per-install state, README, the installer, dotfiles).
function ghupdate.target(root, repoPath)
  if not safe(repoPath) then return nil end
  if ghupdate.TOP_FILES[repoPath] then return fs.combine(fs.getDir(root), repoPath) end
  local rest = repoPath:match("^" .. ghupdate.REPO_DIR .. "/(.+)$")
  if not rest then return nil end
  for part in rest:gmatch("[^/]+") do
    if part:sub(1, 1) == "." then return nil end
  end
  local first = rest:match("^([^/]+)/")
  if first and ghupdate.SKIP_DIRS[first] then return nil end
  if not rest:find("/", 1, true) and ghupdate.SKIP_FILES[rest] then return nil end
  return fs.combine(root, rest)
end

---------------------------------------------------------------------------
-- Small file helpers (binary, so sizes match GitHub's byte counts)
---------------------------------------------------------------------------

function ghupdate.read(path)
  if not fs.exists(path) or fs.isDir(path) then return nil end
  local h = fs.open(path, "rb")
  if not h then return nil end
  local data = h.readAll() or ""
  h.close()
  return data
end

function ghupdate.write(path, data)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local h = fs.open(path, "wb")
  if not h then return false end
  h.write(data)
  h.close()
  return true
end

local function token(path)
  local raw = ghupdate.read(path)
  raw = raw and raw:match("^%s*(.-)%s*$")
  if raw == nil or raw == "" then return nil end
  return raw
end

local function move(from, to)
  local dir = fs.getDir(to)
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  if fs.exists(to) then fs.delete(to) end
  fs.move(from, to)
end

function ghupdate.dir(root, name)
  return fs.combine(fs.combine(root, ghupdate.DIR), name or "")
end

function ghupdate.installed(root)
  return token(fs.combine(root, ghupdate.COMMIT_FILE))
end

function ghupdate.setInstalled(root, sha)
  return ghupdate.write(fs.combine(root, ghupdate.COMMIT_FILE), sha .. "\n")
end

function ghupdate.failedCommit(root)
  return token(ghupdate.dir(root, "failed"))
end

--- Lines "key value" of a small state file -> table.
local function readKV(path)
  local raw = ghupdate.read(path)
  if not raw then return nil end
  local out, entries = {}, {}
  for line in raw:gmatch("[^\n]+") do
    local k, v = line:match("^(%S+)%s+(.-)%s*$")
    if k == "R" or k == "A" then entries[#entries + 1] = { kind = k, path = v }
    elseif k then out[k] = v end
  end
  out.entries = entries
  return out
end

function ghupdate.journal(root)
  return readKV(ghupdate.dir(root, "journal"))
end

local function writeJournal(root, j)
  local lines = { "state " .. j.state, "commit " .. j.commit, "previous " .. (j.previous or "-") }
  for _, e in ipairs(j.entries) do lines[#lines + 1] = e.kind .. " " .. e.path end
  return ghupdate.write(ghupdate.dir(root, "journal"), table.concat(lines, "\n") .. "\n")
end

--- { commit, attempts } of an update that hasn't been confirmed yet, or nil.
function ghupdate.pending(root)
  local p = readKV(ghupdate.dir(root, "pending"))
  if not p or not p.commit then return nil end
  return { commit = p.commit, attempts = tonumber(p.attempts) or 0 }
end

local function writePending(root, commit, attempts)
  return ghupdate.write(ghupdate.dir(root, "pending"), ("commit %s\nattempts %d\n"):format(commit, attempts))
end

---------------------------------------------------------------------------
-- Apply + roll back
---------------------------------------------------------------------------

--- Swap staged files in. changes = { { path = repo path, staged = file }, ... }
--- The old files go to backup/ first; if anything fails half way the swap is
--- undone. Returns true, or false + error.
function ghupdate.swap(root, changes, commit, previous)
  local backup = ghupdate.dir(root, "backup")
  if fs.exists(backup) then fs.delete(backup) end
  local j = { state = "applying", commit = commit, previous = previous, entries = {} }
  for _, c in ipairs(changes) do
    local target = ghupdate.target(root, c.path)
    if not target then return false, "not an installable path: " .. tostring(c.path) end
    if not fs.exists(c.staged) then return false, "staged file missing: " .. c.path end
    j.entries[#j.entries + 1] = { kind = fs.exists(target) and "R" or "A", path = c.path }
  end
  if not writeJournal(root, j) then return false, "could not write the update journal" end

  local ok, err = pcall(function()
    for i, e in ipairs(j.entries) do
      local target = ghupdate.target(root, e.path)
      if e.kind == "R" then move(target, fs.combine(backup, e.path)) end
      move(changes[i].staged, target)
    end
  end)
  if not ok then
    ghupdate.rollback(root, true)
    return false, "swap failed: " .. tostring(err)
  end

  j.state = "applied"
  writeJournal(root, j)
  writePending(root, commit, 0)
  ghupdate.setInstalled(root, commit)
  local stage = ghupdate.dir(root, "stage")
  if fs.exists(stage) then fs.delete(stage) end
  return true
end

--- Undo the last swap: put the backups back, delete added files, restore
--- COMMIT and mark that commit as failed. quiet: don't mark it failed (a
--- swap that broke half way). Returns true + the commit rolled back, or
--- false + error.
function ghupdate.rollback(root, quiet)
  local j = ghupdate.journal(root)
  if not j or not j.commit or (j.state ~= "applying" and j.state ~= "applied") then
    return false, "nothing to roll back"
  end
  local backup = ghupdate.dir(root, "backup")
  for _, e in ipairs(j.entries) do
    local target = ghupdate.target(root, e.path)
    if target then
      local saved = fs.combine(backup, e.path)
      if e.kind == "R" then
        if fs.exists(saved) then move(saved, target) end
      elseif fs.exists(target) then
        fs.delete(target)
      end
    end
  end
  if j.previous and j.previous ~= "-" then ghupdate.setInstalled(root, j.previous)
  else fs.delete(fs.combine(root, ghupdate.COMMIT_FILE)) end
  fs.delete(ghupdate.dir(root, "pending"))
  if not quiet then ghupdate.write(ghupdate.dir(root, "failed"), j.commit .. "\n") end
  j.state = "rolledback"
  writeJournal(root, j)
  return true, j.commit
end

--- True when the last update can be rolled back by hand.
function ghupdate.canRollback(root)
  local j = ghupdate.journal(root)
  return j ~= nil and j.state == "applied"
end

---------------------------------------------------------------------------
-- Boot guard (/startup.lua)
---------------------------------------------------------------------------

--- Call once per boot before starting the app. Returns "rolledback" + commit
--- when it undid an update (reboot then), else nil.
function ghupdate.boot(root)
  local j = ghupdate.journal(root)
  if j and j.state == "applying" then          -- power went out mid-swap
    local ok, commit = ghupdate.rollback(root, true)
    if ok then return "rolledback", commit end
  end
  local p = ghupdate.pending(root)
  if not p then return nil end
  if p.attempts + 1 > ghupdate.MAX_ATTEMPTS then
    local ok, commit = ghupdate.rollback(root)
    if ok then return "rolledback", commit end
    return nil
  end
  writePending(root, p.commit, p.attempts + 1)
  return nil
end

--- The app crashed while an update is unconfirmed: roll it back.
--- Returns true + commit when it did (reboot then).
function ghupdate.failed(root)
  if not ghupdate.pending(root) then return false end
  return ghupdate.rollback(root)
end

--- The app ran long enough: the update is good. Returns its commit, or nil.
function ghupdate.confirm(root)
  local p = ghupdate.pending(root)
  if not p then return nil end
  fs.delete(ghupdate.dir(root, "pending"))
  return p.commit
end

return ghupdate
