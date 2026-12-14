-- Guild events: own event store, independent of C_Calendar (guild events are
-- switched off on Forever). Records are sync-ready (GUILD_PLAN.md §3, §5b D):
-- an event is owned by its creator, a sign-up by the signing character. Every
-- record carries id, owner (GUID), version, modified (server epoch) and a
-- deleted tombstone. Times are server calendar time (year/month/day/hour/minute).
-- Personal events (personal = true) live in their own store, GuildData().personal,
-- which Sync.lua never reads: they stay on this account (own characters in this
-- guild), take no sign-ups and are removed outright on delete (no tombstone).
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

Guild.EVENT_TYPES = {
    { key = "raid", label = "Raid" },
    { key = "dungeon", label = "Dungeon" },
    { key = "pvp", label = "PvP" },
    { key = "meeting", label = "Meeting" },
    { key = "other", label = "Other" },
}
Guild.EVENT_TYPE_BY_KEY = {}
for _, t in ipairs(Guild.EVENT_TYPES) do
    Guild.EVENT_TYPE_BY_KEY[t.key] = t
end

Guild.SIGNUP_STATUS = { signed = "Signed up", tentative = "Tentative", declined = "Declined" }
Guild.ROLES = { tank = "Tank", healer = "Healer", dps = "DPS" }

local idCounter = 0

local function NewID()
    idCounter = idCounter + 1
    local guid = EM.playerGUID or UnitGUID("player")
    return string.format("%s-%d-%d", guid:match("%-(%x+)$") or guid, GetServerTime(), idCounter)
end

local function Stamp(rec)
    rec.version = (rec.version or 0) + 1
    rec.modified = GetServerTime()
end

local function Store(kind)
    local data = Guild:GuildData()
    if not data then
        return nil
    end
    data[kind] = data[kind] or {}
    return data[kind]
end

-- A local change: redraw, and broadcast the record (Sync.lua). Remote changes
-- redraw from Sync.lua without a broadcast. Personal events are never broadcast.
local function Changed(kind, rec)
    EM:SendMessage("EMG_EVENTS_CHANGED")
    if kind ~= "personal" and Guild.SyncPush then
        Guild:SyncPush(kind, rec)
    end
end

local function EventKind(rec)
    return rec.personal and "personal" or "events"
end

--- Rank index of the player in the guild (0 = guild master), nil outside a guild.
function Guild:PlayerRankIndex()
    local guildName, _, rankIndex = GetGuildInfo("player")
    if not guildName then
        return nil
    end
    return rankIndex
end

--- Minimum rank allowed to create events (rank index, lower = higher rank), or
--- nil when the guild master has not set one.
function Guild:MinCreateRank()
    local data = self:GuildData()
    local setting = data and data.settings and data.settings.minCreateRank
    if setting and not setting.deleted then
        return setting.value
    end
    return nil
end

--- Guild master only (GUILD_PLAN.md §6 Q2).
function Guild:SetMinCreateRank(rankIndex)
    if self:PlayerRankIndex() ~= 0 then
        return false, "Only the guild master can change this."
    end
    local data = self:GuildData()
    data.settings = data.settings or {}
    local rec = data.settings.minCreateRank or { id = "minCreateRank" }
    rec.owner = EM.playerGUID
    rec.value = rankIndex
    rec.deleted = nil
    Stamp(rec)
    data.settings.minCreateRank = rec
    Changed("settings", rec)
    return true
end

--- Every member can create events (user, 2026-12-09). The min rank setting above
--- is kept dormant: nothing sets it, so the sync format stays unchanged.
function Guild:CanCreateEvents()
    return self:PlayerRankIndex() ~= nil
end

--- fields: title, type, year, month, day, hour, minute, note, personal. Returns the event or nil, reason.
function Guild:CreateEvent(fields)
    local canWrite, why = self:CanWrite()
    if not canWrite then
        return nil, why
    end
    if not self:CanCreateEvents() then
        return nil, "You are not in a guild."
    end
    local kind = fields.personal and "personal" or "events"
    local events = Store(kind)
    if not events then
        return nil, "Not in a guild."
    end
    if not self.EVENT_TYPE_BY_KEY[fields.type] then
        return nil, "Unknown event type."
    end
    local rec = {
        id = NewID(),
        owner = EM.playerGUID,
        ownerName = EM:PlayerName(),
        title = fields.title,
        type = fields.type,
        year = fields.year,
        month = fields.month,
        day = fields.day,
        hour = fields.hour,
        minute = fields.minute,
        note = fields.note,
        personal = fields.personal and true or nil,
    }
    Stamp(rec)
    events[rec.id] = rec
    Changed(kind, rec)
    return rec
end

--- Creator only, for a start (GUILD_PLAN.md §6 Q3).
function Guild:CanEditEvent(rec)
    return rec ~= nil and rec.owner == EM.playerGUID
end

