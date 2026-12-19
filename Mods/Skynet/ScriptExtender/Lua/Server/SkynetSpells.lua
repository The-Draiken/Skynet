-- SkynetSpells (PASS #92): reads what a spell really does from its stat data, for ANY spell (base game or mod).
--
-- Why: Skynet judged spells by their names and their VerbalIntent tag. That left whole kits unused or misused:
-- Zevlor stood idle when no enemy was in reach although he could have buffed an ally, Wyll's long spell list was
-- cut at 20 entries in book order, and nothing knew whether a spell slot was left. This file reads the spell's own
-- data instead (the same stat format every mod uses, so mod spells are read the same way):
--   damage dice (TooltipDamageList / DealDamage), healing (RegainHitPoints), the statuses it applies and what
--   those statuses do (their Boosts / StatusType / StatusGroups), who it may target (TargetConditions), its
--   costs (UseCosts: action, bonus action, spell slot, rage, ki...), concentration, area, container children.
--
-- What Skynet.lua uses it for (every call there is guarded with `if SkynetSpells then`):
--   * read(spellId)       a cached profile: role attack/control/heal/buff/selfbuff/summon/move/other, support
--   * isSupport(spellId)  "heal" or "buff" only on clear evidence (heals HP / grants a combat boost, no damage,
--                         no harmful status, not enemy-only) - these are never aimed at someone being fought
--   * rankValue(spellId)  for ordering the spell list (useful spells make the 20-spell cap)
--   * canPay(caster, id)  false when the caster has that resource (spell slots, rage...) and not enough of it,
--                         or for an apcs_RestSystem arrow shot when it has no arrows (PASS #101)
--   * noteQueued / onCast forced casts (Osi.UseSpell) don't spend spell slots or class resources: when the
--                         engine didn't take one after the cast resolved, it is taken here
-- Diagnostics: every spell read during play is written to Script Extender\skynet\spell_reads.txt.
--
-- Skynet.lua is at its 200-local limit, which is why this is a separate file (it is loaded before Skynet.lua).

SkynetSpells = SkynetSpells or {}
local S = SkynetSpells

S.cache = {}        -- spellId -> profile
S.statusCache = {}  -- status name -> { good = n, bad = n, control = bool }
S.resNames = {}     -- action resource guid -> name
S.turn = {}         -- caster key -> { bonus = n, action = n } casts Skynet queued this turn
S.pending = {}      -- caster key -> list of { spell, costs, totals, adjAt, t }
S.adjust = {}       -- caster key -> { [resource kind] = units Skynet took itself }
S.dumpLines = {}
S.dumpSeen = {}
S.DUMP_FILE = "skynet/spell_reads.txt"
S.SETTLE_MS = 1500
S.PENDING_MAX_MS = 30000

local GUID_PAT = "(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$"
local function key(id)
  local s = tostring(id or "")
  return (s:match(GUID_PAT) or s):lower()
end
S.key = key

local function say(msg)
  local line = "[Skynet] " .. tostring(msg)
  if Ext and Ext.Utils and Ext.Utils.Print then pcall(Ext.Utils.Print, line) else print(line) end
end

local function nowMs()
  local ok, t = pcall(function() return Ext.Utils.MonotonicTime() end)
  return ok and tonumber(t) or 0
end

local function field(obj, name)
  local ok, v = pcall(function() return obj[name] end)
  if ok then return v end
  return nil
end

-- a stat value as text: strings as they are, string lists joined with ";" (functor lists give "")
local function text(v)
  if v == nil then return "" end
  if type(v) == "string" then return v end
  local parts = {}
  pcall(function() for _, x in pairs(v) do if type(x) == "string" then parts[#parts + 1] = x end end end)
  return table.concat(parts, ";")
end

-- every "Name(...)" call in a string, with nested brackets kept: calls("DealDamage(LevelMapValue(D8),Cold)", "DealDamage")
-- -> { "LevelMapValue(D8),Cold" }
local function calls(str, name)
  local out, s, i, pat = {}, tostring(str or ""), 1, name .. "("
  while true do
    local a = s:find(pat, i, true)
    if not a then break end
    local j, depth = a + #pat, 1
    local start = j
    while j <= #s and depth > 0 do
      local c = s:sub(j, j)
      if c == "(" then depth = depth + 1 elseif c == ")" then depth = depth - 1 end
      j = j + 1
    end
    out[#out + 1] = s:sub(start, j - 2)
    i = j
  end
  return out
end
S.calls = calls

-- top-level comma split: "max(1, 1d4), Fire" -> { "max(1, 1d4)", "Fire" }
local function args(str)
  local out, depth, cur = {}, 0, {}
  for c in tostring(str or ""):gmatch(".") do
    if c == "(" then depth = depth + 1 elseif c == ")" then depth = depth - 1 end
    if c == "," and depth == 0 then
      out[#out + 1] = (table.concat(cur):gsub("^%s+", ""):gsub("%s+$", ""))
      cur = {}
    else
      cur[#cur + 1] = c
    end
  end
  out[#out + 1] = (table.concat(cur):gsub("^%s+", ""):gsub("%s+$", ""))
  return out
end
S.args = args

-- Average of a damage/heal expression. "2d6+3" -> 10, "LevelMapValue(D8Cantrip)" -> 4.5 (one die),
-- "1d4+SpellCastingAbilityModifier" -> 5.5 (a modifier counts +3), "MainMeleeWeapon" -> 6.5 (a weapon), else 0.
function S.diceMean(expr)
  local e = tostring(expr or "")
  local total, found = 0, false
  for n, m in e:gmatch("(%d*)[dD](%d+)") do
    local count, sides = tonumber(n) or 1, tonumber(m) or 0
    if sides > 0 then total = total + count * (sides + 1) / 2; found = true end
  end
  local rest = e:gsub("%d*[dD]%d+", "")
  for sign, k in rest:gmatch("([%+%-])%s*(%d+)") do
    total = total + (sign == "-" and -1 or 1) * (tonumber(k) or 0); found = true
  end
  local whole = tonumber(e:match("^%s*(%d+)%s*$"))
  if whole then total, found = total + whole, true end
  local lower = e:lower()
  if lower:find("modifier", 1, true) then total = total + 3; found = true end
  if not found and lower:find("weapon", 1, true) then total, found = 6.5, true end
  if not found and lower:find("unarmed", 1, true) then total, found = 2.5, true end
  return found and math.max(0, total) or 0
end

-- damage of one DealDamage(...) argument: a formula with no dice (Level, MaxHP/4) still counts as some damage
function S.damageMean(expr)
  local m = S.diceMean(expr)
  if m == 0 and tostring(expr or ""):find("%w") then m = 5 end
  return m
end

-- ---------------------------------------------------------------------------------------------------------------
-- Statuses: what does a status do to whoever has it?

local CONTROL_TYPES = { INCAPACITATED = true, KNOCKED_DOWN = true, FEAR = true, POLYMORPHED = true, SLEEPING = true }
local CONTROL_GROUPS = { "sg_incapacitated", "sg_restrained", "sg_frightened", "sg_charmed", "sg_blinded", "sg_stunned",
  "sg_paralyzed", "sg_prone", "sg_sleeping", "sg_poisoned", "sg_fear", "sg_petrified", "sg_taunted", "sg_mad",
  "sg_confused", "sg_silenced" }
-- combat boosts (good when positive) and harmful ones
local GOOD_BOOSTS = { ac = true, rollbonus = true, temporaryhp = true, damagebonus = true, charweapondamage = true,
  characterweapondamage = true, weapondamage = true, increasemaxhp = true, actionresource = true, spellsavedc = true,
  statusimmunity = true, reroll = true, minimumrollresult = true, criticalhit = true, weaponenchantment = true,
  advantage = true, resistance = true, savingthrowbonus = true, attackbonus = true, ability = true,
  acoverrideformula = true, abilityoverrideminimum = true, invulnerable = true }
local BAD_BOOSTS = { disadvantage = true, actionresourceblock = true, actionresourcemultiplier = true,
  blockspellcast = true, blockverbalcomponent = true, blocksomaticcomponent = true, halveweapondamage = true,
  movementspeedlimit = true, cannotharmcausingentity = true, abilityfailedsavingthrow = true, damagetakenbonus = true,
  blockregainhp = true, cannotharmcauseentity = true, factionoverride = true, aiarchetypeoverride = true }
-- these only help outside a fight (skill checks, jumping...) and don't count as a combat buff
local NONCOMBAT_ARG = { skillcheck = true, rawability = true, ability = true, abilitycheck = true }

-- { good = n, bad = n, control = bool } for a status (cached). Unknown statuses read as all zero.
function S.statusEffect(name)
  local id = tostring(name or "")
  local cached = S.statusCache[id]
  if cached then return cached end
  local r = { good = 0, bad = 0, control = false }
  pcall(function()
    local st = Ext.Stats.Get(id)
    if not st then return end
    local stype = tostring(field(st, "StatusType") or ""):upper()
    if CONTROL_TYPES[stype] then r.control = true end
    local groups = text(field(st, "StatusGroups")):lower()
    for _, g in ipairs(CONTROL_GROUPS) do
      if groups:find(g, 1, true) then r.control = true break end
    end
    for entry in text(field(st, "Boosts")):gmatch("[^;]+") do
      local trimmed = entry:gsub("^%s+", "")
      if trimmed:sub(1, 3):upper() == "IF(" then
        local cond = calls(trimmed, trimmed:sub(1, 2))[1] or ""
        trimmed = trimmed:sub(4 + #cond + 1):gsub("^%s*:%s*", "")
      end
      local name2, inner = trimmed:match("^%s*([%w_]+)%s*%((.*)%)%s*$")
      if name2 then
        local n = name2:lower()
        local a = args(inner)
        local first = (a[1] or ""):lower()
        local negative = inner:find("%-%s*%d") ~= nil
        -- "...(AttackTarget...)" is about attacks AGAINST the holder: advantage there is harmful, disadvantage helps
        local against = first == "attacktarget"
        if (n == "advantage" or n == "criticalhit") and against then
          r.bad = r.bad + 1
        elseif n == "disadvantage" and against then
          r.good = r.good + 1
        elseif n == "resistance" then
          local kind = (a[2] or ""):lower()
          if kind:find("vulnerab", 1, true) then r.bad = r.bad + 1
          elseif kind:find("resist", 1, true) or kind:find("immune", 1, true) then r.good = r.good + 1 end
        elseif n == "advantage" then
          if not NONCOMBAT_ARG[first] then r.good = r.good + 1 end
        elseif n == "rollbonus" or n == "ac" or n == "actionresource" or n == "spellsavedc" or n == "damagebonus" then
          if negative then r.bad = r.bad + 1
          elseif not NONCOMBAT_ARG[first] then r.good = r.good + 1 end
        elseif n == "actionresourcemultiplier" then
          -- Haste: (Movement,200,0) helps; Ray of Frost / Slow style (Movement,50,0) or 0 harms
          local pct = tonumber(a[2])
          if pct and pct > 100 then r.good = r.good + 1 else r.bad = r.bad + 1 end
        elseif GOOD_BOOSTS[n] then
          if negative then r.bad = r.bad + 1 else r.good = r.good + 1 end
        elseif BAD_BOOSTS[n] then
          r.bad = r.bad + 1
        end
      end
    end
    -- a status that hurts every turn is harmful
    if text(field(st, "TickFunctors")):find("DealDamage", 1, true) then r.bad = r.bad + 1 end
  end)
  S.statusCache[id] = r
  return r
end

-- ---------------------------------------------------------------------------------------------------------------
-- Functor lists (SpellSuccess / SpellProperties as engine objects instead of strings)

local function eachFunctor(value, fn)
  pcall(function()
    for _, g in pairs(value) do
      local inner = field(g, "Functors")
      if inner ~= nil and type(inner) ~= "string" then
        for _, f in pairs(inner) do fn(f) end
      else
        fn(g)
      end
    end
  end)
end

local function exprCode(v)
  if v == nil then return "" end
  if type(v) == "string" or type(v) == "number" then return tostring(v) end
  local code = field(v, "Code")
  return code and tostring(code) or ""
end

-- ---------------------------------------------------------------------------------------------------------------
-- Costs: "ActionPoint:1;SpellSlotsGroup:1:1:2;Rage:1" -> kind "action", resources { {slot=true,level=2,amount=1}, {name="Rage",amount=1} }

local TURN_RESOURCES = { actionpoint = true, bonusactionpoint = true, reactionactionpoint = true, movement = true }

function S.parseCosts(useCosts)
  local kind, res = nil, {}
  for entry in tostring(useCosts or ""):gmatch("[^;]+") do
    local parts = {}
    for p in entry:gmatch("[^:]+") do parts[#parts + 1] = (p:gsub("^%s+", ""):gsub("%s+$", "")) end
    local name = parts[1] or ""
    local lname = name:lower()
    if lname == "bonusactionpoint" then kind = "bonus"
    elseif lname == "actionpoint" then kind = kind or "action"
    elseif lname == "reactionactionpoint" then kind = kind or "reaction"
    elseif lname ~= "" and not TURN_RESOURCES[lname] then
      local nums = {}
      for i = 2, #parts do nums[#nums + 1] = tonumber(parts[i]) end
      local amount = nums[1] or 1
      if lname:find("spellslot", 1, true) then
        local level = (#nums >= 2 and nums[#nums]) or 1
        if level and level > 0 and amount > 0 then
          res[#res + 1] = { slot = true, level = level, amount = amount, name = name, warlockOnly = lname == "warlockspellslot" }
        end
      elseif amount > 0 then
        res[#res + 1] = { name = name, amount = amount }
      end
    end
  end
  return kind, res
end

-- ---------------------------------------------------------------------------------------------------------------
-- The reader

local function addStatus(p, name)
  name = name and tostring(name):gsub("[\"'%s]", "") or nil
  if not name or name == "" or p.statusSeen[name] then return end
  p.statusSeen[name] = true
  p.statuses[#p.statuses + 1] = name
end

-- TargetConditions are evaluated as logic, with true / false / nil (unknown) values, for three kinds of target:
-- a foe, an ally, the caster. Words alone mislead: the base game's area spells say
-- "not (HasPassive('SculptSpells', context.Source) and Ally())", which mentions Ally() but excludes no foe
-- (found by running the reader over the whole UTAM stats cache of the user's mods). "~", "&", "|" are accepted too.
local function condTokens(s)
  local toks, i, n = {}, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c:match("%s") then i = i + 1
    elseif c == "(" or c == ")" then toks[#toks + 1] = c; i = i + 1
    elseif c == "&" then toks[#toks + 1] = "and"; i = i + 1
    elseif c == "|" then toks[#toks + 1] = "or"; i = i + 1
    elseif c == "~" or c == "!" then toks[#toks + 1] = "not"; i = i + 1
    else
      local word = s:match("^[%w_%.]+", i)
      if not word then
        toks[#toks + 1] = "?"; i = i + 1
      else
        i = i + #word
        local lw = word:lower()
        if lw == "and" or lw == "or" or lw == "not" then
          toks[#toks + 1] = lw
        elseif s:sub(i, i) == "(" then
          local depth, k = 1, i + 1
          while k <= n and depth > 0 do
            local ch = s:sub(k, k)
            if ch == "(" then depth = depth + 1 elseif ch == ")" then depth = depth - 1 end
            k = k + 1
          end
          toks[#toks + 1] = { name = lw, args = s:sub(i + 1, k - 2) }
          i = k
        else
          toks[#toks + 1] = { name = lw }
        end
      end
    end
  end
  return toks
end

local function and3(a, b) if a == false or b == false then return false end if a == true and b == true then return true end return nil end
local function or3(a, b) if a == true or b == true then return true end if a == false and b == false then return false end return nil end
local function not3(a) if a == nil then return nil end return not a end

-- value of a condition for one kind of target (ctx: atom name -> true/false; anything else is unknown)
function S.evalCondition(tc, ctx)
  local toks = condTokens(tostring(tc or ""))
  if #toks == 0 then return nil end
  local pos = 1
  local parseOr
  local function atom(t)
    -- a creature is never a surface or an item, whatever the argument (Surface('SurfaceFire'))
    if (t.name == "surface" or t.name == "item") and ctx[t.name] ~= nil then return ctx[t.name] end
    if t.args and t.args:find("%S") then
      if t.name == "hasstatus" and ctx.noStatus then return false end
      return nil
    end
    return ctx[t.name]
  end
  local function primary()
    local t = toks[pos]
    if t == "(" then
      pos = pos + 1
      local v = parseOr()
      if toks[pos] == ")" then pos = pos + 1 end
      return v
    end
    if type(t) == "table" then pos = pos + 1; return atom(t) end
    if t ~= nil and t ~= ")" then pos = pos + 1 end
    return nil
  end
  local function unary()
    if toks[pos] == "not" then pos = pos + 1; return not3(unary()) end
    return primary()
  end
  local function parseAnd()
    local v = unary()
    while toks[pos] == "and" do pos = pos + 1; v = and3(v, unary()) end
    return v
  end
  parseOr = function()
    local v = parseAnd()
    while toks[pos] == "or" do pos = pos + 1; v = or3(v, parseAnd()) end
    return v
  end
  local v = parseOr()
  if pos <= #toks then return nil end   -- something it couldn't follow: unknown
  return v
end

-- PASS #92: a spell is judged for a standing target (enemies never heal a downed ally), so IsDowned() is false too:
-- a revive that needs a downed or dead target is not read as an everyday heal.
local FOE = { enemy = true, ally = false, self = false, character = true, item = false, dead = false, isdowned = false, surface = false, ["true"] = true, ["false"] = false }
local FRIEND = { enemy = false, ally = true, self = false, character = true, item = false, dead = false, isdowned = false, surface = false, ["true"] = true, ["false"] = false }
local CASTER = { enemy = false, self = true, character = true, item = false, dead = false, isdowned = false, surface = false, ["true"] = true, ["false"] = false }
local FRIEND_NO_STATUS = setmetatable({ noStatus = true }, { __index = FRIEND })

-- "enemy" / "ally" / "self" / "any" / "object" (no creature at all), whether the caster is excluded, and whether
-- an ally only qualifies when it already has some status (special-purpose helpers)
local function targetsFrom(tc)
  if not tostring(tc or ""):find("%S") then return "any", false, false end
  local foe, friend, caster = S.evalCondition(tc, FOE), S.evalCondition(tc, FRIEND), S.evalCondition(tc, CASTER)
  local canFoe, canFriend, canCaster = foe ~= false, friend ~= false, caster ~= false
  local needsStatus = canFriend and S.evalCondition(tc, FRIEND_NO_STATUS) == false
  local kind
  if canFoe and not canFriend then kind = "enemy"
  elseif canFriend and not canFoe then kind = "ally"
  elseif not canFoe and not canFriend then kind = canCaster and "self" or "object"
  else kind = "any" end
  return kind, not canCaster, needsStatus
end

local function newProfile(id)
  return { id = id, ok = false, role = "other", targets = "any", dmg = 0, heal = 0, statuses = {}, statusSeen = {},
    good = 0, bad = 0, control = false, concentration = false, notSelf = false, needsStatus = false, cost = nil, resources = {}, area = 0, count = 1,
    children = {}, spellType = "", intent = "", summon = false, move = false, support = nil, value = 0 }
end

local function readInto(p, stat)
  p.ok = true
  p.spellType = tostring(field(stat, "SpellType") or ""):lower()
  p.intent = tostring(field(stat, "VerbalIntent") or "")
  p.area = tonumber(field(stat, "AreaRadius")) or 0
  p.count = tonumber(text(field(stat, "AmountOfTargets"))) or 1
  local flagsV = field(stat, "SpellFlags")
  local flags = type(flagsV) == "string" and flagsV or text(flagsV)
  if flags == "" then pcall(function() for _, f in pairs(flagsV) do flags = flags .. ";" .. tostring(f) end end) end
  p.concentration = flags:find("IsConcentration", 1, true) ~= nil
  if flags:find("IsJump", 1, true) then p.move = true; p.jump = true end   -- PASS #94: p.jump (Skynet never jumps)
  p.cost, p.resources = S.parseCosts(text(field(stat, "UseCosts")))
  -- PASS #101: apcs_RestSystem's arrow shots (Projectile_MainHandAttack, Piercing Shot...) need arrows in the pack
  -- (RequirementConditions "HasStatus('apcs_HAS_ARROWS', ...)"); a forced cast skips that check, so canPay does it
  p.needsArrows = text(field(stat, "RequirementConditions")):find("apcs_HAS_ARROWS", 1, true) ~= nil
  for child in text(field(stat, "ContainerSpells")):gmatch("[^;%s]+") do p.children[#p.children + 1] = child end
  local tcText = text(field(stat, "TargetConditions"))
  p.targets, p.notSelf, p.needsStatus = targetsFrom(tcText)
  if p.spellType == "shout" and p.area <= 0 and p.targets == "any" then p.targets = "self" end
  if p.spellType == "teleportation" or p.intent == "Movement" then p.move = true end
  if p.intent == "Summon" then p.summon = true end

  -- damage: the tooltip list first, then the success/properties text
  local dmgText = text(field(stat, "TooltipDamageList"))
  for _, a in ipairs(calls(dmgText, "DealDamage")) do p.dmg = p.dmg + S.damageMean(args(a)[1]) end
  local textSources = {}
  for _, f in ipairs({ "SpellSuccess", "SpellProperties", "SpellFail" }) do
    local v = field(stat, f)
    if type(v) == "string" then
      textSources[#textSources + 1] = { f, v }
    elseif v ~= nil then
      eachFunctor(v, function(fn)
        local tid = tostring(field(fn, "TypeId") or "")
        if tid == "DealDamage" and f ~= "SpellFail" and p.dmg == 0 then
          p.dmg = p.dmg + S.diceMean(exprCode(field(fn, "Damage")))
          if p.dmg == 0 then p.dmg = 5 end
        elseif tid == "RegainHitPoints" and f ~= "SpellFail" then
          local h = S.diceMean(exprCode(field(fn, "HitPoints")))
          p.heal = p.heal + (h > 0 and h or 5)
        elseif tid == "ApplyStatus" and f ~= "SpellFail" then
          addStatus(p, field(fn, "StatusId"))
        elseif tid == "Summon" or tid == "Spawn" then
          p.summon = true
        elseif tid == "Teleport" or tid == "TeleportSource" then
          p.move = true
        end
      end)
    end
  end
  for _, src in ipairs(textSources) do
    local f, v = src[1], src[2]
    if f ~= "SpellFail" then
      if p.dmg == 0 then
        for _, a in ipairs(calls(v, "DealDamage")) do p.dmg = p.dmg + S.damageMean(args(a)[1]) end
      end
      for _, a in ipairs(calls(v, "RegainHitPoints")) do
        local aa = args(a)
        if aa[1] ~= "SELF" and aa[1] ~= "OWNER" then   -- those heal the caster (life drain), not the target
          local expr = aa[1] == "TARGET" and aa[2] or aa[1]
          local h = S.diceMean(expr)
          p.heal = p.heal + (h > 0 and h or 5)
        end
      end
      for _, a in ipairs(calls(v, "ApplyStatus")) do
        local aa = args(a)
        if aa[1] == "SELF" or aa[1] == "OWNER" then
          -- applied to the caster itself
        elseif aa[1] == "TARGET" then addStatus(p, aa[2])
        else addStatus(p, aa[1]) end
      end
      if v:find("Summon(", 1, true) or v:find("Spawn(", 1, true) then p.summon = true end
      if v:find("Teleport", 1, true) then p.move = true end
    end
  end
  for _, a in ipairs(calls(text(field(stat, "TooltipStatusApply")), "ApplyStatus")) do
    local aa = args(a)
    addStatus(p, (aa[1] == "TARGET" or aa[1] == "SELF") and aa[2] or aa[1])
  end
  -- statuses the gates file knows this spell applies (it also uses the naming convention)
  if SkynetGates and SkynetGates.statusesFor then
    local ok, list = pcall(SkynetGates.statusesFor, p.id)
    if ok and type(list) == "table" then for _, st in ipairs(list) do addStatus(p, st) end end
  end
  for _, st in ipairs(p.statuses) do
    local e = S.statusEffect(st)
    p.good, p.bad = p.good + e.good, p.bad + e.bad
    if e.control then p.control = true end
  end
end

local function decideRole(p)
  local selfOnly = p.targets == "self"
  if p.summon then p.role = "summon"
  elseif p.move and p.dmg == 0 then p.role = "move"
  elseif p.dmg > 0 and p.targets ~= "ally" then p.role = "attack"
  elseif p.heal > 0 and p.targets ~= "enemy" then p.role = "heal"
  elseif (p.control or p.bad > p.good) and p.targets ~= "ally" and not selfOnly then p.role = "control"
  elseif p.good > 0 and p.bad == 0 and p.targets ~= "enemy" then p.role = selfOnly and "selfbuff" or "buff"
  elseif p.intent == "Healing" and p.targets ~= "enemy" then p.role = "heal"; p.heal = 5
  elseif p.intent == "Buff" then p.role = selfOnly and "selfbuff" or "buff"
  elseif p.intent == "Debuff" or p.intent == "Control" then p.role = "control"
  elseif p.intent == "Damage" then p.role = "attack"; p.dmg = 5
  end
  -- clear evidence only: these are never aimed at a foe, and Skynet_PlanSupport may cast them on an ally
  -- (not a helper that only works on someone with a given status, nor a spell for surfaces/objects)
  if not selfOnly and not p.needsStatus and p.targets ~= "object" and p.dmg == 0 and p.bad == 0 and not p.control
     and p.targets ~= "enemy" then
    if p.heal > 0 and p.role == "heal" then p.support = "heal"
    elseif p.good > 0 and p.role == "buff" then p.support = "buff" end
  end
  local spread = (p.area > 0 and 1.5 or 1) * math.max(1, math.min(p.count, 3))
  if p.role == "attack" then p.value = 500 + math.min(99, p.dmg * spread)
  elseif p.role == "control" then p.value = 400 + math.min(50, 10 + 5 * #p.statuses)
  elseif p.role == "heal" then p.value = 300 + math.min(99, p.heal * spread)
  elseif p.role == "buff" then p.value = 250 + math.min(49, 8 * p.good * spread)
  elseif p.role == "summon" then p.value = 200
  elseif p.role == "selfbuff" then p.value = 150 + math.min(49, 8 * p.good)
  elseif p.role == "move" then p.value = 100
  else p.value = 0 end
end

local function dump(p)
  if S.dumpSeen[p.id] then return end
  S.dumpSeen[p.id] = true
  local res = {}
  for _, r in ipairs(p.resources) do
    res[#res + 1] = r.slot and ("slot L" .. r.level .. "+") or (r.name .. ":" .. r.amount)
  end
  local line = string.format("%s | role=%s support=%s targets=%s%s dmg=%.1f heal=%.1f good=%d bad=%d control=%s conc=%s cost=%s res=%s statuses=%s children=%d value=%.0f",
    p.id, p.role, tostring(p.support), p.targets, p.needsStatus and "(needs a status)" or "", p.dmg, p.heal, p.good, p.bad, tostring(p.control),
    tostring(p.concentration), tostring(p.cost), table.concat(res, ","), table.concat(p.statuses, ","), #p.children, p.value)
  S.dumpLines[#S.dumpLines + 1] = line
  if #S.dumpLines > 3000 then table.remove(S.dumpLines, 1) end
  if not S.dumpScheduled then
    S.dumpScheduled = true
    pcall(function()
      Ext.Timer.WaitFor(3000, function()
        S.dumpScheduled = false
        pcall(Ext.IO.SaveFile, S.DUMP_FILE, "Skynet spell reads (one line per spell; role/support decide how Skynet uses it)\n"
          .. table.concat(S.dumpLines, "\n") .. "\n", "user")
      end)
    end)
  end
end

--- The cached profile of a spell (never nil; .ok is false when there is no such stat).
function S.read(spellId)
  local id = tostring(spellId or "")
  local p = S.cache[id]
  if p then return p end
  p = newProfile(id)
  local ok, stat = pcall(Ext.Stats.Get, id)
  if ok and stat ~= nil then
    pcall(readInto, p, stat)
    pcall(decideRole, p)
  end
  p.statusSeen = nil
  S.cache[id] = p
  if p.ok then pcall(dump, p) end
  return p
end

function S.isSupport(spellId)
  if spellId == nil or spellId == "" then return nil end
  local ok, p = pcall(S.read, spellId)
  return ok and p and p.support or nil
end

--- what makes a spell wrong to aim at a foe: "heal" / "buff" (support) or "ally-only" (its target rule can never
--- be true for a foe - a forced cast would still land it). nil for everything else.
function S.neverOnFoes(spellId)
  if spellId == nil or spellId == "" then return nil end
  local ok, p = pcall(S.read, spellId)
  if not ok or not p then return nil end
  if p.support then return p.support end
  if p.ok and p.targets == "ally" then return "ally-only" end
  return nil
end

function S.rankValue(spellId)
  local ok, p = pcall(S.read, spellId)
  return ok and p and p.value or 0
end

-- ---------------------------------------------------------------------------------------------------------------
-- Resources: spell slots, rage, ki... (ActionPoint / BonusActionPoint are Skynet_SpendRealActionPoints' job)

local function resName(guid)
  local n = S.resNames[guid]
  if n ~= nil then return n end
  local ok, def = pcall(function() return Ext.StaticData.Get(guid, "ActionResource") end)
  n = (ok and def and def.Name) and tostring(def.Name) or false
  S.resNames[guid] = n
  return n
end

-- name -> list of entries (engine objects with Amount / ResourceId), or nil when the entity can't be read
function S.resources(caster)
  local out
  pcall(function()
    local e = Ext.Entity.Get(caster)
    local res = e and e.ActionResources and e.ActionResources.Resources
    if not res then return end
    out = {}
    for guid, entries in pairs(res) do
      local n = resName(guid)
      if n then
        local list = out[n] or {}
        for _, entry in pairs(entries or {}) do list[#list + 1] = entry end
        out[n] = list
      end
    end
  end)
  return out
end

local function slotEntries(res, warlockOnly)
  local list = {}
  for _, n in ipairs({ "SpellSlot", "WarlockSpellSlot" }) do
    if not (warlockOnly and n == "SpellSlot") then
      for _, e in ipairs(res[n] or {}) do list[#list + 1] = { entry = e, level = tonumber(field(e, "ResourceId")) or 0, kind = n } end
    end
  end
  table.sort(list, function(a, b)
    if a.level ~= b.level then return a.level < b.level end
    return a.kind == "SpellSlot" and b.kind ~= "SpellSlot"
  end)
  return list
end

local function total(list, minLevel)
  local t = 0
  for _, s in ipairs(list) do
    if not minLevel or s.level >= minLevel then t = t + (tonumber(field(s.entry or s, "Amount")) or 0) end
  end
  return t
end

-- units of c's kind that queued, not yet settled casts of this caster will use (any spell-slot cost counts for slots)
function S.queuedUse(caster, c)
  local n = 0
  for _, rec in ipairs(S.pending[key(caster)] or {}) do
    local p = S.cache[rec.spell]
    for _, rc in ipairs(p and p.resources or {}) do
      if (c.slot and rc.slot) or (not c.slot and not rc.slot and rc.name == c.name) then n = n + rc.amount end
    end
  end
  return n
end

--- true when the caster can pay the spell's resource costs. Never blocks when the caster doesn't have that kind of
--- resource at all (many NPC spells list a slot cost the NPC has no slots for; the engine lets those through too).
--- PASS #101: the caster carries arrows (apcs_RestSystem puts apcs_HAS_ARROWS on whoever has some in the pack).
function S.hasArrows(caster)
  local ok, v = pcall(function() return Osi.HasActiveStatus(caster, "apcs_HAS_ARROWS") end)
  return ok and (v == 1 or v == true)
end

function S.canPay(caster, spellId)
  local ok, payable, why = pcall(function()
    local p = S.read(spellId)
    -- PASS #101: no arrows, no arrow shot (the engine would fire a forced one anyway)
    if p.needsArrows and not S.hasArrows(caster) then return false, "no arrows in the pack (apcs_RestSystem)" end
    if #p.resources == 0 then return true end
    local res = S.resources(caster)
    if not res then return true end
    for _, c in ipairs(p.resources) do
      -- casts Skynet queued this plan that haven't been paid for yet use the same pool
      local queued = S.queuedUse(caster, c)
      if c.slot then
        local slots = slotEntries(res, c.warlockOnly)
        if #slots > 0 then
          local okSlot = false
          for _, s in ipairs(slots) do
            if s.level >= c.level and (tonumber(field(s.entry, "Amount")) or 0) >= c.amount then okSlot = true break end
          end
          if okSlot and queued > 0 and total(slots, c.level) - queued < c.amount then okSlot = false end
          if not okSlot then return false, "no spell slot of level " .. c.level .. " or higher left" end
        end
      else
        local list = res[c.name]
        if list and #list > 0 then
          local have = 0
          for _, e in ipairs(list) do have = have + (tonumber(field(e, "Amount")) or 0) end
          if have - queued < c.amount then return false, "not enough " .. c.name .. " (" .. have .. " left, " .. queued .. " already queued, needs " .. c.amount .. ")" end
        end
      end
    end
    return true
  end)
  if not ok then return true end
  return payable, why
end

-- the measure the settle step compares: total units of that kind the caster has now
local function measure(res, c)
  if c.slot then return total(slotEntries(res, c.warlockOnly), c.level) end
  local t = 0
  for _, e in ipairs(res[c.name] or {}) do t = t + (tonumber(field(e, "Amount")) or 0) end
  return t
end

local function kindKey(c) return c.slot and ("slot" .. c.level) or c.name end

-- take `c` from the caster (lowest slot that fits). Returns a short description, or nil.
local function take(caster, res, c)
  local entity = Ext.Entity.Get(caster)
  if c.slot then
    for _, s in ipairs(slotEntries(res, c.warlockOnly)) do
      local amt = tonumber(field(s.entry, "Amount")) or 0
      if s.level >= c.level and amt >= c.amount then
        s.entry.Amount = amt - c.amount
        if entity then pcall(function() entity:Replicate("ActionResources") end) end
        return string.format("one level-%d %s (%d left at that level)", s.level, s.kind == "WarlockSpellSlot" and "warlock slot" or "spell slot", amt - c.amount)
      end
    end
    return nil
  end
  local need = c.amount
  for _, e in ipairs(res[c.name] or {}) do
    local amt = tonumber(field(e, "Amount")) or 0
    local t = math.min(amt, need)
    if t > 0 then e.Amount = amt - t; need = need - t end
    if need <= 0 then break end
  end
  if need < c.amount then
    if entity then pcall(function() entity:Replicate("ActionResources") end) end
    return string.format("%d %s", c.amount - need, c.name)
  end
  return nil
end

--- Skynet queued a forced cast (called from SkynetGates.noteQueued and the position-cast chokepoint).
function S.noteQueued(caster, spellId)
  local k = key(caster)
  if k == "" then return end
  local p = S.read(spellId)
  local tr = S.turn[k] or { bonus = 0, action = 0 }
  if p.cost == "bonus" then tr.bonus = tr.bonus + 1 elseif p.cost == "action" then tr.action = tr.action + 1 end
  S.turn[k] = tr
  if #p.resources == 0 then return end
  local res = S.resources(caster)
  if not res then return end
  local totals, adjAt = {}, {}
  local adj = S.adjust[k] or {}
  for i, c in ipairs(p.resources) do
    totals[i] = measure(res, c)
    adjAt[i] = adj[kindKey(c)] or 0
  end
  local list = S.pending[k] or {}
  local t = nowMs()
  -- forget casts that never happened
  for i = #list, 1, -1 do if t - (list[i].t or 0) > S.PENDING_MAX_MS then table.remove(list, i) end end
  list[#list + 1] = { spell = tostring(spellId), totals = totals, adjAt = adjAt, t = t }
  S.pending[k] = list
end

--- a new Skynet plan for this caster
function S.beginTurn(caster)
  S.turn[key(caster)] = nil
end

--- bonus-action spells Skynet queued for this caster during the current plan
function S.bonusUsed(caster)
  local tr = S.turn[key(caster)]
  return tr and tr.bonus or 0
end

-- after the engine resolved the cast: if it didn't take the cost itself, take it now
function S.settle(caster, rec)
  local p = S.read(rec.spell)
  local res = S.resources(caster)
  if not res then return end
  local k = key(caster)
  local adj = S.adjust[k] or {}
  S.adjust[k] = adj
  for i, c in ipairs(p.resources) do
    local kk = kindKey(c)
    local tookSince = (adj[kk] or 0) - (rec.adjAt[i] or 0)
    local engineSpent = ((rec.totals[i] or 0) - tookSince) - measure(res, c)
    if engineSpent < c.amount and (rec.totals[i] or 0) > 0 then
      local what = take(caster, res, c)
      if what then
        adj[kk] = (adj[kk] or 0) + c.amount
        say(string.format("  SLOT: %s cast %s — the forced cast didn't spend its cost; took %s", tostring(caster):sub(1, 40), rec.spell, what))
      end
    end
  end
end

--- CastSpell feed (any caster): settle a cast Skynet queued
function S.onCast(caster, spellId)
  local k = key(caster)
  local list = S.pending[k]
  if not list or #list == 0 then return end
  local sid = tostring(spellId or "")
  for _, rec in ipairs(list) do
    if rec.spell == sid and not rec.settling then
      rec.settling = true   -- still counted by queuedUse until it is settled
      local function done()
        pcall(S.settle, caster, rec)
        for j, r in ipairs(S.pending[k] or {}) do if r == rec then table.remove(S.pending[k], j) break end end
      end
      local ok = pcall(function() Ext.Timer.WaitFor(S.SETTLE_MS, done) end)
      if not ok then done() end
      return
    end
  end
end

say("SkynetSpells loaded (PASS #92: spell reader, resource costs)")
