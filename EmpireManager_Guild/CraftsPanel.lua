-- Guild > Crafts (GUILD_PLAN.md §5e, Q-5d): "who can craft X". Search box and
-- profession filter over every recipe known in the guild (own characters + synced
-- members); click a recipe to list its crafters with skill and online state.
local EM = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")
local Guild = EM:GetModule("Guild")

local CraftsUI = {}
Guild.CraftsUI = CraftsUI

local panel
local searchText = ""
local profFilter
local selectedRecipe
local recipeIndex = {} -- recipeID -> { prof, crafters = { rec, ... } }

local ONLINE_COLOR = GREEN_FONT_COLOR

local function Stripe(row, index)
    row.Stripe:SetAtlas(index % 2 == 0 and "auctionhouse-rowstripe-1" or "auctionhouse-rowstripe-2")
end

local function ProfLabel(key)
    local info = EM.PROF_INFO_BY_KEY[key]
    return info and (info.label or info.key) or key
end

local function ClassColor(class)
    local cc = class and RAID_CLASS_COLORS[class]
    if cc then
        return cc.r, cc.g, cc.b
    end
    return 1, 1, 1
end

local function SortCrafters(list)
    table.sort(list, function(a, b)
        local ao, bo = Guild:IsMemberOnline(a.owner), Guild:IsMemberOnline(b.owner)
        if ao ~= bo then
            return ao
        end
        if (a.skill or 0) ~= (b.skill or 0) then
            return (a.skill or 0) > (b.skill or 0)
        end
        return (a.ownerName or "") < (b.ownerName or "")
    end)
    return list
end

