--[[
  Neon Pulse auto-clicker (Matcha, external / no hooks)

  The arcade's "Neon Pulse" (arcade.nameroll.com/neon-pulse inside the game's
  in-game browser) is a click-the-circle rhythm game:
    * each note is a numbered circle with a ring around it
    * the ring shrinks onto the circle (~1 s), disappears, and the circle
      stays a moment longer; clicking it then scores 300
    * the next note fades in before the current one is hit (they overlap)

  How the script finds things (no fixed names, since the GUI tree is unknown):
    * the game: a TextLabel whose text has "BPM" (the song line,
      "Into a Groove · 116 BPM"); everything is searched inside its ScreenGui
    * a note: a TextLabel showing only its number (1-99) -> its parent is
      the circle
    * its ring: an object whose corner is up-left of the circle's corner by
      the same amount in x and y (it's centred on the circle) and that gets
      closer over time (objects that never move are ignored)
  It clicks each note once: when its ring is almost on the circle, or right
  after the ring disappears.

  Writes a log to <matcha workspace>/neon_pulse_log.txt
]]

local VERSION = "v2"

-- one copy at a time: starting a new copy stops the older one
local G = (type(getgenv) == "function" and getgenv()) or _G
local RUN_ID = tostring(type(tick) == "function" and tick() or 0) .. "-" .. tostring(math.random(1, 1e9))
G.NeonPulseRunId = RUN_ID
local function stillCurrent() return G.NeonPulseRunId == RUN_ID end

