-- Month grid of Guild > Events, in Blizzard's calendar look (art and texture
-- coords from Blizzard_Calendar, wow-ui-source `forever`), our own data.
-- Blizzard's templates are not inherited: their scripts drive CalendarFrame
-- and C_Calendar. Cells are smaller than Blizzard's 91x91 to fit the main window.
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local Calendar = {}
Guild.Calendar = Calendar

local CELL_W, CELL_H = 105, 63
local HEADER_H = 47 -- month banner (36) + the year tab below it
local WEEKDAY_H = 20
local LINE_H, LINE_GAP = 12, 1
local MAX_LINES = 3
local NUM_CELLS = 42

local TEX = "Interface\\Calendar\\"
local BG_TEX_W = 90 / 256 - 0.001 -- Blizzard's fudge factor against seams
local WEEKDAY_TEX_TOP, WEEKDAY_TEX_H = 180 / 256, 28 / 256 - 0.001
-- Event art fills the cell; crop top and bottom to keep the square art undistorted.
local ICON_CROP = (1 - CELL_H / CELL_W) / 2

local EVENT_ICONS = {
    raid = "Interface\\LFGFrame\\LFGIcon-Raid",
    dungeon = "Interface\\LFGFrame\\LFGIcon-Dungeon",
    pvp = TEX .. "UI-Calendar-Event-PVP",
    meeting = TEX .. "MeetingIcon",
    other = TEX .. "UI-Calendar-Event-Other",
}
do
    local faction = UnitFactionGroup("player")
    if faction == "Alliance" then
        EVENT_ICONS.pvp = TEX .. "UI-Calendar-Event-PVP02"
    elseif faction == "Horde" then
        EVENT_ICONS.pvp = TEX .. "UI-Calendar-Event-PVP01"
    end
end

-- Title colors, as Blizzard colors invite status; the creator gets the moderator color.
local CREATOR_COLOR = { r = 0.54, g = 0.75, b = 1.0 }
-- Personal events (own store, not synced): light purple, picked to stand apart.
local PERSONAL_COLOR = { r = 0.8, g = 0.6, b = 1.0 }
local STATUS_COLORS = {
    signed = GREEN_FONT_COLOR,
    tentative = ORANGE_FONT_COLOR,
    declined = RED_FONT_COLOR,
}

local MONTH_NAMES = {
    MONTH_JANUARY,
    MONTH_FEBRUARY,
    MONTH_MARCH,
    MONTH_APRIL,
    MONTH_MAY,
    MONTH_JUNE,
    MONTH_JULY,
    MONTH_AUGUST,
    MONTH_SEPTEMBER,
    MONTH_OCTOBER,
    MONTH_NOVEMBER,
    MONTH_DECEMBER,
}

-- Blizzard_Calendar sets CALENDAR_FIRST_WEEKDAY (per client language) when it loads;
-- before that the global already holds another value (Sunday, read from screenshots,
-- not measured), so the grid switched order once Blizzard's calendar was opened. Load
-- it before the first draw (not in combat: retried on the next draw).
local function FirstWeekday()
    if not InCombatLockdown() and not C_AddOns.IsAddOnLoaded("Blizzard_Calendar") then
        pcall(C_AddOns.LoadAddOn, "Blizzard_Calendar")
    end
    return CALENDAR_FIRST_WEEKDAY or 2
end

-- Lua's time() normalizes day 0, day 32, month 13, so plain arithmetic works.
local function DateOf(year, month, day)
    return date("*t", time({ year = year, month = month, day = day, hour = 12 }))
end

local function FormatTime(hour, minute)
    if GameTime_GetFormattedTime then
        return GameTime_GetFormattedTime(hour, minute, true)
    end
    return string.format("%02d:%02d", hour, minute)
end

local function TitleColor(rec)
    if rec.personal then
        return PERSONAL_COLOR
    end
    if rec.owner == EM.playerGUID then
        return CREATOR_COLOR
    end
    local signup = Guild:GetSignup(rec.id)
    return signup and STATUS_COLORS[signup.status] or NORMAL_FONT_COLOR
end

-- Shared with the view / create panels (Panels.lua).
Calendar.EVENT_ICONS = EVENT_ICONS
Calendar.STATUS_COLORS = STATUS_COLORS
Calendar.MONTH_NAMES = MONTH_NAMES
Calendar.FormatTime = FormatTime
Calendar.DateOf = DateOf

