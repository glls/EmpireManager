-- Event view and create panels (Guild.xml), docked right of the main window
-- like Blizzard's calendar event frames (GUILD_PLAN.md §5b C). One shows at a time.
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local Panels = {}
Guild.Panels = Panels

local ROLE_ORDER = { "tank", "healer", "dps" }
local ROLE_ATLAS_KEY = { tank = "TANK", healer = "HEALER", dps = "DAMAGER" }
local MINUTES = { 0, 15, 30, 45 }

local function RoleAtlas(role)
    return GetIconForRole(ROLE_ATLAS_KEY[role])
end

local function FullDate(year, month, day)
    local t = Guild.Calendar.DateOf(year, month, day)
    return string.format(
        "%s, %s %d, %d",
        CALENDAR_WEEKDAY_NAMES[t.wday],
        Guild.Calendar.MONTH_NAMES[t.month],
        t.day,
        t.year
    )
end

local function Error(msg)
    UIErrorsFrame:AddMessage(msg, 1, 0.1, 0.1)
end

-- The Sidecar uses the same spot right of the main window.
local function ClearSpot()
    if EmpireManagerSidecar and EmpireManagerSidecar:IsShown() then
        EM:CloseSidecar()
    end
end

function Panels:HideAll()
    EMGuildViewEventFrame:Hide()
    EMGuildCreateEventFrame:Hide()
end

-------------------------------------------------------------------------------
-- Invite and announce (creator, guild events)
-------------------------------------------------------------------------------

-- Same flow as Blizzard's calendar raid invite (Blizzard_Calendar.lua,
-- CalendarCreateEventRaidInviteButton_OnClick): invite what fits; when more
-- people are signed up than a party holds, form a raid first, then click again.
local convertPending = false

local function GroupGUIDs()
    local set = {}
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            local g = UnitGUID("raid" .. i)
            if g then
                set[g] = true
            end
        end
    else
        for i = 1, GetNumSubgroupMembers() do
            local g = UnitGUID("party" .. i)
            if g then
                set[g] = true
            end
        end
    end
    return set
end

