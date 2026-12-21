-- bore_hud.lua : runs on the Smart Glasses (Advanced Peripherals 0.8).
-- Needs: Overlay module + a wireless (or ender) modem in a peripheral slot.
-- Optional: Hotkey module. Tap the hotkey = next page, hold it = hide/show.
-- The first page is the short summary (tracks, fuel, cargo, warnings, the
-- suspension tip); the pages after it list every peripheral.
--
-- Listens for packets from bore_tx.lua and draws a small metrics panel.
--
--   bore_hud                     run the HUD
--   bore_hud set <key> <value>   change a CFG value below, e.g.
--                                `bore_hud set guiWidth 822` (bigger = further right)
--   bore_hud reset               forget the values set that way
-- Values set here live in /borehud/config/hud.cfg and survive updates.

local CFG = {
  channel    = 4242,       -- must match bore_tx.lua
  onlyFrom   = nil,        -- computer ID of the bore, or nil to accept any
  anchor     = "topright", -- "topleft", "topright", "bottomleft" or "bottomright"
  offsetX    = 0,          -- extra nudge in GUI pixels (+ = right)
  offsetY    = 0,          -- extra nudge in GUI pixels (+ = down), e.g. 40 to clear potion icons
  margin     = 4,
  width      = 160,        -- panel width in GUI pixels
  valueCol   = 64,         -- x offset of the value column
  summaryOnly = false,     -- true: the hotkey never shows the full peripheral pages
  charW      = 6,          -- GUI pixels per character, for cutting long text
  lineH      = 9,
  maxLines   = 22,         -- lines per page (below the header)
  staleAfter = 3,          -- seconds without a packet before NO SIGNAL
  bg = 0x000000, bgOpacity = 0.40,
  holdMs     = 500,        -- hotkey held longer than this toggles the HUD
  -- The overlay doesn't tell us the screen size, so "topright" needs the GUI
  -- width: the window's width in pixels / Minecraft's GUI scale. 822 x 516 is
  -- a full-screen 4112 x 2580 window at GUI scale 5.
  guiWidth   = 822,
  guiHeight  = 516,        -- only used by the "bottom..." anchors
}

local CFG_PATH = "/borehud/config/hud.cfg"
local function loadSaved()
  if not fs.exists(CFG_PATH) then return {} end
  local h = fs.open(CFG_PATH, "r")
  local t = h and textutils.unserialise(h.readAll() or "")
  if h then h.close() end
  return type(t) == "table" and t or {}
end
local saved = loadSaved()
for k, v in pairs(saved) do if CFG[k] ~= nil or k == "onlyFrom" then CFG[k] = v end end

