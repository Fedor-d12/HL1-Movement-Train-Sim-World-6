--[[
  HL1 Movement for Train Sim World 6 (UE4SS Lua mod), v9
  GoldSrc-style on-foot movement: HL1 speed / jump / gravity, air-strafing, bunnyhopping.
  F7 = on/off, F8 = UPS counter on/off, the counter inside the game's UI attaches by itself, F9 = try another widget.  Tune CFG below.
  Debug = true writes a status line to ue4ss\UE4SS.log every 2 seconds.
]]

local CFG = {
    StartEnabled  = true,
    ToggleKey     = Key.F7,
    Debug         = true,

    -- Half-Life 1 values, in HL units
    MaxSpeed      = 320,    -- sv_maxspeed
    Accelerate    = 10,     -- sv_accelerate
    AirAccelerate = 10,     -- sv_airaccelerate
    AirWishCap    = 30,     -- air wish-speed cap (this is what makes air-strafing work)
    Friction      = 4,      -- sv_friction
    StopSpeed     = 100,    -- sv_stopspeed
    Gravity       = 800,    -- sv_gravity
    JumpHeight    = 45,     -- jump height in units
    ForceMaxSpeed = false,  -- true = hold run speed at MaxSpeed (TSW sets its own, about 367 UPS)

    AutoBhop      = true,   -- hold SPACE to keep hopping
    JumpBufferSec = 0.06,   -- a jump pressed this early before landing still counts
    BhopCap       = 0,      -- e.g. 1.7 = clamp speed to 1.7 * MaxSpeed on take-off (0 = off)

    UPSHud        = true,   -- on-screen speed counter: horizontal speed in HL units/s (320 = run)
    UPSToggleKey  = Key.F8,
    UPSUmgKey     = Key.F9,  -- move the in-game counter to the next candidate widget if you can't see it
    UPSInject     = true,   -- attach the in-game counter by itself after StableSec seconds of undisturbed play in a map
    StableSec     = 10,     -- widget searches (FindAllOf) only after this many seconds without a menu or a level change
    UMGMaxTries   = 6,      -- automatic attach attempts before giving up (F9 tries again)
    UPSX          = 0.5,    -- position of the in-game counter, fraction of screen width / height (bottom centre)
    UPSY          = 0.935,
    UPSScale      = 1.4,    -- text scale of the old HUD-canvas counter (only used if the game's HUD draw event works)
    UPSBoxScale   = 1.0,    -- size of the in-game counter panel (1.0 = about 260 x 80 px at 1080p)
    UPSGreenFast  = false,  -- true = the number turns green above MaxSpeed
    UPSRounded    = true,   -- rounded panel corners (set false if the panel does not show up)
    ForceShowHUD  = true,   -- if the game keeps its HUD hidden, switch it on (the counter needs it)
    CreateHUD     = false,  -- if the player has no HUD actor at all, spawn a plain one
    UPSFile       = true,   -- also write the UPS to %TEMP%\hl1_ups.txt (used by Extras\UPS_Overlay.ps1)

    UnitToCm      = 1.905,  -- 1 HL unit in Unreal units (cm)
    WorldGravity  = 980,    -- the game's gravity, cm/s^2
    TickMs        = 10,
}

local U = CFG.UnitToCm
local MAX_SPEED = CFG.MaxSpeed * U
local JUMP_VEL  = math.sqrt(2 * CFG.Gravity * CFG.JumpHeight) * U
local MOVE_WALKING, MOVE_FALLING = 1, 3

local BASE = {
    MaxWalkSpeed                = MAX_SPEED,
    MaxAcceleration             = CFG.Accelerate * MAX_SPEED,
    GroundFriction              = CFG.Friction,
    BrakingFrictionFactor       = 1.0,
    bUseSeparateBrakingFriction = false,
    BrakingDecelerationWalking  = CFG.StopSpeed * CFG.Friction * U,
    JumpZVelocity               = JUMP_VEL,
    GravityScale                = (CFG.Gravity * U) / CFG.WorldGravity,
    AirControl                  = 0.0,  -- air movement is done by airAccelerate below
    FallingLateralFriction      = 0.0,
}

local enabled = CFG.StartEnabled
local state = {
    lastT = os.clock(), lastFind = -10, lastDbg = 0, lastLaunch = -10, pressedAt = -100,
    launches = 0, prevMode = 0, ticks = 0, spaceWas = false,
    ups = nil, hudStage = 0, hudSince = 0, hudAddr = nil, firedAddr = nil, hudOK = false, hooked = {},
    attachedAt = 0, showUPS = CFG.UPSHud,
    lastWhy = 0, lastFile = -10, peak = 0, airT = -10,
    loadedAt = os.clock(), stableSince = nil, menuOpen = false, hookPC = nil, pcLostAt = nil,
}
local lastErr
local drawHook  -- assigned below; checkHud uses it to hook the game's own HUD class
local umgUpdate  -- assigned below (in-game counter inside the game's own UMG widgets)
local umgForget  -- assigned below: let go of the counter's widgets without touching them
local TEMP_PATH = (os.getenv("TEMP") or ".") .. "\\hl1_ups.txt"
local UPS_PATH = TEMP_PATH
local MOD_PATH  -- Mods\HL1Movement\ups.txt, next to the script: the overlay finds it without guessing paths
local HOST_PATH  -- ups_host.txt next to the script: remembers which widget the in-game counter lives in
do
    local okS, src = pcall(function() return debug.getinfo(1, "S").source end)
    local dir = okS and type(src) == "string" and src:match("^@(.*)[\\/]Scripts[\\/][^\\/]+$")
    if dir then
        local sep = dir:find("\\", 1, true) and "\\" or "/"
        MOD_PATH, HOST_PATH = dir .. sep .. "ups.txt", dir .. sep .. "ups_host.txt"
    end
end

local function log(msg) print("[HL1Movement] " .. tostring(msg) .. "\n") end

local function logOnce(err)
    if err ~= lastErr then
        lastErr = err
        log("error: " .. tostring(err))
    end
end

local function val(x)
    if type(x) == "userdata" then
        local ok, r = pcall(function() return x:get() end)
        if ok then return r end
    end
    return x
end

-- FVector -> x, y, z (nil if it can't be read)
local function vec(v)
    if v == nil then return end
    local ok, x, y, z = pcall(function() return v.X, v.Y, v.Z end)
    if ok and type(x) == "number" and type(y) == "number" then return x, y, z end
end

local function getPlayer(now)
    local pc = state.pc
    if not (pc and pc:IsValid()) then
        if state.pc then
            state.pcLostAt = now
            if CFG.Debug then log("PlayerController lost (level change or exit)") end
        end
        state.pc = nil
        state.why = "no PlayerController"
        local cand = state.hookPC  -- delivered by the engine's ClientRestart event: no object scan needed
        if cand and cand:IsValid() then
            state.pc, pc = cand, cand
        else
            -- Scanning all objects while a level loads or unloads can crash UE4SS: only a rare last resort
            if now - state.loadedAt < 30 or now - (state.pcLostAt or -100) < 15 or now - state.lastFind < 10 then return end
            state.lastFind = now
            log("no ClientRestart event seen: scanning for the PlayerController (last resort)")
            local ok, found = pcall(FindFirstOf, "PlayerController")
            if not (ok and found and found:IsValid()) then return end
            state.pc, pc = found, found
        end
    end
    local okP, pawn = pcall(function() return pc.Pawn end)
    if not (okP and pawn and pawn:IsValid()) then state.why = "no pawn"; return end
    local okC, cmc = pcall(function() return pawn.CharacterMovement end)
    if not (okC and cmc and cmc:IsValid()) then
        local okN, name = pcall(function() return pawn:GetFullName() end)
        state.why = "pawn " .. (okN and tostring(name) or "?") .. " has no CharacterMovement"
        return pc, pawn, nil
    end
    state.why = nil
    return pc, pawn, cmc
end

local function applyBase(cmc)
    if not state.orig then
        state.orig = {}
        for p in pairs(BASE) do
            local ok, v = pcall(function() return cmc[p] end)
            if ok then state.orig[p] = v end
        end
    end
    for p, v in pairs(BASE) do pcall(function() cmc[p] = v end) end
end

local function restoreBase(cmc)
    if not state.orig then return end
    for p, v in pairs(state.orig) do pcall(function() cmc[p] = v end) end
end

-- Wish direction (unit vector in XY, world space) taken from the movement input
-- the game already computed, so no key polling and no camera maths are needed.
local function wishDir(pawn, cmc)
    local x, y
    if state.accelOK ~= false then
        local ok, v = pcall(function() return cmc.Acceleration end)
        if ok then x, y = vec(v) end
        if x == nil then
            state.accelFail = (state.accelFail or 0) + 1
            if state.accelFail > 20 then state.accelOK = false; log("cmc.Acceleration unreadable, using GetLastMovementInputVector") end
        end
    end
    if x == nil then
        local ok, v = pcall(function() return pawn:GetLastMovementInputVector() end)
        if ok then x, y = vec(v) end
    end
    if x == nil then return 0, 0 end
    local len = math.sqrt(x * x + y * y)
    if len < 1e-3 then return 0, 0 end
    return x / len, y / len
end

-- GoldSrc air acceleration: the speed gain is limited by the projection of the
-- velocity on the wish direction, with the wish speed capped at AirWishCap
local function airAccelerate(vx, vy, wx, wy, dt)
    local cap = math.min(MAX_SPEED, CFG.AirWishCap * U)
    local add = cap - (vx * wx + vy * wy)
    if add <= 0 then return vx, vy end
    local acc = math.min(CFG.AirAccelerate * MAX_SPEED * dt, add)
    return vx + acc * wx, vy + acc * wy
end

-- GoldSrc gains speed once per frame, so a low frame rate means little strafe gain.
-- Run the air acceleration in fixed 10 ms sub-steps and turn the wish direction smoothly from the
-- previous tick to the current one (as a mouse turn would have done at 100 fps).
local function airAccelerateSub(vx, vy, w0x, w0y, w1x, w1y, dt)
    local n = math.max(1, math.min(8, math.floor(dt / 0.01 + 0.5)))
    local h = dt / n
    local a0 = math.atan(w0y, w0x)
    local da = (math.atan(w1y, w1x) - a0 + math.pi) % (2 * math.pi) - math.pi  -- shortest turn
    for k = 1, n do
        local a = a0 + da * k / n
        vx, vy = airAccelerate(vx, vy, math.cos(a), math.sin(a), h)
    end
    return vx, vy
end

local function spaceDown(pc)
    if state.spaceBroken then return false end
    local ok, r = pcall(function()
        state.fnSpace = state.fnSpace or FName("SpaceBar")
        return pc:IsInputKeyDown({ KeyName = state.fnSpace })
    end)
    if not ok then
        state.spaceErr = (state.spaceErr or 0) + 1
        if state.spaceErr >= 5 then
            state.spaceBroken = true
            log("IsInputKeyDown unavailable (hold-to-hop off, single jumps still work): " .. tostring(r))
        end
        return false
    end
    return val(r) == true
end

-- Jump = LaunchCharacter: sets vertical speed, works even if the game has the normal Jump input disabled.
-- If we landed a moment ago, the horizontal speed from before the landing is restored: in HL1 a jump on the
-- landing frame is not slowed by ground friction, this is what makes bunnyhopping keep and gain speed.
local function doJump(pawn, now)
    if now - state.lastLaunch < 0.15 then return end
    state.lastLaunch = now
    state.launches = state.launches + 1
    if state.airV and now - state.airT <= 0.15 then
        local av = state.airV
        state.airV = nil
        pawn:LaunchCharacter({ X = av[1], Y = av[2], Z = JUMP_VEL }, true, true)
    else
        pawn:LaunchCharacter({ X = 0.0, Y = 0.0, Z = JUMP_VEL }, false, true)
    end
end

local function handleJump(pc, pawn, mode, now)
    local down = spaceDown(pc)
    if down and not state.spaceWas then state.pressedAt = now end
    state.spaceWas = down
    if mode ~= MOVE_WALKING then return down end
    local buffered = (now - state.pressedAt) <= CFG.JumpBufferSec
    if (down and CFG.AutoBhop) or buffered then
        local ok, err = pcall(doJump, pawn, now)
        if not ok then logOnce(err) end
        state.pressedAt = -100
    end
    return down
end

-- Write the UPS to files for the external overlay (Extras\Start_UPS_Overlay.bat); also drives the in-game counter
local function writeTo(path, text)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

local function writeUPS(now, noUi)
    if umgUpdate and not noUi then umgUpdate(now) end
    if not CFG.UPSFile or now - state.lastFile < 0.05 then return end
    state.lastFile = now
    local text = (state.ups and state.showUPS) and string.format("%d", math.floor(state.ups + 0.5)) or ""
    local okM = MOD_PATH and writeTo(MOD_PATH, text)
    local okT = writeTo(TEMP_PATH, text)
    if not (okM or okT) and not state.fileWarned then
        state.fileWarned = true
        log("cannot write the UPS file (" .. tostring(MOD_PATH) .. " / " .. TEMP_PATH .. ")")
    end
end

-- Per-HUD rescue if the draw event does not fire (TSW has its own HUD classes, e.g. TS2FrontEndHUD_BP_C):
-- 3 s: report / switch the HUD on; 6 s: hook the HUD class's own ReceiveDrawHUD; 10 s: give up and say so.
-- Starts over whenever the HUD actor changes (new level).
local function checkHud(pc, now)
    if not CFG.UPSHud or state.menuOpen then return end
    local okH, hud = pcall(function() return pc.MyHUD end)
    local valid = okH and hud and hud:IsValid()
    local addr = valid and hud:GetAddress() or nil
    if addr ~= state.hudAddr then
        state.hudAddr, state.hudSince, state.hudStage = addr, now, 0
    end
    state.hudOK = addr ~= nil and state.firedAddr == addr
    if state.hudOK or state.hudStage >= 3 then return end
    local waited = now - state.hudSince
    if state.hudStage == 0 and waited >= 3 then
        state.hudStage = 1
        local ok, err = pcall(function()
            if valid then
                local shown = hud.bShowHUD
                log("HUD actor: " .. hud:GetFullName() .. "  bShowHUD=" .. tostring(shown))
                if CFG.ForceShowHUD and shown == false then
                    hud.bShowHUD = true
                    log("bShowHUD set to true")
                end
            elseif CFG.CreateHUD then
                log("no HUD actor, spawning a plain one")
                pc:ClientSetHUD(StaticFindObject("/Script/Engine.HUD"))
            else
                log("the player controller has no HUD actor")
            end
        end)
        if not ok then log("HUD check failed: " .. tostring(err)) end
    elseif state.hudStage == 1 and waited >= 6 then
        state.hudStage = 2
        local ok, err = pcall(function()
            if not valid then return end
            local path = tostring(hud:GetClass():GetFullName()):match("^%S+%s+(.+)$")
            if path and path ~= "/Script/Engine.HUD" and not state.hooked[path] then
                state.hooked[path] = true
                local okR, errR = pcall(RegisterHook, path .. ":ReceiveDrawHUD", drawHook)
                log("hook " .. path .. ":ReceiveDrawHUD -> " .. (okR and "ok" or tostring(errR)))
            end
        end)
        if not ok then log("HUD class hook failed: " .. tostring(err)) end
    elseif state.hudStage == 2 and waited >= 10 then
        state.hudStage = 3
        log("the HUD draw event does not fire for this HUD, so the in-game counter is unavailable. "
            .. "Use F9 (counter inside the game's own UI) or Extras\\Start_UPS_Overlay.bat (overlay).")
    end
end

local function tick()
    local now = os.clock()
    local dt = now - state.lastT
    state.lastT = now
    if not enabled or dt <= 0 then return end
    if dt > 0.05 then dt = 0.05 end

    local pc, pawn, cmc = getPlayer(now)
    if state.why and CFG.Debug and now - state.lastWhy >= 5 then
        state.lastWhy = now
        log("waiting: " .. state.why)
    end
    if not pc then state.ups = nil; state.stableSince = nil; umgForget(); writeUPS(now, true); return end
    if not cmc then  -- not a Character: movement changes are unavailable, the counter still works
        if state.attachedAt == 0 then state.attachedAt = now end
        local ok, v = pcall(function() return pawn:GetVelocity() end)
        local gx, gy
        if ok then gx, gy = vec(v) end
        state.ups = gx and math.sqrt(gx * gx + gy * gy) / U or nil
        state.stableSince = nil
        writeUPS(now, true)
        return
    end

    local addr = cmc:GetAddress()
    if state.addr ~= addr then
        state.addr, state.orig, state.spaceWas, state.attachedAt = addr, nil, false, now
        state.stableSince = nil  -- a new pawn means a level change: no widget searches for a while
        umgForget()
        local okN, name = pcall(function() return pawn:GetFullName() end)
        name = okN and tostring(name) or "?"
        state.ignore = name:find("DioramaPawn", 1, true) ~= nil  -- the main-menu background pawn
        if not state.ignore then
            applyBase(cmc)
            pcall(function() pawn.JumpMaxCount = 1 end)
        end
        log((state.ignore and "ignoring " or "attached to ") .. name)
    end
    if state.ignore then state.ups = nil; state.stableSince = nil; writeUPS(now, true); return end
    do  -- scene stability: widget searches only after a while of undisturbed play (no menu, nothing loading or unloading)
        local okM, shown = pcall(function() return pc.bShowMouseCursor end)
        local menu = okM and val(shown) == true
        if menu ~= state.menuOpen and CFG.Debug then log(menu and "menu opened: widgets are left alone" or "menu closed") end
        state.menuOpen = menu
        if state.menuOpen then state.stableSince = nil
        elseif not state.stableSince then state.stableSince = now end
    end
    state.ticks = state.ticks + 1
    if state.ticks % 100 == 0 then applyBase(cmc) end  -- the game may reset values

    local mode = val(cmc.MovementMode)
    if CFG.ForceMaxSpeed and mode == MOVE_WALKING then pcall(function() cmc.MaxWalkSpeed = MAX_SPEED end) end
    local down = handleJump(pc, pawn, mode, now)
    local wx, wy = wishDir(pawn, cmc)
    do
        local ux, uy = vec(cmc.Velocity)
        state.ups = ux and math.sqrt(ux * ux + uy * uy) / U or nil  -- horizontal speed, HL units/s
    end
    writeUPS(now)
    if state.ups and state.ups > state.peak then state.peak = state.ups end
    state.dtAvg = state.dtAvg and (state.dtAvg * 0.95 + dt * 0.05) or dt

    if mode == MOVE_FALLING then
        local vx, vy, vz = vec(cmc.Velocity)
        if vx then
            if state.prevMode == MOVE_WALKING and CFG.BhopCap > 0 then
                local spd, cap = math.sqrt(vx * vx + vy * vy), CFG.BhopCap * MAX_SPEED
                if spd > cap then vx, vy = vx * cap / spd, vy * cap / spd end
            end
            if wx ~= 0 or wy ~= 0 then
                local px, py = wx, wy
                if state.prevWT and now - state.prevWT < 0.1 then px, py = state.prevWx, state.prevWy end
                vx, vy = airAccelerateSub(vx, vy, px, py, wx, wy, dt)
                state.prevWx, state.prevWy, state.prevWT = wx, wy, now
            else
                state.prevWT = nil
            end
            cmc.Velocity = { X = vx, Y = vy, Z = vz }
            state.airV, state.airT = { vx, vy }, now  -- remembered for the next landing
        end
    end
    state.prevMode = mode

    checkHud(pc, now)
    if CFG.Debug and now - state.lastDbg >= 2 then
        state.lastDbg = now
        log(string.format("mode=%s space=%s wish=(%.2f,%.2f) ups=%.0f peak=%.0f tickHz=%.0f launches=%d spacePolling=%s hudFired=%s stable=%s menu=%s",
            tostring(mode), tostring(down), wx, wy, state.ups or -1, state.peak, 1 / (state.dtAvg or 1),
            state.launches, tostring(not state.spaceBroken), tostring(state.hudOK),
            state.stableSince and string.format("%.0fs", now - state.stableSince) or "no", tostring(state.menuOpen)))
        state.peak = 0
    end
end

local function safe()
    local ok, err = pcall(tick)
    if not ok then logOnce(err) end
end

local function inGameThread(fn)
    if ExecuteInGameThread then ExecuteInGameThread(fn) else fn() end
end

local okKey, errKey = pcall(RegisterKeyBind, CFG.ToggleKey, function()
    inGameThread(function()
        enabled = not enabled
        local _, _, cmc = getPlayer(os.clock())
        if cmc then
            if enabled then applyBase(cmc) else restoreBase(cmc) end
        end
        log(enabled and "ON" or "OFF")
        if not enabled then state.ups = nil; state.lastFile = -10; writeUPS(os.clock()); umgUpdate(os.clock(), true) end
    end)
end)
if not okKey then log("RegisterKeyBind failed: " .. tostring(errKey)) end

-- SPACE press as a backup source of jump presses (works even if key polling does not)
if Key.SPACE then
    pcall(RegisterKeyBind, Key.SPACE, function()
        inGameThread(function() state.pressedAt = os.clock() end)
    end)
end

-- On-screen UPS counter, drawn from the engine's HUD draw event
local function getFont()
    if state.font == nil then
        state.font = false
        local ok, f = pcall(function()
            local eng = FindFirstOf("GameEngine")
            return eng and eng:IsValid() and eng.MediumFont or nil
        end)
        if ok and f and f:IsValid() then state.font = f end
    end
    return state.font or (CreateInvalidObject and CreateInvalidObject()) or nil
end

local function drawUPS(hud, sizeX, sizeY)
    local ups = state.ups
    if not ups then return end
    local text = string.format("%d UPS", math.floor(ups + 0.5))
    local font = getFont()
    local x = sizeX * CFG.UPSX - #text * 4.5 * CFG.UPSScale  -- rough centring
    local y = sizeY * CFG.UPSY
    local c = ups > CFG.MaxSpeed + 1 and { R = 0.4, G = 1.0, B = 0.4, A = 1.0 } or { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }
    hud:DrawText(text, { R = 0.0, G = 0.0, B = 0.0, A = 0.8 }, x + 1, y + 1, font, CFG.UPSScale, false)
    hud:DrawText(text, c, x, y, font, CFG.UPSScale, false)
end

-- In-game counter inside the game's own UMG widgets.
-- A panel (SizeBox > Border > HorizontalBox with an 'UPS' label and the number) is added to the canvas of a widget that is on screen. It attaches by itself a few seconds after
-- you are in a map; F9 moves it to the next candidate if you can't see it. The chosen widget class is saved in
-- ups_host.txt and preferred next time.
local umg = { active = false, idx = 0, lastUpdate = -10, autoAt = 0, retryAt = 0, tries = 0 }

local function readFile(path)
    if not path then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    local t = f:read("*a")
    f:close()
    return t
end
umg.saved = (readFile(HOST_PATH) or ""):match("^%s*(.-)%s*$")
if umg.saved == "" then umg.saved = nil end

local function umgScore(cls)  -- try the most promising widgets first, menus and loading screens last
    local c = cls:lower()
    local score = c:find("hud", 1, true) and 2 or 0
    for _, bad in ipairs({ "menu", "loading", "pause", "frontend", "splash", "popup", "dialog", "fade", "black" }) do
        if c:find(bad, 1, true) then score = score - 3 end
    end
    return score
end

local function umgFindHosts()
    local hosts = {}
    if CFG.Debug then log("UMG: scanning widgets") end
    local okA, widgets = pcall(FindAllOf, "UserWidget")
    if not (okA and widgets) then return hosts end
    for _, w in ipairs(widgets) do
        pcall(function()
            if not (w:IsValid() and w:IsInViewport()) then return end
            local vis = val(w:GetVisibility())
            if vis == 1 or vis == 2 then return end  -- collapsed / hidden
            local tree = w.WidgetTree
            local root = tree and tree.RootWidget
            if not (root and root:IsValid()) then return end
            if not tostring(root:GetClass():GetFullName()):find("CanvasPanel", 1, true) then return end
            hosts[#hosts + 1] = { w = w, tree = tree, root = root, cls = tostring(w:GetClass():GetFullName()) }
        end)
    end
    table.sort(hosts, function(a, b)
        local sa, sb = umgScore(a.cls), umgScore(b.cls)
        if sa ~= sb then return sa > sb end
        return a.cls < b.cls
    end)
    return hosts
end

local UPS_COLOR = { R = 1.0, G = 0.92, B = 0.55, A = 1.0 }  -- pale yellow, like the Half-Life 2 HUD
local UPS_GREEN = { R = 0.4, G = 1.0, B = 0.4, A = 1.0 }

local function umgMake(cls, outer)
    local obj = StaticConstructObject(StaticFindObject(cls), outer)
    if not (obj and obj:IsValid()) then error("could not create " .. cls) end
    return obj
end

local function umgDrop()  -- take the whole panel off the host widget
    local root = umg.root or umg.text
    if root then pcall(function() if root:IsValid() then root:RemoveFromParent() end end) end
    umg.text, umg.root, umg.green, umg.lastText, umg.vis = nil, nil, nil, nil, nil
end

umgForget = function()  -- level change / teardown: let go of our widgets WITHOUT calling into them (they die with the level)
    umg.text, umg.root, umg.hostW, umg.green, umg.lastText, umg.vis, umg.deadSince = nil, nil, nil, nil, nil, nil, nil
end

local function umgFont(tb, size)  -- keep the game's default font, only change the size
    pcall(function()
        local f = tb.Font
        f.Size = math.floor(size + 0.5)
        tb:SetFont(f)
    end)
end

local function umgRound(border, radius)  -- rounded corners; falls back to a plain box if the brush is not taken
    border:SetBrush({
        DrawAs = 4,  -- RoundedBox
        ImageSize = { X = 32.0, Y = 32.0 },
        TintColor = { SpecifiedColor = { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }, ColorUseRule = 0 },
        OutlineSettings = {
            CornerRadii = { X = radius, Y = radius, Z = radius, W = radius },
            RoundingType = 1,  -- FixedRadius
            Width = 0.0,
            Color = { SpecifiedColor = { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }, ColorUseRule = 0 },
        },
    })
    if val(border.Background.DrawAs) ~= 4 then
        border:SetBrush({
            DrawAs = 3,  -- Image: the default filled box
            ImageSize = { X = 32.0, Y = 32.0 },
            TintColor = { SpecifiedColor = { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }, ColorUseRule = 0 },
        })
    end
end

-- Half-Life 2 style panel: dark translucent box, small "UPS" label on the left, big number next to it.
local function umgAttachTo(h)
    umgDrop()
    if CFG.Debug then log("UMG: attaching to " .. h.cls) end
    local sc = CFG.UPSBoxScale
    local root = umgMake("/Script/UMG.SizeBox", h.tree)
    local border = umgMake("/Script/UMG.Border", h.tree)
    local hbox = umgMake("/Script/UMG.HorizontalBox", h.tree)
    local label = umgMake("/Script/UMG.TextBlock", h.tree)
    local number = umgMake("/Script/UMG.TextBlock", h.tree)
    local ok, err = pcall(function()
        root:SetWidthOverride(258 * sc)
        root:SetHeightOverride(82 * sc)
        root:SetContent(border)
        border:SetContent(hbox)
        local ls = hbox:AddChildToHorizontalBox(label)
        local ns = hbox:AddChildToHorizontalBox(number)
        pcall(function() ls:SetVerticalAlignment(3); ls:SetPadding({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 8 * sc }) end)
        pcall(function() ns:SetVerticalAlignment(3) end)  -- bottom: label and number share a baseline
        local slot = h.root:AddChildToCanvas(root)
        slot:SetAnchors({ Minimum = { X = CFG.UPSX, Y = CFG.UPSY }, Maximum = { X = CFG.UPSX, Y = CFG.UPSY } })
        slot:SetAlignment({ X = 0.5, Y = 0.5 })
        slot:SetAutoSize(true)
        slot:SetPosition({ X = 0.0, Y = 0.0 })
        slot:SetZOrder(100000)
        root:SetVisibility(3)  -- HitTestInvisible: never takes mouse input
    end)
    if not ok then
        pcall(function() root:RemoveFromParent() end)
        error(err)
    end
    -- the looks: a failure here must not lose the counter
    pcall(function()
        border:SetBrushColor({ R = 0.0, G = 0.0, B = 0.0, A = 0.3 })
        border:SetPadding({ Left = 20 * sc, Top = 0.0, Right = 12 * sc, Bottom = 0.0 })
        border:SetHorizontalAlignment(1)
        border:SetVerticalAlignment(2)
    end)
    if CFG.UPSRounded then pcall(umgRound, border, 7 * sc) end
    pcall(function()
        label:SetText(FText("UPS"))
        label:SetMinDesiredWidth(96 * sc)
        label:SetColorAndOpacity({ SpecifiedColor = UPS_COLOR, ColorUseRule = 0 })
        number:SetText(FText("0"))
        number:SetColorAndOpacity({ SpecifiedColor = UPS_COLOR, ColorUseRule = 0 })
    end)
    umgFont(label, 13 * sc)
    umgFont(number, 50 * sc)
    umg.text, umg.root, umg.hostName, umg.hostW, umg.deadSince = number, root, h.cls, h.w, nil
    log("UMG counter attached to " .. h.cls)
    if HOST_PATH then
        pcall(function()
            local f = io.open(HOST_PATH, "w")
            if f then f:write(h.cls); f:close() end
        end)
    end
end

-- auto = true: first attach after entering a map (prefers the widget saved last time); false: F9, next candidate
local function umgNext(auto)
    local hosts = umgFindHosts()
    if #hosts == 0 then
        if not auto then log("UMG: no visible widget with a canvas root found (is a map loaded?)") end
        return false
    end
    if auto then
        umg.idx = umg.autoIdx or 0
        if not umg.autoIdx and umg.saved then
            for i, h in ipairs(hosts) do if h.cls == umg.saved then umg.idx = i - 1 break end end
        end
    else
        umg.autoDone = true
    end
    umg.idx = umg.idx % #hosts + 1
    log("UMG: " .. #hosts .. " candidate widgets, using #" .. umg.idx)
    for i, h in ipairs(hosts) do log(string.format("UMG:   %d. %s", i, h.cls)) end
    umgAttachTo(hosts[umg.idx])
    umg.active = true
    return true
end

umgUpdate = function(now, force)
    if not force and now - umg.lastUpdate < 0.1 then return end
    umg.lastUpdate = now
    local ok, err = pcall(function()
        if state.menuOpen then return end  -- never touch widgets while a menu is open: the level may be about to unload
        local stable = state.stableSince and now - state.stableSince >= CFG.StableSec
        if not umg.active then  -- automatic first attach, once we have been playing undisturbed for a while
            if umg.autoDone or not CFG.UPSInject or not state.ups or not stable or now < umg.autoAt then return end
            umg.autoAt = now + 3
            umg.tries = umg.tries + 1
            local okN, res = pcall(umgNext, true)
            if okN and res then
                umg.autoDone = true
            else
                if not okN then umg.autoIdx = umg.idx; logOnce("umg: " .. tostring(res)) end  -- skip the failing candidate
                if umg.tries >= CFG.UMGMaxTries then
                    umg.autoDone = true
                    log("UMG: no widget could hold the counter, giving up (press F9 in a map to retry)")
                end
            end
            return
        end
        local t = umg.text
        if t and now - (umg.lastAlive or -10) >= 1 then  -- once a second; no call into the host while the scene may be changing
            umg.lastAlive = now
            local alive = false
            pcall(function()
                alive = t:IsValid() and umg.hostW:IsValid()
                if alive and stable then alive = umg.hostW:IsInViewport() end
            end)
            if alive then
                umg.deadSince = nil
            else  -- the host widget is gone (new level) or left the screen: drop the text, look for the widget again
                umg.deadSince = umg.deadSince or now
                if now - umg.deadSince > 1.5 then
                    umgDrop()
                    t, umg.deadSince, umg.retryAt = nil, nil, now
                end
            end
        end
        if t and not t:IsValid() then umgForget(); t = nil end
        if not t then  -- the host widget was destroyed (new level): look for the same widget class again
            if stable and now >= umg.retryAt then
                umg.retryAt = now + 2
                for _, h in ipairs(umgFindHosts()) do
                    if h.cls == umg.hostName then umgAttachTo(h) break end
                end
            end
            return
        end
        local root = umg.root or t
        if enabled and state.showUPS and state.ups then
            if umg.vis ~= 3 then root:SetVisibility(3); umg.vis = 3 end
            local str = string.format("%d", math.floor(state.ups + 0.5))
            if str ~= umg.lastText then t:SetText(FText(str)); umg.lastText = str end
            local green = (CFG.UPSGreenFast and state.ups > CFG.MaxSpeed + 1) or false
            if not umg.colorBad and umg.green ~= green then
                umg.green = green
                if not pcall(function() t:SetColorAndOpacity({ SpecifiedColor = green and UPS_GREEN or UPS_COLOR, ColorUseRule = 0 }) end) then
                    umg.colorBad = true
                end
            end
        elseif umg.vis ~= 1 then
            root:SetVisibility(1)  -- collapsed
            umg.vis = 1
        end
    end)
    if not ok then logOnce("umg: " .. tostring(err)) end
end

drawHook = function(self, SizeX, SizeY)
    local ok, err = pcall(function()
        local hud = self:get()
        local addr = hud:GetAddress()
        if state.firedAddr ~= addr then
            state.firedAddr = addr
            log("HUD draw hook is firing for " .. tostring(hud:GetFullName()))
        end
        if enabled and state.showUPS then
            local t = os.clock()
            if t - (state.lastDraw or -1) > 0.002 then  -- a base + class hook may both fire in one frame
                state.lastDraw = t
                drawUPS(hud, tonumber(val(SizeX)) or 1920, tonumber(val(SizeY)) or 1080)
            end
        end
    end)
    if not ok then logOnce(err) end
end

if CFG.UPSHud then
    local okHook, errHook = pcall(RegisterHook, "/Script/Engine.HUD:ReceiveDrawHUD", drawHook)
    if not okHook then log("HUD hook failed: " .. tostring(errHook)) end
end
if CFG.UPSHud or CFG.UPSFile then
    pcall(RegisterKeyBind, CFG.UPSToggleKey, function()
        inGameThread(function() state.showUPS = not state.showUPS end)
    end)
end

pcall(RegisterKeyBind, CFG.UPSUmgKey, function()
    inGameThread(function()
        local now = os.clock()
        if state.menuOpen or not state.stableSince or now - state.stableSince < 3 then
            log("UMG: wait until you are in the map with no menu open")
            return
        end
        local ok, err = pcall(umgNext)
        if not ok then log("UMG failed: " .. tostring(err)) end
    end)
end)
-- The player controller comes from the engine's own ClientRestart event, so no scan of all objects is needed
-- (a scan while a level loads or unloads is what I suspect crashed the game)
local okCR, errCR = pcall(RegisterHook, "/Script/Engine.PlayerController:ClientRestart", function(self)
    local ok, pc = pcall(function() return self:get() end)
    if ok and pc then state.hookPC = pc end
end)
if not okCR then log("ClientRestart hook failed: " .. tostring(errCR)) end
log("UPS files: " .. tostring(MOD_PATH) .. "  and  " .. TEMP_PATH)

if LoopInGameThreadWithDelay then
    LoopInGameThreadWithDelay(CFG.TickMs, function() safe() return false end)
    log("v9 loaded (game-thread loop). F7 toggles, F8 = UPS counter, F9 = in-game counter (UMG).")
else
    LoopAsync(CFG.TickMs, function() inGameThread(safe) return false end)
    log("v9 loaded (async loop). F7 toggles, F8 = UPS counter, F9 = in-game counter (UMG).")
end