-------------------------------------------------------------------------------
-- Holidays (read-only from C_Calendar, GUILD_PLAN.md §5c 3). Forever's calendar
-- holds only HOLIDAY entries (measured). C_Calendar keeps one month, shared with
-- Blizzard's calendar, and serves that month +-1. Nothing is saved.
-------------------------------------------------------------------------------

local holidays = {} -- ["y-m-d"] = { { title, startTime, endTime }, ... }
-- Days that get the marker: a holiday's start or end, not its ongoing days
-- (Blizzard_Calendar.lua shows begin/end the same way, and hides dontDisplayEnd).
local holidayMarker = {} -- ["y-m-d"] = true
local calendarOpened = false

local function DayKey(year, month, day)
    return year .. "-" .. month .. "-" .. day
end

local function LoadHolidays(year, month)
    if not calendarOpened then
        calendarOpened = true
        C_Calendar.OpenCalendar()
    end
    -- Moving the shared month while Blizzard's calendar is open would move its view.
    -- Then only what it holds (its month +-1) shows. The check avoids a refresh loop.
    local cur = C_Calendar.GetMonthInfo(0)
    local blizzardOpen = CalendarFrame and CalendarFrame:IsShown()
    if not blizzardOpen and cur and (cur.month ~= month or cur.year ~= year) then
        C_Calendar.SetAbsMonth(month, year)
    end
    wipe(holidays)
    wipe(holidayMarker)
    for offset = -1, 1 do
        local info = C_Calendar.GetMonthInfo(offset)
        if info then
            for day = 1, info.numDays do
                for i = 1, C_Calendar.GetNumDayEvents(offset, day) do
                    local e = C_Calendar.GetDayEvent(offset, day, i)
                    if e and e.calendarType == "HOLIDAY" then
                        local key = DayKey(info.year, info.month, day)
                        holidays[key] = holidays[key] or {}
                        table.insert(holidays[key], { title = e.title, startTime = e.startTime, endTime = e.endTime })
                        if
                            e.sequenceType ~= "ONGOING"
                            and not (e.sequenceType == "END" and e.dontDisplayEnd)
                        then
                            holidayMarker[key] = true
                        end
                    end
                end
            end
        end
    end
end

local function FormatCalendarTime(t)
    return string.format("%s %d %s", MONTH_NAMES[t.month], t.monthDay, FormatTime(t.hour, t.minute))
end

-------------------------------------------------------------------------------
-- Tooltips
-------------------------------------------------------------------------------

local function AddEventTooltip(rec)
    local typeInfo = Guild.EVENT_TYPE_BY_KEY[rec.type]
    local c = TitleColor(rec)
    GameTooltip:AddDoubleLine(rec.title or "", FormatTime(rec.hour, rec.minute), c.r, c.g, c.b, 1, 1, 1)
    local typeLabel = typeInfo and typeInfo.label or rec.type
    if rec.personal then
        GameTooltip:AddLine(typeLabel .. ", personal", 1, 1, 1)
        return
    end
    GameTooltip:AddLine(string.format("%s, by %s", typeLabel, rec.ownerName or "?"), 1, 1, 1)
    local counts = Guild:RoleCounts(rec.id)
    GameTooltip:AddLine(string.format("Tank %d  Healer %d  DPS %d", counts.tank, counts.healer, counts.dps), 1, 1, 1)
    local mine = Guild:GetSignup(rec.id)
    if mine then
        local sc = STATUS_COLORS[mine.status] or NORMAL_FONT_COLOR
        GameTooltip:AddLine(Guild.SIGNUP_STATUS[mine.status], sc.r, sc.g, sc.b)
    end
end

local function Line_OnEnter(line)
    if not line.rec then
        return
    end
    GameTooltip:SetOwner(line, "ANCHOR_RIGHT")
    AddEventTooltip(line.rec)
    GameTooltip:Show()
end

