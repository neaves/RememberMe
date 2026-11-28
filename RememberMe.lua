local ADDON_NAME = "RememberMe"

-- The combat log (COMBAT_LOG_EVENT_UNFILTERED / CombatLogGetCurrentEventInfo) is closed
-- to addons entirely on this client -- by design, not a beta gap: Forever's Lua API runs
-- on the modern engine, which keeps the combat log server-side and exposes aggregated
-- results through C_DamageMeter / Details! instead (see damage.lua). Boss-kill credit
-- below uses ENCOUNTER_START/ENCOUNTER_END instead of a UNIT_DIED+elite-flag heuristic --
-- a cleaner signal that was always available alongside CLEU, not a downgrade from it.
--
-- This client has no Dungeon Finder / queue system at all (confirmed: groups are
-- player-assembled, then walked to the instance manually) -- so there's no
-- LFG_COMPLETION_REWARD, IsPartyLFG(), or IsInLFGDungeon() to lean on. That killed two
-- WotLK-era features outright:
--   - "leaver" badge: judged absences at the moment a *queue* confirmed a run was done.
--     With no queue, there's no trustworthy "the run is over, and here's who bailed"
--     moment for a manually-formed group -- mid-run roster churn (deaths, people
--     wandering off, group disbands) is indistinguishable from a real completion.
--     Removed rather than guessed at; see the leaver-free git history if this ever needs
--     revisiting with a different signal.
--   - "lucky" badge (neutral variant of "needy", specifically for LFG strangers): the
--     whole point was softening judgment for a queue-matched group of strangers. With no
--     queue, every group is one you chose to join -- "needy" alone covers it.
-- "dungeons_together" progress now comes from a simple instance-session tracker instead:
-- entering a party/raid instance opens a session against the current roster; any
-- ENCOUNTER_END success while inside marks it a real run; leaving the instance credits
-- everyone who was in that session's roster. Less precise than a queue's own "run
-- complete" signal, but doesn't require guessing who left early.
local frame = CreateFrame("Frame", "RememberMeFrame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("GROUP_ROSTER_UPDATE")
frame:RegisterEvent("QUEST_COMPLETE")
frame:RegisterEvent("ENCOUNTER_END")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
-- UNIT_QUEST_LOG_CHANGED: confirmed real on this client (ForeverDungeonJournal registers
-- it and runs cleanly here) -- fires on any quest-log change, including partial objective
-- progress, not just completion. Gives partial credit for working toward a shared quest
-- together even before the turn-in; quest_progress's low weight + the existing
-- per-interaction cooldown keep repeated ticks from outweighing a real quest_complete.
frame:RegisterEvent("UNIT_QUEST_LOG_CHANGED")
-- RESURRECT_REQUEST: fires with the resurrector's name as a plain string argument -- not
-- an aura/health read, so (unlike buff attribution) there's no reason to expect this to
-- hit the same Secret Value wall. Unconfirmed in-game as of this writing.
frame:RegisterEvent("RESURRECT_REQUEST")

local prevPartyMembers = {}

-- Instance-session state for "dungeons_together" credit (see note above). Reset on every
-- PLAYER_ENTERING_WORLD so a session never bleeds into whatever comes next.
local dungeonSessionRoster = nil -- set of names, captured on instance entry; nil = no active session
local dungeonSessionHadKill = false

-- A unit's name may come back as a Secret Value on this client (Midnight's security
-- system) in some contexts. issecretvalue() is itself only present on clients that have
-- the feature; guard its absence too. Returns nil (treated as "no usable name") instead
-- of ever storing/printing/comparing an opaque secret.
local function SafeUnitName(name)
    if name == nil then return nil end
    if issecretvalue and issecretvalue(name) then return nil end
    return name
end

-- Exposed globally (not local) so other modules -- pvp.lua, damage.lua, chat.lua -- can
-- enumerate the current group without duplicating this loop. Unlike the WotLK original,
-- this covers raids as well as parties: once you're in a raid group (even a small one),
-- "partyN" unit tokens stop resolving to anyone and only "raidN" does.
function RememberMe_GetCurrentPartyNames()
    local names = {}
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            local name = SafeUnitName(UnitName("raid" .. i))
            if name and name ~= "Unknown" then
                names[name] = true
            end
        end
    else
        for i = 1, GetNumSubgroupMembers() do
            local name = SafeUnitName(UnitName("party" .. i))
            if name and name ~= "Unknown" then
                names[name] = true
            end
        end
    end
    return names
end

-- Same roster walk as RememberMe_GetCurrentPartyNames, but keyed the other direction
-- (name -> unit token) for callers that need to query the unit directly, e.g. damage.lua
-- checking UnitGroupRolesAssigned on whoever topped the meters.
function RememberMe_GetUnitByName()
    local byName = {}
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            local unit = "raid" .. i
            local name = SafeUnitName(UnitName(unit))
            if name and name ~= "Unknown" then
                byName[name] = unit
            end
        end
    else
        for i = 1, GetNumSubgroupMembers() do
            local unit = "party" .. i
            local name = SafeUnitName(UnitName(unit))
            if name and name ~= "Unknown" then
                byName[name] = unit
            end
        end
    end
    return byName
end

