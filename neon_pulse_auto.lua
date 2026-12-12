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

local VERSION = "v9"

-- one copy at a time: starting a new copy stops the older one
local G = (type(getgenv) == "function" and getgenv()) or _G
local RUN_ID = tostring(type(tick) == "function" and tick() or 0) .. "-" .. tostring(math.random(1, 1e9))
G.NeonPulseRunId = RUN_ID
local function stillCurrent() return G.NeonPulseRunId == RUN_ID end
-- record mode: _G.NeonPulseRecord = true before loading. It doesn't
-- click: you play, and it logs the ring size at each of YOUR clicks and
-- whether that note was hit, to find the game's real hit window.
-- (Matcha has no getgenv: "getgenv().NeonPulseRecord = true" errors with
-- "attempt to call a nil value", so _G.NeonPulseRecord = true works too)
local RECORD = G.NeonPulseRecord == true or _G.NeonPulseRecord == true

-- v7: click once the ring has CLOSED (ring size = circle size). The v6
-- trace: every click made with the ring ~15px from closing was ignored (the
-- ring then sat closed on the circle ~0.25s with no reaction), and the hits
-- were only clicks Matcha's read lag happened to push past the close. The
-- hit window is the ~0.25s after the ring closes.
local FIRE_RATIO = 0
local FIRE_MIN_GAP = 2       -- px: the ring counts as closed within this
-- v5: the v4 log showed about half the clicks never reached their note
-- (no pop, the ring sat closed until it expired): 8ms after moving, Roblox
-- still had the old cursor position. Now the cursor is parked on the next
-- note early, and a click waits until the cursor has been there this long.
local MOVE_SETTLE = 0.04
-- v6: the v5 log showed clicks still missing (6 of 16, none in the fast
-- part): right after clicking, the cursor was moved on to the next note,
-- and Roblox handled the click on its next frame with the cursor already
-- gone. Keep the cursor still this long after each click, and hold the
-- button down briefly instead of a same-instant click.
local CLICK_HOLD = 0.025
local STAY_AFTER = 0.06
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
    -- v4: log only. In the v3 log the aim was within 1px, then a cursor
    -- read taken while the mouse was moved "corrected" it 300px off.
    if math.abs(ex) > 3 or math.abs(ey) > 3 then
        log("cursor landed", math.floor(ex), math.floor(ey), "px from the target (not corrected)")
    end
    if false then
        -- half-step toward the measured error (cursor reads can be stale)
        offX = offX + ex * 0.5
        offY = offY + ey * 0.5
        log("aim correction: cursor off by", math.floor(ex), math.floor(ey), "-> offset", math.floor(offX), math.floor(offY))
    end
end

local clicks = 0
local aimX, aimY, aimT = nil, nil, 0
local stayUntil = 0
local function moveTo(gx, gy)
    local sx, sy = math.floor(gx + offX + 0.5), math.floor(gy + offY + 0.5)
    if clock() < stayUntil then return sx, sy end -- a click is still being handled
    if aimX and math.abs(aimX - sx) <= 2 and math.abs(aimY - sy) <= 2 then return sx, sy end
    if type(mousemoveabs) == "function" then pcall(mousemoveabs, sx, sy) end
    aimX, aimY, aimT = sx, sy, clock()
    return sx, sy
end

local function clickAt(gx, gy, t)
    while clock() < stayUntil do end -- the previous click is still being handled
    local sx, sy = moveTo(gx, gy)
    -- wait until the cursor has been on the note long enough
    local untilT = aimT + MOVE_SETTLE
    if clock() < untilT then
        log(string.format("  waited %.0fms for the cursor to settle", (untilT - clock()) * 1000))
        while clock() < untilT do end
    end
    -- v9: record mode showed YOUR clicks register every time (41 in a row,
    -- ring 0.98-1.27 x circle) while the script's mostly didn't, at the same
    -- timing. mousemoveabs jumps the cursor without the move events Roblox
    -- tracks the mouse by, so a click right after could be judged at an old
    -- spot. Nudge the cursor with real relative moves just before clicking.
    local function spin(d) local u = clock() + d; while clock() < u do end end
    if type(mousemoverel) == "function" then
        pcall(mousemoverel, 1, 1); spin(0.008)
        pcall(mousemoverel, -1, -1); spin(0.012)
    elseif type(mousemoveabs) == "function" then
        pcall(mousemoveabs, sx + 1, sy + 1); spin(0.008)
        pcall(mousemoveabs, sx, sy); spin(0.012)
    end
    local ok = false
    if type(mouse1press) == "function" and type(mouse1release) == "function" then
        ok = pcall(mouse1press)
        local holdUntil = clock() + CLICK_HOLD
        while clock() < holdUntil do end
        pcall(mouse1release)
    elseif type(mouse1click) == "function" then
        ok = pcall(mouse1click)
    end
    stayUntil = clock() + STAY_AFTER
    clicks = clicks + 1
    pendingCheck = nil
    return ok, sx, sy
