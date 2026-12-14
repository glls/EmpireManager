-- Guild sync (GUILD_PLAN.md §3, §5d): anti-entropy over addon messages, no acks.
-- D (digest): every record in the window as id = version, on GUILD at login and
-- every ~10 min. A peer holding newer records schedules one R (records) on GUILD
-- after 1-5 s and drops a record from that send if another peer sent it first.
-- A peer that sees it is behind whispers its own digest back to the sender, so the
-- sender pushes. Local changes go out at once (SyncPush, from Events.lua).
-- Relays are accepted; every record is checked against the guild roster.
-- Presence (beta diagnostics): every message carries the module version (v). At
-- start an H (hello) goes on GUILD; peers whisper back a V (version) after 1-5 s.
-- Protocol-1 peers without this ignore v, H and V.
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")
local LibSerialize = LibStub("LibSerialize")
local LibDeflate = LibStub("LibDeflate")

local PREFIX = "EMGS"
local PROTOCOL = 1
local KEEP_DAYS = 30
local PERIOD = 600
local DIGEST_REPLY_GAP = 60
local MODULE_VERSION = C_AddOns.GetAddOnMetadata("EmpireManager_Guild", "Version") or "?"

local KINDS = { r = "settings", e = "events", s = "signups", c = "crafts", m = "mains" }
local SHORT = { settings = "r", events = "e", signups = "s", crafts = "c", mains = "m" }
-- Settings first (rank gate), events before their sign-ups.
local APPLY_ORDER = { "r", "e", "s", "c", "m" }
-- Redraw message per kind.
local CHANGED_MSG = {
    settings = "EMG_EVENTS_CHANGED",
    events = "EMG_EVENTS_CHANGED",
    signups = "EMG_EVENTS_CHANGED",
    crafts = "EMG_CRAFTS_CHANGED",
    mains = "EMG_ROSTER_CHANGED",
}

local Comm = {}
LibStub("AceComm-3.0"):Embed(Comm)

local roster = { byGUID = {}, byName = {}, online = {}, loaded = false }
local pending = { settings = {}, events = {}, signups = {}, crafts = {}, mains = {} }
local rejected = {}
local digestReplied = {}
-- GUID -> { version, protocol, seen (GetServerTime) }, this session only.
local peers = {}
local helloReplied = {}
local pushTimer
local started = false

-- "0.1.0-beta1" -> { 0, 1, 0, 1 }; a release ("0.1.0") gets math.huge as the 4th
-- part so it sorts after its betas. Nil when it does not start with a number.
local function ParseVersion(v)
    if type(v) ~= "string" then
        return nil
    end
    local a, b, c = v:match("^(%d+)%.?(%d*)%.?(%d*)")
    if not a then
        return nil
    end
    local pre = v:match("%-%a+(%d+)") or (v:find("-", 1, true) and 0) or math.huge
    return { tonumber(a), tonumber(b) or 0, tonumber(c) or 0, tonumber(pre) or 0 }
end

local function VersionNewer(a, b)
    local pa, pb = ParseVersion(a), ParseVersion(b)
    if not pa or not pb then
        return false
    end
    for i = 1, 4 do
        if pa[i] ~= pb[i] then
            return pa[i] > pb[i]
        end
    end
    return false
end

-- Outdated notice (GUILD_PLAN.md §5l): once per session, when a member runs a
-- newer protocol or module version.
local outdatedShown = false
local function CheckOutdated(version, protocol)
    if outdatedShown then
        return
    end
    if (protocol and protocol > PROTOCOL) or VersionNewer(version, MODULE_VERSION) then
        outdatedShown = true
        EM:ChatMsg(
            string.format(
                "A newer EmpireManager: Guild is available (%s, you have %s). Update to keep syncing with your guild.",
                version or "?",
                MODULE_VERSION
            ),
            true
        )
    end
end

local function Debug(fmt, ...)
    if EmpireManagerGuildDB and EmpireManagerGuildDB.debugSync then
        EM:Print("[sync] " .. string.format(fmt, ...))
    end
end

-- Roster: name / GUID -> rank index, GUID -> online. GUID is the 17th return
-- (measured, §5d), online the 9th.
local function RebuildRoster()
    wipe(roster.byGUID)
    wipe(roster.byName)
    wipe(roster.online)
    local n = GetNumGuildMembers()
    for i = 1, n do
        local name, _, rankIndex, _, _, _, _, _, online, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
        if name and guid then
            roster.byGUID[guid] = rankIndex
            roster.byName[name] = guid
            roster.online[guid] = online or nil
        end
    end
    roster.loaded = n > 0
end

-- Window (Q-4d): events dated from KEEP_DAYS ago onward, in server calendar time.
local function DayValue(y, m, d)
    return time({ year = y, month = m, day = d, hour = 12 })