local function AnnounceJoin(name)
    local score = RememberMe_GetScore(name)
    if score >= RememberMe_AnnounceThreshold then
        DEFAULT_CHAT_FRAME:AddMessage(
            "|cff00ccff[Remember Me]|r You've adventured with " ..
            "|cffffff00" .. name .. "|r before! (Familiarity: " .. score .. ")"
        )
    end
end

frame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        local name = ...
        if name == ADDON_NAME then
            RememberMe_InitDB()
            RememberMe_InitDebugDB()
            prevPartyMembers = RememberMe_GetCurrentPartyNames()
            DEFAULT_CHAT_FRAME:AddMessage("|cff00ccff[Remember Me]|r loaded.")
        end

    elseif event == "GROUP_ROSTER_UPDATE" then
        local current = RememberMe_GetCurrentPartyNames()
        for name in pairs(current) do
            if not prevPartyMembers[name] then
                AnnounceJoin(name)
                RememberMe_AddInteraction(name, "party_join", RememberMe_Weights.party_join)
            end
        end

        RememberMe_Debug(string.format(
            "GROUP_ROSTER_UPDATE: current=%d prev=%d",
            (function() local n=0 for _ in pairs(current) do n=n+1 end return n end)(),
            (function() local n=0 for _ in pairs(prevPartyMembers) do n=n+1 end return n end)()
        ))

        prevPartyMembers = current

    elseif event == "PLAYER_ENTERING_WORLD" then
        local inInstance, instanceType = IsInInstance()
        local inGroupInstance = inInstance and (instanceType == "party" or instanceType == "raid")

        if inGroupInstance and not dungeonSessionRoster then
            -- Just stepped into a dungeon/raid with a session not already open: start one.
            dungeonSessionRoster = RememberMe_GetCurrentPartyNames()
            dungeonSessionHadKill = false
            RememberMe_Debug("Dungeon session started")
        elseif not inGroupInstance and dungeonSessionRoster then
            -- Left the instance. Credit "dungeons_together" only if at least one
            -- ENCOUNTER_END success happened during the session -- otherwise this was
            -- a wipe, an early bail, or just passing through, not a real run.
            if dungeonSessionHadKill then
                RememberMe_Debug("Dungeon session ended with a kill -- crediting dungeons_together")
                for name in pairs(dungeonSessionRoster) do
                    RememberMe_AdvanceProgress(name, "dungeons_together")
                end
            else
                RememberMe_Debug("Dungeon session ended with no kill -- no credit")
            end
            dungeonSessionRoster = nil
            dungeonSessionHadKill = false
        end

    elseif event == "QUEST_COMPLETE" then
        -- Quest completion screen opened; record for all party members
        local current = RememberMe_GetCurrentPartyNames()
        local n = 0
        for name in pairs(current) do
            RememberMe_AddInteraction(name, "quest_complete", RememberMe_Weights.quest_complete)
            RememberMe_AdvanceProgress(name, "quests_together")
            n = n + 1
            RememberMe_Debug("QUEST_COMPLETE: " .. name .. " quests_together=" .. RememberMe_GetProgress(name, "quests_together"))
        end
        RememberMe_Debug("QUEST_COMPLETE: credited " .. n .. " party member(s)")

    elseif event == "UNIT_QUEST_LOG_CHANGED" then
        -- Fires for other units' quest logs too in some contexts; only the player's own
        -- log changing is a signal "we're making progress together" (same guard
        -- ForeverDungeonJournal uses for this event). Logging the raw unit value even on
        -- the filtered-out path -- this event's actual argument on this client hasn't
        -- been independently confirmed to be "player", only copied from a reference
        -- addon, so if quest_progress never seems to fire, check /rmdebug for what this
        -- is actually printing.
        local unit = ...
        RememberMe_Debug("UNIT_QUEST_LOG_CHANGED: unit=" .. tostring(unit))
        if unit ~= "player" then return end
        local current = RememberMe_GetCurrentPartyNames()
        local n = 0
        for name in pairs(current) do
            RememberMe_AddInteraction(name, "quest_progress", RememberMe_Weights.quest_progress)
            n = n + 1
        end
        RememberMe_Debug("UNIT_QUEST_LOG_CHANGED: credited " .. n .. " party member(s)")

    elseif event == "RESURRECT_REQUEST" then
        local name = SafeUnitName((...))
        RememberMe_Debug("RESURRECT_REQUEST: name=" .. tostring(name))
        if name then
            RememberMe_AddInteraction(name, "revived", RememberMe_Weights.revived)
        end

    elseif event == "ENCOUNTER_END" then
        -- args: encounterID, encounterName, difficultyID, groupSize, success
        local _encounterID, encounterName, _difficultyID, _groupSize, success = ...
        RememberMe_Debug("ENCOUNTER_END: " .. tostring(encounterName) .. " success=" .. tostring(success))
        if success == 1 then
            local inInstance, instanceType = IsInInstance()
            if inInstance and (instanceType == "party" or instanceType == "raid") then
                local current = RememberMe_GetCurrentPartyNames()
                for name in pairs(current) do
                    RememberMe_AddInteraction(name, "boss_kill", RememberMe_Weights.boss_kill)
                end
                if dungeonSessionRoster then
                    dungeonSessionHadKill = true
                end
            end
        end
    end
end)
