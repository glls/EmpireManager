local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:NewModule("Guild", "AceEvent-3.0")

function Guild:OnInitialize()
    EmpireManagerGuildDB = EmpireManagerGuildDB or {}
    local db = EmpireManagerGuildDB
    db.guilds = db.guilds or {}
    self.db = db
end

function Guild:OnEnable()
    EM:RegisterDashboardPage("guild", EMGuildPageMixin)
    self:StartReminders()
    self:StartCrafts()
    self:StartSync()
end

--- `/em guild`: this build and the members seen running the module this session.
function Guild:SlashCommand()
    EM:ChatMsg("EmpireManager: Guild " .. self:ModuleVersion(), true)
    if not IsInGuild() then
        EM:ChatMsg("Not in a guild.", true)
        return
    end
    local seen, online = {}, 0
    for i = 1, GetNumGuildMembers() do
        local name, _, _, _, _, _, _, _, isOnline, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
        if isOnline and guid ~= EM.playerGUID then
            online = online + 1
        end
        local peer = guid and self:PeerInfo(guid)
        if peer then
            seen[#seen + 1] = string.format("%s %s", name, peer.version)
        end
    end
    table.sort(seen)
    EM:ChatMsg(string.format("Members running it (seen this session): %d of %d online", #seen, online), true)
    for _, line in ipairs(seen) do
        EM:ChatMsg("  " .. line, true)
    end
end

-- Battlegrounds (GUILD_PLAN.md §5m): once the match starts the game pauses
-- everything guild-related (no guild name, no guild chat). The module goes
-- read-only there, on the guild key remembered from before the match.
Guild.BG_TEXT = "Not available in battlegrounds."
local lastKey

function Guild:InBattleground()
    local _, kind = IsInInstance()
    return kind == "pvp" or kind == "arena"
end

--- False, reason while changes are not allowed (battlegrounds).
function Guild:CanWrite()
    if self:InBattleground() then
        return false, self.BG_TEXT
    end
    return true
end

-- Data of the current guild, keyed by GuildKey(guild, ruleset). Nil when not in
-- a guild or before the guild name is known (GetGuildInfo is late at login).
-- In a battleground: the data from before the match (read-only, see CanWrite),
-- or nil when there was none this session.
function Guild:GuildData()
    if self:InBattleground() then
        return lastKey and self.db.guilds[lastKey]
    end
    local guildName = GetGuildInfo("player")
    local key = EM:GuildKey(guildName, EM:PlayerRealm())
    if not key then
        return nil
    end
    lastKey = key
    local guilds = self.db.guilds
    guilds[key] = guilds[key] or {}
    return guilds[key]
end