local function Cell_OnEnter(cell)
    local events = cell.events or {}
    local hols = cell.holidays
    if #events == 0 and not hols then
        return
    end
    GameTooltip:SetOwner(cell, "ANCHOR_RIGHT")
    for i, rec in ipairs(events) do
        if i > 1 then
            GameTooltip:AddLine(" ")
        end
        AddEventTooltip(rec)
    end
    if hols then
        if #events > 0 then
            GameTooltip:AddLine(" ")
        end
        GameTooltip:AddLine("Holidays", 1, 0.82, 0)
        for _, h in ipairs(hols) do
            GameTooltip:AddLine(h.title, 1, 1, 1)
            if h.startTime and h.endTime then
                GameTooltip:AddLine(
                    FormatCalendarTime(h.startTime) .. " - " .. FormatCalendarTime(h.endTime),
                    1,
                    1,
                    1
                )
            end
        end
    end
    GameTooltip:Show()
end

-------------------------------------------------------------------------------
-- Widgets
-------------------------------------------------------------------------------

local function CreateLine(cell)
    local line = CreateFrame("Button", nil, cell)
    line:SetSize(CELL_W - 8, LINE_H)
    line.Text1 = line:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    line.Text1:SetJustifyH("LEFT")
    line.Text1:SetWordWrap(false)
    line.Text2 = line:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    local hl = line:CreateTexture(nil, "HIGHLIGHT")
    hl:SetTexture(TEX .. "EventHighlight")
    hl:SetTexCoord(0, 1, 0, 0.5)
    hl:SetBlendMode("ADD")
    hl:SetPoint("TOPLEFT", -2, 1)
    hl:SetPoint("BOTTOMRIGHT", 2, -2)
    line:SetScript("OnEnter", Line_OnEnter)
    line:SetScript("OnLeave", GameTooltip_Hide)
    line:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    line:SetScript("OnClick", function(self, button)
        if button == "RightButton" then
            Calendar:SelectCell(self:GetParent())
            Calendar:ShowDayMenu(self:GetParent())
        elseif self.rec then
            Calendar:SelectCell(self:GetParent())
            Guild.Panels:ShowEvent(self.rec.id)
        end
    end)
    line:Hide()
    return line
end

local function CreateCell(parent, index)
    local cell = CreateFrame("Button", nil, parent)
    cell:SetSize(CELL_W, CELL_H)
    cell:SetID(index)

    local bg = cell:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetTexture(TEX .. "CalendarBackground")
    local left = random(0, 1) * BG_TEX_W
    local top = random(0, 1) * BG_TEX_W
    bg:SetTexCoord(left, left + BG_TEX_W, top, top + BG_TEX_W)

    cell.EventTexture = cell:CreateTexture(nil, "BORDER")
    cell.EventTexture:SetAllPoints()
    cell.EventTexture:Hide()

    cell.EventBackground = cell:CreateTexture(nil, "ARTWORK")
    cell.EventBackground:SetTexture(TEX .. "CalendarEventBackground")
    cell.EventBackground:SetTexCoord(0, 0.671875, 0, 0.671875)
    cell.EventBackground:SetPoint("TOPLEFT", 0, -18)
    cell.EventBackground:SetPoint("BOTTOMRIGHT")
    cell.EventBackground:Hide()

    -- Days outside the viewed month (Blizzard uses shaped shadow art here).
    cell.Dark = cell:CreateTexture(nil, "OVERLAY", nil, 7)
    cell.Dark:SetAllPoints()
    cell.Dark:SetColorTexture(0, 0, 0, 0.55)
    cell.Dark:Hide()

    cell.Date = cell:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    cell.Date:SetPoint("CENTER", cell, "TOPLEFT", 16, -14)

    -- Holiday marker; names in the day tooltip.
    cell.Holiday = cell:CreateTexture(nil, "OVERLAY")
    cell.Holiday:SetTexture("Interface\\COMMON\\ReputationStar")
    cell.Holiday:SetTexCoord(0, 0.5, 0, 0.5)
    cell.Holiday:SetSize(14, 14)
    cell.Holiday:SetPoint("LEFT", cell.Date, "RIGHT", 2, 0)
    cell.Holiday:Hide()

    local hl = cell:CreateTexture(nil, "HIGHLIGHT")
    hl:SetTexture(TEX .. "Highlights")
    hl:SetTexCoord(0, 0.34375, 0, 0.6875)
    hl:SetBlendMode("ADD")
    hl:SetPoint("TOPLEFT", 1, -1)
    hl:SetPoint("BOTTOMRIGHT", -1, 1)
    hl:SetAlpha(0.5)
    cell.Highlight = hl

    cell.More = CreateFrame("Button", nil, cell)
    cell.More:SetSize(15, 11)
    cell.More:SetPoint("TOPRIGHT", -5, -7)
    cell.More:SetNormalTexture(TEX .. "MoreArrow")
    cell.More:GetNormalTexture():SetTexCoord(0, 0.9375, 0, 0.6875)
    cell.More:SetScript("OnEnter", function(self)
        Cell_OnEnter(self:GetParent())
    end)
    cell.More:SetScript("OnLeave", GameTooltip_Hide)
    cell.More:Hide()

    cell.lines = {}
    for i = 1, MAX_LINES do
        cell.lines[i] = CreateLine(cell)
    end

    cell:SetScript("OnEnter", Cell_OnEnter)
    cell:SetScript("OnLeave", GameTooltip_Hide)
    cell:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    cell:SetScript("OnClick", function(self, button)
        Calendar:SelectCell(self)
        if button == "RightButton" then
            Calendar:ShowDayMenu(self)
        end
    end)
    cell:SetScript("OnDoubleClick", function(self)
        if Guild:CanCreateEvents() then
            Guild.Panels:ShowCreate()
        end
    end)
    return cell