end

-------------------------------------------------------------------------------
-- notes
-------------------------------------------------------------------------------
--[[
  v3: the v2 log mapped the game:
    Arcade.NeonPulse.Field            the play area
      Frame (181x181) + TextLabel "1"  a note's circle (number inside)
      Frame (303x303 -> shrinking)     its ring, a sibling, same centre
  and showed v1/v2 only looked twice a second: they read the whole screen
  GUI (~3000 objects) every pass, and a ring closes in ~1 s. v3 reads only
  Field (a handful of objects) every frame, and uses real sizes (they read
  fine here) to tell when a ring has reached its circle.
]]
local notes = {}      -- [circleId] = { number, firstSeen, seen, startRing, ring, ringSeen, clicked, cx, cy, size }
local traceLines = 0

local function children(obj)
    local ok, list = pcall(function() return obj:GetChildren() end)
    return ok and type(list) == "table" and list or {}
end

local function numberIn(frame)
    for _, ch in ipairs(children(frame)) do
        local text = get(ch, "Text")
        if type(text) == "string" then
            text = text:gsub("%s+", "")
            if text:match("^%d%d?$") and text ~= "0" then return text end
        end
    end
    return nil
end

local function readField(field, t)
    -- two routes, merged by Address: Field:GetChildren() and
    -- NeonPulse:GetDescendants() (Matcha can serve a stale child list)
    local seen, items = {}, {}
    local function add(obj)
        local id = idOf(obj)
        if seen[id] then return end
        seen[id] = true
        local x, y = xy(get(obj, "AbsolutePosition"))
        local w, h = xy(get(obj, "AbsoluteSize"))
        if x and w and w > 4 and get(obj, "Visible") ~= false then
            items[#items + 1] = { obj = obj, id = id, x = x, y = y, w = w, h = h,
                cx = x + w / 2, cy = y + h / 2 }
        end
    end
    for _, ch in ipairs(children(field)) do add(ch) end
    if gameFrame then
        for _, d in ipairs(descendants(gameFrame)) do
            if get(d, "Parent") == field or (get(get(d, "Parent"), "Name") == "Field") then add(d) end
        end
    end
    return items
end

