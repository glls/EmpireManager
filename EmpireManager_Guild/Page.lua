-- Guild page of the main window: sub-tabs Roster, Events and Crafts (GUILD_PLAN.md §5b B, §5e, §5f).
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

EMGuildPageMixin = {}

local SUB_TABS = { "Roster", "Events", "Crafts" }

-- Help per sub-tab, read by the main window's info button (Dashboard.lua
-- ResolveTabHelp). First two lines gold, the rest white.
local HELP = {
    Roster = {
        "Guild: Roster",
        "Every member of your guild, with rank, professions and main/alt.",
        " ",
        "A gold * marks a main; its alts are listed under it. Hover a member for rank, zone, note and professions.",
        "Use the search box to filter by name. Untick Show offline to hide offline members.",
        "Classes: tick one or more classes to list only those characters. An alt stays under its main only when the main is listed too.",
        "Hover a member to see the EmpireManager: Guild version they run (members seen this session). /em guild lists them in chat.",
        "Main: pick this character's main from your characters in this guild, or this character itself to mark it as a main. Members running EmpireManager: Guild see it. None shares nothing.",
        "Professions come from the server (icon only) and, with skill, from recipes members share in Crafts.",
    },
    Events = {
        "Guild: Events",
        "A guild calendar shared by members running EmpireManager: Guild, plus your personal events.",
        " ",
        "Click a day to select it. Double-click it or click New Event to create an event there.",
        "Right-click a day for a menu with Create Event and that day's events.",
        "Click an event to view it, sign up (Sign Up, Tentative or Decline) and pick your role.",
        "Every member can create events. Visibility: Personal (default) is seen only by your characters in this guild and takes no sign-ups; Guild is seen by every member running EmpireManager: Guild.",
        "The creator can edit or delete the event from its view. A personal event can be made a guild event later, not the other way round.",
        "On a guild event the creator also gets Announce (posts it in guild chat) and Invite (invites the signed-up members who are online).",
        "Mouse wheel or the arrows change the month. A star marks a day with holidays: hover the day for their names.",
        " ",
        "Event titles: purple = personal, blue = created by you, green = signed up, orange = tentative, red = declined.",
        "A reminder pops up 15 minutes before an event you created, signed up or are tentative for, on any of your characters.",
        "Guild events from the last 30 days onward are kept and synced.",
        "In battlegrounds the game pauses guild features: events stay visible, but nothing can be changed or synced until you leave.",
    },
    Crafts = {
        "Guild: Crafts",
        "Who in the guild can craft what.",
        " ",
        "Search a recipe by name or pick a profession, then click a recipe to list its crafters. Online crafters are listed first.",
        "Shift+click a recipe to link it in chat. Ctrl+click to link the crafted item.",
        " ",
        "Sharing (top right): tick Share this character's recipes, pick its professions, then open each profession window once to send your recipes. Off by default, per character. Crafting professions start ticked; gathering professions, Cooking, First Aid and Fishing start unticked. Unticking removes the recipes you shared.",
        "Only members running EmpireManager: Guild who share their recipes show up here.",
    },
}

function EMGuildPageMixin:OnLoad()
    local content = CreateFrame("Frame", nil, self, "EMGuildPageContentTemplate")
    content:SetAllPoints()
    self.Content = content
    self.panels = { Roster = content.RosterPanel, Events = content.EventsPanel, Crafts = content.CraftsPanel }

    -- Same inset fix as the Roster page: sit right under the sub-tabs, no corner art.
    local inset = content.Inset
    inset:ClearAllPoints()
    inset:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 8)
    inset:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT", 0, 0)
    for _, key in ipairs({ "BGCornerTopLeft", "BGCornerTopRight", "BGCornerBottomLeft", "BGCornerBottomRight" }) do
        if inset[key] then
            inset[key]:Hide()
        end
    end

    Guild.Calendar:Init(content.EventsPanel)
    Guild.CraftsUI:Init(content.CraftsPanel)
    Guild.RosterUI:Init(content.RosterPanel)
    -- Leaving the Guild tab closes the docked event panels.
    self:HookScript("OnHide", function()
        Guild.Panels:HideAll()
    end)

    Mixin(self, TabSystemOwnerMixin)
    TabSystemOwnerMixin.OnLoad(self)
    self:SetTabSystem(content.TabSystem)

    self._selectedTab = 1
    self._tabIDs = {}
    for i, name in ipairs(SUB_TABS) do
        self._tabIDs[i] = self:AddNamedTab(name)
        self:SetTabCallback(self._tabIDs[i], function()
            self._selectedTab = i
            -- The docked event panels belong to Events.
            if name ~= "Events" then
                Guild.Panels:HideAll()
            end
            for key, panel in pairs(self.panels) do
                panel:SetShown(key == name)
            end
            -- Redraw the help tooltip if it is open (same as the Roster tab).
            local infoBtn = EM.dashboardFrame and EM.dashboardFrame.InfoButton
            if infoBtn and infoBtn:IsShown() and GameTooltip:GetOwner() == infoBtn then
                infoBtn:GetScript("OnEnter")(infoBtn)
            end
        end)
    end

    -- Own receiver id: AceEvent keeps one handler per (receiver, message).
    EM.RegisterMessage("EmpireManager_GuildPage", "EMG_EVENTS_CHANGED", function()
        if self:IsVisible() then
            self:Refresh()
        end
    end)
end

function EMGuildPageMixin:OnShow()
    -- Opening the tab starts on the current month.
    Guild.Calendar:GoToToday()
    self:SetTab(self._tabIDs[self._selectedTab or 1])
    self:Refresh()
end

function EMGuildPageMixin:GetHelpLines()
    return HELP[SUB_TABS[self._selectedTab or 1]]
end

function EMGuildPageMixin:Refresh()
    Guild.Calendar:Refresh()
    Guild.CraftsUI:Refresh()
    Guild.RosterUI:Refresh()
end