end

function Calendar:Init(panel)
    self.panel = panel
    local now = C_DateAndTime.GetCurrentCalendarTime()
    self.year, self.month = now.year, now.month

    local gridW = CELL_W * 7
    local grid = CreateFrame("Frame", nil, panel)
    grid:SetSize(gridW, HEADER_H + WEEKDAY_H + CELL_H * 6)
    grid:SetPoint("TOP")
    self.grid = grid

    -- Month banner, year tab, prev/next buttons.
    local monthBg = grid:CreateTexture(nil, "OVERLAY")
    monthBg:SetTexture(TEX .. "CalendarBackground")
    monthBg:SetTexCoord(0, 0.5546875, 0.828125, 0.96875)
    monthBg:SetSize(142, 36)
    monthBg:SetPoint("TOP")
    self.MonthName = grid:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
    self.MonthName:SetPoint("CENTER", monthBg)

    local yearBg = grid:CreateTexture(nil, "ARTWORK")
    yearBg:SetTexture(TEX .. "CalendarBackground")
    yearBg:SetTexCoord(0, 0.5546875, 0.828125, 0.96875)
    yearBg:SetSize(47, 24)
    yearBg:SetPoint("TOP", monthBg, "BOTTOM", -2, 13)
    self.YearName = grid:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    self.YearName:SetPoint("CENTER", yearBg, 0, -1)

    local function NavButton(dir)
        local b = CreateFrame("Button", nil, grid)
        b:SetSize(32, 32)
        local name = dir < 0 and "PrevPage" or "NextPage"
        b:SetNormalTexture("Interface\\Buttons\\UI-SpellbookIcon-" .. name .. "-Up")
        b:SetPushedTexture("Interface\\Buttons\\UI-SpellbookIcon-" .. name .. "-Down")
        b:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
        if dir < 0 then
            b:SetPoint("RIGHT", monthBg, "LEFT", 0, -1)
        else
            b:SetPoint("LEFT", monthBg, "RIGHT", 0, -1)
        end
        b:SetScript("OnClick", function()
            Calendar:ShiftMonth(dir)
        end)
        return b
    end
    NavButton(-1)
    NavButton(1)

    local newEvent = CreateFrame("Button", nil, grid, "UIPanelButtonTemplate")
    newEvent:SetSize(95, 22)
    newEvent:SetPoint("TOPRIGHT", 0, -6)
    newEvent:SetText("New Event")
    newEvent:SetMotionScriptsWhileDisabled(true)
    newEvent:SetScript("OnClick", function()
        Guild.Panels:ShowCreate()
    end)
    newEvent:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("New Event", 1, 0.82, 0)
        GameTooltip:AddLine("Creates an event on the selected day (today if none).", 1, 1, 1, true)
        if not self:IsEnabled() then
            GameTooltip:AddLine(Guild:InBattleground() and Guild.BG_TEXT or "You are not in a guild.", 1, 1, 1, true)
        end
        GameTooltip:Show()
    end)
    newEvent:SetScript("OnLeave", GameTooltip_Hide)
    self.NewEventButton = newEvent

    -- Weekday row.
    self.weekdayNames = {}
    for i = 1, 7 do
        local wbg = grid:CreateTexture(nil, "BACKGROUND")
        wbg:SetTexture(TEX .. "CalendarBackground")
        local l = (i % 2) * BG_TEX_W
        wbg:SetTexCoord(l, l + BG_TEX_W, WEEKDAY_TEX_TOP, WEEKDAY_TEX_TOP + WEEKDAY_TEX_H)
        wbg:SetSize(CELL_W, WEEKDAY_H)
        wbg:SetPoint("TOPLEFT", (i - 1) * CELL_W, -HEADER_H)
        local name = grid:CreateFontString(nil, "ARTWORK", "GameFontNormal")
        name:SetPoint("CENTER", wbg)
        name:SetTextColor(1, 1, 0.604)
        self.weekdayNames[i] = name
    end

    -- Day cells.
    self.cells = {}
    for i = 1, NUM_CELLS do
        local cell = CreateCell(grid, i)
        local col = (i - 1) % 7
        local row = math.floor((i - 1) / 7)
        cell:SetPoint("TOPLEFT", col * CELL_W, -(HEADER_H + WEEKDAY_H + row * CELL_H))
        self.cells[i] = cell
    end

    -- Today marker: Blizzard's glow only (static; Blizzard pulses it). Its silver
    -- frame art is left out (user). Sizes: Blizzard's art around a 91x91 cell, with
    -- the overhang halved for our smaller cells.
    local TODAY_ART = 0.5
    local today = CreateFrame("Frame", nil, grid)
    today:SetSize(CELL_W + (145 - 91) * TODAY_ART, CELL_H + (140 - 91) * TODAY_ART)
    local glow = today:CreateTexture(nil, "OVERLAY")
    glow:SetTexture(TEX .. "CurrentDay")
    glow:SetTexCoord(0.5625, 1, 0, 0.5078125)
    glow:SetBlendMode("ADD")
    glow:SetSize(CELL_W + (112 - 91) * TODAY_ART, CELL_H + (130 - 91) * TODAY_ART)
    glow:SetPoint("CENTER", 2 * TODAY_ART, 15 * TODAY_ART)
    glow:SetAlpha(0.6)
    today:EnableMouse(false)
    today:Hide()
    self.Today = today

    -- Holiday data arrives after OpenCalendar / SetAbsMonth.
    local listener = CreateFrame("Frame", nil, panel)
    listener:RegisterEvent("CALENDAR_UPDATE_EVENT_LIST")
    listener:SetScript("OnEvent", function()
        if panel:IsVisible() then
            Calendar:Refresh()
        end
    end)

    panel:EnableMouseWheel(true)
    panel:SetScript("OnMouseWheel", function(_, delta)
        Calendar:ShiftMonth(delta > 0 and -1 or 1)
    end)