-- score and accuracy labels (NeonPulse.TextLabel "1,800" and "100.00%"),
-- logged after each click so the log shows whether clicks hit
local function scoreText()
    if not gameFrame then return "?" end
    local parts = {}
    for _, ch in ipairs(children(gameFrame)) do
        local text = get(ch, "Text")
        if type(text) == "string" and (text:match("^[%d,]+$") or text:match("^[%d.]+%%$")) then parts[#parts + 1] = text end
    end
    return table.concat(parts, " ")
end

-------------------------------------------------------------------------------
-- v8: fresh ring size from memory
-------------------------------------------------------------------------------
--[[
  Matcha's property reads (AbsoluteSize) run 0-80ms behind the game by a
  varying amount, so clicks at the same read size landed at different real
  moments: v4-v6 (read 195-197) hit ~45%, v7 (read 182-184) hit 25%.
  Memory reads are current (the menu found the same). GuiObject.Size is a
  UDim2 at +0x2C8: X.Scale float, X.Offset int, Y.Scale float, Y.Offset int.
  ring/circle from memory x the circle's on-screen size = fresh ring size.
]]
local SIZE_OFFSET = 0x2C8
local memOK = type(memory_read) == "function"
local function memSize(obj)
    if not memOK then return nil end
    local addr = get(obj, "Address")
    if type(addr) ~= "number" then return nil end
    local ok, xs, xo = pcall(function()
        return memory_read("float", addr + SIZE_OFFSET), memory_read("int", addr + SIZE_OFFSET + 4)
    end)
    if not ok then return nil end
    return xs, xo
end
local memLogged = 0
local function freshRing(ring, circle)
    local rs, ro = memSize(ring.obj)
    local cs, co = memSize(circle.obj)
    if not rs or not cs then return nil end
    local ratio
    if math.abs(cs) > 1e-4 and math.abs(rs) > 1e-4 and math.abs(co) < 2 and math.abs(ro) < 2 then
        ratio = rs / cs                       -- both sized by scale
    elseif co > 4 and ro > 4 and math.abs(cs) < 1e-4 and math.abs(rs) < 1e-4 then
        ratio = ro / co                       -- both sized in pixels
    end
    if memLogged < 3 then
        memLogged = memLogged + 1
        log("memory sizes: ring", rs, ro, "circle", cs, co, "-> ratio", ratio, "property ratio", ring.w / circle.w)
    end
    if not ratio or ratio < 0.8 or ratio > 5 then return nil end
    -- sanity: must roughly agree with the (older) property read
    if math.abs(ratio - ring.w / circle.w) > 0.6 then return nil end
    return ratio * circle.w
end

-------------------------------------------------------------------------------
-- v8: self-calibration
-------------------------------------------------------------------------------
-- Click points to try, as ring size / circle size. The first notes cycle
-- through them and record which ones pop; then it keeps the best one.
local TRY = { 1.30, 1.24, 1.18, 1.12, 1.06, 1.00 }
local TRIES_EACH = 3
local CALIB_FILE = "neon_pulse_calibration.txt"
local calib = { tries = {}, hits = {}, best = nil, next = 1 }
for i = 1, #TRY do calib.tries[i], calib.hits[i] = 0, 0 end
pcall(function()
    if type(readfile) == "function" then
        local saved = tonumber(readfile(CALIB_FILE))
        if saved and saved >= 0.9 and saved <= 1.6 then calib.best = saved end
    end
end)
-- v9: your own hits (record mode) scored 300 with the ring at 0.98-1.10 x
-- the circle, so click in the middle of that. No more trial clicks.
local CLICK_AT = 1.05
local function pickTarget()
    if true then return CLICK_AT, nil end
    if calib.best then return calib.best, nil end
    -- the least-tried point, in turn
    local idx, least
    for k = 0, #TRY - 1 do
        local i = (calib.next + k - 1) % #TRY + 1
        if not least or calib.tries[i] < least then idx, least = i, calib.tries[i] end
    end
    calib.next = idx % #TRY + 1
    return TRY[idx], idx
end
local function recordResult(idx, popped)
    if not idx then return end
    calib.tries[idx] = calib.tries[idx] + 1
    if popped then calib.hits[idx] = calib.hits[idx] + 1 end
    local parts = {}
    for i = 1, #TRY do parts[#parts + 1] = string.format("%.2f:%d/%d", TRY[i], calib.hits[i], calib.tries[i]) end
    log("  calibration", table.concat(parts, " "))
    for i = 1, #TRY do if calib.tries[i] < TRIES_EACH then return end end
    -- all tried: best hit rate; ties -> the middle of the tied run
    local bestRate = -1
    for i = 1, #TRY do bestRate = math.max(bestRate, calib.hits[i] / calib.tries[i]) end
    local tied = {}
    for i = 1, #TRY do if calib.hits[i] / calib.tries[i] == bestRate then tied[#tied + 1] = i end end
    calib.best = TRY[tied[math.floor((#tied + 1) / 2)]]
    log("CALIBRATED: clicking at ring/circle", calib.best, string.format("(hit rate %.0f%%)", bestRate * 100))
    if type(writefile) == "function" then pcall(writefile, CALIB_FILE, tostring(calib.best)) end
end

local VK_LBUTTON = 0x01
local function mouseDown()
    if type(iskeypressed) == "function" then
        local ok, v = pcall(iskeypressed, VK_LBUTTON)
        if ok and type(v) == "boolean" then return v end
    end
    if type(ismouse1pressed) == "function" then
        local ok, v = pcall(ismouse1pressed)
        if ok and type(v) == "boolean" then return v end
    end
    local ok, v = pcall(function() return UIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) end)
    if ok then return v == true end
    return false
end
local wasDown = false
local recordStats = {} -- [bucket] = { hits, tries }

local function step(field, t)
    local items = readField(field, t)
    local circles, rings = {}, {}
    for _, it in ipairs(items) do
        local num = numberIn(it.obj)
        if num then it.number = num; circles[#circles + 1] = it
        elseif get(it.obj, "Text") == nil then rings[#rings + 1] = it end
    end

    for _, c in ipairs(circles) do
        -- its ring: same centre, bigger or equal
        local ring
        for _, r in ipairs(rings) do
            if math.abs(r.cx - c.cx) < 6 and math.abs(r.cy - c.cy) < 6 and r.w >= c.w - 6 then
                if not ring or r.w < ring.w then ring = r end
            end
        end
        local n = notes[c.id]
        if not n then
            n = { number = c.number, firstSeen = t }
            notes[c.id] = n
        end
        n.seen, n.cx, n.cy, n.size = t, c.cx, c.cy, c.w
        if not n.baseSize then n.baseSize = c.w end
        if ring then
            local fresh = freshRing(ring, c)
            n.fresh = fresh
            n.ring, n.ringSeen = ring.w, t
            if not n.startRing or ring.w > n.startRing then n.startRing = ring.w end
        end

        if not n.clicked then
            local why
            local travel = n.startRing and (n.startRing - c.w) or 0
            if not n.target then n.target, n.targetIdx = pickTarget() end
            local fireAt = c.w * n.target
            local now = n.fresh or (ring and ring.w)
            if ring and now and now <= fireAt then
                why = string.format("ring %.0f (%s) / circle %.0f, target %.2f", now, n.fresh and "memory" or "property", c.w, n.target)
            elseif not ring and n.ringSeen and t - n.ringSeen < 0.3 and n.ring
                and n.ring - c.w < math.max(20, travel * 0.1) then
                -- v4: only if the ring was nearly closed (v3 clicked a note
                -- whose ring vanished at 302/182, far too early)
                why = string.format("ring gone (last %.0f / circle %.0f)", n.ring, c.w)
            end
            if why and RECORD then why = nil end
            if why then
                local ok, sx, sy = clickAt(c.cx, c.cy, t)
                n.scoreBefore = scoreText()
                n.clicked = t
                n.lastClick = clock()
                n.clickCount = 1
                log(string.format("%.3f", t), "click note", n.number, why, "ring start", n.startRing and math.floor(n.startRing),
                    "seen for", string.format("%.2f", t - n.firstSeen), "at", math.floor(c.cx), math.floor(c.cy),
                    "screen", sx, sy, "ok", ok)
            end
        end
    end

    if RECORD then
        local down = mouseDown()
        if down and not wasDown then
            -- your click: the unclicked note under the cursor (or the next due)
            local mx, my = cursorGui()
            local pick, pickD
            for _, c in ipairs(circles) do
                local n = notes[c.id]
                if not n.clicked then
                    local d = mx and math.sqrt((n.cx - mx) ^ 2 + (n.cy - my) ^ 2) or (n.ring or 999)
                    if not pickD or d < pickD then pick, pickD = n, d end
                end
            end
            if pick then
                pick.clicked = t
                pick.userRatio = (pick.ringSeen == t and (pick.fresh or pick.ring) or pick.baseSize or 182) / (pick.baseSize or 182)
                pick.target = pick.userRatio
                log(string.format("%.3f", t), "YOUR click on note", pick.number, string.format("ring/circle %.3f", pick.userRatio),
                    pick.ringSeen == t and (pick.fresh and "(memory)" or "(property)") or "(ring already gone)",
                    "cursor", mx and math.floor(mx), my and math.floor(my), "note at", math.floor(pick.cx), math.floor(pick.cy))
            else
                log(string.format("%.3f", t), "YOUR click: no note on screen")
            end
        end
        wasDown = down
    end

    -- park the cursor on the next note to close (the unclicked one with the
    -- smallest ring), so it is already there when the click comes
    local nextNote
    for _, c in ipairs(circles) do
        local n = notes[c.id]
        if not n.clicked and n.ringSeen == t and (not nextNote or n.ring < nextNote.ring) then nextNote = n end
    end
    if nextNote and not RECORD then moveTo(nextNote.cx, nextNote.cy) end

    if #circles > 0 and traceLines < 6000 and t - (G.NeonPulseTraceAt or 0) > 0.03 then
        G.NeonPulseTraceAt = t
        traceLines = traceLines + 1
        local parts = {}
        for _, c in ipairs(circles) do
            local n = notes[c.id]
            parts[#parts + 1] = string.format("%s:c%.0f/r%s/m%s%s", c.number, c.w, n.ringSeen == t and string.format("%.0f", n.ring) or "-",
                n.ringSeen == t and n.fresh and string.format("%.0f", n.fresh) or "-",
                n.clicked and "*" or "")
        end
        log(string.format("%.3f T n=%d %s", t, #items, table.concat(parts, " ")))
    end

    for id, n in pairs(notes) do
        if n.clicked and not n.popChecked then
            if n.size and n.baseSize and n.size > n.baseSize * 1.04 then
                n.popChecked = true
                log("  note", n.number, "POP (hit) at ring/circle", n.target, "after", n.clickCount or 1, "click(s)")
                if RECORD then G.NeonPulseRecordHits = (G.NeonPulseRecordHits or 0) + 1 else recordResult(n.targetIdx, true) end
            elseif not RECORD and (n.clickCount or 1) < 4 and t - n.lastClick > 0.09 and n.seen == t
                and (not n.ring or n.ringSeen ~= t or n.ring <= n.baseSize * 1.25) then
                -- not taken: the game ignores clicks that don't register (no
                -- penalty) and the closed ring stays clickable ~0.25s, so retry
                n.clickCount = (n.clickCount or 1) + 1
                local ok = clickAt(n.cx, n.cy, t)
                n.lastClick = clock()
                log(string.format("%.3f", t), "  retry", n.clickCount, "on note", n.number, "ok", ok)
            elseif t - (n.lastClick or n.clicked) > 0.3 then
                n.popChecked = true
                log("  note", n.number, "no pop (miss) at ring/circle", n.target)
                if not RECORD then recordResult(n.targetIdx, false) end
            end
        end
        if n.clicked and not n.judged and t - n.clicked > 0.25 then
            n.judged = true
            log("  note", n.number, "score before", n.scoreBefore, "after", scoreText())
        end
        if t - n.seen > 0.5 then
            if not n.clicked then
                log(string.format("%.3f", t), "MISSED note", n.number, "seen", string.format("%.2f", n.seen - n.firstSeen),
                    "s, last ring", n.ring, "circle", n.size, "start", n.startRing)
            end
            notes[id] = nil
        end
    end
    checkAim(t)
end

-------------------------------------------------------------------------------
-- main loop
-------------------------------------------------------------------------------
log("started", VERSION, RECORD and "RECORD MODE (no auto clicks)" or "auto mode", "memory_read:", type(memory_read), "run", RUN_ID, "mousemoveabs:", type(mousemoveabs), "mouse1click:", type(mouse1click),
    "mouse1press:", type(mouse1press), "writefile:", type(writefile), "cursor read:", cursorGui())

local lastFlush, field, dumped, frames, rateAt = 0, nil, false, 0, 0
while stillCurrent() do
    local t = clock()
    if t - lastFlush > 1 then lastFlush = t; flushLog() end

    -- find the game (a full PlayerGui scan, so only once a second while closed)
    if field and (get(field, "Parent") == nil or get(gameFrame, "Parent") == nil) then
        field = nil
        log("Neon Pulse closed")
        notes = {}
    end
    if not field and t > rootCheckAt then
        rootCheckAt = t + 1
        local top, bpm, gf = findRoot()
        if gf then
            gameFrame, gamePath = gf, fullName(gf)
            local ok, f = pcall(function() return gf:FindFirstChild("Field") end)
            field = ok and f or nil
            log("found Neon Pulse:", gamePath, "Field:", field ~= nil, "via", fullName(bpm))
            if field and not dumped then dumped = true; log("map of", gamePath); dumpTree(gf) end
        end
    end

    if field then
        local ok, err = pcall(step, field, t)
        if not ok then log("ERROR", err) end
        frames = frames + 1
        if t - rateAt > 10 then
            if rateAt > 0 then log(string.format("reads per second: %.0f", frames / (t - rateAt))) end
            rateAt, frames = t, 0
        end
        wait_()
    else
        wait_(0.2)
    end
end
flushLog()
print("[NeonPulse] " .. VERSION .. " stopped (a newer copy started)")
