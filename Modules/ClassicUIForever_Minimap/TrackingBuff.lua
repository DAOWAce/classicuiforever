local _, ns = ...

-- Reconcile actual aura identity and anchors after native fills. Keep the
-- existing scoped watcher and release only positions we own.
local MM, IsSecret = ns.MM, ns.IsSecret
local C_UnitAuras = _G.C_UnitAuras
local REFILL_EVENTS = { "GROUP_ROSTER_UPDATE", "PLAYER_SPECIALIZATION_CHANGED", "PLAYER_ENTERING_WORLD",
    "WEAPON_ENCHANT_CHANGED", "WEAPON_SLOT_CHANGED", "CVAR_UPDATE", "PLAYER_IN_COMBAT_CHANGED",
    "PLAYER_REGEN_ENABLED", "GLOBAL_MOUSE_UP", "EDIT_MODE_LAYOUTS_UPDATED" }
local VEHICLE_EVENTS = { "UNIT_ENTERED_VEHICLE", "UNIT_EXITING_VEHICLE", "UNIT_EXITED_VEHICLE" }
local AURA_EVENTS = { "UNIT_AURA", "UNIT_DISPLAYPOWER" }
local buffs, frames, container, watch, job
local homes = setmetatable({}, { __mode = "k" })
local shifted, wanted = {}, {}
local spell, icon, auraID, hidden
local seenInfo, seenLayout, seenExample
local kept, settled, dirty, applying = false, false, false, false
local SetWatch, RestoreAll

local function IsTracking(info)
    if IsSecret(info) or type(info) ~= "table" then return false end
    local sid = ns.Safe(info.spellId) or ns.Safe(info.spellID)
    if spell ~= nil and sid ~= nil then return sid == spell end
    local id = ns.Safe(info.auraInstanceID)
    if auraID ~= nil and id ~= nil then return id == auraID end
    -- A matching permanent icon is not sufficient evidence on its own.
    -- Do not query restricted aura indices during a fight.
    if InCombatLockdown() then return false end
    local tex, dur, index = ns.Safe(info.texture), ns.Safe(info.duration), ns.Safe(info.index)
    if spell == nil or icon == nil or tex ~= icon or dur ~= 0 or type(index) ~= "number" then return false end
    local get = C_UnitAuras and C_UnitAuras.GetAuraDataByIndex
    if not get then return false end
    local ok, aura = pcall(get, "player", index, "HELPFUL")
    if not ok or IsSecret(aura) or type(aura) ~= "table" then return false end
    return ns.Safe(aura.spellId) == spell and ns.Safe(aura.icon) == tex and ns.Safe(aura.duration) == dur
end

local function Find()
    if not PlayerFrame or ns.Safe(PlayerFrame.unit) ~= "player" then return nil, 0 end
    local t, n = nil, 0
    for i = 1, #frames do
        local b = frames[i]
        if b and ns.Safe(b.hasValidInfo) and not ns.Safe(b.isExample) then
            if not t and ns.Safe(b.auraType) == "Buff" and IsTracking(b.buttonInfo) then t = i end
            if t then n = i end
        elseif t then
            break
        end
    end
    return t, n
end

local function Resolve()
    if InCombatLockdown() then return end
    local get = C_UnitAuras and C_UnitAuras.GetPlayerAuraBySpellID
    if not get or spell == nil then return end
    local ok, aura = pcall(get, spell)
    if not ok or IsSecret(aura) then return end
    if type(aura) ~= "table" then auraID = nil return end
    auraID = ns.Safe(aura.auraInstanceID)
end

local function Home(b)
    local count = b:GetNumPoints()
    if IsSecret(count) or count ~= 1 then return nil end
    local p, rel, rp, x, y = b:GetPoint(1)
    if ns.AnySecret(p, rel, rp, x, y) or not p or not rp
        or type(x) ~= "number" or type(y) ~= "number" then return nil end
    if rel == watch then return shifted[b] end
    if rel ~= container then return nil end
    local h = homes[b]
    if not h then h = {} homes[b] = h end
    h[1], h[2], h[3], h[4], h[5] = p, rel, rp, x, y
    return h
end

local function Unshift(b, h)
    local _, rel = b:GetPoint(1)
    if IsSecret(rel) then return false end
    if rel == watch then ns.SetPointIf(b, h[1], h[2], h[3], h[4], h[5]) end
    return true
end

local function Unhide(b)
    if (ns.Safe(b.hasValidInfo) or ns.Safe(b.isExample)) and not b:IsShown() then b:Show() end
end

local function Blocked()
    if not InCombatLockdown() then return false end
    for i = 1, #frames do
        if frames[i]:IsProtected() then return true end
    end
    return false