local function BuildIndex()
    wipe(recipeIndex)
    for _, rec in ipairs(Guild.Crafts:Records()) do
        if not profFilter or rec.prof == profFilter then
            for _, rid in ipairs(rec.recipes) do
                local entry = recipeIndex[rid]
                if not entry then
                    entry = { prof = rec.prof, crafters = {} }
                    recipeIndex[rid] = entry
                end
                entry.crafters[#entry.crafters + 1] = rec
            end
        end
    end
end

local function ProfsPresent()
    local seen, list = {}, {}
    for _, rec in ipairs(Guild.Crafts:Records()) do
        if not seen[rec.prof] then
            seen[rec.prof] = true
            list[#list + 1] = rec.prof
        end
    end
    table.sort(list, function(a, b)
        return ProfLabel(a) < ProfLabel(b)
    end)
    return list
end

local function UpdateSelection()
    panel.RecipeList.ScrollBox:ForEachFrame(function(row, data)
        row.Selected:SetShown(data.recipeID == selectedRecipe)
    end)
end

local function RefreshCrafters()
    local list = panel.CrafterList
    local entry = selectedRecipe and recipeIndex[selectedRecipe]
    local rows = {}
    if entry then
        list.Title:SetText(Guild.Crafts:RecipeDisplay(selectedRecipe).name)
        local crafters = {}
        for i, rec in ipairs(entry.crafters) do
            crafters[i] = rec
        end
        for i, rec in ipairs(SortCrafters(crafters)) do
            rows[i] = { rec = rec, index = i }
        end
    else
        list.Title:SetText("Select a recipe")
    end
    list.ScrollBox:SetDataProvider(CreateDataProvider(rows), ScrollBoxConstants.RetainScrollPosition)
end

local function RecipeRowEnter(row)
    local data = row:GetElementData()
    local d = Guild.Crafts:RecipeDisplay(data.recipeID)
    GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
    if d.itemID then
        GameTooltip:SetItemByID(d.itemID)
    else
        GameTooltip:SetSpellByID(data.recipeID)
    end
    GameTooltip:AddLine("Shift+click: link the recipe in chat", 0, 1, 0)
    if d.itemID then
        GameTooltip:AddLine("Ctrl+click: link the crafted item in chat", 0, 1, 0)
    end
    GameTooltip:Show()
end

-- Shift+click: the recipe link (user, always, enchants included).
-- Ctrl+click: the crafted item, when the recipe makes one and the item is cached.
local function RecipeLink(recipeID)
    return C_TradeSkillUI.GetRecipeLink(recipeID) or C_Spell.GetSpellLink(recipeID)
end

local function ItemLink(recipeID)
    local d = Guild.Crafts:RecipeDisplay(recipeID)
    return d.itemID and select(2, C_Item.GetItemInfo(d.itemID)) or nil
end

local function InsertLink(link)
    if link then
        local insert = (ChatFrameUtil and ChatFrameUtil.InsertLink) or ChatEdit_InsertLink
        insert(link)
    end
end

local function InitRecipeList()
    local view = CreateScrollBoxListLinearView()
    view:SetElementInitializer("EMGuildCraftRowTemplate", function(row, data)
        local d = Guild.Crafts:RecipeDisplay(data.recipeID)
        Stripe(row, data.index)
        row.Icon:SetTexture(d.icon)
        row.Icon:Show()
        row.Name:SetText(d.name)
        row.Name:SetTextColor(1, 1, 1)
        local quality = d.itemID and C_Item.GetItemQualityByID(d.itemID)
        local qc = quality and quality > 1 and ITEM_QUALITY_COLORS[quality]
        if qc then
            row.Name:SetTextColor(qc.r, qc.g, qc.b)
        end
        row.Mid:SetWidth(100)
        row.Mid:SetText(ProfLabel(data.prof))
        row.Mid:SetTextColor(1, 0.82, 0)
        row.Right:SetWidth(40)
        row.Right:SetText(data.count)
        row.Selected:SetShown(data.recipeID == selectedRecipe)
        row:SetScript("OnEnter", RecipeRowEnter)
        row:SetScript("OnLeave", GameTooltip_Hide)
        row:SetScript("OnClick", function()
            if IsControlKeyDown() then
                InsertLink(ItemLink(data.recipeID))
                return
            elseif IsShiftKeyDown() then
                InsertLink(RecipeLink(data.recipeID))
                return
            end
            selectedRecipe = data.recipeID
            UpdateSelection()
            RefreshCrafters()
        end)
    end)
    view:SetElementExtent(20)
    ScrollUtil.InitScrollBoxListWithScrollBar(panel.RecipeList.ScrollBox, panel.RecipeList.ScrollBar, view)
end

local function InitCrafterList()
    local view = CreateScrollBoxListLinearView()
    view:SetElementInitializer("EMGuildCraftRowTemplate", function(row, data)
        local rec = data.rec
        Stripe(row, data.index)
        row.Icon:Hide()
        row.Icon:SetWidth(1)
        row.Name:SetText(rec.ownerName or "?")
        row.Name:SetTextColor(ClassColor(rec.class))
        row.Mid:SetWidth(60)
        row.Mid:SetText(rec.skill and rec.maxSkill and (rec.skill .. "/" .. rec.maxSkill) or "")
        row.Mid:SetTextColor(1, 1, 1)
        row.Right:SetWidth(50)
        if Guild:IsMemberOnline(rec.owner) then
            row.Right:SetText("Online")
            row.Right:SetTextColor(ONLINE_COLOR.r, ONLINE_COLOR.g, ONLINE_COLOR.b)
        else
            row.Right:SetText("")
        end
        row.Selected:Hide()
    end)
    view:SetElementExtent(20)
    ScrollUtil.InitScrollBoxListWithScrollBar(panel.CrafterList.ScrollBox, panel.CrafterList.ScrollBar, view)
end

-- "Sharing: OFF" or "Sharing: Alchemy, Tailoring" on the share dropdown.
local function UpdateShareText()
    local names = {}
    if Guild.Crafts:IsSharing() then
        for _, key in ipairs(Guild.Crafts:OwnProfs()) do
            if Guild.Crafts:IsSharingProf(key) then
                names[#names + 1] = ProfLabel(key)
            end
        end
    end
    local text = not Guild.Crafts:IsSharing() and "Sharing: OFF"
        or (#names == 0 and "Sharing: no profession")
        or ("Sharing: " .. table.concat(names, ", "))
    panel.ShareDropdown:OverrideText(text)
end

-- Stop sharing (all, or one profession when data.prof is set): the records are
-- removed for every member, so it asks first.
StaticPopupDialogs["EMG_STOP_SHARING"] = {
    text = "Stop sharing %s?\n\nGuild members will no longer see these recipes in Crafts. To share again, tick it and open each profession window once.",
    button1 = "Stop sharing",
    button2 = CANCEL,
    OnAccept = function(self, data)
        data = data or self.data or {}
        if data.prof then
            Guild.Crafts:SetSharingProf(data.prof, false)
        else
            Guild.Crafts:SetSharing(false)
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    showAlert = true,
    preferredIndex = 3,
}

function CraftsUI:Init(p)
    panel = p

    local search = CreateFrame("EditBox", nil, p, "SearchBoxTemplate")
    search:SetSize(220, 20)
    search:SetPoint("TOPLEFT", 6, -3)
    search:HookScript("OnTextChanged", function(box)
        searchText = strlower(strtrim(box:GetText() or ""))
        CraftsUI:Refresh()
    end)
    p.SearchBox = search

    local dd = CreateFrame("DropdownButton", nil, p, "WowStyle1DropdownTemplate")
    dd:SetWidth(170)
    dd:SetPoint("LEFT", search, "RIGHT", 12, 0)
    dd:SetupMenu(function(_, root)
        root:CreateRadio("All professions", function()
            return profFilter == nil
        end, function()
            profFilter = nil
            CraftsUI:Refresh()
        end)
        for _, key in ipairs(ProfsPresent()) do
            root:CreateRadio(ProfLabel(key), function()
                return profFilter == key
            end, function()
                profFilter = key
                CraftsUI:Refresh()
            end)
        end
    end)
    p.ProfDropdown = dd

    -- Per guild and character, default off (Q-5f..5i); then per profession (§5j).
    local share = CreateFrame("DropdownButton", nil, p, "WowStyle1DropdownTemplate")
    share:SetWidth(210)
    share:SetPoint("TOPRIGHT", -4, -3)
    share:SetupMenu(function(_, root)
        root:CreateCheckbox("Share this character's recipes", function()
            return Guild.Crafts:IsSharing()
        end, function()
            if Guild.Crafts:IsSharing() then
                -- Unticking deletes the shared records for everyone: confirm.
                StaticPopup_Show("EMG_STOP_SHARING", "this character's recipes", nil, {})
            else
                Guild.Crafts:SetSharing(true)
            end
        end)
        local profs = Guild.Crafts:OwnProfs()
        if #profs > 0 then
            root:CreateDivider()
        end
        for _, key in ipairs(profs) do
            local cb = root:CreateCheckbox(ProfLabel(key), function()
                return Guild.Crafts:IsSharingProf(key)
            end, function()
                if Guild.Crafts:IsSharingProf(key) then
                    StaticPopup_Show("EMG_STOP_SHARING", ProfLabel(key), nil, { prof = key })
                else
                    Guild.Crafts:SetSharingProf(key, true)
                end
            end)
            cb:SetEnabled(function()
                return Guild.Crafts:IsSharing()
            end)
        end
    end)
    share:SetScript("OnEnter", function(btn)
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetText("Share this character's recipes", 1, 0.82, 0)
        GameTooltip:AddLine(
            "Lets guild members running EmpireManager: Guild see this character's recipes and skill, per profession. Crafting professions start on; gathering professions, Cooking, First Aid and Fishing start off. Off: nothing is saved, and recipes shared earlier are removed.",
            1,
            1,
            1,
            true
        )
        GameTooltip:Show()
    end)
    share:SetScript("OnLeave", GameTooltip_Hide)
    p.ShareDropdown = share

    InitRecipeList()
    InitCrafterList()

    p:SetScript("OnShow", function()
        CraftsUI:Refresh()
    end)
    -- Own receiver id: AceEvent keeps one handler per (receiver, message).
    local function OnChange()
        if panel:IsVisible() then
            CraftsUI:Refresh()
        end
    end
    EM.RegisterMessage("EmpireManager_GuildCrafts", "EMG_CRAFTS_CHANGED", OnChange)
    EM.RegisterMessage("EmpireManager_GuildCrafts", "EMG_ROSTER_CHANGED", OnChange)
end

function CraftsUI:Refresh()
    if not panel or not panel:IsVisible() then
        return
    end
    UpdateShareText()
    BuildIndex()
    local rows = {}
    local any = next(recipeIndex) ~= nil
    for rid, entry in pairs(recipeIndex) do
        local name = Guild.Crafts:RecipeDisplay(rid).name
        if searchText == "" or strlower(name):find(searchText, 1, true) then
            rows[#rows + 1] = { recipeID = rid, prof = entry.prof, count = #entry.crafters, name = name }
        end
    end
    table.sort(rows, function(a, b)
        if a.name ~= b.name then
            return a.name < b.name
        end
        return a.recipeID < b.recipeID
    end)
    for i, row in ipairs(rows) do
        row.index = i
    end

    local empty = panel.RecipeList.EmptyText
    if not any then
        empty:SetText(
            "No recipes shared yet.\n\nTick \"Share this character's recipes\" (top right) and open each profession window once, on every character you want to share. Guild members need EmpireManager: Guild to share theirs."
        )
        empty:Show()
    elseif #rows == 0 then
        empty:SetText("No recipe matches the search.")
        empty:Show()
    else
        empty:Hide()
    end

    if selectedRecipe and not recipeIndex[selectedRecipe] then
        selectedRecipe = nil
    end
    panel.RecipeList.ScrollBox:SetDataProvider(CreateDataProvider(rows), ScrollBoxConstants.RetainScrollPosition)
    RefreshCrafters()
end
