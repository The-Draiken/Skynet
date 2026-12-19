-- PASS #104: KILL GUARD - a character the player does not control kills someone on its own turn with only movement
-- left: its turn ends there instead of an AI planning that movement.
-- MCM (General Settings): EndTurnAfterKill, off by default. User, 2026-12-11: "I think this should be added to Skynet
-- instead of What Caused the Crash".
--
-- Why (Emerald Grove raid, 2026-12-11, honor mode): Remira (S_DEN_RaidAdventurer_4faf77a0, an NPC ally) killed a goblin
-- with Projectile_ArrowOfFire_ER and the game died about 3 s later, three runs out of three. What Caused the Crash's
-- kill watch recorded the moment: the base game AI was playing her turn (the save was made mid-turn, so no TurnStarted
-- fired and Skynet never had the turn), she had no action and no bonus action left, 6.5 m of movement and a goblin
-- 2.7 m away; the game then stalled 1.4 s, 0.6 s and 0.7 s inside the engine (the mods' Lua took almost none of it)
-- and crashed. Suspected, not proven: the AI working out what to do with that movement after the kill. Kills by the
-- party never crashed - no AI plans anything after them.
--
-- When on, after a kill by a character the player does not control (an enemy, an NPC ally, an origin outside the
-- party, an NPC's summon) during its own turn:
--   * no action, no bonus action and no extra attack left, and the base game AI is playing the turn (Skynet handed the
--     rest back, or never had it - also a turn already running when the save was loaded) -> the turn is ended right
--     there (Osi.EndTurn from the KilledBy event);
--   * Skynet still holds the turn (its queued casts playing out) -> nothing is cut: Skynet takes the real action points
--     as it queues (PASS #89), so they read 0 before its casts are done. When Skynet would hand the rest of the turn to
--     the base game AI, it ends the turn instead (SkynetFC.handBack asks G.endInsteadOfHandBack);
--   * a killer that can still act (an action, a bonus action, an extra attack waiting) keeps its turn.
-- Never touched: party members and their summons (Skynet_PlayerControlledReason), a kill during someone else's turn
-- (a reaction, burning, a trap). Cost: that character doesn't use the rest of its movement after the kill.
-- Off: each kill and cast only checks the switch. Switching it in MCM applies at once, no reload.
-- Script Extender/skynet/kill_guard.txt lists each decision. Console (server):
--   !skynet_killguard           show the state
--   !skynet_killguard on|off    switch it for this session only (the MCM setting is not changed)
--   !skynet_killguard mcm       follow the MCM setting again

SkynetKillGuard = SkynetKillGuard or {}
local G = SkynetKillGuard
local MOD_UUID = "e883778e-f8ae-9d7c-aa01-e738c7fb1040"
local NULL_GUID = "00000000-0000-0000-0000-000000000000"
G.SETTING = "EndTurnAfterKill"
G.DEFAULT = false                -- must match MCM_blueprint.json (tests/test_pass104.lua checks it)
G.REPORT = "skynet/kill_guard.txt"
G.KEEP_LINES = 60
G.MCM_EVERY_MS = 2000            -- the switch is re-read from MCM at most this often (MCM events update it at once)
G.mcmAt = G.mcmAt or -1e9
G.killed = G.killed or {}        -- guid -> { victim, spell }: killed someone during its current turn
G.ended = G.ended or {}          -- guid -> true: the guard ended (or had Skynet end) its current turn
G.spells = G.spells or {}        -- story action id -> spell (only while on: names the spell in the report)
G.nSpells = G.nSpells or 0
G.lines = G.lines or {}
G.count = G.count or 0           -- turns ended this session

local function str(v) local ok, r = pcall(tostring, v) return ok and r or "?" end
local function say(msg) pcall(Ext.Utils.Print, "[Skynet] KILL GUARD: " .. msg) end
local function now() local ok, t = pcall(Ext.Utils.MonotonicTime) return ok and tonumber(t) or 0 end
local function clock() local ok, c = pcall(Ext.Timer.ClockTime) return ok and str(c) or "" end
local function guidOf(s)
    s = str(s)
    return s:match("(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$") or s
end
local function real(s) return type(s) == "string" and s ~= "" and guidOf(s) ~= NULL_GUID end
-- "S_DEN_RaidAdventurer_4faf77a0-b883-..." -> "S_DEN_RaidAdventurer_4faf77a0"
local function short(s)
    s = str(s)
    local g = guidOf(s)
    if g ~= s then return s:sub(1, #s - #g) .. g:sub(1, 8) end
    return g:sub(1, 8)
end
local function name(s)
    local n = nil
    pcall(function()
        local h = Osi.GetDisplayName(s)
        if h ~= nil and h ~= "" then n = Osi.ResolveTranslatedString(h) end
    end)
    if type(n) == "string" and n ~= "" then return n .. " (" .. short(s) .. ")" end
    return short(s)
end
local function num(v)
    if v == nil then return "?" end
    if v == math.floor(v) then return string.format("%d", math.floor(v)) end
    return string.format("%.1f", v)
end

---------------------------------------------------------------------------
-- The switch
---------------------------------------------------------------------------
local function readMcm()
    local ok, v = pcall(function() return Mods.BG3MCM.MCMAPI:GetSettingValue(G.SETTING, MOD_UUID) end)
    if ok and v ~= nil then G.mcm = (v == true) elseif G.mcm == nil then G.mcm = G.DEFAULT end
end

function G.enabled()
    if G.override ~= nil then return G.override end
    local t = now()
    if G.mcm == nil or t - G.mcmAt >= G.MCM_EVERY_MS then
        G.mcmAt = t
        readMcm()
    end
    return G.mcm == true
end

---------------------------------------------------------------------------
-- What the engine says about the killer
---------------------------------------------------------------------------
-- Is it this character's turn right now, and has the engine already been asked to end it? (active nil = can't tell)
function G.turnOf(who)
    local active, ending = nil, false
    pcall(function()
        local tb = Ext.Entity.Get(guidOf(who)).TurnBased
        if tb ~= nil then active, ending = tb.IsActiveCombatTurn == true, tb.RequestedEndTurn == true end
    end)
    if active == nil then
        -- the Osiris way, as SkynetFC.endTurnNow checks it
        pcall(function()
            local c = Osi.CombatGetGuidFor(who)
            if real(c) then
                local a = Osi.CombatGetActiveEntity(c)
                active = real(a) and guidOf(a) == guidOf(who)
            end
        end)
    end
    return active, ending
end

-- What is left this turn: { ActionPoint =, BonusActionPoint =, Movement = } (a missing entry could not be read).
-- Read the way Skynet_GetRealActionPoints reads it.
function G.left(who)
    local r = {}
    pcall(function()
        for rid, entries in pairs(Ext.Entity.Get(guidOf(who)).ActionResources.Resources) do
            local okD, def = pcall(function() return Ext.StaticData.Get(rid, "ActionResource") end)
            local n = okD and def and str(def.Name) or nil
            if n == "ActionPoint" or n == "BonusActionPoint" or n == "Movement" then
                local sum = 0
                for _, e in ipairs(entries or {}) do sum = sum + (tonumber(e.Amount) or 0) end
                r[n] = (r[n] or 0) + sum
            end
        end
    end)
    return r
end

-- An extra attack waiting (EXTRA_ATTACK, EXTRA_ATTACK_2, WILDSTRIKE_EXTRA_ATTACK, their _Q queue statuses...): the next
-- weapon attack is free, so the character can still act even with no action left. Returns the status, or nil.
function G.extraAttack(who)
    local found = nil
    pcall(function()
        for _, id in pairs(Ext.Entity.Get(guidOf(who)).StatusContainer.Statuses) do
            local s = str(id)
            if s:find("EXTRA_ATTACK", 1, true) then found = s return end
        end
    end)
    if found then return found end
    for _, s in ipairs({ "EXTRA_ATTACK", "EXTRA_ATTACK_2", "EXTRA_ATTACK_Q", "EXTRA_ATTACK_2_Q" }) do
        local ok, has = pcall(Osi.HasActiveStatus, who, s)
        if ok and has == 1 then return s end
    end
    return nil
end

-- Why the player controls this character (nil = an AI plays it).
function G.playerControls(who)
    if Skynet_PlayerControlledReason then
        local ok, why = pcall(Skynet_PlayerControlledReason, who)
        if ok then return why end
    end
    local okP, p = pcall(Osi.IsPlayer, who)
    if okP and p == 1 then return "a player character" end
    local okM, m = pcall(Osi.IsPartyMember, who, 1)
    if okM and m == 1 then return "in the party" end
    return nil
end

local function skynetHolds(who)
    if not Skynet_HoldsTurn then return false end
    local ok, r = pcall(Skynet_HoldsTurn, who)
    return ok and r == true
end

-- The resources text when only movement is left; nil and why not otherwise.
local function onlyMovementLeft(who)
    local r = G.left(who)
    local a, b, m = r.ActionPoint, r.BonusActionPoint, r.Movement
    local res = string.format("%s action, %s bonus action, %s m movement left", num(a), num(b), num(m))
    if a == nil or b == nil then return nil, "its action points could not be read" end
    if a >= 1 or b >= 1 then return nil, res end
    local ea = G.extraAttack(who)
    if ea then return nil, res .. ", but an extra attack is waiting (" .. ea .. ")" end
    return res
end

---------------------------------------------------------------------------
-- Report (Script Extender/skynet/kill_guard.txt)
---------------------------------------------------------------------------
function G.write()
    local out = {
        "SKYNET KILL GUARD - kills by characters the player does not control, during their own turn. Newest last.",
        "Written " .. clock() .. ". Switch: " .. (G.enabled() and "on" or "off") ..
            (G.override ~= nil and " (console, this session only)" or " (MCM)") .. ". Turns ended this session: " .. G.count .. ".",
        "ENDED = only movement was left: the turn was ended so no AI plans that movement after the kill.",
        "WAIT  = Skynet was still playing that turn: it ends the turn instead of handing the leftover movement to the base game AI.",
        "KEPT  = the killer could still act, or it was not its turn.",
        "" }
    for _, l in ipairs(G.lines) do out[#out + 1] = l end
    pcall(Ext.IO.SaveFile, G.REPORT, table.concat(out, "\n") .. "\n")
end

function G.note(text)
    G.lines[#G.lines + 1] = "[" .. clock() .. "] " .. text
    while #G.lines > G.KEEP_LINES do table.remove(G.lines, 1) end
    G.write()
end

---------------------------------------------------------------------------
-- The guard
---------------------------------------------------------------------------
local function killText(who, k)
    return name(who) .. " killed " .. k.victim .. (k.spell and (" with " .. k.spell) or "")
end

-- KilledBy(defender, attack owner, attacker, story action)
function G.onKilledBy(victim, owner, attacker, sid)
    if not G.enabled() then return end
    -- whose kill: the attacker itself (a summon acts on its own turn) or the attack's owner (the caster)
    local cands = {}
    if real(attacker) then cands[#cands + 1] = attacker end
    if real(owner) and not (real(attacker) and guidOf(owner) == guidOf(attacker)) then cands[#cands + 1] = owner end
    if #cands == 0 then return end
    local who, ending = nil, false
    for _, c in ipairs(cands) do
        local active, e = G.turnOf(c)
        if active then who, ending = c, e break end
    end
    local spell = sid ~= nil and G.spells[str(sid)] or nil
    if not who then
        local c = real(owner) and owner or attacker
        if not G.playerControls(c) then
            G.note("KEPT   " .. killText(c, { victim = name(victim), spell = spell }) .. " - not during its own turn")
        end
        return
    end
    if G.playerControls(who) then return end
    local key = guidOf(who)
    local k = { victim = name(victim), spell = spell }
    G.killed[key] = k
    if G.ended[key] or ending then return end   -- a second kill by the same action, or the turn is already ending
    if skynetHolds(who) then
        G.note("WAIT   " .. killText(who, k) .. " - Skynet is still playing this turn; it ends the turn instead of handing the leftover movement to the base game AI")
        return
    end
    local res, why = onlyMovementLeft(who)
    if not res then
        G.note("KEPT   " .. killText(who, k) .. " - " .. why)
        return
    end
    G.ended[key] = true
    local ok, err = pcall(Osi.EndTurn, who)
    if ok then G.count = G.count + 1 end
    local line = (ok and "ENDED  " or "FAILED ") .. killText(who, k) .. " - " .. res .. "; " ..
        (ok and "turn ended right after the kill (the base game AI was playing it)" or ("Osi.EndTurn failed: " .. str(err)))
    G.note(line)
    say(line)
    -- the turn trace, when it is recording this turn ("END TURN" makes it write to disk at once)
    if SkynetTrace and SkynetTrace.line then pcall(SkynetTrace.line, "  END TURN (kill guard): " .. line) end
end

-- Asked by SkynetFC.handBack when Skynet is about to hand the rest of a turn to the base game AI. Returns the reason to
-- end the turn instead (Skynet ends it), or nil to hand it back as usual.
function G.endInsteadOfHandBack(who)
    if not G.enabled() then return nil end
    local key = guidOf(who)
    local k = G.killed[key]
    if not k or G.ended[key] then return nil end
    local active, ending = G.turnOf(who)
    if active == false or ending then return nil end
    local res, why = onlyMovementLeft(who)
    if not res then
        G.note("KEPT   " .. killText(who, k) .. " - Skynet's actions are done and it can still act (" .. why .. "): the base game AI gets the rest as usual")
        return nil
    end
    G.ended[key] = true
    G.count = G.count + 1
    local line = "ENDED  " .. killText(who, k) .. " - " .. res .. "; Skynet's actions are done: turn ended instead of handing the movement to the base game AI"
    G.note(line)
    say(line)
    return "kill guard: it killed " .. k.victim .. " this turn and has only movement left (" .. res .. ")"
end

---------------------------------------------------------------------------
-- Hooks
---------------------------------------------------------------------------
local function listen(event, arity, fn)
    local ok, err = pcall(Ext.Osiris.RegisterListener, event, arity, "after", function(...)
        local okF, errF = pcall(fn, ...)
        if not okF then say("error in " .. event .. ": " .. str(errF)) end
    end)
    if not ok then say("could not listen to " .. event .. ": " .. str(err)) end
end

local function rememberSpell(sid, spell)
    if sid == nil or not G.enabled() then return end
    if G.nSpells >= 400 then G.spells, G.nSpells = {}, 0 end
    G.spells[str(sid)] = str(spell)
    G.nSpells = G.nSpells + 1
end

local function turnOver(who)
    local key = guidOf(who)
    G.killed[key], G.ended[key] = nil, nil
end

listen("KilledBy", 4, G.onKilledBy)
listen("UsingSpell", 5, function(_, spell, _, _, sid) rememberSpell(sid, spell) end)
listen("UsingSpellOnTarget", 6, function(_, _, spell, _, _, sid) rememberSpell(sid, spell) end)
listen("CastSpell", 5, function(_, spell, _, _, sid) rememberSpell(sid, spell) end)
listen("TurnStarted", 1, turnOver)
listen("TurnEnded", 1, turnOver)
listen("LevelGameplayStarted", 2, function()
    G.mcmAt = -1e9
    if G.enabled() then
        say("on - a turn ends right after the character's kill when only movement is left (Script Extender/" .. G.REPORT .. ")")
    end
end)

pcall(function()
    Ext.Events.GameStateChanged:Subscribe(function(e)
        local to = str(e and e.ToState)
        if to:find("Unload") or to:find("Load") or to:find("Menu") then
            G.killed, G.ended, G.spells, G.nSpells = {}, {}, {}, 0
        end
    end)
end)

-- MCM: switching it applies at once
local function onMcm(payload)
    if type(payload) ~= "table" then return end
    if str(payload.modUUID or payload.modGUID or "") ~= MOD_UUID or str(payload.settingId or "") ~= G.SETTING then return end
    local v = payload.value
    if v == nil then
        local ok, mv = pcall(function() return Mods.BG3MCM.MCMAPI:GetSettingValue(G.SETTING, MOD_UUID) end)
        v = ok and mv
    end
    G.mcm, G.mcmAt = (v == true), now()
    say("switched " .. (G.mcm and "ON" or "OFF") .. " in MCM" ..
        (G.override ~= nil and (" (the console's '" .. (G.override and "on" or "off") .. "' still applies this session)") or ""))
    G.write()
end
pcall(function()
    local events = Ext.ModEvents and Ext.ModEvents.BG3MCM
    if not events then return end
    for _, n in ipairs({ "MCM_Setting_Saved", "MCM_Setting_Reset" }) do
        if events[n] then events[n]:Subscribe(onMcm) end
    end
end)

pcall(Ext.RegisterConsoleCommand, "skynet_killguard", function(_, arg)
    local a = string.lower(str(arg or ""))
    if a == "on" then G.override = true
    elseif a == "off" then G.override = false
    elseif a == "mcm" then G.override = nil end
    G.mcmAt = -1e9
    local on = G.enabled()
    say(string.format("%s (%s); MCM setting: %s; turns ended this session: %d; details in Script Extender/%s",
        on and "ON" or "OFF", G.override ~= nil and "console, this session only" or "following MCM",
        G.mcm and "on" or "off", G.count, G.REPORT))
    G.write()
end)

return G
