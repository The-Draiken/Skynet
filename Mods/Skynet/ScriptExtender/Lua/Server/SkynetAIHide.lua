-- PASS #71: hide spells the base game AI cannot handle from it; Skynet still casts them (it uses spells directly and
-- ignores a spell's AI flags).
--
-- Why (Grove raid, 2026-11-27): Wyll's turn froze and crashed the game even while Skynet played it - Skynet only
-- swaps the archetype, the engine's own AI planner still works out the turn. Two dumps showed that planner running
-- out of memory scoring Target_Command_Container; halving tests over his 42 spells, done in the console with
--     local st = Ext.Stats.Get(name); st.AIFlags = "CanNotUse"; st:Sync()
-- proved it (the game survived with the container hidden from the AI, and only then).
--
-- PASS #72 (the first version did not work in game - it reported 27,636 spells hidden and the game still crashed):
--   * it wrote the spell's existing flags plus CanNotUse as one "A;B" string and never read the value back. Now it
--     writes exactly what the console tests proved ("CanNotUse" on its own; the spell's own flags are kept for
--     restoring), reads it back, and counts a spell as hidden only when CanNotUse is really there;
--   * 27,636 spells in one go froze the game for ~35 s: the risk list goes first, the rest in batches across frames;
--   * every TurnStarted re-checks the acting character's own spells (Skynet.lua onTurnStarted calls ensureFor), so a
--     listed spell that is not hidden at that moment is hidden there and then, and the turn trace says so;
--   * Script Extender/Skynet/ai_hide.txt says what was hidden, what was verified and what failed.
--
-- MCM (General Settings):
--   HideAIRiskSpells    (on)  - every spell What Caused the Crash flags in Script Extender/WhatCausedTheCrash/ai_risk.json
--   HideModEditedSpells (off) - every spell a mod added or changed (the same file lists them). Strong: base-game-AI
--                               characters (anyone Skynet does not play, or the rest of a turn Skynet hands back) are
--                               left with the game's own unchanged spells only.
--   HideExtraordinarySpells (on, PASS #107) - the Rest System's three penalty spells (Heroic Action Surge, Hyper
--                               Focus, Dig Deeper): only Skynet casts them, under its own rule. Needs no scan.
-- AIFlags belong to the spell, not the character, so a hidden spell is hidden from the base game AI for everyone who
-- has it. Applied when each level starts (after WCC's scan); a spell no longer wanted hidden gets its own flags back at
-- the next level start. Console (server): !skynet_aihide (apply now), !skynet_aihide_check <spell> (show its flags).

SkynetAIHide = SkynetAIHide or {}
local H = SkynetAIHide
local MOD_UUID = "e883778e-f8ae-9d7c-aa01-e738c7fb1040"
local FILE = "WhatCausedTheCrash/ai_risk.json"
local REPORT = "skynet/ai_hide.txt"
local BATCH = 400
H.original = H.original or {}   -- spell -> its AIFlags (as a list) before Skynet touched it, this session
H.hidden = H.hidden or {}       -- spell -> why (verified CanNotUse)
H.want = H.want or {}           -- spell -> why, the current wish list
H.failed = H.failed or {}       -- spell -> why it could not be hidden
H.run = 0

local function str(v) local ok, r = pcall(tostring, v) return ok and r or "?" end
local function say(msg) pcall(Ext.Utils.Print, "[Skynet] AI HIDE: " .. msg) end
local function now() local ok, t = pcall(Ext.Utils.MonotonicTime) return ok and tonumber(t) or 0 end
local function setting(id, default)
    local ok, v = pcall(function() return Mods.BG3MCM.MCMAPI:GetSettingValue(id, MOD_UUID) end)
    if ok and v ~= nil then return v end
    return default
end

-- AIFlags read back as a list of names or a string, depending on the Script Extender version.
local function flagList(v)
    local out = {}
    if type(v) == "table" or type(v) == "userdata" then
        pcall(function() for _, f in pairs(v) do out[#out + 1] = str(f) end end)
    elseif v ~= nil then
        for f in str(v):gmatch("[^;%s,]+") do out[#out + 1] = f end
    end
    return out
end
local function has(list, name) for _, f in ipairs(list) do if f == name then return true end end return false end
local function readFlags(stat)
    local ok, v = pcall(function() return stat.AIFlags end)
    if not ok then return nil end
    return flagList(v)
end

-- PASS #107 (user, 2026-12-12: NPCs use Heroic Action Surge "far too soon... could Skynet hide heroic action surge
-- from the base game AI"; then "All three"): the Rest System gives every humanoid NPC Heroic Action Surge, Hyper Focus
-- and Dig Deeper, and each makes the caster sick for 3 turns from its next turn (Slimy Doom, Blinding Sickness, Flesh
-- Rot). Skynet casts them only under its own rule (Skynet_ExtraordinaryAllowed, PASS #56/#90); the base game AI had no
-- such rule: in the Grove raid Skynet held Heroic Action Surge on Wyll's, Zevlor's and Remira's turns (their side at
-- 89-96% HP), then the base game AI cast it for Barth (full HP, and he did nothing with the extra action) and Aradin
-- (his first turn, his side winning) once Skynet had handed their turns back. Now the base game AI never sees them
-- (MCM HideExtraordinarySpells, on). Skynet still casts them: it takes its spells from the spell book, never from
-- AIFlags, and casts with Osi.UseSpell, which vanilla's own story uses on spells whose AIFlags are CanNotUse (Halsin's
-- Shout_WildShape_Dismiss, Shout_Hide, the skeletal dragon's Supernova).
--   * the spells: the three below, plus any spell whose name holds one of them (another mod's copy - Skynet's rule
--     matches names the same way), caught in the acting character's spell book at turn start (ensureFor);
--   * no scan needed, so they are hidden as the level starts (hideRationedNow), not 1.5 s later: a save made during
--     an NPC's turn resumes that turn with no TurnStarted, straight into the base game AI;
--   * switching it off gives them their own flags back at once (apply, like the other two options).
H.RATIONED = { "Shout_HeroicActionSurge", "Shout_HyperFocus", "Shout_DigDeeper" }
H.RATIONED_KEYS = { "heroicactionsurge", "hyperfocus", "digdeeper" }
H.RATIONED_WHY = "Rest System penalty spell - only Skynet casts it, when its own rule allows"
function H.isRationed(spell)
    local s = string.lower(str(spell))
    for _, k in ipairs(H.RATIONED_KEYS) do
        if s:find(k, 1, true) then return true end
    end
    return false
end
function H.rationOn() return setting("HideExtraordinarySpells", true) ~= false end

-- Returns ok, what-happened.
function H.hide(spell, why)
    local okS, stat = pcall(Ext.Stats.Get, spell)
    if not okS or not stat then return false, "no such spell" end
    local cur = readFlags(stat)
    if cur == nil then return false, "its AIFlags cannot be read" end
    if has(cur, "CanNotUse") then
        H.hidden[spell] = why
        return true, "already hidden"
    end
    if H.original[spell] == nil then H.original[spell] = cur end
    -- exactly what the console tests did. (PASS #75: no list fallback - Script Extender refuses one: "Cannot use table
    -- value for stat property AIFlags of type AIFlags!")
    local tries = { function() stat.AIFlags = "CanNotUse" end }
    local lastErr = nil
    for _, try in ipairs(tries) do
        local okW, err = pcall(try)
        if okW then
            pcall(function() stat:Sync() end)
            local back = readFlags(stat)
            if back and has(back, "CanNotUse") then
                H.hidden[spell] = why
                H.failed[spell] = nil
                return true, "hidden"
            end
            lastErr = "set, but it reads back as [" .. table.concat(back or {}, ";") .. "]"
        else
            lastErr = str(err)
        end
    end
    H.failed[spell] = lastErr
    return false, lastErr
end

function H.restore(spell)
    local orig = H.original[spell]
    H.hidden[spell] = nil
    if orig == nil then return end
    local ok, stat = pcall(Ext.Stats.Get, spell)
    if not (ok and stat) then return end
    -- PASS #75: text only (Script Extender refuses a list for AIFlags). The spell's own flags as one ";" value - or
    -- "" for none; if a combined value does not read back, its first flag at least.
    local function readsBack()
        local back = readFlags(stat) or {}
        if has(back, "CanNotUse") and not has(orig, "CanNotUse") then return false end
        for _, f in ipairs(orig) do if not has(back, f) then return false end end
        return true
    end
    local done = pcall(function() stat.AIFlags = table.concat(orig, ";") end) and readsBack()
    if not done and #orig > 1 then done = pcall(function() stat.AIFlags = orig[1] end) end
    pcall(function() stat:Sync() end)
    if not done then H.failed[spell] = "could not give its own AI flags back (now [" .. table.concat(readFlags(stat) or {}, ";") .. "])" end
end

local function readRisk()
    -- fresh from What Caused the Crash when it is loaded, else its last file
    local okW, data = pcall(function()
        local wcc = Mods and Mods.What_Caused_the_Crash and Mods.What_Caused_the_Crash.WCC
        return wcc and wcc.AIRiskLast and wcc.AIRiskLast()
    end)
    if okW and type(data) == "table" then return data, "What Caused the Crash" end
    local ok, raw = pcall(Ext.IO.LoadFile, FILE)
    if ok and raw and raw ~= "" then
        local okP, t = pcall(Ext.Json.Parse, raw)
        if okP and type(t) == "table" then return t, FILE end
    end
    return nil, nil
end

local function writeReport(st)
    local lines = {
        "SKYNET - spells hidden from the base game AI (Skynet still casts them)",
        string.format("Run %d (%s). Risk list: %s. Every mod-edited spell: %s. Rest System penalty spells: %s. List from: %s.", st.run, str(st.why),
            st.wantRisk and "on" or "off", st.wantEdited and "on" or "off", st.wantRationed and "on" or "off",
            str(st.source or "nowhere - What Caused the Crash has not scanned yet")),
        string.format("Wanted hidden: %d. Hidden and checked (CanNotUse reads back): %d. Failed: %d. Given back: %d.%s",
            st.wanted, st.hid, st.failedN, st.restored, st.done and string.format(" Took %.1f s.", (now() - st.t0) / 1000) or " Still working through the rest..."),
        "",
    }
    -- PASS #107
    lines[#lines + 1] = "REST SYSTEM PENALTY SPELLS (only Skynet casts them, when its own rule allows):"
    if st.wantRationed then
        for _, s in ipairs(st.rationedNames) do
            lines[#lines + 1] = string.format("  %-45s %s", s, H.hidden[s] and "hidden" or ("NOT hidden - " .. str(H.failed[s] or "not reached yet")))
        end
        for _, s in ipairs(st.rationedAbsent) do
            lines[#lines + 1] = string.format("  %-45s %s", s, "not in this game (is the Rest System loaded?)")
        end
    else
        for _, s in ipairs(H.RATIONED) do
            lines[#lines + 1] = string.format("  %-45s %s", s, H.hidden[s] and ("switched off, hidden all the same - " .. str(H.hidden[s]))
                or "switched off - the base game AI may use it")
        end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "RISK LIST (What Caused the Crash flagged these):"
    for _, s in ipairs(st.riskNames) do
        lines[#lines + 1] = string.format("  %-45s %s", s, H.hidden[s] and "hidden" or ("NOT hidden - " .. str(H.failed[s] or "not reached yet")))
    end
    local nf = 0
    for s, why in pairs(H.failed) do
        if nf == 0 then lines[#lines + 1] = "" lines[#lines + 1] = "FAILED (first 50):" end
        nf = nf + 1
        if nf <= 50 then lines[#lines + 1] = "  " .. s .. ": " .. str(why) end
    end
    pcall(Ext.IO.SaveFile, REPORT, table.concat(lines, "\n"))
end

function H.apply(why)
    H.run = H.run + 1
    local run = H.run
    local st = { run = run, why = why, t0 = now(), wantRisk = setting("HideAIRiskSpells", true) ~= false,
                 wantEdited = setting("HideModEditedSpells", false) == true, hid = 0, failedN = 0, restored = 0,
                 riskNames = {}, wanted = 0 }
    local data, source = readRisk()
    st.source = source
    -- PASS #74 (reported live: switching "Hide every mod-edited spell" on hid "0 of 0"): What Caused the Crash only
    -- lists mod-edited spells when this option is already on as it scans (the list is 27,000 names, and reading which
    -- mod changed every spell is the heavy part). So when the option is on and the list has no mod-edited names,
    -- ask it to scan again now; when that scan finishes it calls apply again with the names.
    if st.wantEdited and not (data and data.editedChecked == true) then
        local asked = pcall(function()
            local wcc = Mods and Mods.What_Caused_the_Crash and Mods.What_Caused_the_Crash.WCC
            if not (wcc and wcc.AIRiskScan) then error("What Caused the Crash is not loaded") end
            if H.askedScanAt and now() - H.askedScanAt < 60000 then return end   -- one request a minute
            H.askedScanAt = now()
            wcc.AIRiskScan("Skynet needs the mod-edited list", 0)
        end)
        st.waitingForEdited = asked
        say(asked and "the list has no mod-edited spells yet - asked What Caused the Crash to scan for them; they will be hidden when it finishes (a few seconds, then about a minute in small batches)"
            or "the list has no mod-edited spells and What Caused the Crash is not loaded to make one - only the risk list can be hidden")
    end
    local want, order = {}, {}
    -- PASS #107: the Rest System's penalty spells first, list or no list - they go with the quick part below. A copy
    -- ensureFor caught at a turn start (in H.hidden by now) stays hidden too.
    st.wantRationed = H.rationOn()
    st.rationedNames, st.rationedAbsent = {}, {}
    if st.wantRationed then
        local names = {}
        for _, s in ipairs(H.RATIONED) do names[#names + 1] = s end
        for s in pairs(H.hidden) do if H.isRationed(s) then names[#names + 1] = s end end
        for _, s in ipairs(names) do
            if not want[s] then
                local okS, stat = pcall(Ext.Stats.Get, s)
                if okS and stat then
                    want[s] = H.RATIONED_WHY; order[#order + 1] = s; st.rationedNames[#st.rationedNames + 1] = s
                else
                    st.rationedAbsent[#st.rationedAbsent + 1] = s
                end
            end
        end
    end
    if data then
        if st.wantRisk then
            for _, s in ipairs(data.flagged or {}) do
                s = str(s)
                if not want[s] then want[s] = "flagged by What Caused the Crash"; order[#order + 1] = s; st.riskNames[#st.riskNames + 1] = s end
            end
        end
        if st.wantEdited then
            for _, s in ipairs(data.edited or {}) do
                s = str(s)
                if not want[s] then want[s] = "changed by a mod"; order[#order + 1] = s end
            end
        end
    end
    H.want = want
    st.wanted = #order
    -- PASS #73: spells to give back. The risk ones at once (a few dozen); a big mod-edited batch slowly, like hiding.
    local giveBack = {}
    for spell in pairs(H.hidden) do
        if not want[spell] then giveBack[#giveBack + 1] = spell end
    end

    -- PASS #73 (reported live: with "every mod-edited spell" on, the game crashed while loading, ~5 s after the level
    -- started, partway through 27,636 spells changed in batches of 400 every frame). Now:
    --   * the risk list (a few dozen spells) is still done right away - it has to be in place before the first turn;
    --   * the mod-edited spells start only once loading has settled (EDITED_SETTLE_MS after the level starts; 1 s
    --     after an MCM change or the console) and go EDITED_BATCH at a time, EDITED_GAP_MS apart;
    --   * switching either option in MCM applies it straight away, no reload needed (MCM_Setting_Saved below).
    local nQuick = #st.rationedNames + #st.riskNames   -- PASS #107: the penalty spells lead the quick part
    local i, g = 0, 0
    local step
    local function finish()
        st.done = true
        writeReport(st)
        local msg
        -- PASS #107: the penalty spells are hidden with or without What Caused the Crash's list
        local ratHidden = 0
        for _, s in ipairs(st.rationedNames) do if H.hidden[s] then ratHidden = ratHidden + 1 end end
        local rat = st.wantRationed and string.format("Rest System penalty spells %d of %d", ratHidden, #st.rationedNames)
            or "Rest System penalty spells off"
        if not data then
            msg = string.format("no list from What Caused the Crash yet (%s) - no risk spells hidden; %s%s%s - see Script Extender/%s",
                FILE, rat, st.failedN > 0 and string.format("; %d FAILED", st.failedN) or "",
                st.restored > 0 and string.format("; %d given back", st.restored) or "", REPORT)
        else
            local riskHidden = 0
            for _, s in ipairs(st.riskNames) do if H.hidden[s] then riskHidden = riskHidden + 1 end end
            msg = string.format("%d of %d spell(s) hidden and checked (risk list %s: %d of %d; mod-edited %s; %s)%s%s - see Script Extender/%s",
                st.hid, st.wanted, st.wantRisk and "on" or "off", riskHidden, #st.riskNames, st.wantEdited and "on" or "off", rat,
                st.failedN > 0 and string.format("; %d FAILED", st.failedN) or "",
                st.restored > 0 and string.format("; %d given back", st.restored) or "", REPORT)
        end
        say(msg .. " [" .. str(why) .. "]")
        if SkynetTrace and SkynetTrace.line then pcall(SkynetTrace.line, "AI HIDE: " .. msg) end
    end
    step = function()
        if run ~= H.run then return end                -- a newer apply took over
        -- 1) the Rest System's penalty spells (PASS #107) and the risk list, all of it now
        while i < nQuick do
            i = i + 1
            local ok = H.hide(order[i], want[order[i]])
            if ok then st.hid = st.hid + 1 else st.failedN = st.failedN + 1 end
        end
        -- 2) give back, slowly when it is a big batch
        if g < #giveBack then
            local stop = math.min(#giveBack, g + ((#giveBack <= BATCH) and BATCH or H.EDITED_BATCH))
            while g < stop do g = g + 1; H.restore(giveBack[g]); st.restored = st.restored + 1 end
            if g < #giveBack then
                writeReport(st)
                pcall(Ext.Timer.WaitFor, H.EDITED_GAP_MS, step)
                return
            end
        end
        -- 3) the mod-edited spells: after loading has settled, a small batch at a time
        if i < #order then
            if not st.editedStarted then
                st.editedStarted = true
                writeReport(st)
                local wait = (why == "level started") and H.EDITED_SETTLE_MS or 1000
                say(string.format("risk list done (%d); %d mod-edited spell(s) follow in %d s, %d every %.2f s",
                    nQuick, #order - nQuick, wait // 1000, H.EDITED_BATCH, H.EDITED_GAP_MS / 1000))
                pcall(Ext.Timer.WaitFor, wait, step)
                return
            end
            local stop = math.min(#order, i + H.EDITED_BATCH)
            while i < stop do
                i = i + 1
                local ok = H.hide(order[i], want[order[i]])
                if ok then st.hid = st.hid + 1 else st.failedN = st.failedN + 1 end
            end
            if i < #order then
                if i % (H.EDITED_BATCH * 20) < H.EDITED_BATCH then writeReport(st) end
                pcall(Ext.Timer.WaitFor, H.EDITED_GAP_MS, step)
                return
            end
        end
        finish()
    end
    step()
    return st
end

H.EDITED_BATCH = 100        -- mod-edited spells changed per step
H.EDITED_GAP_MS = 250       -- between steps (27,636 spells take about 70 s)
H.EDITED_SETTLE_MS = 15000  -- after the level starts, before the first mod-edited spell is touched

-- Called by Skynet.lua at every TurnStarted, before anything else: the acting character's own listed spells must be
-- hidden before the engine's AI starts on the turn. Returns the names it had to hide now (normally none).
function H.ensureFor(character)
    local ration = H.rationOn()   -- PASS #107
    if next(H.want) == nil and not ration then return nil end
    local okE, book = pcall(function() return Ext.Entity.Get(character).SpellBook.Spells end)
    if not okE or not book then return nil end
    local fixed, failed = {}, {}
    pcall(function()
        for _, sp in pairs(book) do
            local id = str(sp.Id and sp.Id.OriginatorPrototype or "")
            -- PASS #107: a Rest System penalty spell not on the list yet (another mod's copy, met here first)
            if ration and id ~= "" and not H.want[id] and H.isRationed(id) then H.want[id] = H.RATIONED_WHY end
            if id ~= "" and H.want[id] and not H.hidden[id] then
                local ok, what = H.hide(id, H.want[id])
                if ok then fixed[#fixed + 1] = id else failed[#failed + 1] = id .. " (" .. str(what) .. ")" end
            end
        end
    end)
    if (#fixed > 0 or #failed > 0) and SkynetTrace and SkynetTrace.line then
        pcall(SkynetTrace.line, "AI HIDE at turn start for " .. str(character):sub(1, 40) .. ": " ..
            (#fixed > 0 and ("hid " .. table.concat(fixed, ", ")) or "") ..
            (#failed > 0 and ((#fixed > 0 and "; " or "") .. "COULD NOT HIDE " .. table.concat(failed, ", ")) or ""))
    end
    return fixed
end

-- PASS #107: the Rest System's penalty spells as the level starts, before anyone's turn (apply follows 1.5 s later
-- and keeps them). Returns how many are hidden.
function H.hideRationedNow()
    if not H.rationOn() then return 0 end
    local n = 0
    for _, s in ipairs(H.RATIONED) do
        local okS, stat = pcall(Ext.Stats.Get, s)
        if okS and stat then
            H.want[s] = H.want[s] or H.RATIONED_WHY
            if H.hide(s, H.want[s]) then n = n + 1 end
        end
    end
    return n
end

pcall(Ext.Osiris.RegisterListener, "LevelGameplayStarted", 2, "after", function()
    -- after What Caused the Crash's own scan (it runs at SessionLoaded and, failing that, at this event)
    pcall(Ext.Timer.WaitFor, 1500, function() pcall(H.apply, "level started") end)
end)
Ext.RegisterConsoleCommand("skynet_aihide", function() pcall(H.apply, "console") end)

-- PASS #73: switching either option in MCM applies it straight away (no reload needed). Only once a level is running:
-- during loading the level-start pass above takes care of it.
H.levelRunning = H.levelRunning or false
pcall(Ext.Osiris.RegisterListener, "LevelGameplayStarted", 2, "before", function()
    H.levelRunning = true
    pcall(H.hideRationedNow)   -- PASS #107
end)
pcall(function()
    Ext.Events.GameStateChanged:Subscribe(function(e)
        local to = str(e and e.ToState)
        if to:find("Unload") or to:find("Load") or to:find("Menu") then H.levelRunning = false end
    end)
end)
local function onMcm(payload)
    if type(payload) ~= "table" then return end
    local mod = str(payload.modUUID or payload.modGUID or "")
    local id = str(payload.settingId or "")
    if mod ~= MOD_UUID or (id ~= "HideAIRiskSpells" and id ~= "HideModEditedSpells"
        and id ~= "HideExtraordinarySpells") then return end   -- PASS #107: the third option
    if not H.levelRunning then return end
    pcall(Ext.Timer.WaitFor, 200, function() pcall(H.apply, "MCM: " .. id .. " switched") end)
end
pcall(function()
    local events = Ext.ModEvents and Ext.ModEvents.BG3MCM
    if not events then return end
    for _, name in ipairs({ "MCM_Setting_Saved", "MCM_Setting_Reset" }) do
        if events[name] then events[name]:Subscribe(onMcm) end
    end
end)
Ext.RegisterConsoleCommand("skynet_aihide_check", function(_, spell)
    local ok, stat = pcall(Ext.Stats.Get, str(spell))
    if not ok or not stat then say("no spell called " .. str(spell)) return end
    say(str(spell) .. " AIFlags = [" .. table.concat(readFlags(stat) or { "unreadable" }, ";") .. "]" ..
        (H.hidden[str(spell)] and " (hidden by Skynet)" or "") .. (H.failed[str(spell)] and (" (failed: " .. H.failed[str(spell)] .. ")") or ""))
end)