local args = { ... }
if args[1] == "set" or args[1] == "reset" then
  if args[1] == "reset" then
    saved = {}
  else
    local key, raw = args[2], args[3]
    if not key or CFG[key] == nil and key ~= "onlyFrom" then
      local names = {}
      for k in pairs(CFG) do names[#names + 1] = k end
      table.sort(names)
      print("Usage: bore_hud set <key> <value>. Keys: " .. table.concat(names, ", "))
      return
    end
    local value
    if raw == nil or raw == "nil" then value = nil
    elseif raw == "true" or raw == "false" then value = raw == "true"
    elseif tonumber(raw) then value = tonumber(raw)
    else value = raw end
    saved[key] = value
  end
  if not fs.exists(fs.getDir(CFG_PATH)) then fs.makeDir(fs.getDir(CFG_PATH)) end
  local h = fs.open(CFG_PATH, "w")
  h.write(textutils.serialise(saved))
  h.close()
  print("Saved. Reboot (or run bore_hud) to see it.")
  return
end

local COL = {
  title = 0xFFC94A, key = 0xB8B8B8, val = 0xFFFFFF,
  ok = 0x6CFF6C, warn = 0xFFB020, bad = 0xFF4040, dim = 0x808080,
  horizon = 0x6CC8FF, frame = 0x404040,
}
local STATUS_COL = { warn = COL.warn, bad = COL.bad, ok = COL.ok }

---------------------------------------------------------------- setup
if type(smartglasses) ~= "table" then error("Run this on Smart Glasses", 0) end
local mods = smartglasses.modules or {}
local ov = mods["advancedperipherals:overlay"] or mods.overlay
if not ov then error("No Overlay module in the glasses", 0) end
local hasHotkey = mods["advancedperipherals:hotkey"] ~= nil or mods.hotkey ~= nil

local modem = peripheral.find("modem", function(_, m) return m.isWireless and m.isWireless() end)
if not modem then error("No wireless/ender modem in a glasses peripheral slot", 0) end
modem.open(CFG.channel)

ov.clear()

-- only send a setter when the value actually changed (each set is a packet)
local cache = {}
local function set(obj, field, value)
  local c = cache[obj]
  if not c then c = {}; cache[obj] = c end
  if c[field] == value then return end
  c[field] = value
  local f = obj["set" .. field]
  if f then pcall(f, value) end
end

-- Rectangles are placed by their centre; these take the top-left corner.
local function rect(x, y, w, h, color, opacity)
  return ov.createRectangle({ gui = true, x = x + w / 2, y = y + h / 2, sizeX = w, sizeY = h,
    color = color, opacity = opacity })
end

local function fit(text, px)
  text = tostring(text or "")
  local n = math.max(1, math.floor(px / CFG.charW))
  if #text <= n then return text end
  return text:sub(1, n - 1) .. "~"
end

local function txt(x, y, color, size)
  return ov.createText({ gui = true, x = x, y = y, content = "", color = color or COL.val,
    shadow = true, fontSize = size or 1 })
end

---------------------------------------------------------------- layout
-- If the overlay can report its size, use that; else CFG.guiWidth/guiHeight.
local guiW, guiH, guiScale = CFG.guiWidth, CFG.guiHeight, 1
local guiSrc = "CFG.guiWidth (bore_hud set guiWidth N)"
do
  for _, name in ipairs({ "getGuiSize", "getScreenSize", "getSize", "getWindowSize" }) do
    local fn = ov[name]
    if type(fn) == "function" then
      local ok, w, h, sc = pcall(fn)
      if ok and type(w) == "table" then
        local t = w
        w = t.width or t.w or t.x or t[1]
        h = t.height or t.h or t.y or t[2]
        sc = t.scale or t.guiScale or t[3]
      end
      if ok and type(w) == "number" and w > 0 then
        guiW, guiH, guiScale = w, (type(h) == "number" and h) or guiH, (type(sc) == "number" and sc) or 1
        guiSrc = ("%s -> %s x %s, scale %s"):format(name, tostring(w), tostring(h), tostring(sc))
        if guiScale > 1 and guiW / guiScale >= 320 then guiW, guiH = guiW / guiScale, guiH / guiScale end
        break
      end
    end
  end
  if saved.guiWidth then guiW, guiSrc = saved.guiWidth, "hud.cfg (bore_hud set guiWidth N)" end
  if saved.guiHeight then guiH = saved.guiHeight end
end

local HEAD_LINES = 3
local panelH = (HEAD_LINES + CFG.maxLines + 1) * CFG.lineH + 8
local X = (CFG.anchor:match("right") and (guiW - CFG.width - CFG.margin) or CFG.margin) + CFG.offsetX
local Y = (CFG.anchor:match("^bottom") and (guiH - panelH - CFG.margin) or CFG.margin) + CFG.offsetY
local ATT = 22 -- attitude indicator size

local BG_W = CFG.width + 4
local bg = rect(X - 2, Y - 2, BG_W, 10, CFG.bg, CFG.bgOpacity)
local function setBgHeight(h)
  set(bg, "SizeY", h)
  set(bg, "Y", Y - 2 + h / 2)
end

local hTitle = txt(X, Y, COL.title)
local hLink  = txt(X + CFG.width - 44, Y, COL.dim)
local hRow1  = txt(X, Y + CFG.lineH + 1, COL.val)
local hRow2  = txt(X, Y + 2 * CFG.lineH + 1, COL.val)

-- attitude widget: frame + horizon line that rolls/pitches with the bore
local attCX = X + CFG.width - ATT / 2 - 2
local attCY = Y + CFG.lineH + ATT / 2 + 1
local attFrame = rect(attCX - ATT / 2, attCY - ATT / 2, ATT, ATT, COL.frame, 0.6)
local attLine = ov.createLine({ gui = true, x = attCX - ATT / 2, y = attCY, endX = attCX + ATT / 2,
  endY = attCY, color = COL.horizon, width = 2 })
local attNose = rect(attCX - 1, attCY - 1, 2, 2, 0xFFFFFF, 1)

local bodyY = Y + HEAD_LINES * CFG.lineH + 6
local lines = {}
for i = 1, CFG.maxLines do
  local y = bodyY + (i - 1) * CFG.lineH
  lines[i] = { k = txt(X, y, COL.key), v = txt(X + CFG.valueCol, y, COL.val) }
end

local function setLine(i, k, kc, v, vc)
  local L = lines[i]
  local keyPx = v and v ~= "" and (CFG.valueCol - 4) or CFG.width
  set(L.k, "Content", fit(k, keyPx)); set(L.k, "Color", kc or COL.key)
  set(L.v, "Content", fit(v, CFG.width - CFG.valueCol)); set(L.v, "Color", vc or COL.val)
end

local function setVisible(on)
  set(bg, "Enabled", on); set(hTitle, "Enabled", on); set(hLink, "Enabled", on)
  set(hRow1, "Enabled", on); set(hRow2, "Enabled", on)
  set(attFrame, "Enabled", on); set(attLine, "Enabled", on); set(attNose, "Enabled", on)
  for _, L in ipairs(lines) do set(L.k, "Enabled", on); set(L.v, "Enabled", on) end
end

---------------------------------------------------------------- drawing
local function f(n, d) if type(n) ~= "number" then return "-" end return string.format("%." .. (d or 0) .. "f", n) end

local function compass(h)
  if type(h) ~= "number" then return "" end
  local pts = { "S", "SE", "E", "NE", "N", "NW", "W", "SW" } -- 0 = south, 90 = east (Avionics nav-table convention)
  return pts[math.floor(((h % 360) + 22.5) / 45) % 8 + 1]
end

local function drawAttitude(pitch, roll, status)
  local half = ATT / 2 - 1
  if type(roll) ~= "number" then
    set(attLine, "Color", COL.dim)
    return
  end
  local r = math.rad(roll)
  local dy = math.max(-half, math.min(half, (pitch or 0) / 45 * half))
  local cx, cy = attCX, attCY + dy
  local ex, ey = math.cos(r) * half, math.sin(r) * half
  pcall(attLine.setPos, cx - ex, cy - ey, 0)
  pcall(attLine.setEndPos, cx + ex, cy + ey)
  set(attLine, "Color", STATUS_COL[status] or COL.horizon)
end

local summary
local page, hidden = 0, false   -- page 0 = summary, 1.. = every peripheral
local last, lastT = nil, nil
local received, ignored = 0, 0

local modemSide = peripheral.getName and peripheral.getName(modem) or "?"
local function status()
  local okc, count = pcall(ov.getObjectsCount)
  term.setBackgroundColor(colors.black)
  term.clear(); term.setCursorPos(1, 1)
  term.setTextColor(colors.yellow); print("bore_hud running")
  term.setTextColor(colors.white)
  print("channel " .. CFG.channel .. " via modem '" .. modemSide .. "'")
  print("overlay objects: " .. tostring(okc and count or "?"))
  print("hotkey module: " .. (hasHotkey and "yes" or "no"))
  print(("gui %dx%d scale %s, panel at %d,%d"):format(guiW, guiH, tostring(guiScale), X, Y))
  print("size from: " .. guiSrc)
  print("not flush right? bore_hud set guiWidth N")
  print("")
  if not lastT then
    term.setTextColor(colors.orange); print("waiting for bore_tx...")
  else
    local age = (os.epoch("utc") - lastT) / 1000
    term.setTextColor(age > CFG.staleAfter and colors.red or colors.lime)
    print(("packets %d from '%s'"):format(received, tostring(last.name)))
    print(("last %.1fs ago, %d sections"):format(age, #(last.secs or {})))
  end
  if ignored > 0 then term.setTextColor(colors.gray); print(ignored .. " other msgs on channel ignored") end
  term.setTextColor(colors.gray)
  print(hidden and "HUD hidden (hold hotkey)" or "")
  print("Ctrl+T to stop")
  term.setTextColor(colors.white)
end

-- Split text into lines that fit the panel.
local function wrap(text, px, maxLines)
  local n = math.max(8, math.floor(px / CFG.charW))
  local out, line = {}, ""
  for word in tostring(text):gmatch("%S+") do
    if line == "" then line = word
    elseif #line + 1 + #word <= n then line = line .. " " .. word
    else out[#out + 1] = line; line = word end
  end
  if line ~= "" then out[#out + 1] = line end
  while #out > maxLines do table.remove(out) end
  return out
end

local function amount(mb)
  if mb >= 10000 then return ("%.0f B"):format(mb / 1000) end
  return ("%d mB"):format(mb)
end

-- The short page: only what you look at while driving, plus warnings.
function summary(pkt, h)
  local out = {}
  local function add(k, v, c) out[#out + 1] = { k, COL.key, v, c or COL.val } end
  if h.grounded then
    local down, n = h.grounded[1], h.grounded[2]
    local c = down < n and (down * 2 <= n and COL.bad or COL.warn) or COL.ok
    local v = down .. "/" .. n .. " down"
    if h.grip and h.grip < 0.99 then v = ("%d/%d  grip %.2f"):format(down, n, h.grip) end
    add("Tracks", v, c)
  end
  for i, fl in ipairs(h.fluids or {}) do
    if i > 2 then break end
    add(fl[1]:gsub("_", " "), amount(fl[2]), fl[2] <= 0 and COL.bad or nil)
  end
  if h.cargo then
    add("Cargo", ("%d%%"):format(math.floor(h.cargo * 100 + 0.5)), (h.cargo > 0.95 and COL.bad) or (h.cargo > 0.8 and COL.warn) or nil)
  end
  -- warnings from any section the lines above don't already cover
  local skip = { Storage = true, Velocity = true }
  local warned = 0
  for _, sec in ipairs(pkt.secs or {}) do
    local title = tostring(sec.title)
    if not skip[title] and not title:match("^Tracks") then
      for _, r in ipairs(sec.rows or {}) do
        if (r[3] == "warn" or r[3] == "bad") and warned < 4 then
          warned = warned + 1
          add(title, tostring(r[2]), STATUS_COL[r[3]])
        end
      end
    end
  end
  if h.tune then
    out[#out + 1] = { "Suspension", COL.title }
    for _, line in ipairs(wrap(h.tune, CFG.width, 3)) do
      out[#out + 1] = { line, STATUS_COL[h.tuneS] or COL.warn }
    end
  end
  if #out == 0 then add("All good", "") end
  return out
end

local function render()
  if hidden then return end
  local now = os.epoch("utc")
  local stale = (not lastT) or (now - lastT) / 1000 > CFG.staleAfter

  if not last then
    set(hTitle, "Content", "BORE HUD")
    set(hLink, "Content", "waiting"); set(hLink, "Color", COL.warn)
    set(hRow1, "Content", "ch " .. CFG.channel)
    set(hRow2, "Content", "")
    for i = 1, CFG.maxLines do setLine(i) end
    setBgHeight(HEAD_LINES * CFG.lineH + 8)
    return
  end

  local h = last.head or {}
  set(hTitle, "Content", fit(last.name or "bore", CFG.width - ATT - 40))
  if stale then
    set(hLink, "Content", "NO SIGNAL " .. f((now - lastT) / 1000) .. "s"); set(hLink, "Color", COL.bad)
    set(hLink, "X", X + CFG.width - 90)
  else
    set(hLink, "Content", "LIVE"); set(hLink, "Color", COL.ok)
    set(hLink, "X", X + CFG.width - ATT - 30)
  end

  local spd = h.speed or (h.fwd and math.abs(h.fwd))
  local row1 = string.format("%s m/s  %s %s", f(spd, 1), f(h.hdg), compass(h.hdg))
  local row2 = string.format("P %s  R %s", f(h.pitch, 0), f(h.roll, 0))
  if h.alt then row2 = row2 .. "  Y " .. f(h.alt) end
  if h.stress then row1 = row1 .. "  SU " .. f(h.stress * 100) .. "%" end
  set(hRow1, "Content", fit(row1, CFG.width - ATT - 6))
  set(hRow2, "Content", fit(row2, CFG.width - ATT - 6))
  local worst = (h.rollS == "bad" or h.pitchS == "bad") and "bad"
             or ((h.rollS == "warn" or h.pitchS == "warn") and "warn") or nil
  set(hRow2, "Color", STATUS_COL[worst] or COL.val)
  set(hRow1, "Color", (h.stress and h.stress >= 0.95 and COL.bad) or (h.stress and h.stress >= 0.8 and COL.warn) or COL.val)
  drawAttitude(h.pitch, h.roll, worst)

  local flat
  local pages = 1
  if page == 0 then
    flat = summary(last, h)
  else
    -- every section, every row
    flat = {}
    for _, s in ipairs(last.secs or {}) do
      flat[#flat + 1] = { s.title, COL.title }
      for _, r in ipairs(s.rows or {}) do
        flat[#flat + 1] = { "  " .. tostring(r[1]), COL.key, tostring(r[2]), STATUS_COL[r[3]] or COL.val }
      end
    end
    pages = math.max(1, math.ceil(#flat / CFG.maxLines))
    if page > pages then page = 0; flat = summary(last, h); pages = 1 end
  end
  local first = page > 0 and (page - 1) * CFG.maxLines or 0
  local used = 0
  for i = 1, CFG.maxLines do
    local e = flat[first + i]
    if e then
      used = i
      setLine(i, e[1], stale and COL.dim or e[2], e[3], stale and COL.dim or e[4])
    else
      setLine(i)
    end
  end
  if page > 0 then
    setLine(math.min(CFG.maxLines, used + 1), "page " .. page .. "/" .. pages, COL.dim, hasHotkey and "(hotkey)" or "", COL.dim)
    used = math.min(CFG.maxLines, used + 1)
  end
  setBgHeight(HEAD_LINES * CFG.lineH + 8 + used * CFG.lineH)
end

---------------------------------------------------------------- main loop
render()
status()
local tick = os.startTimer(0.5)
while true do
  local ev = { os.pullEvent() }
  local e = ev[1]
  if e == "modem_message" then
    local ch, msg = ev[3], ev[5]
    if ch == CFG.channel and type(msg) == "table" and msg.proto == "borehud"
       and (CFG.onlyFrom == nil or msg.id == CFG.onlyFrom) then
      last, lastT = msg, os.epoch("utc")
      received = received + 1
      render()
    elseif ch == CFG.channel then
      ignored = ignored + 1
    end
  elseif e == "timer" and ev[2] == tick then
    render() -- keeps the NO SIGNAL counter ticking
    status()
    tick = os.startTimer(0.5)
  elseif e == "glasses_key_pressed" then
    local ms = ev[3] or 0
    if ms >= CFG.holdMs then
      hidden = not hidden
      setVisible(not hidden)
      if not hidden then render() end
    else
      page = CFG.summaryOnly and 0 or page + 1
      render()
    end
  end
end