--- Signed-up members (status "signed") who are online, not you, not in your group.
local function InviteCandidates(eventID)
    local inGroup = GroupGUIDs()
    local list = {}
    for _, s in ipairs(Guild:GetSignups(eventID)) do
        if
            s.status == "signed"
            and s.owner ~= EM.playerGUID
            and not inGroup[s.owner]
            and Guild:IsMemberOnline(s.owner)
            and s.ownerName
        then
            list[#list + 1] = s.ownerName
        end
    end
    return list
end

local function InviteSignedUp(eventID)
    local list = InviteCandidates(eventID)
    if #list == 0 then
        return
    end
    local members = GetNumGroupMembers()
    local maxCount
    if not IsInRaid() then
        if members + #list > MAX_PARTY_MEMBERS + 1 then
            convertPending = true
            if members > 0 then
                C_PartyInfo.ConvertToRaid()
                EM:ChatMsg("Converting to a raid: click Invite again to invite the rest.", true)
                return
            end
        end
        maxCount = MAX_PARTY_MEMBERS + 1 - math.max(members, 1)
    else
        maxCount = MAX_RAID_MEMBERS - members
    end
    for i = 1, math.min(#list, maxCount) do
        C_PartyInfo.InviteUnit(list[i])
    end
end

do
    local f = CreateFrame("Frame")
    f:RegisterEvent("GROUP_ROSTER_UPDATE")
    f:SetScript("OnEvent", function()
        -- Not in a party at the first click: form the raid once the party exists.
        if convertPending and IsInGroup() and not IsInRaid() and UnitIsGroupLeader("player") then
            C_PartyInfo.ConvertToRaid()
            EM:ChatMsg("Converting to a raid: click Invite again to invite the rest.", true)
        end
        if IsInRaid() then
            convertPending = false
        end
        Panels:RefreshView()
    end)
end

local ANNOUNCE_GAP = 60
local lastAnnounce = {}

local function Announce(rec)
    -- Guild chat is paused in battlegrounds too.
    local canWrite, why = Guild:CanWrite()
    if not canWrite then
        Error(why)
        return
    end
    local last = lastAnnounce[rec.id]
    if last and GetTime() - last < ANNOUNCE_GAP then
        Error("Already announced, wait a minute.")
        return
    end
    lastAnnounce[rec.id] = GetTime()
    local typeInfo = Guild.EVENT_TYPE_BY_KEY[rec.type]
    local t = Guild.Calendar.DateOf(rec.year, rec.month, rec.day)
    local msg = string.format(
        "Guild event: %s, %s %s %d, %s (%s). Sign up in EmpireManager: Guild.",
        rec.title or "",
        CALENDAR_WEEKDAY_NAMES[t.wday],
        Guild.Calendar.MONTH_NAMES[t.month],
        t.day,
        Guild.Calendar.FormatTime(rec.hour, rec.minute),
        typeInfo and typeInfo.label or rec.type
    )
    local send = C_ChatInfo and C_ChatInfo.SendChatMessage or SendChatMessage
    send(msg, "GUILD")
end

-------------------------------------------------------------------------------
-- View panel
-------------------------------------------------------------------------------

local view = EMGuildViewEventFrame

local function InitView()
    view.Header:Setup("Guild Event")
    view.CloseButton:SetScript("OnClick", function()
        view:Hide()
    end)

    view.roleButtons = { tank = view.RoleTank, healer = view.RoleHealer, dps = view.RoleDps }
    -- Hidden for personal events.
    view.signupRegions = {
        view.SignUpButton,
        view.TentativeButton,
        view.DeclineButton,
        view.RoleLabel,
        view.RoleTank,
        view.RoleHealer,
        view.RoleDps,
        view.Divider,
        view.Counts,
        view.List,
    }
    for _, role in ipairs(ROLE_ORDER) do
        local b = view.roleButtons[role]
        b.Icon:SetAtlas(RoleAtlas(role))
        b:SetScript("OnClick", function()
            view.selectedRole = role
            Panels:UpdateRoleButtons()
            -- Changing the role of an existing sign-up applies right away.
            local mine = view.eventID and Guild:GetSignup(view.eventID)
            if mine and mine.status ~= "declined" then
                local ok, err = Guild:SetSignup(view.eventID, mine.status, role)
                if not ok then
                    Error(err)
                end
            end
        end)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine(Guild.ROLES[role], 1, 1, 1)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", GameTooltip_Hide)
    end

    local function Respond(status)
        if not view.eventID then
            return
        end
        local role = view.selectedRole
        if status ~= "declined" and not role then
            Error("Pick a role first.")
            return
        end
        local ok, err = Guild:SetSignup(view.eventID, status, status ~= "declined" and role or nil)
        if not ok then
            Error(err)
        end
    end
    view.SignUpButton:SetScript("OnClick", function()
        Respond("signed")
    end)
    view.TentativeButton:SetScript("OnClick", function()
        Respond("tentative")
    end)
    view.DeclineButton:SetScript("OnClick", function()
        Respond("declined")
    end)

    view.EditButton:SetScript("OnClick", function()
        if view.eventID then
            Panels:ShowEdit(view.eventID)
        end
    end)
    view.InviteButton:SetMotionScriptsWhileDisabled(true)
    view.InviteButton:SetScript("OnClick", function()
        if view.eventID then
            InviteSignedUp(view.eventID)
        end
    end)
    view.InviteButton:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Invite", 1, 0.82, 0)
        local n = view.eventID and #InviteCandidates(view.eventID) or 0
        GameTooltip:AddLine(
            string.format("Invites the %d signed-up members who are online and not in your group.", n),
            1,
            1,
            1,
            true
        )
        GameTooltip:AddLine(
            "More than a party holds: the group becomes a raid first, then click again for the rest.",
            1,
            1,
            1,
            true
        )
        GameTooltip:Show()
    end)
    view.InviteButton:SetScript("OnLeave", GameTooltip_Hide)

    view.AnnounceButton:SetScript("OnClick", function()
        local rec = view.eventID and Guild:GetEvent(view.eventID)
        if rec and not rec.personal then
            Announce(rec)
        end
    end)
    view.AnnounceButton:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Announce", 1, 0.82, 0)
        GameTooltip:AddLine(
            "Posts the event (title, day, time, type) in guild chat, so members without the addon see it too.",
            1,
            1,
            1,
            true
        )
        GameTooltip:Show()
    end)
    view.AnnounceButton:SetScript("OnLeave", GameTooltip_Hide)

    -- Same red as the storage rule dialog's Delete (Tabs.lua).
    view.DeleteButton:SetText("|cffff4444Delete|r")
    view.DeleteButton:SetScript("OnClick", function()
        local rec = view.eventID and Guild:GetEvent(view.eventID)
        if rec then
            StaticPopup_Show("EMG_DELETE_EVENT", rec.title or "", nil, { eventID = rec.id })
        end
    end)

    local scrollView = CreateScrollBoxListLinearView()
    scrollView:SetElementInitializer("EMGuildSignupRowTemplate", function(row, rec)
        if rec.role then
            row.RoleIcon:SetAtlas(RoleAtlas(rec.role))
            row.RoleIcon:Show()
        else
            row.RoleIcon:Hide()
        end
        row.Name:SetText(rec.ownerName or "?")
        local cc = rec.class and RAID_CLASS_COLORS[rec.class]
        if cc then
            row.Name:SetTextColor(cc.r, cc.g, cc.b)
        else
            row.Name:SetTextColor(1, 1, 1)
        end
        local sc = Guild.Calendar.STATUS_COLORS[rec.status] or NORMAL_FONT_COLOR
        row.Status:SetText(Guild.SIGNUP_STATUS[rec.status] or "")
        row.Status:SetTextColor(sc.r, sc.g, sc.b)
    end)
    ScrollUtil.InitScrollBoxListWithScrollBar(view.List.ScrollBox, view.List.ScrollBar, scrollView)
