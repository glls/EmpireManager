-- Guild roster data (GUILD_PLAN.md §5f): members from GetGuildRosterInfo, their
-- professions and main/alt links. Professions merge three sources by profession
-- key: the server's guild club data (two primary professions, every member),
-- the main addon's registry (own characters, local only) and shared crafts
-- records (Cooking, First Aid, fresher skill). Main/alt (Q-6b, option A of
-- 2026-12-07): each character may name one of its own characters in the guild as
-- its main, or itself ("this is a main"). The choice is a synced record (Sync.lua
-- kind "m"); "None" (the default) sends nothing and deletes an earlier choice.
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local Roster = {}
Guild.Roster = Roster

local function Store()
    local data = Guild:GuildData()
    if not data then
        return nil
    end
    data.mains = data.mains or {}
    return data.mains
end

local function PlayerGUID()
    return EM.playerGUID or UnitGUID("player")
end

--- Members of the guild roster: { guid, name, rank, rankIndex, level, class,
--- zone, note, online }. Empty until the roster has loaded.
function Roster:Members()
    local out = {}
    for i = 1, GetNumGuildMembers() do
        local name, rank, rankIndex, level, className, zone, note, _, online, _, class, _, _, _, _, _, guid =
            GetGuildRosterInfo(i)
        if name and guid then
            out[#out + 1] = {
                guid = guid,
                name = Ambiguate(name, "guild"),
                rank = rank,
                rankIndex = rankIndex or 99,
                level = level,
                class = class,
                className = className,
                zone = zone,
                note = note,
                online = online and true or false,
            }
        end
    end
    return out
end

--- A character's choice: the GUID it named (itself when it is a main), or nil
--- for "None" or a main no longer in the guild.
function Roster:GetChoice(guid)
    local store = Store()
    local rec = store and store[guid]
    if rec and not rec.deleted and rec.main and Guild:InRoster(rec.main) then
        return rec.main
    end
    return nil
end

--- The main of an alt (nil for a main or a character with no choice).
function Roster:GetMain(guid)
    local main = self:GetChoice(guid)
    return main ~= guid and main or nil
end

--- Whether the character marked itself as a main.
function Roster:IsMain(guid)
    return self:GetChoice(guid) == guid
end

--- Own characters (this account) in the current guild's roster, the logged-in
--- one included: the choices for "Main:".
function Roster:OwnCharacters()
    local out = {}
    local registry = EM.db and EM.db.global.registry
    if not registry then
        return out
    end
    for guid in pairs(registry) do
        if Guild:InRoster(guid) then
            out[#out + 1] = guid
        end
    end
    return out
end

--- Sets the logged-in character's main in this guild: an own character, itself
--- (a main), or nil ("None").
function Roster:SetMain(mainGUID)
    local canWrite, why = Guild:CanWrite()
    if not canWrite then
        UIErrorsFrame:AddMessage(why, 1, 0.1, 0.1)
        return
    end
    local store = Store()
    if not store then
        return
    end
    local me = PlayerGUID()
    local rec = store[me]
    if not mainGUID then
        if not rec or rec.deleted then
            return
        end
        rec.deleted, rec.main = true, nil
    else
        if rec and not rec.deleted and rec.main == mainGUID then
            return
        end
        rec = rec or { id = me, owner = me }
        rec.deleted, rec.main = nil, mainGUID
    end
    rec.version = (rec.version or 0) + 1
    rec.modified = GetServerTime()
    store[me] = rec
    if Guild.SyncPush then
        Guild:SyncPush("mains", rec)
    end
    EM:SendMessage("EMG_ROSTER_CHANGED")
end

-- GUID -> { [profKey] = 0 } from the guild club (server side). Professions are
-- filled on Forever, the skill is not (always 1), so no skill comes from here.
local function ServerProfessions()
    local out = {}
    local club = C_Club and C_Club.GetGuildClubId and C_Club.GetGuildClubId()
    if not club then
        return out
    end
    local ok, members = pcall(C_Club.GetClubMembers, club)
    if not ok or type(members) ~= "table" then
        return out
    end
    for _, memberId in ipairs(members) do
        local info = C_Club.GetMemberInfo(club, memberId)
        if info and info.guid then
            for n = 1, 2 do
                local id = info["profession" .. n .. "ID"]
                local pi = id
                    and EM:ProfInfoFromEntryProf({ skillLineID = id, name = info["profession" .. n .. "Name"] })
                if pi then
                    out[info.guid] = out[info.guid] or {}
                    -- Rank is 1 on Forever (user, 2026-12-07): no skill from the server, profession only.
                    out[info.guid][pi.key] = 0
                end
            end
        end
    end
    return out
end

--- GUID -> list of { key, skill }, sorted by profession label.
function Roster:Professions()
    local merged = {}
    local function Put(guid, key, skill)
        if not Guild.CRAFT_PROFS[key] or not EM.PROF_INFO_BY_KEY[key] then
            return
        end
        merged[guid] = merged[guid] or {}
        local old = merged[guid][key]
        if not old or (skill or 0) > old then
            merged[guid][key] = skill or 0
        end
    end
    for guid, profs in pairs(ServerProfessions()) do
        for key, skill in pairs(profs) do
            Put(guid, key, skill)
        end
    end
    local registry = EM.db and EM.db.global.registry
    if registry then
        for guid, entry in pairs(registry) do
            if Guild:InRoster(guid) then
                for _, p in ipairs(entry.professions or {}) do
                    local pi = EM:ProfInfoFromEntryProf(p)
                    if pi then
                        Put(guid, pi.key, p.skill)
                    end
                end
            end
        end
    end
    for _, rec in ipairs(Guild.Crafts:Records()) do
        Put(rec.owner, rec.prof, rec.skill)
    end
    local out = {}
    for guid, profs in pairs(merged) do
        local list = {}
        for key, skill in pairs(profs) do
            list[#list + 1] = { key = key, skill = skill }
        end
        table.sort(list, function(a, b)
            local la, lb = EM.PROF_INFO_BY_KEY[a.key].label or a.key, EM.PROF_INFO_BY_KEY[b.key].label or b.key
            return la < lb
        end)
        out[guid] = list
    end
    return out
end
