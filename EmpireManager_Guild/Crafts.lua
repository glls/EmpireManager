-- Guild crafts (GUILD_PLAN.md §5e): learned recipes of each own character in the
-- guild, one record per character and profession, synced like events (Sync.lua
-- kind "c"). Recipes are read only while the character's own profession window is
-- open. The window's list follows its search and filters, so a scan only adds
-- recipes and never removes one (a recipe cannot be unlearned; dropping the
-- profession tombstones the whole record). Sharing is opt-in per guild and
-- character (Q-5f..5i): off = nothing is saved, and existing records are deleted
-- (tombstones, so members drop them too).
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local Crafts = {}
Guild.Crafts = Crafts

Guild.MAX_CRAFT_RECIPES = 800

-- Q-5b, widened 2026-12-10 (§5j): crafting, gathering, Cooking, First Aid and
-- Fishing; on Forever gathering and secondary professions craft a few items too
-- (camps). A profession without learned recipes never gets a record (Scan).
-- Archaeology is Retail only. Keys as in the main addon's PROF_INFO_BY_KEY.
local SECONDARY_SHARED = { cooking = true, firstaid = true, fishing = true }
Guild.CRAFT_PROFS = {}
for key, info in pairs(EM.PROF_INFO_BY_KEY) do
    if info.category == "crafting" or info.category == "gathering" or SECONDARY_SHARED[key] then
        Guild.CRAFT_PROFS[key] = true
    end
end

-- Per-profession sharing (GUILD_PLAN.md §5j): once a character shares, each of its
-- professions can be ticked on or off. Crafting professions start on; gathering
-- and secondary ones (few recipes, mostly known by everyone) start off.
local function DefaultOn(key)
    local info = EM.PROF_INFO_BY_KEY[key]
    return info ~= nil and info.category == "crafting"
end

-- Skill-ups while crafting would send the full record each time: changes are
-- pushed together, when the profession window closes or PUSH_DELAY later.
local PUSH_DELAY = 30
local LOGIN_CHECK_DELAY = 15

local dirty = {}
local pushTimer, scanTimer, checkTimer
local windowOpen = false
local ready = false

local function Store()
    local data = Guild:GuildData()
    if not data then
        return nil
    end
    data.crafts = data.crafts or {}
    return data.crafts
end

local function Stamp(rec)
    rec.version = (rec.version or 0) + 1
    rec.modified = GetServerTime()
end

local function PlayerGUID()
    return EM.playerGUID or UnitGUID("player")
end

--- Whether the character shares its recipes with the guild (default off).
function Crafts:IsSharing(guid)
    local data = Guild:GuildData()
    return data and data.shareCrafts and data.shareCrafts[guid or PlayerGUID()] == true or false
end

--- Whether the character shares this profession: sharing on, then the player's
--- choice for it, else the default (DefaultOn).
function Crafts:IsSharingProf(key, guid)
    guid = guid or PlayerGUID()
    if not self:IsSharing(guid) then
        return false
    end
    local data = Guild:GuildData()
    local choice = data and data.shareProfs and data.shareProfs[guid] and data.shareProfs[guid][key]
    if choice ~= nil then
        return choice
    end
    return DefaultOn(key)
end

