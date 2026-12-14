-- Guild > Roster (GUILD_PLAN.md §5f): every guild member with level, rank,
-- professions and online state. Alts that named a main sit indented under it
-- (Q-6c); "Main:" sets the logged-in character's main (Q-6b); "Show offline"
-- (Q-6d, default on). Class filter (§5n): several classes, matching characters
-- only (an alt sits under its main only when the main matches too).
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local RosterUI = {}
Guild.RosterUI = RosterUI

local panel
local searchText = ""
local showOffline = true
local classFilter = {} -- class token -> true; empty = all classes
local classNames = {} -- class token -> localized name, classes in the roster
local nameByGUID = {}

local INDENT = 16
local ONLINE_COLOR = GREEN_FONT_COLOR

local function Stripe(row, index)
    row.Stripe:SetAtlas(index % 2 == 0 and "auctionhouse-rowstripe-1" or "auctionhouse-rowstripe-2")
end

local function ClassColor(class)
    local cc = class and RAID_CLASS_COLORS[class]
    if cc then
        return cc.r, cc.g, cc.b
    end
    return 1, 1, 1
end

local function ProfText(list)
    if not list then
        return ""
    end
    local parts = {}
    for _, p in ipairs(list) do
        local info = EM.PROF_INFO_BY_KEY[p.key]
        parts[#parts + 1] = "|T" .. info.icon .. ":14:14|t " .. (p.skill and p.skill > 0 and p.skill or "")
    end
    return table.concat(parts, "  ")
end

local function RowEnter(row)
    local data = row:GetElementData()
    local m = data.member
    GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
    GameTooltip:SetText(m.name, ClassColor(m.class))
    GameTooltip:AddDoubleLine("Rank", m.rank or "", 1, 0.82, 0, 1, 1, 1)
    if m.zone and m.zone ~= "" then
        GameTooltip:AddDoubleLine("Zone", m.zone, 1, 0.82, 0, 1, 1, 1)
    end
    if m.note and m.note ~= "" then
        GameTooltip:AddDoubleLine("Note", m.note, 1, 0.82, 0, 1, 1, 1)
    end
    for _, p in ipairs(data.profs or {}) do
        local info = EM.PROF_INFO_BY_KEY[p.key]
        GameTooltip:AddDoubleLine(
            "|T" .. info.icon .. ":14:14|t " .. (info.label or p.key),
            p.skill and p.skill > 0 and p.skill or "",
            1,
            1,
            1,
            1,
            1,
            1
        )
    end
    if data.isMain then
        GameTooltip:AddLine("Main", 1, 0.82, 0)
    end
    if data.mainGUID then
        GameTooltip:AddDoubleLine("Alt of", nameByGUID[data.mainGUID] or "?", 1, 0.82, 0, 1, 1, 1)
    end
    -- Presence (Sync.lua): seen this session only.
    local peer = m.guid == EM.playerGUID and { version = Guild:ModuleVersion() } or Guild:PeerInfo(m.guid)
    if peer then
        GameTooltip:AddDoubleLine("EmpireManager: Guild", peer.version, 1, 0.82, 0, 1, 1, 1)
    end
    GameTooltip:Show()
end

local function InitList()
    local view = CreateScrollBoxListLinearView()
    view:SetElementInitializer("EMGuildRosterRowTemplate", function(row, data)
        local m = data.member
        Stripe(row, data.index)
        row.Name:ClearAllPoints()
        row.Name:SetPoint("LEFT", 6 + (data.mainGUID and INDENT or 0), 0)
        row.Name:SetPoint("RIGHT", row.Level, "LEFT", -8, 0)
        row.Name:SetText(data.isMain and (m.name .. " |cffffd100*|r") or m.name)
        row.Name:SetTextColor(ClassColor(m.class))
        row.Level:SetText(m.level or "")
        row.Rank:SetText(m.rank or "")
        row.Rank:SetTextColor(1, 1, 1)
        row.Profs:SetText(ProfText(data.profs))
        if m.online then
            row.Status:SetText("Online")
            row.Status:SetTextColor(ONLINE_COLOR.r, ONLINE_COLOR.g, ONLINE_COLOR.b)
        else
            row.Status:SetText("")
        end
        row:SetScript("OnEnter", RowEnter)
        row:SetScript("OnLeave", GameTooltip_Hide)
    end)
    view:SetElementExtent(20)
    ScrollUtil.InitScrollBoxListWithScrollBar(panel.List.ScrollBox, panel.List.ScrollBar, view)
end

local function InitHeader()
    local h = panel.List.Header
    h:EnableMouse(false)
    h.Highlight:Hide()
    h.Stripe:Hide()
    for key, text in pairs({ Name = "Name", Level = "Level", Rank = "Rank", Profs = "Professions", Status = "" }) do
        h[key]:SetFontObject("GameFontNormalSmall")
        h[key]:SetText(text)
    end
end

local function MainLabel()
    local choice = Guild.Roster:GetChoice(EM.playerGUID or UnitGUID("player"))
    return choice and (nameByGUID[choice] or "?") or "None"
end

function RosterUI:Init(p)
    panel = p

    local search = CreateFrame("EditBox", nil, p, "SearchBoxTemplate")
    search:SetSize(200, 20)
    search:SetPoint("TOPLEFT", 6, -3)
    search:HookScript("OnTextChanged", function(box)
        searchText = strlower(strtrim(box:GetText() or ""))
        RosterUI:Refresh()
    end)

    local offline = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
    offline:SetSize(24, 24)
    offline:SetPoint("LEFT", search, "RIGHT", 12, 0)
    offline:SetChecked(showOffline)
    local offLabel = offline:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    offLabel:SetPoint("LEFT", offline, "RIGHT", 2, 0)
    offLabel:SetText("Show offline")
    offline:SetScript("OnClick", function(btn)
        showOffline = btn:GetChecked()
        RosterUI:Refresh()
    end)

    local classes = CreateFrame("DropdownButton", nil, p, "WowStyle1DropdownTemplate")
    classes:SetWidth(140)
    classes:SetPoint("LEFT", offLabel, "RIGHT", 14, 0)
    classes:SetupMenu(function(_, root)
        root:CreateButton("All classes", function()
            wipe(classFilter)
            RosterUI:Refresh()
        end)
        root:CreateDivider()
        local list = {}
        for token in pairs(classNames) do
            list[#list + 1] = token
        end
        table.sort(list, function(a, b)
            return classNames[a] < classNames[b]
        end)
        for _, token in ipairs(list) do
            local r, g, b = ClassColor(token)
            local text = string.format("|cff%02x%02x%02x%s|r", r * 255, g * 255, b * 255, classNames[token])
            root:CreateCheckbox(text, function()
                return classFilter[token] == true
            end, function()
                classFilter[token] = not classFilter[token] or nil
                RosterUI:Refresh()
            end)
        end
    end)
    p.ClassDropdown = classes

    -- Per guild and character (Q-6b): one of your own characters in this guild.
    local dd = CreateFrame("DropdownButton", nil, p, "WowStyle1DropdownTemplate")
    dd:SetWidth(170)
    dd:SetPoint("TOPRIGHT", -2, -1)
    -- "None" (default) = not set, nothing shared. The logged-in character is
    -- listed too: picking it marks it as a main.
    dd:SetDefaultText("None")
    dd:SetupMenu(function(_, root)
        local me = EM.playerGUID or UnitGUID("player")
        root:CreateRadio("None", function()
            return Guild.Roster:GetChoice(me) == nil
        end, function()
            Guild.Roster:SetMain(nil)
        end)
        local own = Guild.Roster:OwnCharacters()
        table.sort(own, function(a, b)
            return (nameByGUID[a] or "") < (nameByGUID[b] or "")
        end)
        for _, guid in ipairs(own) do
            root:CreateRadio(nameByGUID[guid] or guid, function()
                return Guild.Roster:GetChoice(me) == guid
            end, function()
                Guild.Roster:SetMain(guid)
            end)
        end
    end)
    dd:SetScript("OnEnter", function(btn)
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetText("Main", 1, 0.82, 0)
        GameTooltip:AddLine(
            "Pick this character's main from your characters in this guild. Guild members running EmpireManager: Guild see this character under its main. Pick this character itself to mark it as a main. None: nothing is shared.",
            1,
            1,
            1,
            true
        )
        GameTooltip:Show()
    end)
    dd:SetScript("OnLeave", GameTooltip_Hide)
    local mainLabel = p:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    mainLabel:SetPoint("RIGHT", dd, "LEFT", -6, 0)
    mainLabel:SetText("Main:")
    p.MainDropdown = dd

    InitHeader()
    InitList()

    p:SetScript("OnShow", function()
        if IsInGuild() then
            C_GuildInfo.GuildRoster()
        end
        RosterUI:Refresh()
    end)
    local function OnChange()
        if panel:IsVisible() then
            RosterUI:Refresh()
        end
    end
    EM.RegisterMessage("EmpireManager_GuildRoster", "EMG_ROSTER_CHANGED", OnChange)
    EM.RegisterMessage("EmpireManager_GuildRoster", "EMG_CRAFTS_CHANGED", OnChange)
end

local function SortMembers(a, b)
    if a.rankIndex ~= b.rankIndex then
        return a.rankIndex < b.rankIndex
    end
    return a.name < b.name
end

function RosterUI:Refresh()
    if not panel or not panel:IsVisible() then
        return
    end
    local members = Guild.Roster:Members()
    wipe(nameByGUID)
    wipe(classNames)
    local byGUID = {}
    for _, m in ipairs(members) do
        if m.class then
            classNames[m.class] = m.className or m.class
        end
        nameByGUID[m.guid] = m.name
        byGUID[m.guid] = m
    end
    panel.MainDropdown:OverrideText(MainLabel())

    -- Groups: a main and the alts that named it. An alt whose main is itself an
    -- alt stays on its own (one level only).
    local altsOf, isAlt = {}, {}
    for _, m in ipairs(members) do
        local main = Guild.Roster:GetMain(m.guid)
        if main and byGUID[main] and not Guild.Roster:GetMain(main) then
            altsOf[main] = altsOf[main] or {}
            table.insert(altsOf[main], m)
            isAlt[m.guid] = main
        end
    end

    local function Matches(m)
        return searchText == "" or strlower(m.name):find(searchText, 1, true) ~= nil
    end

    local filtering = next(classFilter) ~= nil
    local picked, last = 0, nil
    for token in pairs(classFilter) do
        picked, last = picked + 1, token
    end
    panel.ClassDropdown:OverrideText(
        picked == 0 and "All classes" or picked == 1 and (classNames[last] or last) or ("Classes: " .. picked)
    )

    local profs = Guild.Roster:Professions()
    local tops = {}
    for _, m in ipairs(members) do
        if not isAlt[m.guid] then
            tops[#tops + 1] = m
        end
    end
    table.sort(tops, SortMembers)

    local rows = {}
    for _, top in ipairs(tops) do
        local all = { top }
        local alts = altsOf[top.guid] or {}
        table.sort(alts, SortMembers)
        for _, a in ipairs(alts) do
            all[#all + 1] = a
        end
        -- Class filter: only matching characters; an alt is indented only under
        -- a main that is shown too.
        local group = {}
        for _, m in ipairs(all) do
            if not filtering or classFilter[m.class] then
                group[#group + 1] = m
            end
        end
        local mainShown = group[1] == top
        -- A group shows whole when any member is online / matches the search.
        local anyOnline, anyMatch = false, false
        for _, m in ipairs(group) do
            anyOnline = anyOnline or m.online
            anyMatch = anyMatch or Matches(m)
        end
        if (showOffline or anyOnline) and anyMatch then
            for _, m in ipairs(group) do
                rows[#rows + 1] = {
                    member = m,
                    profs = profs[m.guid],
                    mainGUID = (m ~= top and mainShown) and top.guid or nil,
                    isMain = Guild.Roster:IsMain(m.guid),
                }
            end
        end
    end
    for i, row in ipairs(rows) do
        row.index = i
    end

    local empty = panel.List.EmptyText
    if #members == 0 then
        empty:SetText(
            Guild:InBattleground() and "The guild roster is " .. Guild.BG_TEXT:lower()
                or IsInGuild() and "Loading the guild roster..."
                or "Not in a guild."
        )
        empty:Show()
    elseif #rows == 0 then
        empty:SetText("No member matches.")
        empty:Show()
    else
        empty:Hide()
    end
    panel.List.ScrollBox:SetDataProvider(CreateDataProvider(rows), ScrollBoxConstants.RetainScrollPosition)
end