end

local function WhenCalm()
    ns.WhenCalm("trackingBuff", function()
        if kept then dirty = true SetWatch("on") else RestoreAll() end
    end)
end

function RestoreAll()
    if not hidden and not next(shifted) then return end
    if Blocked() then WhenCalm() return end
    for b, h in pairs(shifted) do
        if Unshift(b, h) then shifted[b] = nil end
    end
    if hidden then Unhide(hidden) end
    hidden = nil
end

local function Reconcile()
    seenInfo, seenLayout, seenExample = buffs.auraInfo, container.currentGridLayoutInfo, frames[1].isExample
    local fresh = dirty
    dirty, settled = false, false
    if Blocked() then
        dirty = true
        WhenCalm()
        job:Sleep()
        return
    end
    Resolve()
    local t, n = Find()
    local target = t and frames[t]
    if target and target ~= hidden and not target:IsShown() then target = nil end
    for b in pairs(wanted) do wanted[b] = nil end
    if target then
        local previous = Home(target)
        if not previous then target = nil end
        if target then
            for k = t + 1, n do
                local b = frames[k]
                local h = Home(b)
                if not h then target = nil break end
                wanted[b], previous = previous, h
            end
        end
    end
    if not target then
        RestoreAll()
        -- At most one ordinary scheduler retry for a transient missing aura.
        settled = not fresh and not next(shifted)
        return
    end
    for b, h in pairs(shifted) do
        if not wanted[b] then
            if not Unshift(b, h) then RestoreAll() return end
            shifted[b] = nil
        end
    end
    if hidden and hidden ~= target then Unhide(hidden) end
    hidden = nil
    for k = t + 1, n do
        local b, h = frames[k], wanted[frames[k]]
        ns.SetPointIf(b, h[1], watch, h[3], h[4], h[5])
        shifted[b] = homes[b]
    end
    if target:IsShown() then target:Hide() end
    hidden, settled = target, true
end

local function Pass()
    if not kept or applying then return end
    applying = true
    local ok, err = pcall(Reconcile)
    applying = false
    if not ok then
        job:Sleep()
        geterrorhandler()(err)
    end
end

local function Changed()
    return dirty or buffs.auraInfo ~= seenInfo or container.currentGridLayoutInfo ~= seenLayout
        or frames[1].isExample ~= seenExample or (hidden ~= nil and hidden:IsShown())
end

local function Watch()
    if Changed() then return true end
    if settled and not ns.EditMode.state and not buffs:GetScript("OnUpdate") then SetWatch("idle") end
    return false
end
local function Kept() return kept end
local function OnRefill()
    if kept and not applying then dirty = true SetWatch("on") end
end
local function OnNativeRefill()
    if not InCombatLockdown() then OnRefill() end
end

local function Init()
    if frames then return true end
    local bf = BuffFrame
    if not (bf and bf.auraFrames and bf.auraFrames[1] and bf.AuraContainer) then return false end
    buffs, frames, container = bf, bf.auraFrames, bf.AuraContainer
    watch = CreateFrame("Frame", nil, UIParent)
    watch:SetAllPoints(container)
    job = ns.Sched.OnFrame(watch, { name = "minimap.trackingBuff", every = 1, pre = Watch, fn = Pass, awake = false })
    watch:SetScript("OnEvent", OnRefill)
    ns.RegisterEvents(watch, REFILL_EVENTS)
    ns.RegisterEvents(watch, VEHICLE_EVENTS, "player")
    ns.RegisterEvents(watch, AURA_EVENTS, "player", "vehicle")
    ns.OnEditMode(OnRefill)
    -- Native refill hooks wake only, never move frames inside the client call.
    if type(bf.UpdateAuraButtons) == "function" then hooksecurefunc(bf, "UpdateAuraButtons", OnNativeRefill) end
    if type(container.UpdateGridLayout) == "function" then hooksecurefunc(container, "UpdateGridLayout", OnNativeRefill) end
    MM.TrackingBuffChanged, MM.TrackingBuffKept = Changed, Kept
    return true
end

function SetWatch(mode)
    if mode == "on" then
        if not Init() then return false end
        job:Wake()
    elseif job then
        if mode == "off" then RestoreAll() end
        job:Sleep()
    end
    return true
end

function MM.TrackingBuff(info)
    local newSpell = info and ns.Safe(info.spellID) or nil
    if newSpell ~= spell then auraID = nil end
    spell, icon = newSpell, info and ns.Safe(info.texture) or nil
    kept = spell ~= nil or icon ~= nil
    if not kept then SetWatch("off") return end
    dirty = true
    if SetWatch("on") then Pass() end
end
