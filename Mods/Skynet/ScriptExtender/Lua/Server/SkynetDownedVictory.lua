-- =============================================================================
-- SkynetDownedVictory.lua -- PASS #110: a fight where every enemy is left downed is won (Skynet on its own)
-- -----------------------------------------------------------------------------
-- User, 2026-12-18: "if Skynet is installed by itself, it has these rules, but they're adjusted for the base game
-- experience. And then if the REST system is installed ... Skynet doesn't control the experience, but instead the
-- REST system controls the experience."
--
-- The rules are the Rest System's (DownedVictory.lua, the user's own design):
--   1. Every enemy in the fight downed (or dead), at least one party member up -> the fight ends, and the party gets
--      HALF the XP for each downed enemy.
--   2. The party kills a downed enemy -> the other half.
--   3. A downed enemy bleeds out on its own (nobody from the party hit it) -> nothing more.
--   4. The party short rests -> the downed enemies get back up (at their HP, at least 1); a long rest -> full HP.
--   5. An enemy that gets back up (rest, an ally's heal, its own death saves) counts as never beaten: kill it later
--      and the party gets the full XP again (the earlier half is kept).
--
-- Base game XP, not the Rest System's: every party member gets the enemy's whole kill value for their own level from
-- the game's ExperienceReward table (read live: vanilla's, or whatever a mod replaced it with), nobody's share is
-- split or capped. So "half" is half of that, paid to each party member (Osi.AddExplorationExperience).
-- The other half: when a beaten enemy dies, what the game itself paid each member for it in the next few seconds is
-- measured. Party kill: the game paid the full value -> the half already paid is taken back off (the total is one
-- kill's worth); the game paid nothing -> the other half is paid. Bleed-out: whatever the game paid is taken back off.
-- A correction never takes a character below the start of their current level (no un-levelling).
--
-- Downed = the game's DOWNED (Rest System's DownedEnemies, other mods) or Skynet's own enemy downed system
-- (SKYNET_DOWNED, MCM "Enemy downed system", off by default). With nothing that downs enemies, this never fires.
--
-- The Rest System loaded (any version) -> this file does nothing: its own DownedVictory.lua and its XP rules are in
-- charge. Sparring duels (apcs_SPARRING_NONLETHAL) are never touched. A beaten enemy can't rejoin combat
-- (SetCanJoinCombat 0) until it gets up. The beaten list is kept in the save (PersistentVars.SkynetDownedVictory).
-- Log lines start with "[Skynet] DOWNED VICTORY:".
-- =============================================================================

SkynetDV = SkynetDV or {}
local DV = SkynetDV

DV.REST_SYSTEM_UUID = "645184c2-5240-164d-408f-919df0888e6d"
DV.CHECK_DELAY_MS = 1200      -- let a round of downs / deaths settle before judging the fight
DV.END_SETTLE_MS = 1500
DV.END_MAX_TRIES = 3
DV.KILL_WINDOW_MS = 3000      -- how long after a beaten enemy's death the game's own XP grant is waited for
DV.PARTY_HIT_FRESH_MS = 4000  -- a party hit this recent makes a death a party kill
DV.SNAPSHOT_EVERY_MS = 2000   -- XP snapshots while beaten enemies are alive
DV.RISE_CHECK_MS = 700
DV.REST_REVIVE_DELAY_MS = 1500
DV.DEATHDOOR_CLEAR_MS = 600
DV.DOWNED_STATUSES = { "DOWNED", "SKYNET_DOWNED" }
DV.SPARRING_STATUS = "apcs_SPARRING_NONLETHAL"

DV.pendingCheck = DV.pendingCheck or {}  -- combatGuid -> true while a check is queued
DV.ending = DV.ending or {}              -- combatGuid -> true while it is being ended
DV.downedIn = DV.downedIn or {}          -- combatGuid -> true: a downed enemy was seen in it
DV.lastPartyHit = DV.lastPartyHit or {}  -- enemy -> ms of the last party hit
DV.snap = DV.snap or {}                  -- party member -> TotalExperience before the next kill grant
DV.windows = DV.windows or 0             -- open kill windows (no snapshot refresh while > 0)
DV.pulsing = false
DV.restBusyUntil = 0
DV.deferLogged = false

function DV.Log(message)
    local text = "[Skynet] DOWNED VICTORY: " .. tostring(message)
    if Ext ~= nil and Ext.Utils ~= nil and Ext.Utils.Print ~= nil then Ext.Utils.Print(text) else print(text) end
end

function DV.Now()
    local ok, t = pcall(function() return Ext.Utils.MonotonicTime() end)
    return ok and tonumber(t) or 0
