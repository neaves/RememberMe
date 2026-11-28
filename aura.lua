-- DISABLED -- not loaded by RememberMe.toc. Kept on disk as a record of two confirmed
-- dead ends, in case this client's API ever opens up here.
--
-- Was meant to credit buff_given / buff_received interactions (see score.lua for
-- weights). The WotLK original did this via COMBAT_LOG_EVENT_UNFILTERED
-- SPELL_AURA_APPLIED, which is unavailable on this client (combat log is closed to
-- addons -- see RememberMe.lua). Two successive replacement attempts both hit a wall:
--
-- 1. UNIT_AURA's `updateInfo` payload is itself Secret-Value-tainted -- reading
--    `updateInfo.isFullUpdate` or `updateInfo.addedAuras` errors with "attempt to
--    perform boolean test on ... a secret boolean value" (confirmed in-game,
--    2026-11-27). Worked around by ignoring `updateInfo` and unconditionally
--    re-scanning via AuraUtil.ForEachAura instead.
-- 2. That rescan itself is blocked: AuraUtil.ForEachAura / GetAuraSlots refuses to run
--    at all "when secret while tainted by 'RememberMe'" (confirmed in-game, same day) --
--    addon code reading another unit's aura data to drive a decision is closed off by
--    design on this client, not just this specific access pattern. This matches
--    wowforeverguides.com's guidance that addons are meant to let Blizzard's own aura
--    frames control visibility and skin the provided elements, not read aura payloads
--    to decide things -- there's no third API left to try here.
--
-- Net result: there is currently no way for addon code on this client to determine who
-- cast a buff on whom. buff_given/buff_received are dormant (see score.lua) until/unless
-- this client exposes a non-secret attribution path.

local function SafeUnitName(name)
    if name == nil then return nil end
    if issecretvalue and issecretvalue(name) then return nil end
    return name
end

local function CreditAura(unit, aura)
    -- No isHelpful/isHarmful check needed: AuraUtil.ForEachAura is called below with the
    -- "HELPFUL" filter, which already restricts to buffs.
    local sourceUnit = aura.sourceUnit
    if not sourceUnit or not UnitExists(sourceUnit) or not UnitIsPlayer(sourceUnit) then return end

    local playerGUID = UnitGUID("player")
    local unitGUID = UnitGUID(unit)
    local sourceGUID = UnitGUID(sourceUnit)

    if sourceGUID == playerGUID and unitGUID ~= playerGUID then
        local name = SafeUnitName(UnitName(unit))
        if name then
            RememberMe_AddInteraction(name, "buff_given", RememberMe_Weights.buff_given)
        end
    elseif unitGUID == playerGUID and sourceGUID ~= playerGUID then
        local name = SafeUnitName(UnitName(sourceUnit))
        if name then
            RememberMe_AddInteraction(name, "buff_received", RememberMe_Weights.buff_received)
        end
    end
end

local function RescanUnit(unit)
    AuraUtil.ForEachAura(unit, "HELPFUL", nil, function(aura)
        if aura then
            CreditAura(unit, aura)
        end
        return false -- keep iterating
    end)
end

local trackedUnits = {}

local function TrackUnit(unit)
    trackedUnits[unit] = true
end

local function UntrackUnit(unit)
    trackedUnits[unit] = nil
end

-- RegisterUnitEvent only accepts up to two unit tokens, which can't cover a 5-person
-- party or a raid -- so this uses a plain RegisterEvent("UNIT_AURA") (fires for every
-- unit, not just the ones asked for) and filters by `trackedUnits` inside the handler.
local auraFrame = CreateFrame("Frame", "RememberMeAuraFrame")
auraFrame:RegisterEvent("UNIT_AURA")
auraFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
auraFrame:RegisterEvent("GROUP_ROSTER_UPDATE")

local function RefreshTrackedUnits()
    local wanted = { player = true }
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            wanted["raid" .. i] = true
        end
    else
        for i = 1, GetNumSubgroupMembers() do
            wanted["party" .. i] = true
        end
    end

    for unit in pairs(trackedUnits) do
        if not wanted[unit] then
            UntrackUnit(unit)
        end
    end
    for unit in pairs(wanted) do
        if not trackedUnits[unit] then
            TrackUnit(unit)
        end
    end
end

auraFrame:SetScript("OnEvent", function(self, event, unit)
    if event == "UNIT_AURA" then
        if trackedUnits[unit] then
            RescanUnit(unit)
        end
        return
    end
    -- PLAYER_ENTERING_WORLD / GROUP_ROSTER_UPDATE: roster may have changed shape.
    RefreshTrackedUnits()
end)