end

--- Back to the current month with no day selected (New Event then targets today).
function Calendar:GoToToday()
    local now = C_DateAndTime.GetCurrentCalendarTime()
    self.year, self.month = now.year, now.month
    self.selectedDate = nil
end

function Calendar:ShiftMonth(dir)
    local t = DateOf(self.year, self.month + dir, 1)
    self.year, self.month = t.year, t.month
    self:Refresh()
end

function Calendar:SelectCell(cell)
    if self.selected and self.selected ~= cell then
        self.selected:UnlockHighlight()
        self.selected.Highlight:SetAlpha(0.5)
    end
    self.selected = cell
    cell:LockHighlight()
    cell.Highlight:SetAlpha(1)
    self.selectedDate = { year = cell.year, month = cell.month, day = cell.day }
    -- A day in the previous or next month switches the view to that month.
    if cell.year ~= self.year or cell.month ~= self.month then
        self.year, self.month = cell.year, cell.month
        self:Refresh()
    end
    Guild.Panels:OnDateSelected()
end

--- The selected day, or today when none is selected (server calendar time).
function Calendar:SelectedDate()
    if self.selectedDate then
        return self.selectedDate
    end
    local now = C_DateAndTime.GetCurrentCalendarTime()
    return { year = now.year, month = now.month, day = now.monthDay }
end