end

function DV.Wait(ms, fn)
    Ext.Timer.WaitFor(ms, function()
        local ok, err = pcall(fn)
        if not ok then DV.Log("timer failed: " .. tostring(err)) end
    end)
end

-- Osi.* are callable userdata in this SE build: always call them in pcall.
function DV.Osi(name, ...)
    local fn = Osi ~= nil and Osi[name] or nil
    if fn == nil then return nil end
    local ok, result = pcall(fn, ...)
    if ok then return result end
    return nil
end

function DV.Is(name, ...) return DV.Osi(name, ...) == 1 end

-- The Rest System decides when it is loaded (its own DownedVictory.lua and XP rules).
-- (Asked on every listened event, so the answer is kept: which mods are loaded doesn't change during a session.)
function DV.Active()
    if DV.restLoaded == nil then
        local ok, loaded = pcall(function() return Ext.Mod.IsModLoaded(DV.REST_SYSTEM_UUID) end)
        DV.restLoaded = ok and loaded == true
    end
    if DV.restLoaded then
        if not DV.deferLogged then
            DV.deferLogged = true
            DV.Log("the Rest System is loaded: its DownedVictory and XP rules are in charge, Skynet's copy stays off.")
        end
        return false
    end
    return true
end

function DV.Store()
    PersistentVars = PersistentVars or {}
    PersistentVars.SkynetDownedVictory = PersistentVars.SkynetDownedVictory or {}
    return PersistentVars.SkynetDownedVictory   -- enemy -> { tier = <XPReward>, paid = { member = xp } }
end

function DV.IsDead(c) return DV.Is("IsDead", c) end
function DV.IsDowned(c)
    for _, s in ipairs(DV.DOWNED_STATUSES) do
        if DV.Is("HasActiveStatus", c, s) then return true end
    end
    return false
end
function DV.IsPartySide(c)
    if DV.Is("IsPlayer", c) or DV.Is("IsPartyMember", c, 1) then return true end
    if Skynet_PlayerControlledReason then
        local ok, why = pcall(Skynet_PlayerControlledReason, c)
        if ok and why then return true end
    end
    return false
end

-- Everyone in the party who gets XP (the base game: every party member, downed too; the dead don't).
function DV.PartyMembers()
    local members, seen = {}, {}
    local ok, rows = pcall(function() return Osi.DB_Players:Get(nil) end)
    if ok and type(rows) == "table" then
        for _, row in pairs(rows) do
            local m = row[1]
            if m ~= nil and not seen[m] and not DV.IsDead(m) then
                seen[m] = true
                members[#members + 1] = m
            end
        end
    end
    return members
end

function DV.IsEnemyOfParty(c, members)
    for _, member in ipairs(members) do
        if DV.Is("IsEnemy", member, c) then return true end
    end
    return false
end

function DV.Combatants(combatGuid)
    local list = {}
    local ok, rows = pcall(function() return Osi.DB_Is_InCombat:Get(nil, combatGuid) end)
    if ok and type(rows) == "table" then
        for _, row in pairs(rows) do
            if row[1] ~= nil then list[#list + 1] = row[1] end
        end
    end
    return list
end

function DV.Short(c)
    local s = tostring(c or "?")
    return (s:gsub("_%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x+$", ""))
end

-- =============================================================================
--   XP: the game's own table
-- =============================================================================

-- The enemy's XPReward (a reward UUID, sometimes a tier name), from its stats.
function DV.TierOf(enemy)
    local tier = nil
    pcall(function()
        local entity = Ext.Entity.Get(enemy)
        local statsId = entity ~= nil and entity.Data ~= nil and entity.Data.StatsId or nil
        local stat = statsId ~= nil and Ext.Stats.Get(statsId) or nil
        local reward = stat ~= nil and tostring(stat.XPReward or "") or ""
        if reward ~= "" then tier = reward end
    end)
    return tier
end

function DV.RewardResource(tier)
    if tier == nil then return nil end
    local ok, res = pcall(Ext.StaticData.Get, tier, "ExperienceReward")
    if ok and res ~= nil then return res end
    local okAll, all = pcall(Ext.StaticData.GetAll, "ExperienceReward")   -- a tier given by name
    if okAll and type(all) == "table" then
        for _, id in ipairs(all) do
            local okR, r = pcall(Ext.StaticData.Get, id, "ExperienceReward")
            if okR and r ~= nil and tostring(r.Name) == tier then return r end
        end
    end
    return nil
end

function DV.LevelOf(member)
    local level = tonumber(DV.Osi("GetLevel", member))
    if level == nil then
        pcall(function() level = tonumber(Ext.Entity.Get(member).EocLevel.Level) end)
    end
    return math.max(1, math.floor(level or 1))
end

-- One kill of this enemy for this party member, as the base game pays it (its tier's value at the member's level;
-- past the table's last level, its last value). 0 when it can't be read.
function DV.KillValue(tier, member)
    local res = DV.RewardResource(tier)
    if res == nil then return 0 end
    local value = 0
    pcall(function()
        local list = res.PerLevelRewards
        local n = #list
        if n > 0 then value = tonumber(list[math.min(DV.LevelOf(member), n)]) or 0 end
    end)
    return value
end

function DV.TotalXP(member)
    local total = nil
    pcall(function() total = tonumber(Ext.Entity.Get(member).Experience.TotalExperience) end)
    return total
end

function DV.LevelXP(member)
    local current = nil
    pcall(function() current = tonumber(Ext.Entity.Get(member).Experience.CurrentLevelExperience) end)
    return current
end

function DV.Grant(member, amount, reason)
    amount = math.floor(amount + 0.5)
    if amount == 0 then return 0 end
    if amount < 0 then
        local inLevel = DV.LevelXP(member)
        if inLevel ~= nil and -amount > inLevel then
            DV.Log(string.format("%s: %d XP to take back, only %d into this level - took %d (no un-levelling)",
                DV.Short(member), -amount, inLevel, inLevel))
            amount = -math.max(0, math.floor(inLevel))
            if amount == 0 then return 0 end
        end
    end
    local ok, err = pcall(Osi.AddExplorationExperience, member, amount)
    if not ok then DV.Log("AddExplorationExperience failed for " .. DV.Short(member) .. ": " .. tostring(err)) return 0 end
    DV.Log(string.format("%s %+d XP (%s)", DV.Short(member), amount, reason))
    return amount
end

-- XP snapshots, refreshed while beaten enemies are alive and no kill window is open: the base for measuring what the
-- game pays for a beaten enemy's death.
function DV.Snapshot()
    for _, member in ipairs(DV.PartyMembers()) do
        local total = DV.TotalXP(member)
        if total ~= nil then DV.snap[member] = total end
    end
end

function DV.Pulse()
    if DV.pulsing then return end
    DV.pulsing = true
    local function tick()
        if next(DV.Store()) == nil then DV.pulsing = false return end
        if DV.windows == 0 then DV.Snapshot() end
        DV.Wait(DV.SNAPSHOT_EVERY_MS, tick)
    end
    DV.Wait(DV.SNAPSHOT_EVERY_MS, tick)
end

-- =============================================================================
--   1. JUDGING THE FIGHT
-- =============================================================================

-- The downed enemies when every enemy in the fight is downed or dead, at least one is downed and someone in the party
-- is still up; else nil and why.
function DV.Verdict(combatGuid)
    local members = DV.PartyMembers()
    local partyUp = false
    for _, member in ipairs(members) do
        if not DV.IsDowned(member) then partyUp = true break end
    end
    if not partyUp then return nil, "party down" end
    local downed, partyInFight = {}, false
    for _, c in ipairs(DV.Combatants(combatGuid)) do
        if DV.IsPartySide(c) then
            partyInFight = true
        elseif not DV.IsDead(c) and DV.IsEnemyOfParty(c, members) then
            if DV.Is("HasActiveStatus", c, DV.SPARRING_STATUS) then return nil, "sparring" end
            if not DV.IsDowned(c) then return nil, "enemy standing" end
            downed[#downed + 1] = c
        end
    end
    if not partyInFight then return nil, "party not in this fight" end
    if #downed == 0 then return nil, "no downed enemy" end
    return downed
end

function DV.QueueCheck(combatGuid)
    if combatGuid == nil or combatGuid == "" or DV.pendingCheck[combatGuid] or DV.ending[combatGuid] then return end
    DV.pendingCheck[combatGuid] = true
    DV.Wait(DV.CHECK_DELAY_MS, function()
        DV.pendingCheck[combatGuid] = nil
        DV.Check(combatGuid)
    end)
end

function DV.Check(combatGuid)
    if not DV.Active() or DV.ending[combatGuid] or not DV.Is("CombatIsActive", combatGuid) then return false end
    local downed = DV.Verdict(combatGuid)
    if downed == nil then return false end
    DV.Victory(combatGuid, downed)
    return true
end

-- =============================================================================
--   2. ENDING IT: half the XP now, beaten enemies kept out of combat
-- =============================================================================

function DV.Victory(combatGuid, downed)
    DV.ending[combatGuid] = true
    DV.downedIn[combatGuid] = nil
    local store, names = DV.Store(), {}
    local members = DV.PartyMembers()
    for _, enemy in ipairs(downed) do
        local rec = { tier = DV.TierOf(enemy), paid = {} }
        store[enemy] = rec
        names[#names + 1] = DV.Short(enemy)
        for _, member in ipairs(members) do
            local value = DV.KillValue(rec.tier, member)
            if value > 0 then
                rec.paid[member] = DV.Grant(member, value / 2, "half for beating " .. DV.Short(enemy))
            else
                DV.Log("no XP value found for " .. DV.Short(enemy) .. " (" .. tostring(rec.tier) .. "): nothing paid now")
            end
        end
    end
    DV.Log("every enemy is down: ending the fight. Beaten: " .. table.concat(names, ", "))
    DV.EndCombat(combatGuid, downed, 1)
    DV.Wait(DV.END_SETTLE_MS, DV.Snapshot)   -- after the half has landed
    DV.Pulse()
end

function DV.EndCombat(combatGuid, downed, attempt)
    for _, enemy in ipairs(downed) do
        DV.Osi("SetCanJoinCombat", enemy, 0)
        DV.Osi("LeaveCombat", enemy)
    end
    DV.Osi("EndCombat", combatGuid)
    DV.Wait(DV.END_SETTLE_MS, function()
        if DV.Is("CombatIsActive", combatGuid) and attempt < DV.END_MAX_TRIES then
            DV.EndCombat(combatGuid, downed, attempt + 1)
            return
        end
        if DV.Is("CombatIsActive", combatGuid) then
            DV.Log("combat " .. tostring(combatGuid) .. " would not end after " .. attempt .. " tries.")
        else
            DV.Log("combat ended after " .. attempt .. " try(s).")
        end
        DV.ending[combatGuid] = nil
    end)
end

-- =============================================================================
--   3. THE OTHER HALF: a beaten enemy dies
-- =============================================================================

function DV.OnBeatenDied(enemy)
    local store = DV.Store()
    local rec = store[enemy]
    if rec == nil then return end
    store[enemy] = nil
    local hit = DV.lastPartyHit[enemy]
    DV.lastPartyHit[enemy] = nil
    local partyKill = hit ~= nil and (DV.Now() - hit) <= DV.PARTY_HIT_FRESH_MS
    local before = {}
    for member, total in pairs(DV.snap) do before[member] = total end
    DV.windows = DV.windows + 1
    DV.Log(DV.Short(enemy) .. (partyKill and " finished off by the party: the other half." or " bled out on its own: no more XP."))
    DV.Wait(DV.KILL_WINDOW_MS, function()
        DV.windows = math.max(0, DV.windows - 1)
        DV.Settle(enemy, rec, partyKill, before)
    end)
end

-- What the game paid each member for this death (since the snapshot), brought to the rule.
function DV.Settle(enemy, rec, partyKill, before)
    for _, member in ipairs(DV.PartyMembers()) do
        local now, was = DV.TotalXP(member), before[member]
        local gained = (now ~= nil and was ~= nil) and math.max(0, now - was) or 0
        local paid = (rec.paid or {})[member] or 0
        if partyKill then
            if gained > 0 then
                local back = math.min(paid, gained)
                if back > 0 then DV.Grant(member, -back, "the game paid the whole kill of " .. DV.Short(enemy) .. "; the half paid earlier comes off") end
            elseif paid > 0 then
                local value = DV.KillValue(rec.tier, member)
                DV.Grant(member, math.max(paid, value - paid), "other half for " .. DV.Short(enemy))
            end
        elseif gained > 0 then
            DV.Grant(member, -gained, DV.Short(enemy) .. " bled out: the game's kill XP comes off")
        end
    end
    DV.Snapshot()
end

-- =============================================================================
--   4/5. GETTING BACK UP: a rest, a heal or its own death saves
-- =============================================================================

function DV.Rose(enemy, how)
    local store = DV.Store()
    if store[enemy] == nil then return end
    store[enemy] = nil
    DV.lastPartyHit[enemy] = nil
    DV.Osi("SetCanJoinCombat", enemy, 1)
    DV.Log(DV.Short(enemy) .. " got back up (" .. tostring(how) .. "): counts as never beaten, full XP if killed.")
end

function DV.StandUp(enemy, fullHp)
    if fullHp then
        DV.Osi("SetHitpointsPercentage", enemy, 100)
    else
        local hp = tonumber(DV.Osi("GetHitpoints", enemy)) or 0
        if hp < 1 then DV.Osi("SetHitpoints", enemy, 1) end
    end
    for _, s in ipairs({ "DOWNED", "SKYNET_DOWNED", "SKYNET_PRONE_DOWNED" }) do DV.Osi("RemoveStatus", enemy, s) end
    -- Skynet's own downed system (and RogueTest's DeathDoor_CM) mark anyone whose down ends with Death's Door; the rest
    -- is what got this enemy up, so it comes out of it fresh.
    DV.Wait(DV.DEATHDOOR_CLEAR_MS, function()
        if DV.Is("HasActiveStatus", enemy, "DEATHDOOR") then DV.Osi("RemoveStatus", enemy, "DEATHDOOR") end
    end)
end

function DV.ReviveBeaten(longRest)
    if not DV.Active() then return end
    local list = {}
    for enemy, _ in pairs(DV.Store()) do list[#list + 1] = enemy end
    for _, enemy in ipairs(list) do
        if DV.IsDead(enemy) then
            DV.Store()[enemy] = nil
        else
            if DV.IsDowned(enemy) then DV.StandUp(enemy, longRest) end
            DV.Rose(enemy, longRest and "party long rest" or "party short rest")
        end
    end
end

-- After a load: forget the dead, release anyone already up, start the snapshots again.
function DV.Reconcile()
    if not DV.Active() then return end
    local list = {}
    for enemy, _ in pairs(DV.Store()) do list[#list + 1] = enemy end
    for _, enemy in ipairs(list) do
        if DV.IsDead(enemy) then DV.Store()[enemy] = nil
        elseif not DV.IsDowned(enemy) then DV.Rose(enemy, "up after load") end
    end
    if next(DV.Store()) ~= nil then DV.Snapshot() DV.Pulse() end
end

-- =============================================================================
--   LISTENERS (each checks DV.Active(): nothing runs while the Rest System is loaded)
-- =============================================================================

function DV.IsDownedStatus(status)
    for _, s in ipairs(DV.DOWNED_STATUSES) do
        if status == s then return true end
    end
    return false
end

function DV.Listen(event, arity, fn)
    if Ext == nil or Ext.Osiris == nil or Ext.Osiris.RegisterListener == nil then return end
    Ext.Osiris.RegisterListener(event, arity, "after", function(...)
        if not DV.Active() then return end
        local ok, err = pcall(fn, ...)
        if not ok then DV.Log(event .. " failed: " .. tostring(err)) end
    end)
end

DV.Listen("StatusApplied", 4, function(object, status, _, _)
    if not DV.IsDownedStatus(status) or DV.IsPartySide(object) then return end
    local combatGuid = DV.Osi("CombatGetGuidFor", object)
    if combatGuid ~= nil and combatGuid ~= "" then
        DV.downedIn[combatGuid] = true
        DV.QueueCheck(combatGuid)
    end
end)

DV.Listen("StatusRemoved", 4, function(object, status, _, _)
    if not DV.IsDownedStatus(status) or DV.Store()[object] == nil then return end
    DV.Wait(DV.RISE_CHECK_MS, function()
        if DV.Store()[object] == nil then return end
        if DV.IsDead(object) then DV.OnBeatenDied(object)
        elseif not DV.IsDowned(object) then DV.Rose(object, "healed or stood up") end
    end)
end)

DV.Listen("Died", 1, function(character)
    if DV.Store()[character] ~= nil then DV.OnBeatenDied(character) end
    -- the last standing enemy died while others lie downed: judge those fights again
    for combatGuid, _ in pairs(DV.downedIn) do
        if DV.Is("CombatIsActive", combatGuid) then DV.QueueCheck(combatGuid) else DV.downedIn[combatGuid] = nil end
    end
end)

DV.Listen("AttackedBy", 7, function(defender, attackerOwner, attacker, _, _, _, _)
    if DV.Store()[defender] == nil then return end
    if (attackerOwner ~= nil and DV.IsPartySide(attackerOwner)) or (attacker ~= nil and DV.IsPartySide(attacker)) then
        DV.lastPartyHit[defender] = DV.Now()
    end
end)

DV.Listen("ShortRested", 1, function(character)
    if not DV.IsPartySide(character) then return end
    local now = DV.Now()
    if now < DV.restBusyUntil then return end -- one ShortRested per party member
    DV.restBusyUntil = now + 3000
    DV.Wait(DV.REST_REVIVE_DELAY_MS, function() DV.ReviveBeaten(false) end)
end)

DV.Listen("LongRestFinished", 0, function()
    DV.ReviveBeaten(true)
end)

DV.Listen("SavegameLoaded", 0, function()
    DV.Wait(2500, DV.Reconcile)
end)

DV.Log("module loaded (does nothing while the Rest System is loaded)")