--- Same fields as CreateEvent. Sign-ups are kept, also when the time changes (§5c Q-3b-1b).
--- A personal event can become a guild event (moved to the synced store, same id);
--- a guild event cannot become personal: members already hold it.
function Guild:UpdateEvent(eventID, fields)
    local canWrite, why = self:CanWrite()
    if not canWrite then
        return nil, why
    end
    local rec = self:GetEvent(eventID)
    if not rec then
        return nil, "Event not found."
    end
    if not self:CanEditEvent(rec) then
        return nil, "Only the creator can edit this event."
    end
    if not self.EVENT_TYPE_BY_KEY[fields.type] then
        return nil, "Unknown event type."
    end
    if fields.personal and not rec.personal then
        return nil, "A guild event cannot become personal."
    end
    if rec.personal and not fields.personal then
        local events = Store("events")
        if not events then
            return nil, "Not in a guild."
        end
        Store("personal")[rec.id] = nil
        rec.personal = nil
        events[rec.id] = rec
    end
    rec.title = fields.title
    rec.type = fields.type
    rec.year = fields.year
    rec.month = fields.month
    rec.day = fields.day
    rec.hour = fields.hour
    rec.minute = fields.minute
    rec.note = fields.note
    Stamp(rec)
    Changed(EventKind(rec), rec)
    return rec
end

--- Tombstone, kept so the deletion can sync. Sign-ups stay with their owners and
--- are hidden with the event (§5c Q-3b-1a). The date stays for a later cleanup.
function Guild:DeleteEvent(eventID)
    local canWrite, why = self:CanWrite()
    if not canWrite then
        return nil, why
    end
    local rec = self:GetEvent(eventID)
    if not rec then
        return nil, "Event not found."
    end
    if not self:CanEditEvent(rec) then
        return nil, "Only the creator can delete this event."
    end
    if rec.personal then
        Store("personal")[rec.id] = nil
        Changed("personal", rec)
        return true
    end
    rec.deleted = true
    rec.title, rec.type, rec.note, rec.hour, rec.minute = nil, nil, nil, nil, nil
    Stamp(rec)
    Changed("events", rec)
    return true
end

function Guild:GetEvent(eventID)
    local events = Store("events")
    if not events then
        return nil
    end
    local rec = events[eventID] or Store("personal")[eventID]
    if rec and not rec.deleted then
        return rec
    end
    return nil
end

--- Guild and personal events of the current guild: calls fn(id, rec) for every
--- record, tombstones included.
function Guild:ForEachEvent(fn)
    for _, kind in ipairs({ "events", "personal" }) do
        local store = Store(kind)
        if not store then
            return
        end
        for id, rec in pairs(store) do
            fn(id, rec)
        end
    end
end

--- Live events on one day, sorted by start time.
function Guild:GetEventsForDay(year, month, day)
    local list = {}
    self:ForEachEvent(function(_, rec)
        if not rec.deleted and rec.year == year and rec.month == month and rec.day == day then
            list[#list + 1] = rec
        end
    end)
    table.sort(list, function(a, b)
        if a.hour ~= b.hour then
            return a.hour < b.hour
        end
        if a.minute ~= b.minute then
            return a.minute < b.minute
        end
        return a.id < b.id
    end)
    return list
end

--- Sign the logged-in character up. status: signed / tentative / declined; role: tank / healer / dps.
function Guild:SetSignup(eventID, status, role)
    local canWrite, why = self:CanWrite()
    if not canWrite then
        return nil, why
    end
    local event = self:GetEvent(eventID)
    if not event then
        return nil, "Event not found."
    end
    -- A sign-up is synced and would leak the personal event's id.
    if event.personal then
        return nil, "Personal events take no sign-ups."
    end
    if not self.SIGNUP_STATUS[status] then
        return nil, "Unknown status."
    end
    if role and not self.ROLES[role] then
        return nil, "Unknown role."
    end
    local signups = Store("signups")
    local id = eventID .. "|" .. EM.playerGUID
    local rec = signups[id] or { id = id, event = eventID, owner = EM.playerGUID }
    rec.ownerName = EM:PlayerName()
    rec.class = select(2, UnitClass("player"))
    rec.status = status
    rec.role = role
    rec.deleted = nil
    Stamp(rec)
    signups[id] = rec
    Changed("signups", rec)
    return rec
end

--- One character's live sign-up for an event (default: the logged-in character).
function Guild:GetSignup(eventID, guid)
    local signups = Store("signups")
    local rec = signups and signups[eventID .. "|" .. (guid or EM.playerGUID)]
    if rec and not rec.deleted then
        return rec
    end
    return nil
end

--- Live sign-ups of one event.
function Guild:GetSignups(eventID)
    local list = {}
    local signups = Store("signups")
    if not signups then
        return list
    end
    for _, rec in pairs(signups) do
        if rec.event == eventID and not rec.deleted then
            list[#list + 1] = rec
        end
    end
    table.sort(list, function(a, b)
        return (a.ownerName or "") < (b.ownerName or "")
    end)
    return list
end

--- Counts per role of the signed-up characters (tentative and declined not counted).
function Guild:RoleCounts(eventID)
    local counts = { tank = 0, healer = 0, dps = 0 }
    for _, rec in ipairs(self:GetSignups(eventID)) do
        if rec.status == "signed" and rec.role then
            counts[rec.role] = counts[rec.role] + 1
        end
    end
    return counts
end