--- Professions of the logged-in character that can be shared (CRAFT_PROFS), in
--- GetProfessions order.
function Crafts:OwnProfs()
    local out = {}
    local idxs = { GetProfessions() }
    for i = 1, 5 do
        local name, skillLineID, _
        if idxs[i] then
            name, _, _, _, _, _, skillLineID = GetProfessionInfo(idxs[i])
        end
        local pi = name and EM:ProfInfoFromEntryProf({ name = name, skillLineID = skillLineID })
        if pi and Guild.CRAFT_PROFS[pi.key] then
            out[#out + 1] = pi.key
        end
    end
    return out
end

local function Tombstone(rec)
    rec.deleted = true
    rec.recipes, rec.skill, rec.maxSkill = nil, nil, nil
    Stamp(rec)
end

local function FlushDirty()
    if pushTimer then
        pushTimer:Cancel()
        pushTimer = nil
    end
    local store = Store()
    if store and Guild.SyncPush then
        for id in pairs(dirty) do
            if store[id] then
                Guild:SyncPush("crafts", store[id])
            end
        end
    end
    wipe(dirty)
end

local function MarkChanged(rec)
    EM:SendMessage("EMG_CRAFTS_CHANGED")
    dirty[rec.id] = true
    if not windowOpen and not pushTimer then
        pushTimer = C_Timer.NewTimer(PUSH_DELAY, FlushDirty)
    end
end

-- Profession key of the open window. First Aid by skill line first (Utils.lua
-- PROF_KEY_BY_SKILL_LINE), then Enum.Profession, both locale-free.
local function OpenProfKey(info)
    return EM.PROF_KEY_BY_SKILL_LINE[info.professionID]
        or (info.parentProfessionID and EM.PROF_KEY_BY_SKILL_LINE[info.parentProfessionID])
        or (info.profession and EM.ENUM_PROFESSION_TO_KEY[info.profession])
end

local function Call(fn)
    return fn and fn()
end

--- Adds the open window's learned recipes to the player's record.
function Crafts:Scan()
    local C = C_TradeSkillUI
    if not Guild:CanWrite() or not C or not Call(C.IsTradeSkillReady) then
        return
    end
    -- Someone else's list (link, guild view) or an NPC crafter: not ours.
    if Call(C.IsTradeSkillLinked) or Call(C.IsTradeSkillGuild) or Call(C.IsTradeSkillGuildMember) or Call(C.IsNPCCrafting) then
        return
    end
    local info = C.GetBaseProfessionInfo and C.GetBaseProfessionInfo()
    local key = info and OpenProfKey(info)
    if not key or not Guild.CRAFT_PROFS[key] then
        return
    end
    local store = Store()
    if not store or not Crafts:IsSharingProf(key) then
        return
    end

    local guid = PlayerGUID()
    local id = guid .. "|" .. key
    local rec = store[id]
    local old = (rec and not rec.deleted and rec.recipes) or {}
    local known, list = {}, {}
    for _, rid in ipairs(old) do
        known[rid] = true
        list[#list + 1] = rid
    end
    local getIDs = C.GetAllRecipeIDs or C.GetFilteredRecipeIDs
    for _, rid in ipairs(Call(getIDs) or {}) do
        if not known[rid] and #list < Guild.MAX_CRAFT_RECIPES then
            local ri = C.GetRecipeInfo(rid)
            if ri and ri.learned and not ri.isRecraft then
                known[rid] = true
                list[#list + 1] = rid
            end
        end
    end
    -- A profession without learned recipes gets no record.
    if #list == 0 then
        return
    end

    local skill, maxSkill = info.skillLevel, info.maxSkillLevel
    if rec and not rec.deleted and #list == #old and rec.skill == skill and rec.maxSkill == maxSkill then
        return
    end
    rec = rec or { id = id, owner = guid, prof = key }
    rec.deleted = nil
    rec.ownerName = EM:PlayerName()
    rec.class = select(2, UnitClass("player"))
    rec.skill, rec.maxSkill = skill, maxSkill
    rec.recipes = list
    Stamp(rec)
    store[id] = rec
    MarkChanged(rec)
end

--- Deletes live records of own characters (this account) that do not share, or
--- not that profession (Q-5i: records saved before the option existed count as
--- off). Alts are covered too, since they share the db; members' records are left
--- alone.
function Crafts:EnforceSharing()
    local store = Store()
    local registry = EM.db and EM.db.global.registry
    if not store or not registry then
        return
    end
    for _, rec in pairs(store) do
        if not rec.deleted and registry[rec.owner] and not self:IsSharingProf(rec.prof, rec.owner) then
            Tombstone(rec)
            MarkChanged(rec)
        end
    end
end

--- Turns sharing on or off for the logged-in character in the current guild.
function Crafts:SetSharing(on)
    local canWrite, why = Guild:CanWrite()
    if not canWrite then
        UIErrorsFrame:AddMessage(why, 1, 0.1, 0.1)
        return
    end
    local data = Guild:GuildData()
    if not data then
        return
    end
    data.shareCrafts = data.shareCrafts or {}
    data.shareCrafts[PlayerGUID()] = on and true or nil
    if on then
        self:Scan()
    else
        self:EnforceSharing()
        FlushDirty()
    end
    EM:SendMessage("EMG_CRAFTS_CHANGED")
end

--- Ticks one profession of the logged-in character on or off (sharing must be on).
--- Off deletes its record for everyone; on adds it at the next scan of that window.
function Crafts:SetSharingProf(key, on)
    local canWrite, why = Guild:CanWrite()
    if not canWrite then
        UIErrorsFrame:AddMessage(why, 1, 0.1, 0.1)
        return
    end
    local data = Guild:GuildData()
    if not data then
        return
    end
    local guid = PlayerGUID()
    data.shareProfs = data.shareProfs or {}
    data.shareProfs[guid] = data.shareProfs[guid] or {}
    data.shareProfs[guid][key] = on and true or false
    if on then
        self:Scan()
    else
        self:EnforceSharing()
        FlushDirty()
    end
    EM:SendMessage("EMG_CRAFTS_CHANGED")
end

--- Skill levels from GetProfessions, and tombstones for dropped professions.
function Crafts:CheckProfessions()
    local store = Store()
    if not store or not ready or not Guild:CanWrite() then
        return
    end
    self:EnforceSharing()
    local have = {}
    local p1, p2, p3, p4, p5 = GetProfessions()
    for _, idx in pairs({ p1, p2, p3, p4, p5 }) do
        local name, _, skill, maxSkill, _, _, skillLineID = GetProfessionInfo(idx)
        local pi = name and EM:ProfInfoFromEntryProf({ name = name, skillLineID = skillLineID })
        if pi then
            have[pi.key] = { skill = skill, maxSkill = maxSkill }
        end
    end
    local guid = PlayerGUID()
    for _, rec in pairs(store) do
        if rec.owner == guid and not rec.deleted then
            local h = have[rec.prof]
            if not h then
                Tombstone(rec)
                MarkChanged(rec)
            elseif h.skill ~= rec.skill or h.maxSkill ~= rec.maxSkill then
                rec.skill, rec.maxSkill = h.skill, h.maxSkill
                Stamp(rec)
                MarkChanged(rec)
            end
        end
    end
end

local function ScanSoon()
    if not scanTimer then
        scanTimer = C_Timer.NewTimer(1, function()
            scanTimer = nil
            Crafts:Scan()
        end)
    end
end

local function CheckSoon()
    if not checkTimer then
        checkTimer = C_Timer.NewTimer(2, function()
            checkTimer = nil
            Crafts:CheckProfessions()
        end)
    end
end

--- recipeID -> { name, itemID, icon }, cached for the session once the name resolves.
local displayCache = {}
function Crafts:RecipeDisplay(recipeID)
    local c = displayCache[recipeID]
    if c then
        return c
    end
    local name = C_Spell.GetSpellName(recipeID)
    local itemID
    local ok, out = pcall(C_TradeSkillUI.GetRecipeOutputItemData, recipeID)
    if ok and type(out) == "table" and out.itemID and out.itemID > 0 then
        itemID = out.itemID
    end
    c = {
        name = name or ("Recipe " .. recipeID),
        itemID = itemID,
        icon = (itemID and C_Item.GetItemIconByID(itemID)) or C_Spell.GetSpellTexture(recipeID),
    }
    if name then
        displayCache[recipeID] = c
    end
    return c
end

--- Live records of the current guild whose owner is still in the roster.
function Crafts:Records()
    local store = Store()
    local out = {}
    if not store then
        return out
    end
    local checkRoster = Guild:RosterLoaded()
    for _, rec in pairs(store) do
        if not rec.deleted and rec.recipes and Guild.CRAFT_PROFS[rec.prof] and (not checkRoster or Guild:InRoster(rec.owner)) then
            out[#out + 1] = rec
        end
    end
    return out
end

function Guild:StartCrafts()
    self:RegisterEvent("TRADE_SKILL_SHOW", function()
        windowOpen = true
        ScanSoon()
    end)
    self:RegisterEvent("TRADE_SKILL_LIST_UPDATE", ScanSoon)
    self:RegisterEvent("TRADE_SKILL_DATA_SOURCE_CHANGED", ScanSoon)
    self:RegisterEvent("TRADE_SKILL_CLOSE", function()
        windowOpen = false
        FlushDirty()
    end)
    self:RegisterEvent("SKILL_LINES_CHANGED", CheckSoon)
    -- GetProfessions can be incomplete right after login: no tombstones before then.
    C_Timer.After(LOGIN_CHECK_DELAY, function()
        ready = true
        CheckSoon()
    end)
end
