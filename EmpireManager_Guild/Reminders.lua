-- Event reminders (GUILD_PLAN.md §5c 2): 15 minutes before an event you created,
-- signed up for or are tentative for, on any of your characters (alts share the db).
-- Center-screen text + chat line + sound. Plus one chat line at login listing
-- today's events (guild and personal). Fired reminders are remembered for the session only, so
-- a /reload inside the window repeats them (accepted, no saved data).
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local REMIND_MINUTES = 15
local TICK_SECONDS = 30

local fired = {}
local loginLineDone = false

-- Minutes from now to an event's start, both in server calendar time. time() reads
-- the tables as local time; the offset cancels out in the difference.
local function StartTime(rec)
    return time({ year = rec.year, month = rec.month, day = rec.day, hour = rec.hour, min = rec.minute })
end

local function MinutesUntil(rec, now)
    local nowT = time({ year = now.year, month = now.month, day = now.monthDay, hour = now.hour, min = now.minute })
    return (StartTime(rec) - nowT) / 60
end

local function IsOwnCharacter(guid)
    local registry = EM.db and EM.db.global and EM.db.global.registry
    return guid == EM.playerGUID or (registry and registry[guid] ~= nil)
end

local function Concerns(rec, signups)
    if IsOwnCharacter(rec.owner) then
        return true
    end
    for _, s in pairs(signups) do
        if s.event == rec.id and not s.deleted and IsOwnCharacter(s.owner) then
            if s.status == "signed" or s.status == "tentative" then
                return true
            end
        end
    end
    return false
end

local function Remind(rec, mins)
    local msg = string.format(
        "%s in %d min: %s (%s)",
        rec.personal and "Personal event" or "Guild event",
        math.ceil(mins),
        rec.title or "",
        Guild.Calendar.FormatTime(rec.hour, rec.minute)
    )
    RaidNotice_AddMessage(RaidWarningFrame, msg, ChatTypeInfo["RAID_WARNING"])
    PlaySound(SOUNDKIT.RAID_WARNING)
    EM:ChatMsg(msg, true)
end

local function LoginLine(now)
    local parts = {}
    for _, rec in ipairs(Guild:GetEventsForDay(now.year, now.month, now.monthDay)) do
        if MinutesUntil(rec, now) > 0 then
            parts[#parts + 1] = (rec.title or "?") .. " " .. Guild.Calendar.FormatTime(rec.hour, rec.minute)
        end
    end
    if #parts > 0 then
        EM:ChatMsg("Events today: " .. table.concat(parts, ", "))
    end
end

local function Tick()
    -- GetGuildInfo is late at login: wait until the guild data is reachable.
    local data = Guild:GuildData()
    if not data then
        return
    end
    local now = C_DateAndTime.GetCurrentCalendarTime()
    if not loginLineDone then
        loginLineDone = true
        LoginLine(now)
    end
    local signups = data.signups or {}
    Guild:ForEachEvent(function(id, rec)
        -- Keyed by start time: an event moved to a new time reminds again.
        if not rec.deleted and fired[id] ~= StartTime(rec) then
            local mins = MinutesUntil(rec, now)
            if mins > 0 and mins <= REMIND_MINUTES and Concerns(rec, signups) then
                fired[id] = StartTime(rec)
                Remind(rec, mins)
            end
        end
    end)
end

function Guild:StartReminders()
    if self.reminderTicker then
        return
    end
    self.reminderTicker = C_Timer.NewTicker(TICK_SECONDS, Tick)
    C_Timer.After(5, Tick)
end