-- click when the ring's gap to the circle is this fraction of where it started
-- (~0.06 s before it closes: Matcha's reads lag the game a little)
local FIRE_RATIO = 0.07
local FIRE_MIN_GAP = 3       -- px: always fire once the ring is this close
local MOVE_SETTLE = 0.008    -- s between moving the mouse and clicking
local DEBUG = true

-------------------------------------------------------------------------------
-- helpers
-------------------------------------------------------------------------------
local LOG_FILE = "neon_pulse_log.txt"
local logLines, logDirty, flushedUpTo, logStarted = {}, false, 0, false
local function log(...)
    if not DEBUG then return end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    local line = table.concat(parts, " ")
    print("[NeonPulse] " .. line)
    if #logLines < 8000 then logLines[#logLines + 1] = line; logDirty = true end
end
local function flushLog()
    if not logDirty or type(writefile) ~= "function" then return end
    logDirty = false
    if type(appendfile) == "function" and logStarted then
        local chunk = {}
        for i = flushedUpTo + 1, #logLines do chunk[#chunk + 1] = logLines[i] end
        if #chunk > 0 then pcall(appendfile, LOG_FILE, "\n" .. table.concat(chunk, "\n")) end
    else
        pcall(writefile, LOG_FILE, table.concat(logLines, "\n"))
        logStarted = true
    end
    flushedUpTo = #logLines
end

local clock = (type(tick) == "function" and tick) or os.clock
local wait_ = (task and task.wait) or wait

local function get(obj, prop)
    local ok, v = pcall(function() return obj[prop] end)
    if ok then return v end
    return nil
end
local function xy(v)
    if v == nil then return nil end
    local x = get(v, "X") or get(v, "x")
    local y = get(v, "Y") or get(v, "y")
    if type(x) == "number" and type(y) == "number" then return x, y end
    return nil
end
local function idOf(obj)
    local a = get(obj, "Address")
    if a ~= nil then return tostring(a) end
    return tostring(obj)
end
local function descendants(obj)
    local ok, list = pcall(function() return obj:GetDescendants() end)
    return ok and type(list) == "table" and list or {}
end

-------------------------------------------------------------------------------
-- finding the game
-------------------------------------------------------------------------------
local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

local function playerGui()
    return LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui")
end

-- the ScreenGui holding a "... BPM" label
local root, rootPath, rootCheckAt = nil, nil, 0
local gameFrame, gamePath -- Arcade.NeonPulse
local function fullName(obj)
    local ok, n = pcall(function() return obj:GetFullName() end)
    return ok and n or tostring(get(obj, "Name"))
end
local function findRoot()
    local pg = playerGui()
    if not pg then return nil end
    for _, obj in ipairs(descendants(pg)) do
        local text = get(obj, "Text")
        if type(text) == "string" and text:find("BPM", 1, true) then
            local node, top = obj, obj
            for _ = 1, 40 do
                local parent = get(node, "Parent")
                if parent == nil then break end
                if get(parent, "Name") == "PlayerGui" then top = node; break end
                node = parent
                top = node
            end
            -- the game's own frame: the label's ancestor named NeonPulse
            local game_, node2 = nil, obj
            for _ = 1, 40 do
                if node2 == nil or node2 == top then break end
                if get(node2, "Name") == "NeonPulse" then game_ = node2; break end
                node2 = get(node2, "Parent")
            end
            return top, obj, game_
        end
    end
    return nil
end

local function dumpTree(top)
    -- one-time map of the game's GUI, so the log shows its structure
    local n = 0
    for _, obj in ipairs(descendants(top)) do
        local x, y = xy(get(obj, "AbsolutePosition"))
        if x then
            n = n + 1
            if n > 400 then log("  ...more"); break end
            local sx, sy = xy(get(obj, "AbsoluteSize"))
            local text = get(obj, "Text")
            log(string.format("  %s [%s] pos=%d,%d size=%s,%s%s", fullName(obj), tostring(get(obj, "ClassName")),
                math.floor(x), math.floor(y), tostring(sx and math.floor(sx)), tostring(sy and math.floor(sy)),
                type(text) == "string" and (" text=" .. text:sub(1, 30)) or ""))
        end
    end
end

-------------------------------------------------------------------------------
-- mouse: GUI position -> screen position
-------------------------------------------------------------------------------
local UIS = game:GetService("UserInputService")
local mouseObj = LocalPlayer and get(LocalPlayer, "GetMouse") and (function()
    local ok, m = pcall(function() return LocalPlayer:GetMouse() end)
    return ok and m or nil
end)()

-- Where the cursor is, in the same GUI coordinates as AbsolutePosition.
local function cursorGui()
    if mouseObj then
        local x, y = get(mouseObj, "X"), get(mouseObj, "Y")
        if type(x) == "number" and type(y) == "number" then return x, y end
    end
    local ok, v = pcall(function() return UIS:GetMouseLocation() end)
    if ok and v then
        local x, y = xy(v)
        if x then return x, y - 58 end -- GetMouseLocation includes the top bar
    end
    return nil
end

-- offset from GUI coordinates to mousemoveabs coordinates: starts at the
-- Roblox top bar (58px) and corrects itself from where the cursor really lands
-- v1 log: this game's GUI coordinates already match the screen (the window
-- sits at GUI y 61, where it is on screen); starting at +58 aimed the first
-- clicks 58px low until the correction caught up.
local offX, offY = 0, 0
local function setOffsetsFromGui() end
local pendingCheck -- { gx, gy, at }
local function checkAim(t)
    if not pendingCheck or t - pendingCheck.at < 0.12 then return end
    local cx, cy = cursorGui()
    local p = pendingCheck
    pendingCheck = nil
    if not cx then return end
    local ex, ey = p.gx - cx, p.gy - cy
    if math.abs(ex) < 400 and math.abs(ey) < 400 and (math.abs(ex) > 2 or math.abs(ey) > 2) then
        -- half-step toward the measured error (cursor reads can be stale)
        offX = offX + ex * 0.5
        offY = offY + ey * 0.5
        log("aim correction: cursor off by", math.floor(ex), math.floor(ey), "-> offset", math.floor(offX), math.floor(offY))
    end
end

local clicks = 0
local function clickAt(gx, gy, t)
    local sx, sy = math.floor(gx + offX + 0.5), math.floor(gy + offY + 0.5)
    if type(mousemoveabs) == "function" then
        pcall(mousemoveabs, sx, sy)
        local untilT = clock() + MOVE_SETTLE
        while clock() < untilT do end
    end
    local ok = false
    if type(mouse1click) == "function" then
        ok = pcall(mouse1click)
    elseif type(mouse1press) == "function" and type(mouse1release) == "function" then
        ok = pcall(mouse1press)
        wait_()
        pcall(mouse1release)
    end
    clicks = clicks + 1
    pendingCheck = { gx = gx, gy = gy, at = t }
    return ok, sx, sy
end

-------------------------------------------------------------------------------
-- notes
-------------------------------------------------------------------------------
--[[
  notes[circleId] = { startGap, gap, ringSeen, clicked, seen, x, y, r }
  movers[objId]   = { first = first gap seen to some circle }  (rings move)
]]
local notes = {}
local firstGap = {}   -- [circleId .. ">" .. objId] = gap when first seen

local function isNumberLabel(obj)
    local text = get(obj, "Text")
    if type(text) ~= "string" then return false end
    text = text:gsub("%s+", "")
    return text:match("^%d%d?$") ~= nil and text ~= "0"