end

local function Cutoff()
    local now = C_DateAndTime.GetCurrentCalendarTime()
    return DayValue(now.year, now.month, now.monthDay) - KEEP_DAYS * 86400
end

local function EventInWindow(rec, cutoff)
    if type(rec.year) ~= "number" or type(rec.month) ~= "number" or type(rec.day) ~= "number" then
        return false
    end
    return DayValue(rec.year, rec.month, rec.day) >= cutoff
end

local function Stores(data)
    data.settings = data.settings or {}
    data.events = data.events or {}
    data.signups = data.signups or {}
    data.crafts = data.crafts or {}
    data.mains = data.mains or {}
    return data
end

-- Incoming records are rebuilt from known fields only (no injected keys, bounded strings).
local function Str(v, max)
    if type(v) == "string" then
        return v:sub(1, max)
    end
end

local function Num(v)
    if type(v) == "number" then
        return v
    end
end

local function Base(r)
    local c = {
        id = Str(r.id, 80),
        owner = Str(r.owner, 40),
        version = Num(r.version),
        modified = Num(r.modified),
        deleted = r.deleted == true or nil,
    }
    if not (c.id and c.owner and c.version and c.modified) then
        return nil
    end
    return c
end

local SANITIZE = {
    settings = function(r, c)
        if c.id ~= "minCreateRank" then
            return nil
        end
        c.value = Num(r.value)
        return c
    end,
    events = function(r, c)
        c.ownerName = Str(r.ownerName, 64)
        c.year, c.month, c.day = Num(r.year), Num(r.month), Num(r.day)
        if not (c.year and c.month and c.day) then
            return nil
        end
        if not c.deleted then
            c.title = Str(r.title, 31)
            c.type = Guild.EVENT_TYPE_BY_KEY[r.type] and r.type or nil
            c.hour, c.minute = Num(r.hour), Num(r.minute)
            c.note = Str(r.note, 255)
            if not (c.title and c.type and c.hour and c.minute) then
                return nil
            end
        end
        return c
    end,
    signups = function(r, c)
        c.event = Str(r.event, 80)
        c.ownerName = Str(r.ownerName, 64)
        c.class = Str(r.class, 20)
        c.status = Guild.SIGNUP_STATUS[r.status] and r.status or nil
        c.role = Guild.ROLES[r.role] and r.role or nil
        if not c.event or c.id ~= c.event .. "|" .. c.owner then
            return nil
        end
        if not c.deleted and not c.status then
            return nil
        end
        return c
    end,
    -- One character's recipes in one profession (Crafts.lua): id = owner|prof.
    crafts = function(r, c)
        c.prof = Guild.CRAFT_PROFS[r.prof] and r.prof or nil
        if not c.prof or c.id ~= c.owner .. "|" .. c.prof then
            return nil
        end
        c.ownerName = Str(r.ownerName, 64)
        c.class = Str(r.class, 20)
        if not c.deleted then
            if type(r.recipes) ~= "table" then
                return nil
            end
            c.skill, c.maxSkill = Num(r.skill), Num(r.maxSkill)
            local list = {}
            for _, v in ipairs(r.recipes) do
                if #list >= Guild.MAX_CRAFT_RECIPES then
                    break
                end
                if type(v) == "number" then
                    list[#list + 1] = v
                end
            end
            c.recipes = list
        end
        return c
    end,
    -- One character's main (Roster.lua, Q-6b): id = owner, main = the main's GUID
    -- (the owner itself when it is a main).
    mains = function(r, c)
        if c.id ~= c.owner then
            return nil
        end
        if not c.deleted then
            c.main = Str(r.main, 40)
            if not c.main then
                return nil
            end
        end
        return c
    end,
}

local function Sanitize(kind, raw)
    local c = Base(raw)
    return c and SANITIZE[kind](raw, c)
end

-- Q-4b / Q-4e: owner must be in the guild; an id never changes owner (settings
-- excepted, the guild master can change); events pass the min rank when one is
-- set (deletes always pass); the rank setting comes from the guild master.
local function Authorized(kind, rec, store)
    local rank = roster.byGUID[rec.owner]
    if rank == nil then
        return false
    end
    local old = store[rec.id]
    if kind == "settings" then
        return rank == 0
    end
    if old and old.owner ~= rec.owner then
        return false
    end
    if kind == "events" and not rec.deleted then
        local minRank = Guild:MinCreateRank()
        if minRank and rank > minRank then
            return false
        end
    end
    return true
end

-- Higher version wins; tie: modified, then owner GUID (§3).
local function Newer(a, b)
    if not b then
        return true
    end
    if a.version ~= b.version then
        return a.version > b.version
    end
    if a.modified ~= b.modified then
        return a.modified > b.modified
    end
    return a.owner > b.owner
end

local function Send(msg, dist, target, prio)
    msg.p = PROTOCOL
    msg.v = MODULE_VERSION
    local raw = LibSerialize:Serialize(msg)
    local encoded = LibDeflate:EncodeForWoWAddonChannel(LibDeflate:CompressDeflate(raw))
    Debug("send %s %s%s: %d bytes (raw %d)", msg.t, dist, target and (" " .. target) or "", #encoded, #raw)
    Comm:SendCommMessage(PREFIX, encoded, dist, target, prio)
end

local function BuildDigest(data)
    local cutoff = Cutoff()
    local d = { t = "D", r = {}, e = {}, s = {}, c = {}, m = {} }
    for id, rec in pairs(data.settings) do
        d.r[id] = rec.version
    end
    for id, rec in pairs(data.events) do
        if EventInWindow(rec, cutoff) then
            d.e[id] = rec.version
        end
    end
    for id, rec in pairs(data.signups) do
        if d.e[rec.event] then
            d.s[id] = rec.version
        end
    end
    -- Crafts are not time-windowed: kept until the owner leaves the guild (Q-5e).
    for id, rec in pairs(data.crafts) do
        d.c[id] = rec.version
    end
    for id, rec in pairs(data.mains) do
        d.m[id] = rec.version
    end
    return d
end

local function FlushPush()
    pushTimer = nil
    local data = Guild:GuildData()
    if not data or not Guild:CanWrite() then
        return
    end
    Stores(data)
    local msg = { t = "R" }
    local any = false
    for kind, ids in pairs(pending) do
        local list = {}
        for id in pairs(ids) do
            local rec = data[kind][id]
            if rec then
                list[#list + 1] = rec
            end
        end
        wipe(ids)
        if #list > 0 then
            msg[SHORT[kind]] = list
            any = true
        end
    end
    if any then
        Send(msg, "GUILD", nil, "BULK")
    end
end

-- One timer at a time; ids added while it waits go out with it (Q-4c).
local function SchedulePush()
    if not pushTimer then
        pushTimer = C_Timer.NewTimer(1 + math.random() * 4, FlushPush)
    end
end

local function OnDigest(data, msg, dist, sender)
    local mine = BuildDigest(data)
    local added, behind = false, false
    for short, kind in pairs(KINDS) do
        local theirs = type(msg[short]) == "table" and msg[short] or {}
        for id, v in pairs(mine[short]) do
            local tv = theirs[id]
            if type(tv) ~= "number" or tv < v then
                pending[kind][id] = true
                added = true
            end
        end
        for id, tv in pairs(theirs) do
            if type(tv) == "number" and (mine[short][id] or 0) < tv and (rejected[id] or 0) < tv then
                behind = true
            end
        end
    end
    if added then
        SchedulePush()
    end
    -- A whispered digest is already a reply: never answer it (no ping-pong).
    if behind and dist == "GUILD" then
        local last = digestReplied[sender]
        if not last or GetTime() - last > DIGEST_REPLY_GAP then
            digestReplied[sender] = GetTime()
            Send(mine, "WHISPER", sender, "NORMAL")
        end
    end
end

local function OnRecords(data, msg)
    local cutoff = Cutoff()
    local changed, needPush = {}, false
    for _, short in ipairs(APPLY_ORDER) do
        local kind = KINDS[short]
        local list = msg[short]
        if type(list) == "table" then
            local store = data[kind]
            for _, raw in ipairs(list) do
                local rec = type(raw) == "table" and Sanitize(kind, raw)
                if rec then
                    local mine = store[rec.id]
                    if Newer(rec, mine) then
                        pending[kind][rec.id] = nil
                        if Authorized(kind, rec, store) and (kind ~= "events" or EventInWindow(rec, cutoff)) then
                            store[rec.id] = rec
                            changed[CHANGED_MSG[kind]] = true
                        else
                            rejected[rec.id] = rec.version
                            Debug("rejected %s %s", kind, rec.id)
                        end
                    elseif Newer(mine, rec) then
                        -- The sender holds an older copy: correct it.
                        pending[kind][rec.id] = true
                        needPush = true
                    else
                        -- Someone else sent what we were about to send.
                        pending[kind][rec.id] = nil
                    end
                end
            end
        end
    end
    for message in pairs(changed) do
        EM:SendMessage(message)
    end
    if needPush then
        SchedulePush()
    end
end

local function Decode(text)
    local compressed = LibDeflate:DecodeForWoWAddonChannel(text)
    local raw = compressed and LibDeflate:DecompressDeflate(compressed)
    if not raw then
        return nil
    end
    local ok, msg = LibSerialize:Deserialize(raw)
    if ok and type(msg) == "table" then
        return msg
    end
end

local function OnComm(prefix, text, dist, sender)
    if prefix ~= PREFIX or sender == EM:PlayerName() then
        return
    end
    if not started or not roster.byName[sender] or not Guild:CanWrite() then
        return
    end
    local data = Guild:GuildData()
    if not data then
        return
    end
    local ok, msg = pcall(Decode, text)
    if not ok or type(msg) ~= "table" then
        return
    end
    -- Presence before the protocol check: a peer on a newer build shows up too.
    peers[roster.byName[sender]] = {
        version = type(msg.v) == "string" and msg.v:sub(1, 24) or "?",
        protocol = type(msg.p) == "number" and msg.p or nil,
        seen = GetServerTime(),
    }
    EM:SendMessage("EMG_PEERS_CHANGED")
    local peer = peers[roster.byName[sender]]
    CheckOutdated(peer.version, peer.protocol)
    if type(msg.p) ~= "number" or msg.p > PROTOCOL then
        return
    end
    if msg.t == "H" then
        local last = helloReplied[sender]
        if not last or GetTime() - last > DIGEST_REPLY_GAP then
            helloReplied[sender] = GetTime()
            C_Timer.After(1 + math.random() * 4, function()
                Send({ t = "V" }, "WHISPER", sender, "BULK")
            end)
        end
        return
    end
    Debug("recv %s %s from %s: %d bytes", tostring(msg.t), dist, sender, #text)
    Stores(data)
    if msg.t == "D" then
        OnDigest(data, msg, dist, sender)
    elseif msg.t == "R" then
        OnRecords(data, msg)
    end
end

local function Prune(data)
    local cutoff = Cutoff()
    local n = 0
    for id, rec in pairs(data.events) do
        if not EventInWindow(rec, cutoff) then
            data.events[id] = nil
            n = n + 1
        end
    end
    for id, rec in pairs(data.signups) do
        if not data.events[rec.event] then
            data.signups[id] = nil
            n = n + 1
        end
    end
    -- Crafts and mains of characters no longer in the guild (Q-5e). Only with a
    -- roster that holds the player, so a half-loaded roster cannot wipe everything.
    local me = EM.playerGUID or UnitGUID("player")
    if roster.byGUID[me] then
        for _, store in ipairs({ data.crafts, data.mains }) do
            for id, rec in pairs(store) do
                if not roster.byGUID[rec.owner] then
                    store[id] = nil
                    n = n + 1
                end
            end
        end
    end
    if n > 0 then
        Debug("pruned %d records", n)
    end
end

local function SendDigest()
    local data = IsInGuild() and Guild:CanWrite() and Guild:GuildData()
    if data then
        Send(BuildDigest(Stores(data)), "GUILD", nil, "NORMAL")
    end
end

local function Periodic()
    SendDigest()
    C_Timer.After(PERIOD + math.random(-60, 60), Periodic)
end

-- Starts once the guild and the roster are known (GetGuildInfo is late at login).
local function TryStart()
    if started or not roster.loaded or not Guild:CanWrite() then
        return
    end
    local data = Guild:GuildData()
    if not data then
        return
    end
    started = true
    Prune(Stores(data))
    Send({ t = "H" }, "GUILD", nil, "BULK")
    C_Timer.After(5 + math.random() * 10, Periodic)
end

--- A local change: broadcast the record at once. Before sync has started it waits
--- for the next digest round.
function Guild:SyncPush(kind, rec)
    if not started or not SHORT[kind] or not Guild:CanWrite() then
        return
    end
    pending[kind][rec.id] = nil
    Send({ t = "R", [SHORT[kind]] = { rec } }, "GUILD", nil, kind == "crafts" and "BULK" or "NORMAL")
end

--- Module version of a guild member seen this session ({ version, protocol, seen }), or nil.
function Guild:PeerInfo(guid)
    return peers[guid]
end

function Guild:ModuleVersion()
    return MODULE_VERSION
end

--- Roster queries for the UI (Crafts, Roster). False / nil until the roster has loaded.
function Guild:RosterLoaded()
    return roster.loaded
end

function Guild:InRoster(guid)
    return roster.byGUID[guid] ~= nil
end

function Guild:IsMemberOnline(guid)
    return roster.online[guid] == true
end

function Guild:StartSync()
    Comm:RegisterComm(PREFIX, OnComm)
    self:RegisterEvent("GUILD_ROSTER_UPDATE", function()
        RebuildRoster()
        TryStart()
        EM:SendMessage("EMG_ROSTER_CHANGED")
    end)
    if IsInGuild() then
        C_GuildInfo.GuildRoster()
    end
end