end

function Panels:UpdateRoleButtons()
    for role, b in pairs(view.roleButtons) do
        local selected = view.selectedRole == role
        b.Icon:SetDesaturated(not selected)
        b.Icon:SetAlpha(selected and 1 or 0.5)
    end
end

function Panels:ShowEvent(eventID)
    local rec = Guild:GetEvent(eventID)
    if not rec then
        return
    end
    ClearSpot()
    EMGuildCreateEventFrame:Hide()
    if view.eventID ~= eventID then
        local mine = Guild:GetSignup(eventID)
        view.selectedRole = mine and mine.role or nil
    end
    view.eventID = eventID
    view:Show()
    self:RefreshView()
end

function Panels:RefreshView()
    if not view:IsShown() then
        return
    end
    local rec = view.eventID and Guild:GetEvent(view.eventID)
    if not rec then
        view:Hide()
        return
    end
    local typeInfo = Guild.EVENT_TYPE_BY_KEY[rec.type]
    local personal = rec.personal == true
    view.Header:Setup(personal and "Personal Event" or "Guild Event")
    view.Icon:SetTexture(Guild.Calendar.EVENT_ICONS[rec.type] or Guild.Calendar.EVENT_ICONS.other)
    view.Title:SetText(rec.title or "")
    view.TypeName:SetText(
        (typeInfo and typeInfo.label or rec.type) .. (personal and ", personal (only you)" or ", guild")
    )
    view.CreatorName:SetText("Created by " .. (rec.ownerName or "?"))
    view.DateLabel:SetText(
        FullDate(rec.year, rec.month, rec.day) .. "  " .. Guild.Calendar.FormatTime(rec.hour, rec.minute)
    )
    view.Description.Text:SetText(rec.note or "")

    -- Personal events take no sign-ups (Events.lua SetSignup).
    for _, region in ipairs(view.signupRegions) do
        region:SetShown(not personal)
    end

    local mine = Guild:GetSignup(rec.id)
    local current = mine and mine.status
    view.SignUpButton:SetButtonState(current == "signed" and "PUSHED" or "NORMAL", current == "signed")
    view.TentativeButton:SetButtonState(current == "tentative" and "PUSHED" or "NORMAL", current == "tentative")
    view.DeclineButton:SetButtonState(current == "declined" and "PUSHED" or "NORMAL", current == "declined")
    self:UpdateRoleButtons()

    local canEdit = Guild:CanEditEvent(rec)
    view.EditButton:SetShown(canEdit)
    view.DeleteButton:SetShown(canEdit)
    view.AnnounceButton:SetShown(canEdit and not personal)
    view.InviteButton:SetShown(canEdit and not personal)
    view.InviteButton:SetEnabled(#InviteCandidates(rec.id) > 0)

    local counts = Guild:RoleCounts(rec.id)
    view.Counts:SetText(string.format("Tank %d, Healer %d, DPS %d", counts.tank, counts.healer, counts.dps))
    view.List.ScrollBox:SetDataProvider(
        CreateDataProvider(Guild:GetSignups(rec.id)),
        ScrollBoxConstants.RetainScrollPosition
    )
end

-------------------------------------------------------------------------------
-- Create panel
-------------------------------------------------------------------------------

local create = EMGuildCreateEventFrame

local function InitCreate()
    create.Header:Setup("Create Event")
    create.CloseButton:SetScript("OnClick", function()
        create:Hide()
    end)
    create.TitleEdit:SetScript("OnEnterPressed", EditBox_ClearFocus)
    create.TitleEdit:SetScript("OnEscapePressed", EditBox_ClearFocus)

    create.TypeDropdown:SetWidth(110)
    create.TypeDropdown:SetupMenu(function(_, root)
        for _, t in ipairs(Guild.EVENT_TYPES) do
            root:CreateRadio(t.label, function()
                return create.eventType == t.key
            end, function()
                create.eventType = t.key
                create.Icon:SetTexture(Guild.Calendar.EVENT_ICONS[t.key])
            end)
        end
    end)

    -- Personal: own store, never synced. A guild event cannot become personal
    -- (Events.lua UpdateEvent), so editing one disables the dropdown.
    create.VisibilityDropdown:SetWidth(110)
    create.VisibilityDropdown:SetMotionScriptsWhileDisabled(true)
    create.VisibilityDropdown:SetupMenu(function(_, root)
        root:CreateRadio("Personal", function()
            return create.personal
        end, function()
            create.personal = true
        end)
        root:CreateRadio("Guild", function()
            return not create.personal
        end, function()
            create.personal = false
        end)
    end)
    create.VisibilityDropdown:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Visibility", 1, 0.82, 0)
        GameTooltip:AddLine("Personal: only your characters in this guild see it. No sign-ups.", 1, 1, 1, true)
        GameTooltip:AddLine(
            "Guild: every member running EmpireManager: Guild sees it and can sign up.",
            1,
            1,
            1,
            true
        )
        if not self:IsEnabled() then
            GameTooltip:AddLine("A guild event cannot become personal.", 1, 1, 1, true)
        end
        GameTooltip:Show()
    end)
    create.VisibilityDropdown:SetScript("OnLeave", GameTooltip_Hide)

    create.HourDropdown:SetWidth(70)
    create.HourDropdown:SetupMenu(function(_, root)
        for h = 0, 23 do
            root:CreateRadio(string.format("%02d", h), function()
                return create.hour == h
            end, function()
                create.hour = h
            end)
        end
    end)

    create.MinuteDropdown:SetWidth(70)
    create.MinuteDropdown:SetupMenu(function(_, root)
        for _, m in ipairs(MINUTES) do
            root:CreateRadio(string.format("%02d", m), function()
                return create.minute == m
            end, function()
                create.minute = m
            end)
        end
    end)

    create.CreateButton:SetScript("OnClick", function()
        local title = strtrim(create.TitleEdit:GetText() or "")
        if title == "" then
            Error("Enter a title.")
            return
        end
        local d = create.date
        local fields = {
            title = title,
            type = create.eventType,
            year = d.year,
            month = d.month,
            day = d.day,
            hour = create.hour,
            minute = create.minute,
            note = strtrim(create.Description.ScrollingEditBox:GetInputText() or ""),
            personal = create.personal,
        }
        local rec, err
        if create.editID then
            rec, err = Guild:UpdateEvent(create.editID, fields)
        else
            rec, err = Guild:CreateEvent(fields)
        end
        if not rec then
            Error(err)
            return
        end
        create:Hide()
        Panels:ShowEvent(rec.id)
    end)