end

local playfields = {} -- [id] = object: parents of note containers (read directly too)
local traceLines = 0
local function children(obj)
    local ok, list = pcall(function() return obj:GetChildren() end)
    return ok and type(list) == "table" and list or {}
end
local function insideGame(obj)
    if not gamePath then return true end
    local n = fullName(obj)
    return n:sub(1, #gamePath) == gamePath
end
local labelInside = {} -- [labelId] = bool (cached: GetFullName per label once)

local function step(top, t)
    -- Matcha caches child lists, so a new note can stay invisible to one
    -- route for a while (v1 first saw some rings already nearly closed).
    -- Read several routes and merge them by Address.
    local lists, counts = {}, {}
    lists[1] = descendants(top)
    if gameFrame then lists[2] = descendants(gameFrame) end
    local extra = {}
    for _, pf in pairs(playfields) do
        for _, ch in ipairs(children(pf)) do
            extra[#extra + 1] = ch
            for _, d in ipairs(descendants(ch)) do extra[#extra + 1] = d end
        end
    end
    lists[3] = extra
    local merged = {}
    for i = 1, 3 do
        counts[i] = lists[i] and #lists[i] or 0
        for _, obj in ipairs(lists[i] or {}) do merged[#merged + 1] = obj end
    end
    local objs, seenIds = {}, {}
    local labels = {}
    for _, obj in ipairs(merged) do
        local id = idOf(obj)
        if not seenIds[id] then
            seenIds[id] = true
            local x, y = xy(get(obj, "AbsolutePosition"))
            if x and not (x < 2 and y < 2) and get(obj, "Visible") ~= false then
                local o = { obj = obj, id = id, x = x, y = y, text = get(obj, "Text") }
                objs[#objs + 1] = o
                if isNumberLabel(obj) then
                    if labelInside[id] == nil then labelInside[id] = insideGame(obj) end
                    if labelInside[id] then labels[#labels + 1] = o end
                end
            end
        end
    end

    -- circles: the number labels' parents
    local circles = {}
    for _, lbl in ipairs(labels) do
        local parent = get(lbl.obj, "Parent")
        if parent then
            local px, py = xy(get(parent, "AbsolutePosition"))
            local cid = idOf(parent)
            if px and not circles[cid] then
                local holder = get(parent, "Parent")
                local pf = holder and get(holder, "Parent")
                if pf and not playfields[idOf(pf)] then
                    playfields[idOf(pf)] = pf
                    log("note found:", fullName(parent), "-> also reading", fullName(pf))
                    -- one-time map of a note
                    for _, d in ipairs(descendants(holder)) do
                        local dx, dy = xy(get(d, "AbsolutePosition"))
                        local sx, sy = xy(get(d, "AbsoluteSize"))
                        log("   note part", fullName(d), tostring(get(d, "ClassName")), dx and math.floor(dx), dy and math.floor(dy),
                            "size", sx and math.floor(sx), sy and math.floor(sy), "text", tostring(get(d, "Text")))
                    end
                end
                local sx = xy(get(parent, "AbsoluteSize"))
                circles[cid] = { id = cid, x = px, y = py, size = (sx and sx > 4) and sx or nil,
                    number = lbl.text, labelId = lbl.id }
            end
        end
    end

    for cid, c in pairs(circles) do
        -- its ring: centred on it (dx ~ dy), up-left, and getting closer
        local bestGap
        for _, o in ipairs(objs) do
            if o.id ~= cid and o.id ~= c.labelId and o.text == nil then
                local dx, dy = c.x - o.x, c.y - o.y
                if dx > -4 and dy > -4 and dx < 400 and math.abs(dx - dy) < 6 then
                    local key = cid .. ">" .. o.id
                    local g = math.max(dx, dy)
                    local f = firstGap[key]
                    if not f then firstGap[key] = { g = g, t = t }; f = firstGap[key] end
                    f.last = t
                    -- a ring shrinks: only count objects that have moved in
                    if f.g - g >= 12 and (not bestGap or g < bestGap) then bestGap = g end
                end
            end
        end

        local n = notes[cid]
        if not n then
            n = { seen = t, firstSeen = t, number = c.number }
            notes[cid] = n
        end
        n.seen = t
        n.x, n.y, n.size = c.x, c.y, c.size or n.size
        if bestGap then
            n.ringSeen = t
            n.gap = bestGap
            -- start gap: the biggest gap seen while it was moving
            local start = 0
            for key, f in pairs(firstGap) do
                if key:sub(1, #cid + 1) == cid .. ">" and f.g > start and f.g < 400 then start = f.g end
            end
            if start > (n.startGap or 0) then n.startGap = start end
        end

        if not n.clicked then
            local fireGap = math.max(FIRE_MIN_GAP, (n.startGap or 0) * FIRE_RATIO)
            local why
            if n.gap and n.ringSeen == t and n.gap <= fireGap then
                why = "ring at gap " .. string.format("%.1f", n.gap)
            elseif n.ringSeen and n.ringSeen < t and t - n.ringSeen < 0.25 and n.gap
                and n.startGap and n.gap < n.startGap * 0.35 then
                why = "ring gone (last gap " .. string.format("%.1f", n.gap) .. ")"
            end
            if why then
                -- aim at the centre: known size, or estimated from the ring
                -- (rings start ~3x the circle's size: start gap ~ diameter)
                local half = n.size and n.size / 2 or math.max(20, math.min(120, (n.startGap or 80) / 2))
                local gx, gy = n.x + half, n.y + half
                local ok, sx, sy = clickAt(gx, gy, t)
                n.clicked = t
                log(string.format("%.3f", t), "click note", n.number, why, "start", n.startGap and math.floor(n.startGap),
                    "at gui", math.floor(gx), math.floor(gy), "screen", sx, sy, "ok", ok)
            end
        end
    end

    if next(circles) and traceLines < 4000 then
        traceLines = traceLines + 1
        local parts = {}
        for cid, c in pairs(circles) do
            local n = notes[cid]
            parts[#parts + 1] = string.format("%s:gap=%s%s", tostring(c.number), n and n.gap and string.format("%.0f", n.gap) or "-",
                n and n.clicked and "(clicked)" or "")
        end
        log(string.format("%.3f T routes=%d/%d/%d %s", t, counts[1], counts[2], counts[3], table.concat(parts, " ")))
    end

    -- forget notes and pairings that are gone
    for cid, n in pairs(notes) do
        if t - n.seen > 1 then
            if not n.clicked then
                log(string.format("%.3f", t), "MISSED note", n.number, "never clicked: seen for",
                    string.format("%.2f", n.seen - n.firstSeen), "s, last gap", n.gap, "start", n.startGap)
            end
            notes[cid] = nil
        end
    end
    for key, f in pairs(firstGap) do
        if t - (f.last or f.t) > 1 then firstGap[key] = nil end
    end
    checkAim(t)
end

-------------------------------------------------------------------------------
-- main loop
-------------------------------------------------------------------------------
log("started", VERSION, "run", RUN_ID, "mousemoveabs:", type(mousemoveabs), "mouse1click:", type(mouse1click),
    "mouse1press:", type(mouse1press), "writefile:", type(writefile), "cursor read:", cursorGui())

local lastFlush, wasFound, dumped = 0, false, {}
while stillCurrent() do
    local t = clock()
    if t - lastFlush > 1 then lastFlush = t; flushLog() end

    if not root or (t > rootCheckAt and get(root, "Parent") == nil) then
        if t > rootCheckAt then
            rootCheckAt = t + 1
            local top, bpm, gf = findRoot()
            if top then
                root = top
                rootPath = fullName(top)
                gameFrame = gf
                gamePath = gf and fullName(gf) or nil
                local ignore = get(top, "IgnoreGuiInset")
                setOffsetsFromGui(ignore == true)
                log("found Neon Pulse in", rootPath, "via label", fullName(bpm), "IgnoreGuiInset", ignore)
                -- v1's map ran out of lines before the game: map only the game
                if not dumped[rootPath] then dumped[rootPath] = true; log("map of", gamePath); dumpTree(gameFrame or top) end
            else
                root = nil
            end
        end
    end
    if (root ~= nil) ~= wasFound then
        wasFound = root ~= nil
        if not wasFound then log("Neon Pulse not open"); notes = {}; firstGap = {}; playfields = {} end
    end

    if root then
        local ok, err = pcall(step, root, t)
        if not ok then log("ERROR", err) end
        -- the song label must still be there (it goes when the game closes)
        if t > rootCheckAt then
            rootCheckAt = t + 1
            local still = false
            for _, obj in ipairs(descendants(root)) do
                local text = get(obj, "Text")
                if type(text) == "string" and text:find("BPM", 1, true) then still = true; break end
            end
            if not still then root = nil end
        end
        wait_()
    else
        wait_(0.1)
    end
end
flushLog()
print("[NeonPulse] " .. VERSION .. " stopped (a newer copy started)")