--- Right-click menu of a day (Blizzard's calendar offers Create Event the same way).
function Calendar:ShowDayMenu(cell)
    MenuUtil.CreateContextMenu(cell, function(_, root)
        root:CreateTitle(string.format("%s %d", MONTH_NAMES[cell.month], cell.day))
        local create = root:CreateButton("Create Event", function()
            Guild.Panels:ShowCreate()
        end)
        if not Guild:CanCreateEvents() then
            create:SetEnabled(false)
        end
        for _, rec in ipairs(cell.events or {}) do
            root:CreateButton(rec.title or "?", function()
                Guild.Panels:ShowEvent(rec.id)
            end)
        end
    end)
end

local function LayoutLines(cell, events)
    local count = #events
    local big = count == 1
    for i, line in ipairs(cell.lines) do
        local rec = events[i]
        line.rec = rec
        if rec then
            line:ClearAllPoints()
            line.Text1:ClearAllPoints()
            line.Text2:ClearAllPoints()
            line.Text1:SetText(rec.title or "")
            line.Text2:SetText(FormatTime(rec.hour, rec.minute))
            local c = TitleColor(rec)
            line.Text1:SetTextColor(c.r, c.g, c.b)
            if big then
                line:SetHeight(LINE_H * 2)
                line:SetPoint("BOTTOMLEFT", cell, "BOTTOMLEFT", 4, 3)
                line.Text1:SetPoint("TOPLEFT")
                line.Text1:SetPoint("TOPRIGHT")
                line.Text2:SetPoint("BOTTOMLEFT")
                line.Text2:SetJustifyH("LEFT")
            else
                line:SetHeight(LINE_H)
                line:SetPoint("TOPLEFT", cell, "TOPLEFT", 4, -22 - (i - 1) * (LINE_H + LINE_GAP))
                line.Text2:SetPoint("RIGHT")
                line.Text2:SetJustifyH("RIGHT")
                line.Text1:SetPoint("LEFT")
                line.Text1:SetPoint("RIGHT", line.Text2, "LEFT", -2, 0)
            end
            line:Show()
        else
            line:Hide()
        end
    end
    cell.More:SetShown(count > MAX_LINES)

    local first = events[1]
    if first then
        cell.EventTexture:SetTexture(EVENT_ICONS[first.type] or EVENT_ICONS.other)
        cell.EventTexture:SetTexCoord(0, 1, ICON_CROP, 1 - ICON_CROP)
        cell.EventTexture:Show()
        cell.EventBackground:Show()
    else
        cell.EventTexture:Hide()
        cell.EventBackground:Hide()
    end
end

function Calendar:Refresh()
    if not self.cells then
        return
    end
    local year, month = self.year, self.month
    local first = FirstWeekday()

    self.NewEventButton:SetEnabled(Guild:CanCreateEvents() and Guild:CanWrite())
    self.MonthName:SetText(MONTH_NAMES[month])
    self.YearName:SetText(year)
    for i = 1, 7 do
        local weekday = (i - 2 + first) % 7 + 1
        self.weekdayNames[i]:SetText(CALENDAR_WEEKDAY_NAMES[weekday])
    end

    LoadHolidays(year, month)

    local now = C_DateAndTime.GetCurrentCalendarTime()
    local firstOfMonth = DateOf(year, month, 1)
    local leading = (firstOfMonth.wday - first + 7) % 7
    local sel = self.selectedDate
    self.Today:Hide()
    if self.selected then
        self.selected:UnlockHighlight()
        self.selected.Highlight:SetAlpha(0.5)
        self.selected = nil
    end

    for i, cell in ipairs(self.cells) do
        local t = DateOf(year, month, 1 - leading + (i - 1))
        cell.year, cell.month, cell.day = t.year, t.month, t.day
        cell.Date:SetText(t.day)
        cell.Dark:SetShown(t.month ~= month)

        local events = Guild:GetEventsForDay(t.year, t.month, t.day)
        cell.events = events
        LayoutLines(cell, events)
        local key = DayKey(t.year, t.month, t.day)
        cell.holidays = holidays[key]
        cell.Holiday:SetShown(holidayMarker[key] == true)

        if t.year == now.year and t.month == now.month and t.day == now.monthDay then
            self.Today:ClearAllPoints()
            self.Today:SetPoint("CENTER", cell)
            self.Today:SetFrameLevel(cell:GetFrameLevel() + 2)
            self.Today:Show()
        end
        if sel and sel.year == t.year and sel.month == t.month and sel.day == t.day then
            self.selected = cell
            cell:LockHighlight()
            cell.Highlight:SetAlpha(1)
        end
    end
end