end

function Panels:ShowCreate()
    if not Guild:CanCreateEvents() then
        Error("You are not in a guild.")
        return
    end
    ClearSpot()
    view:Hide()
    create.editID = nil
    create.Header:Setup("Create Event")
    -- Default personal (user, 2026-12-09): nothing reaches the guild by accident.
    create.personal = true
    create.VisibilityDropdown:SetEnabled(true)
    create.CreateButton:SetText("Create")
    create.TitleEdit:SetText("")
    create.Description.ScrollingEditBox:ClearText()
    create.eventType = create.eventType or "raid"
    create.hour = create.hour or 20
    create.minute = create.minute or 0
    self:OpenCreatePanel()
    self:OnDateSelected()
    create.TitleEdit:SetFocus()
end

--- The create panel, prefilled. It keeps the event's date until another grid day
--- is clicked, which moves the event (same as create).
function Panels:ShowEdit(eventID)
    local rec = Guild:GetEvent(eventID)
    if not Guild:CanEditEvent(rec) then
        Error("Only the creator can edit this event.")
        return
    end
    ClearSpot()
    view:Hide()
    create.editID = rec.id
    create.Header:Setup("Edit Event")
    create.personal = rec.personal == true
    create.VisibilityDropdown:SetEnabled(create.personal)
    create.CreateButton:SetText("Save")
    create.TitleEdit:SetText(rec.title or "")
    create.Description.ScrollingEditBox:SetText(rec.note or "")
    create.eventType = rec.type
    create.hour = rec.hour
    create.minute = rec.minute
    create.date = { year = rec.year, month = rec.month, day = rec.day }
    create.DateLabel:SetText(FullDate(rec.year, rec.month, rec.day))
    self:OpenCreatePanel()
end

function Panels:OpenCreatePanel()
    create.Icon:SetTexture(Guild.Calendar.EVENT_ICONS[create.eventType])
    create.TypeDropdown:GenerateMenu()
    create.VisibilityDropdown:GenerateMenu()
    create.HourDropdown:GenerateMenu()
    create.MinuteDropdown:GenerateMenu()
    create:Show()
end

--- The create panel follows the day selected in the grid.
function Panels:OnDateSelected()
    if not create:IsShown() then
        return
    end
    local d = Guild.Calendar:SelectedDate()
    create.date = d
    create.DateLabel:SetText(FullDate(d.year, d.month, d.day))
end

-------------------------------------------------------------------------------

StaticPopupDialogs["EMG_DELETE_EVENT"] = {
    text = "Delete the event \"%s\"?",
    button1 = DELETE,
    button2 = CANCEL,
    OnAccept = function(self)
        local eventID = self.data and self.data.eventID
        if not eventID then
            return
        end
        local ok, err = Guild:DeleteEvent(eventID)
        if not ok then
            Error(err)
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    showAlert = true,
    preferredIndex = 3,
}

InitView()
InitCreate()

EM.RegisterMessage("EmpireManager_GuildPanels", "EMG_EVENTS_CHANGED", function()
    Panels:RefreshView()
end)
