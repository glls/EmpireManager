-- ----------------------------------------------------------------------------
--                                   EmpireManager
--                              https://wow.cyberpunk.gr
--                (c) by George Litos (l0neshad0w),  All Rights Reserved
--                   For detailed license information check LICENSE.md
-- ----------------------------------------------------------------------------

-- Restock.lua - Bank Restock engine.
--
-- Par-level top-up: on bank open, keep a floor of specific items in a chosen bank
-- by depositing from this character's bags. Floor only (deposit, never withdraw).
-- Self-contained deposit loop (does NOT reuse the triage move engine, which rebuilds
-- its move list from triage classification each batch). Uses the low-level bank
-- accessors in MoveContexts (PickupItem / GetNumSlots / IsItemAllowedInBank) and the
-- same fire-move -> wait BAG_UPDATE_DELAYED -> verify-count settle pattern.

local EmpireManager = LibStub("AceAddon-3.0"):GetAddon("EmpireManager")

local MoveContexts = EmpireManager.MoveContexts

-- Live count of an itemID in the open destination bank's containers. Reads the
-- slots directly (authoritative), not the saved snapshot. Uses the context's own
-- GetItemInfo so guild banks (which read via GetGuildBankItemInfo, not C_Container)
-- are counted correctly.
local function CountInBankContainers(ctx, itemID)
    local total = 0
    local first, last = ctx.ContainerRange()
    for container = first, last do
        local numSlots = ctx.GetNumSlots(container)
        for slot = 1, numSlots do
            local info = ctx.GetItemInfo(container, slot)
            if info and info.itemID == itemID then
                total = total + (info.stackCount or 1)
            end
        end
    end
    return total
end

-- All bag slots (bags 0-5) holding itemID, newest-first is irrelevant; returns
-- { {bag, slot, count}, ... } so the deposit loop can pick stacks to move.
local function FindBagStacks(itemID)
    local stacks = {}
    for bag = 0, 5 do
        local numSlots = C_Container.GetContainerNumSlots(bag) or 0
        for slot = 1, numSlots do
            local info = C_Container.GetContainerItemInfo(bag, slot)
            if info and info.itemID == itemID and not info.isLocked then
                stacks[#stacks + 1] = { bag = bag, slot = slot, count = info.stackCount or 1 }
            end
        end
    end
    return stacks
end

-- Scan the open destination bank ONCE and build the list of slots that can receive
-- `itemID`, ordered partials-first (top up existing stacks before opening fresh
-- slots), then empty slots. Each entry carries `room` = how many more units it can
-- take, so the caller can assign multiple deposits to one slot and decrement as it
-- goes, and `empty` for a slot that held nothing (ClaimEmptySlot). Built once per
-- deposit pass, avoiding a full bank rescan per bag stack.
-- Empty slots in a special bag the item fits come before the other empties.
local function BuildDestSlots(ctx, itemID)
    local maxStack = (select(8, C_Item.GetItemInfo(itemID))) or 1
    if maxStack < 1 then
        maxStack = 1
    end
    local partials, specials, empties = {}, {}, {}
    local first, last = ctx.ContainerRange()
    for container = first, last do
        -- A special bag in a bank bag slot takes only matching items (ItemFitsBag).
        local numSlots = (not ctx.ItemFits or ctx.ItemFits(itemID, container)) and ctx.GetNumSlots(container) or 0
        local into = (numSlots > 0 and ctx.ItemFits and EmpireManager:IsSpecialBagFor(itemID, container)) and specials
            or empties
        for slot = 1, numSlots do
            local info = ctx.GetItemInfo(container, slot)
            if not info then
                into[#into + 1] = { container = container, slot = slot, room = maxStack, empty = true }
            elseif info.itemID == itemID then
                local room = maxStack - (info.stackCount or 1)
                if room > 0 then
                    partials[#partials + 1] = { container = container, slot = slot, room = room }
                end
            end
        end
    end
    -- Empties append after partials (all entry tables share the same shape).
    for i = 1, #specials do
        partials[#partials + 1] = specials[i]
    end
    for i = 1, #empties do
        partials[#partials + 1] = empties[i]
    end
    return partials
end

-- Claim capacity from the first destination slot with room. Grants at most `want`
-- units (never more than the slot's remaining room), decrements that slot's room by
-- the granted amount (so it can never go negative), and returns
-- container, slot, granted. Returns nil when no slot has any room left. The caller
-- loops on the remainder so one bag stack can fan out across several dest slots.
local function ClaimDestSlot(slots, want)
    for _, s in ipairs(slots) do
        if s.room > 0 then
            local granted = math.min(want, s.room)
            s.room = s.room - granted
            return s.container, s.slot, granted
        end
    end
    return nil
end

-- Claim the first still-empty slot (list order, so special bags first) for a whole
-- stack of `count`. Returns container, slot, count, or nil when none is left.
local function ClaimEmptySlot(slots, count)
    for _, s in ipairs(slots) do
        if s.empty and s.room >= count then
            s.empty = false
            s.room = s.room - count
            return s.container, s.slot, count
        end
    end
    return nil
end

-- Which source stacks to move for `need` units, with the fewest splits: whole
-- stacks, largest first, each while it fits in what is still needed; then the
-- remainder split off the smallest stack left (smaller than every stack left, so
-- one split). Returns { {stack, amount}, ... }; the sum never exceeds `need`.
local function PlanSourceStacks(stacks, need)
    local order = {}
    for i, st in ipairs(stacks) do
        order[i] = { st = st, i = i }
    end
    table.sort(order, function(a, b)
        if a.st.count ~= b.st.count then
            return a.st.count > b.st.count
        end
        return a.i < b.i
    end)
    local plan, left, rest = {}, need, nil
    for _, o in ipairs(order) do
        if left <= 0 then
            break
        end
        if o.st.count <= left then
            plan[#plan + 1] = { stack = o.st, amount = o.st.count }
            left = left - o.st.count
        else
            rest = o.st -- descending order: the last one skipped is the smallest
        end
    end
    if left > 0 and rest then
        plan[#plan + 1] = { stack = rest, amount = left }
    end
    return plan
end

-- Which banks can supply a `dest = "bags"` floor right now, in priority order.
-- The guild bank is always its own frame (interaction type 10, separate from
-- BANKFRAME/AccountBanker), so it never opens alongside the others: when it is
-- open it is the only source. Otherwise char bank comes before warband, and
-- warband-only mode (Distance Inhibitor) has no char bank to offer.
local function SourceOrderFor(self)
    if self:IsGuildBankOpen() then
        return { "guildbank" }
    end
    if not self.bankIsOpen then
        return {}
    end
    if self:IsWarbandBankOnly() then
        return { "warbandbank" }
    end
    if not self.HAS_WARBAND_BANK then
        return { "charbank" }
    end
    return { "charbank", "warbandbank" }
end

-- All slots in an open bank holding `itemID`, smallest stack first (stable order;
-- PlanSourceStacks picks which ones move). Returns { {container, slot, count}, ... }.
local function FindBankStacks(ctx, itemID)
    local stacks = {}
    local first, last = ctx.ContainerRange()
    for container = first, last do
        local numSlots = ctx.GetNumSlots(container)
        for slot = 1, numSlots do
            local info = ctx.GetItemInfo(container, slot)
            if info and info.itemID == itemID and not info.isLocked then
                stacks[#stacks + 1] = { container = container, slot = slot, count = info.stackCount or 1 }
            end
        end
    end
    table.sort(stacks, function(a, b)
        if a.count ~= b.count then
            return a.count < b.count
        end
        if a.container ~= b.container then
            return a.container < b.container
        end
        return a.slot < b.slot
    end)
    return stacks
end

-- Free bag slots that can receive `itemID`, partials first (top up an existing
-- stack before consuming an empty slot), then empties in special bags the item
-- fits (mining bag, retail reagent bag), then other empties. Same shape/semantics
-- as BuildDestSlots, but over bags 0-5, each only when the item fits it (ItemFitsBag).
local function BuildBagDestSlots(itemID)
    local maxStack = (select(8, C_Item.GetItemInfo(itemID))) or 1
    if maxStack < 1 then
        maxStack = 1
    end
    local partials, specials, empties = {}, {}, {}
    for bag = 0, 5 do
        if EmpireManager:ItemFitsBag(itemID, bag) then
            local into = EmpireManager:IsSpecialBagFor(itemID, bag) and specials or empties
            local numSlots = C_Container.GetContainerNumSlots(bag) or 0
            for slot = 1, numSlots do
                local info = C_Container.GetContainerItemInfo(bag, slot)
                if not info then
                    into[#into + 1] = { container = bag, slot = slot, room = maxStack, empty = true }
                elseif info.itemID == itemID then
                    local room = maxStack - (info.stackCount or 1)
                    if room > 0 then
                        partials[#partials + 1] = { container = bag, slot = slot, room = room }
                    end
                end
            end
        end
    end
    for i = 1, #specials do
        partials[#partials + 1] = specials[i]
    end
    for i = 1, #empties do
        partials[#partials + 1] = empties[i]
    end
    return partials
end

-- True if a bags entry targets the current character. Mirrors the file-local
-- RestockEntryTargetsMe in TriageLogic.lua (not exported), for the same
-- `chars` array / legacy single `char` shapes.
local function EntryTargetsMe(self, entry)
    local guid = self.playerGUID
    if entry.chars then
        for _, g in ipairs(entry.chars) do
            if g == guid then
                return true
            end
        end
        return false
    end
    return entry.char == guid
end

-- Reachability: which restock destinations can THIS character top up at the
-- currently open bank. Warband: whenever warband containers are open. Char bank:
-- only the owner, and only when the regular (non-warband-only) bank is open. Guild:
-- when the guild bank is open and the entry's guild is this character's guild.
-- Bags: filled FROM whichever bank is open (withdraw side; see SourceOrderFor).
local function EntryReachableNow(self, entry)
    if entry.dest == "bags" then
        -- Bags floors are filled FROM a bank (the mirror of every other dest).
        -- Reachable whenever any bank is open and this character is a target;
        -- which bank actually supplies the units is decided by SourceOrderFor.
        if not self.bankIsOpen and not self:IsGuildBankOpen() then
            return false
        end
        return EntryTargetsMe(self, entry)
    end
    if entry.dest == "warbandbank" then
        local wbFirst, wbLast = self:BankRange("warbandbank")
        for bag = wbFirst, wbLast do
            if (C_Container.GetContainerNumSlots(bag) or 0) > 0 then
                return true
            end
        end
        return false
    elseif entry.dest == "charbank" then
        if not self.bankIsOpen or self:IsWarbandBankOnly() then
            return false
        end
        -- Owner-only (decision C). entry.chars holds target GUIDs; the open char
        -- bank belongs to the current player, so only top up if they're a target.
        local guid = self.playerGUID
        if entry.chars then
            for _, g in ipairs(entry.chars) do
                if g == guid then
                    return true
                end
            end
        elseif entry.char == guid then
            return true
        end
        return false
    elseif entry.dest == "guildbank" then
        if not self:IsGuildBankOpen() or not entry.guild then
            return false
        end
        -- The open guild bank belongs to the current character's guild; the entry
        -- must target that same guild (deposit rights are checked per-tab at move
        -- time, like the triage guild deposit path). Match realm too when the entry
        -- carries one, so same-name guilds on different realms don't collide.
        local guildName, _, _, guildRealm = GetGuildInfo("player")
        if not guildName or guildName == "" then
            return false
        end
        if entry.guild ~= guildName then
            return false
        end
        if entry.realm and guildRealm and EmpireManager:NormRealm(entry.realm) ~= EmpireManager:NormRealm(guildRealm) then
            return false
        end
        return true
    end
    return false
end

-- Build the deposit plan: ordered list of { ctx, destType, itemID, name, move } for
-- every restock entry reachable now that is below its floor, in restockList priority
-- order. `move` is the exact deficit we can cover from bags (never exceeds target).
-- `skipped` (optional) holds rows the user dismissed in the confirm dialog, as
-- skipped[entry][srcType or "deposit"] = true. Lives for one run only.
function EmpireManager:ComputeRestockPlan(skipped)
    local list = self.db.global.restockList
    if not list or #list == 0 then
        return {}
    end
    local plan = {}
    for _, entry in ipairs(list) do
        if entry.itemID and entry.target and entry.target > 0 and EntryReachableNow(self, entry) then
            local skip = skipped and skipped[entry]
            if entry.dest == "bags" then
                -- Withdraw side: the deficit is in BAGS and the supply is in the
                -- open bank(s). One plan item per supplying bank, in priority
                -- order, so a floor can be covered across char bank + warband.
                local deficit = entry.target - self:CountItemInBags(entry.itemID)
                for _, srcType in ipairs(SourceOrderFor(self)) do
                    if deficit <= 0 then
                        break
                    end
                    local srcCtx = MoveContexts[srcType]
                    if srcCtx then
                        local available = CountInBankContainers(srcCtx, entry.itemID)
                        local move = math.min(deficit, available)
                        -- A dismissed source still consumes its share of the deficit,
                        -- so the next bank does not silently cover it instead.
                        if move > 0 and not (skip and skip[srcType]) then
                            plan[#plan + 1] = {
                                ctx = srcCtx,
                                withdraw = true,
                                destType = "bags",
                                srcType = srcType,
                                itemID = entry.itemID,
                                name = entry.name or ("Item " .. entry.itemID),
                                move = move,
                                entry = entry,
                            }
                        end
                        if move > 0 then
                            deficit = deficit - move
                        end
                    end
                end
            else
                local ctx = MoveContexts[entry.dest]
                if ctx then
                    local inBank = CountInBankContainers(ctx, entry.itemID)
                    local deficit = entry.target - inBank
                    if deficit > 0 then
                        local have = self:CountItemInBags(entry.itemID)
                        local move = math.min(deficit, have)
                        if move > 0 and not (skip and skip.deposit) then
                            plan[#plan + 1] = {
                                ctx = ctx,
                                destType = entry.dest,
                                itemID = entry.itemID,
                                name = entry.name or ("Item " .. entry.itemID),
                                move = move,
                                entry = entry, -- source rule (guild/char for dialog headers)
                            }
                        end
                    end
                end
            end
        end
    end
    return plan
end

-- Execute one plan: deposit `move` of each item from bags into its bank. Sequential
-- per item (split partial stacks to hit the target exactly, never overshoot the
-- floor). Fires moves, waits for bag settle, re-verifies, advances. Calls onDone
-- with the total number of items deposited.
function EmpireManager:ExecuteRestockPlan(plan, onDone)
    onDone = onDone or function() end
    if not plan or #plan == 0 then
        onDone(0)
        return
    end

    local idx = 0
    local totalDeposited = 0
    -- Deposited units only. Withdrawals count toward the return value (so callers
    -- see total work done) but must not inflate `itemsStashed`, which means
    -- "items deposited to bank".
    local stashedForStat = 0
    -- Units this run has already pulled into bags, per itemID, counted the moment
    -- the move fires. The floor guards below cannot use CountItemInBags alone: a
    -- re-entering pass starts before BAG_UPDATE_DELAYED has landed, so it reads the
    -- pre-move count (trace: two passes both saw inBags=0 for a target of 2) and
    -- withdraws the deficit again. Counting at fire time is what makes the clamp
    -- immune to the settle lag.
    local pulledThisRun = {}
    -- Mirror of pulledThisRun for the deposit side: units placed INTO a bank this
    -- run, counted when the move fires. Keyed by itemID and destination, because one
    -- itemID can have rows for different banks with separate floors.
    local depositedThisRun = {}
    local function DepositKey(item)
        return (item.itemID or 0) .. ":" .. (item.destType or "?")
    end
    local listener = self:AcquireListener()
    local settleTimer -- debounce after BAG_UPDATE_DELAYED
    local fallbackTimer -- fires if no BAG_UPDATE_DELAYED arrives

    local function clearTimers()
        if settleTimer then
            settleTimer:Cancel()
            settleTimer = nil
        end
        if fallbackTimer then
            fallbackTimer:Cancel()
            fallbackTimer = nil
        end
    end

    local function cleanup()
        clearTimers()
        listener:UnregisterAllEvents()
        self:ReleaseListener(listener)
    end

    local processNext -- forward decl

    -- True if the bank this plan item touches is currently open. For a deposit
    -- that is the destination bank; for a withdraw it is the source bank.
    local function bankOpenFor(item)
        local bankType = item.withdraw and item.srcType or item.destType
        if bankType == "guildbank" then
            return self:IsGuildBankOpen()
        end
        return self.bankIsOpen
    end

    -- Fire one batch of deposits for `item`: move up to `need` units of the itemID
    -- from bags into the prebuilt `destSlots`, capped at `maxMoves` pickup/place
    -- pairs (guild = 1, warband = 5, char = unlimited). Returns how many pickup/place
    -- pairs it fired (0 = nothing could be placed this pass). Verified afterward by
    -- re-counting bags, so the return is best-effort intent, not confirmed success.
    --
    -- PlanSourceStacks picks the stacks: whole ones first, each into an empty slot
    -- (ClaimEmptySlot, special bags first), then one split for the remainder, which
    -- tops up a partial first (ClaimDestSlot). With no empty slot left, a whole stack
    -- fans out across partials like the remainder: ClaimDestSlot grants only what one
    -- slot can hold, so the floor is hit precisely and no slot overflows. A placement
    -- moves the stack whole when the slot takes all of it, otherwise it splits off
    -- exactly the granted amount. `maxMoves` bounds the WoW rate-limited APIs per pass.
    local function depositItem(item, destSlots, maxMoves)
        if not bankOpenFor(item) then
            return 0, nil
        end
        -- Clamp to what the floor STILL needs, read live. `item.move` was computed
        -- when the plan was built; a re-entering pass would otherwise re-fire the
        -- whole of it. The bank count plus this run's uncommitted deposits is the
        -- floor's truth, and the credit keeps it right when a move has fired but the
        -- settle has not landed yet.
        local need = item.move
        if item.entry and item.entry.target then
            local inBank = CountInBankContainers(item.ctx, item.itemID)
                + (depositedThisRun[DepositKey(item)] or 0)
            local stillNeeded = item.entry.target - inBank
            if stillNeeded < need then
                need = stillNeeded
            end
        end
        if need <= 0 then
            return 0, nil
        end
        local moves = 0
        local lastTab
        -- Source moves are ALWAYS from a bag, so pickup/split use the C_Container API
        -- regardless of destination type (the guild context's SplitItem targets a
        -- guild-tab source and would be wrong here). Only the destination PLACE uses
        -- ctx.PickupItem.
        local allowed = {}
        for _, st in ipairs(FindBagStacks(item.itemID)) do
            if item.ctx.IsItemAllowedInBank(st.bag, st.slot) then
                allowed[#allowed + 1] = st
            end
        end
        for _, pick in ipairs(PlanSourceStacks(allowed, need)) do
            if need <= 0 then
                break
            end
            local st = pick.stack
            -- One bag stack may fan across several dest slots. `remaining` tracks
            -- how much of this stack is still to place.
            local remaining = math.min(need, pick.amount)
            while remaining > 0 and not (maxMoves > 0 and moves >= maxMoves) do
                local destC, destS, granted
                if remaining == st.count then
                    destC, destS, granted = ClaimEmptySlot(destSlots, remaining)
                end
                if not destC then
                    destC, destS, granted = ClaimDestSlot(destSlots, remaining)
                end
                if not destC then
                    -- No dest slot has room left; bank is full for this item.
                    return moves, lastTab
                end
                if granted >= st.count then
                    -- The bag stack fits entirely here: move it whole. `granted`
                    -- equals `remaining` here, so the while loop exits after this.
                    C_Container.PickupContainerItem(st.bag, st.slot)
                else
                    -- Split off exactly `granted` so the floor is hit precisely and
                    -- the destination slot never overflows.
                    C_Container.SplitContainerItem(st.bag, st.slot, granted)
                end
                -- Confirm the cursor actually holds the item before placing.
                -- A pickup or split can fail silently (locked slot, item still in
                -- flight); placing nothing and counting a move inflates the
                -- result and hides the failure. The withdraw path has always
                -- done this.
                if GetCursorInfo() ~= "item" then
                    ClearCursor()
                    return moves, lastTab
                end
                item.ctx.PickupItem(destC, destS)
                ClearCursor()
                lastTab = destC
                depositedThisRun[DepositKey(item)] = (depositedThisRun[DepositKey(item)] or 0) + granted
                need = need - granted
                remaining = remaining - granted
                moves = moves + 1
            end
        end
        return moves, lastTab
    end

    -- Fire one batch of withdrawals for `item`: move up to `need` units of the
    -- itemID out of the open source bank into bags. Mirror image of depositItem -
    -- the source is a bank slot (ctx.PickupItem / ctx.SplitItem) and the
    -- destination is a bag slot (C_Container.PickupContainerItem). Capped at
    -- `maxMoves` pickup/place pairs by the same per-context batch size.
    --
    -- Splitting is the normal case here, not the exception: a floor of 1 against a
    -- bank stack of 6 must split. When the whole source stack is wanted AND the
    -- receiving slot can hold it, the stack moves whole; otherwise exactly
    -- `granted` units are split off.
    local function withdrawItem(item, bagSlots, maxMoves)
        if not bankOpenFor(item) then
            return 0, nil
        end
        -- Clamp to what the floor STILL needs, read live. `item.move` was computed
        -- when the plan was built; by the time this pass fires, earlier passes (or
        -- anything else that touched bags) may already have covered part of it.
        -- Re-deriving from the live count is what keeps a floor of 1 from being
        -- satisfied twice.
        local need = item.move
        if item.entry and item.entry.target then
            local stillNeeded = item.entry.target
                - (self:CountItemInBags(item.itemID) + (pulledThisRun[item.itemID] or 0))
            if stillNeeded < need then
                need = stillNeeded
            end
        end
        if need <= 0 then
            return 0, nil
        end
        local moves = 0
        local lastTab
        local isGuild = (item.srcType == "guildbank")
        for _, pick in ipairs(PlanSourceStacks(FindBankStacks(item.ctx, item.itemID), need)) do
            if need <= 0 then
                break
            end
            local st = pick.stack
            local remaining = math.min(need, pick.amount)
            while remaining > 0 and not (maxMoves > 0 and moves >= maxMoves) do
                -- Whole stack: an empty slot (special bags first); else top up / spill.
                local destBag, destSlot, granted
                if remaining == st.count then
                    destBag, destSlot, granted = ClaimEmptySlot(bagSlots, remaining)
                end
                if not destBag then
                    destBag, destSlot, granted = ClaimDestSlot(bagSlots, remaining)
                end
                if not destBag then
                    -- Bags are full for this item; report what we could not take.
                    return moves, lastTab
                end
                ClearCursor()
                if granted >= st.count and not isGuild then
                    -- Whole source stack wanted and it fits: move it intact. The
                    -- guild bank always goes through SplitGuildBankItem (proven
                    -- more reliable than PickupGuildBankItem, per the takeout path).
                    item.ctx.PickupItem(st.container, st.slot)
                else
                    item.ctx.SplitItem(st.container, st.slot, granted)
                end
                -- Guild bank moves lie about success; confirm the cursor actually
                -- holds the item before placing it, or we place nothing and count
                -- a phantom move.
                if GetCursorInfo() ~= "item" then
                    ClearCursor()
                    return moves, lastTab
                end
                C_Container.PickupContainerItem(destBag, destSlot)
                ClearCursor()
                lastTab = st.container
                pulledThisRun[item.itemID] = (pulledThisRun[item.itemID] or 0) + granted
                need = need - granted
                remaining = remaining - granted
                moves = moves + 1
            end
        end
        return moves, lastTab
    end

    -- Deposit for `item`, settle, then re-enter the same item if it made progress and
    -- is still short (batched contexts loop until satisfied). Any context re-enters:
    -- guild moves one at a time, warband five at a time, char unlimited - each pass
    -- re-scans dest slots and bag positions from the post-settle state. A pass that
    -- makes no progress (`moved <= 0`) or exhausts the no-progress retry budget ends
    -- the loop so a full/blocked tab can't spin forever.
    local function runItem(item, depositedSoFar, noProgress)
        noProgress = noProgress or 0
        if not bankOpenFor(item) then
            -- Bank closed mid-run; skip this item, try the next.
            processNext()
            return
        end

        -- Already met this item's target during the run? (Re-entry guard.)
        if depositedSoFar >= item.move then
            processNext()
            return
        end

        local batchSize = item.ctx.batchSize or 0
        local before = self:CountItemInBags(item.itemID)
        -- Scan the receiving slots fresh each pass so re-entry sees the post-settle
        -- state (a merged partial stack, a newly emptied slot, etc.). Deposits
        -- receive into the bank; withdrawals receive into bags.
        local fired, lastTab
        if item.withdraw then
            fired, lastTab = withdrawItem(item, BuildBagDestSlots(item.itemID), batchSize)
        else
            fired, lastTab = depositItem(item, BuildDestSlots(item.ctx, item.itemID), batchSize)
        end
        -- Guild: refresh the server's view of the tab we touched so the next pass
        -- counts the moved item.
        if fired > 0 and lastTab and item.ctx.needsQueryAfterMove and item.ctx.QueryAfterMove then
            item.ctx.QueryAfterMove(lastTab)
        end
        if fired <= 0 then
            processNext()
            return
        end

        local isGuild = (item.withdraw and item.srcType or item.destType) == "guildbank"

        -- Apply a verified move count: chat, tally, then either re-enter the
        -- same item if it still has a deficit or advance. Extracted so the
        -- verification-delay branch can call it with the corrected count.
        local function applyMoved(moved)
            if moved > 0 then
                totalDeposited = totalDeposited + moved
                depositedSoFar = depositedSoFar + moved
                if not item.withdraw then
                    stashedForStat = stashedForStat + moved
                end
                self:ChatMsg(string.format(
                    "|cff4d99ff[Restock]|r %s %d x %s",
                    item.withdraw and "Withdrew" or "Deposited", moved, item.name
                ))
            end
            -- Withdrawals re-check the LIVE bag count against the floor instead of
            -- trusting the running tally. All plan items share one listener and one
            -- 0.4s settle window, so in a mixed plan a deposit still draining bags
            -- can land inside a withdraw's measurement window and under-report it -
            -- and an under-reported pass would re-enter and withdraw the units a
            -- second time. The floor's truth is directly observable (how many are in
            -- bags now vs. the target), so consult that and never overshoot.
            if item.withdraw then
                -- Retire the fire-time credit only for units the live bag count can
                -- now see: `moved` is the verified delta, so those units are visible
                -- and double-counting them would suppress a later legitimate pass.
                -- Anything still in flight keeps its credit until it lands. Clearing
                -- unconditionally here would re-open the original bug, because the
                -- next pass starts immediately after this and may still read a stale
                -- count.
                local pulled = (pulledThisRun[item.itemID] or 0) - moved
                pulledThisRun[item.itemID] = pulled > 0 and pulled or nil
            end
            if not item.withdraw then
                local k = DepositKey(item)
                local pushed = (depositedThisRun[k] or 0) - moved
                depositedThisRun[k] = pushed > 0 and pushed or nil
            end
            if item.withdraw and item.entry then
                local floor = item.entry.target or 0
                if self:CountItemInBags(item.itemID) + (pulledThisRun[item.itemID] or 0) >= floor then
                    processNext()
                    return
                end
            elseif item.entry then
                -- Same guard for deposits: the floor's truth is what the bank holds
                -- now plus anything this run moved that has not settled, not the
                -- per-row depositedSoFar tally, which reads zero exactly when the
                -- settle window closed early and the retry would double-deposit.
                local floor = item.entry.target or 0
                local inBank = CountInBankContainers(item.ctx, item.itemID)
                    + (depositedThisRun[DepositKey(item)] or 0)
                if inBank >= floor then
                    processNext()
                    return
                end
            end
            -- Re-enter the same item if it still has a deficit. Batched contexts
            -- (warband 5, guild 1) need several passes; char (unlimited) usually
            -- finishes in one. A pass that moves something resets the retry budget;
            -- a no-progress pass bumps it and bails after 2 fruitless retries, so a
            -- genuinely full or blocked destination can't loop endlessly.
            if depositedSoFar < item.move then
                if moved > 0 then
                    runItem(item, depositedSoFar, 0)
                elseif noProgress < 2 then
                    runItem(item, depositedSoFar, noProgress + 1)
                else
                    processNext()
                end
            else
                processNext()
            end
        end

        local function finishBatch()
            clearTimers()
            listener:UnregisterAllEvents()
            local afterSettle = self:CountItemInBags(item.itemID)
            -- Per-item bag count, not slot occupancy: a split leaves the source
            -- slot populated, so an occupancy metric misreports every partial move.
            local movedProvisional = item.withdraw and (afterSettle - before) or (before - afterSettle)
            if movedProvisional <= 0 then
                applyMoved(0)
                return
            end
            -- Verification pass. WoW's rejected-placement recovery leaves the
            -- item on the cursor and returns it to bags asynchronously (~1-2s
            -- after ClearCursor). The `after` count at settle time reads that
            -- transient "not in bags" state as a successful move; a second
            -- count 1.5s later catches the cursor-return so we don't report a
            -- deposit that never actually landed. If some units did bounce
            -- back, chat says so and the corrected count feeds applyMoved,
            -- which triggers the existing noProgress retry path.
            C_Timer.After(1.5, function()
                local afterVerify = self:CountItemInBags(item.itemID)
                local movedReal = item.withdraw and (afterVerify - before) or (before - afterVerify)
                if movedReal < 0 then
                    movedReal = 0
                end
                if movedReal < movedProvisional then
                    local bounced = movedProvisional - movedReal
                    self:ChatMsg(string.format(
                        "|cffff8800[Restock]|r %d x %s bounced back (%s rejected)",
                        bounced, item.name, item.withdraw and "bags" or "destination"
                    ))
                end
                applyMoved(movedReal)
            end)
        end

        -- Each settle event resets a short debounce so we wait until moves stop
        -- arriving before counting. Success is measured by what left bags
        -- (BAG_UPDATE_DELAYED); guild banks also fire GUILDBANKBAGSLOTS_CHANGED,
        -- which we register so the debounce tracks the slower guild round-trip.
        listener:RegisterEvent("BAG_UPDATE_DELAYED")
        if isGuild then
            listener:RegisterEvent("GUILDBANKBAGSLOTS_CHANGED")
        end
        listener:SetScript("OnEvent", function()
            if fallbackTimer then
                fallbackTimer:Cancel()
                fallbackTimer = nil
            end
            if settleTimer then
                settleTimer:Cancel()
            end
            settleTimer = C_Timer.NewTimer(0.4, finishBatch)
        end)
        -- Fallback if the settle events never arrive (guild round-trip is slower).
        fallbackTimer = C_Timer.NewTimer(isGuild and 2.5 or 1.5, finishBatch)
    end

    processNext = function()
        idx = idx + 1
        local item = plan[idx]
        if not item then
            cleanup()
            if stashedForStat > 0 then
                self:IncrementStat("itemsStashed", stashedForStat)
            end
            -- Re-snapshot so the Fill column reflects the new counts. Bag
            -- counts feed "Character Bags" rules; SnapshotBankItemCounts writes
            -- the per-itemID ledger for warband + char bank Fill;
            -- SnapshotGuildBank writes guildbank Fill (clearing the once-per-open
            -- dedup guard first). Without these the Restock tab keeps showing
            -- the pre-deposit counts until the bank is closed and reopened.
            C_Timer.After(0.5, function()
                self:SnapshotOpenBankCapacity()
                self:SnapshotBagItemCounts()
                self:SnapshotBankItemCounts()
                if self:IsGuildBankOpen() and self.SnapshotGuildBank then
                    self._guildBankSnapshotDone = nil
                    self:SnapshotGuildBank()
                end
                if self.RefreshRestockTab then
                    self:RefreshRestockTab()
                end
            end)
            onDone(totalDeposited)
            return
        end
        runItem(item, 0)
    end

    processNext()
end

-- Header label for a plan destination: "Warband Bank", "Guild Bank (Foo)",
-- "Character Bank (Ax)". Used as a section heading in the confirm dialog so the
-- user can see where each batch is going at a glance.
local function DestHeaderText(self, item)
    if item.withdraw then
        -- Withdrawals are grouped by the bank the units come FROM; the
        -- destination is always this character's bags.
        local srcName = item.srcType == "warbandbank" and "Warband Bank"
            or item.srcType == "guildbank" and string.format("Guild Bank (%s)", GetGuildInfo("player") or "Guild")
            or "Character Bank"
        return "From " .. srcName
    end
    if item.destType == "warbandbank" then
        return "To Warband Bank"
    elseif item.destType == "guildbank" then
        local guild = item.entry and item.entry.guild or "Guild"
        return string.format("To Guild Bank (%s)", guild)
    elseif item.destType == "charbank" then
        -- charbank rules are owner-only in the engine, so item.entry.chars must
        -- include the current player. Show that name for clarity.
        local myGuid = UnitGUID("player")
        for _, g in ipairs(item.entry and item.entry.chars or {}) do
            if g == myGuid then
                local entry = self.db.global.registry[myGuid]
                if entry and entry.name then
                    return string.format("To Character Bank (%s)", entry.name)
                end
                break
            end
        end
        return "To Character Bank"
    end
    return item.destType or "?"
end

-- Plan-row identity that survives a recompute: the rule plus which bank a
-- withdraw comes from (one bags rule can split across two banks).
local function SkipKey(item)
    return item.withdraw and item.srcType or "deposit"
end

-- Recompute the open confirm dialog's plan from live counts (minus dismissed
-- rows) and redraw it in place, keeping the scroll position. Closes the dialog
-- when nothing is left to move. Used by right-click dismiss and by bag/bank
-- changes while the dialog is open.
local function RefreshRestockDialog(addon)
    local f = EmpireManagerRestockConfirmDialog
    if not (f and f:IsShown()) then
        return
    end
    local sf = f.ScrollFrame
    -- A hovered row is about to be rebound to another item; drop its tooltip.
    local owner = GameTooltip:GetOwner()
    if owner and owner:GetParent() == sf.Content then
        GameTooltip:Hide()
    end
    local plan = addon:ComputeRestockPlan(f._skipped)
    if #plan == 0 then
        f:Hide()
        return
    end
    local scroll = sf:GetVerticalScroll()
    addon:ShowRestockConfirmDialog(plan, f._skipped)
    sf:SetVerticalScroll(math.min(scroll, math.max(0, sf.Content:GetHeight() - sf:GetHeight())))
end

-- Custom confirm dialog: scrollable list of top-ups grouped by destination, each
-- row rendered with quality color + item icon + hover tooltip. Replaces the old
-- StaticPopup which capped at 6 lines and had no colors/icons/destinations.
-- Right-click a row (or a section header) to dismiss it from this transfer;
-- `skipped` carries those dismissals through redraws and into the run. While
-- open, the dialog follows bag and guild bank changes (RefreshRestockDialog).
function EmpireManager:ShowRestockConfirmDialog(plan, skipped)
    skipped = skipped or {}
    local f = EmpireManagerRestockConfirmDialog
    if not f then
        -- Defensive fallback: XML frame missing -> just execute the plan.
        self:RunRestockPlan(plan)
        return
    end
    f._skipped = skipped

    local function Dismiss(items)
        for _, it in ipairs(items) do
            skipped[it.entry] = skipped[it.entry] or {}
            skipped[it.entry][SkipKey(it)] = true
        end
        RefreshRestockDialog(self)
    end

    if not f._initialized then
        f:SetBackdrop({
            bgFile = "Interface\\Buttons\\WHITE8X8",
            edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
            tile = true,
            tileSize = 32,
            edgeSize = 32,
            insets = { left = 8, right = 8, top = 8, bottom = 8 },
        })
        f:SetBackdropColor(0.06, 0.06, 0.09, 0.95)
        f:RegisterForDrag("LeftButton")
        f.ScrollFrame:SetScrollChild(f.ScrollFrame.Content)
        f._pool = EmpireManager:CreateWidgetPool()

        -- Action buttons are built once; OK rebinds its OnClick per show because
        -- the handler captures that show's plan.
        f.OkButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        f.OkButton:SetSize(100, 28)
        f.OkButton:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 24, 18)
        f.CancelButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        f.CancelButton:SetSize(100, 28)
        f.CancelButton:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -24, 18)
        f.CancelButton:SetText("Cancel")
        f.CancelButton:SetScript("OnClick", function()
            f:Hide()
        end)
        f.CloseButton:SetScript("OnClick", function()
            f:Hide()
        end)

        -- Live update: only listen while shown. Bank moves made by this character
        -- also change bags, so BAG_UPDATE_DELAYED covers char/warband banks;
        -- GUILDBANKBAGSLOTS_CHANGED adds other members' guild bank moves.
        -- Debounced so a burst of events redraws once.
        f:SetScript("OnEvent", function()
            if f._refreshTimer then
                f._refreshTimer:Cancel()
            end
            f._refreshTimer = C_Timer.NewTimer(0.3, function()
                f._refreshTimer = nil
                RefreshRestockDialog(self)
            end)
        end)
        f:HookScript("OnShow", function()
            f:RegisterEvent("BAG_UPDATE_DELAYED")
            f:RegisterEvent("GUILDBANKBAGSLOTS_CHANGED")
        end)
        f:HookScript("OnHide", function()
            f:UnregisterAllEvents()
            if f._refreshTimer then
                f._refreshTimer:Cancel()
                f._refreshTimer = nil
            end
        end)
        f._initialized = true
    end

    f.TitleText:SetText("EmpireManager - Confirm Restock")

    -- Return the last show's rows and headers to the pool; the build below reuses
    -- them (WoW never frees a created widget, so recreating leaked every show).
    local pool = f._pool
    pool:ReleaseAll()

    local sf = f.ScrollFrame
    local content = sf.Content
    -- Show BEFORE measuring/building. A hidden frame has not been laid out, so
    -- sf:GetWidth() returns 0 and every row button below is sized to width -16,
    -- i.e. invisible: the dialog opens with a header and no items. (Same reason
    -- ShowDebugPopup has to Show() before it sets text.)
    f:Show()
    content:SetWidth(sf:GetWidth())

    local y = 8

    -- Header
    local hdr = pool:AcquireText(content, "GameFontNormalLarge")
    hdr:SetPoint("TOPLEFT", content, "TOPLEFT", 8, -y)
    -- A plan can mix directions (deposit to a bank, withdraw to bags), so the
    -- header, sub-header and action button all adapt to what it actually contains.
    --
    -- Counts are in UNITS, not plan rows: one rule can split across several banks
    -- (a bags floor sourced from char bank + warband is two rows, one item), so a
    -- row count would overstate the work. Rules are counted separately, by identity,
    -- for the same reason.
    local hasDeposit, hasWithdraw = false, false
    local depositUnits, withdrawUnits = 0, 0
    local ruleSet, ruleCount = {}, 0
    for _, it in ipairs(plan) do
        if it.withdraw then
            hasWithdraw = true
            withdrawUnits = withdrawUnits + (it.move or 0)
        else
            hasDeposit = true
            depositUnits = depositUnits + (it.move or 0)
        end
        if it.entry and not ruleSet[it.entry] then
            ruleSet[it.entry] = true
            ruleCount = ruleCount + 1
        end
    end

    local function units(n)
        return string.format("%d item%s", n, n == 1 and "" or "s")
    end

    local hdrText
    if hasWithdraw and not hasDeposit then
        hdrText = string.format("Take out %s into your bags?", units(withdrawUnits))
    elseif hasDeposit and not hasWithdraw then
        hdrText = string.format("Deposit %s from your bags?", units(depositUnits))
    else
        hdrText = string.format(
            "Deposit %s, take out %s?",
            units(depositUnits), units(withdrawUnits)
        )
    end
    hdr:SetText("|cffffcc00" .. hdrText .. "|r")
    y = y + 26

    -- Sub-header
    local sub = pool:AcquireText(content, "GameFontHighlight")
    sub:SetPoint("TOPLEFT", content, "TOPLEFT", 8, -y)
    -- "rule" is the word the user sees in the Restock tab; "floor" is internal.
    -- A plain label, not a dangling "To meet ..." purpose clause with no main verb.
    sub:SetText(string.format(
        "|cffffffffFrom %d Restock rule%s:|r",
        ruleCount, ruleCount == 1 and "" or "s"
    ))
    y = y + 22

    y = y + 4

    -- Group rows by destination header. Plan order follows restockList priority, so
    -- rows for one bank can be non-contiguous; emitting a header whenever the text
    -- merely CHANGED printed "From Warband Bank" twice with another section between.
    -- Bucket first, then render: section order is first appearance, and row order
    -- inside a section keeps plan priority.
    local groupOrder, groups = {}, {}
    for _, item in ipairs(plan) do
        local headerText = DestHeaderText(self, item)
        local bucket = groups[headerText]
        if not bucket then
            bucket = {}
            groups[headerText] = bucket
            groupOrder[#groupOrder + 1] = headerText
        end
        bucket[#bucket + 1] = item
    end

    for _, headerText in ipairs(groupOrder) do
        y = y + 4 -- spacer above each group
        local groupItems = groups[headerText]
        local grp = pool:Acquire("group", function()
            local b = CreateFrame("Button", nil, content)
            b:RegisterForClicks("RightButtonUp")
            b.Text = b:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            b.Text:SetPoint("LEFT", b, "LEFT", 0, 0)
            return b
        end)
        grp:SetSize(content:GetWidth() - 8, 18)
        grp:SetPoint("TOPLEFT", content, "TOPLEFT", 8, -y)
        grp.Text:SetText("|cffffcc00" .. headerText .. "|r")
        grp:SetScript("OnClick", function()
            Dismiss(groupItems)
        end)
        grp:SetScript("OnEnter", function(btn)
            GameTooltip:SetOwner(btn, "ANCHOR_CURSOR_RIGHT")
            GameTooltip:AddLine("Right-click: skip this section", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        grp:SetScript("OnLeave", function()
            GameTooltip:Hide()
        end)
        y = y + 18

        for _, item in ipairs(groupItems) do
            -- Row: icon + "N x colored name"
            local _, itemLink, quality, _, _, _, _, _, _, icon = C_Item.GetItemInfo(item.itemID)
            icon = icon or 134400
            local btn = pool:Acquire("row", function()
                local b = CreateFrame("Button", nil, content)
                b:RegisterForClicks("RightButtonUp")
                b.Icon = b:CreateTexture(nil, "ARTWORK")
                b.Icon:SetSize(16, 16)
                b.Icon:SetPoint("LEFT", b, "LEFT", 0, 0)
                b.Text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                b.Text:SetPoint("LEFT", b.Icon, "RIGHT", 6, 0)
                b.Text:SetPoint("RIGHT", b, "RIGHT", 0, 0)
                b.Text:SetJustifyH("LEFT")
                return b
            end)
            btn:SetSize(content:GetWidth() - 16, 18)
            btn:SetPoint("TOPLEFT", content, "TOPLEFT", 16, -y)
            btn.Icon:SetTexture(icon)
            local qc = quality and ITEM_QUALITY_COLORS[quality]
            local coloredName = (qc and qc.hex or "|cffffffff") .. (item.name or "?") .. "|r"
            btn.Text:SetText(string.format("%d x %s", item.move, coloredName))

            local hoverLink = itemLink or item.itemID
            btn:SetScript("OnClick", function()
                Dismiss({ item })
            end)
            btn:SetScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_CURSOR_RIGHT")
                if type(hoverLink) == "string" then
                    GameTooltip:SetHyperlink(hoverLink)
                else
                    GameTooltip:SetItemByID(hoverLink)
                end
                GameTooltip:AddLine("Right-click: skip this item", 1, 1, 1, true)
                GameTooltip:Show()
            end)
            btn:SetScript("OnLeave", function()
                GameTooltip:Hide()
            end)
            y = y + 18
        end
    end
    content:SetHeight(y + 10)

    -- Fit the frame to content up to a cap so 3-item plans don't render an
    -- awkwardly tall dialog and 30-item plans use the scrollbar.
    local desiredHeight = math.min(math.max(200, y + 120), 500)
    f:SetHeight(desiredHeight)

    f.OkButton:SetText((hasWithdraw and not hasDeposit) and "Take Out" or (hasWithdraw and "Move" or "Deposit"))
    f.OkButton:SetScript("OnClick", function()
        f:Hide()
        self:RunRestockPlan(plan, nil, skipped)
    end)

    -- Reset scroll to top so a fresh plan doesn't open mid-list from a prior use.
    sf:SetVerticalScroll(0)
end

-- How many extra passes a run may take to satisfy its rules. A pass only happens
-- when the previous one actually moved something, so this bounds a genuinely
-- blocked destination rather than normal batching.
local RESTOCK_RECONCILE_PASSES = 2

-- Run a plan, then RECONCILE against the rules (docs/RESTOCK.md, Engine contract 2).
-- In-flight measurement cannot be trusted - moves are asynchronous, several rows can
-- touch one itemID, and a settle window can close before the server round-trip lands.
-- So the authority is the state after everything settles: recompute the plan and, if a
-- reachable rule is still short while progress was being made, run again. Anything
-- still unmet after that is reported instead of being silently left short.
-- `skipped` keeps rows dismissed in the confirm dialog out of the reconcile passes.
function EmpireManager:RunRestockPlan(plan, pass, skipped)
    pass = pass or 1
    self:ExecuteRestockPlan(plan, function(moved)
        C_Timer.After(0.6, function()
            local remaining = self:ComputeRestockPlan(skipped)
            if #remaining == 0 then
                return -- every reachable rule is satisfied
            end
            if moved > 0 and pass <= RESTOCK_RECONCILE_PASSES then
                self:RunRestockPlan(remaining, pass + 1, skipped)
                return
            end
            local parts = {}
            for _, it in ipairs(remaining) do
                parts[#parts + 1] = string.format("%d x %s", it.move or 0, it.name or "?")
            end
            self:ChatMsg(string.format(
                "|cffff8800[Restock]|r Still short of the rule: %s",
                table.concat(parts, ", ")
            ), true)
        end)
    end)
end

-- Decide silent vs. confirm, then run. Called on bank open (after capacity settles).
function EmpireManager:MaybeRestock()
    if InCombatLockdown() then
        return
    end
    local plan = self:ComputeRestockPlan()
    if #plan == 0 then
        return
    end

    if self.db.global.options.autoRestock then
        self:RunRestockPlan(plan)
    else
        self:ShowRestockConfirmDialog(plan)
    end
end

-- Close the confirm dialog when the bank or guild bank closes: the plan it
-- shows became stale (destinations no longer reachable, dest counts frozen at
-- open time). EM_BANK_CLOSED is sent by both BANKFRAME_CLOSED and guild-bank
-- PLAYER_INTERACTION_MANAGER_FRAME_HIDE(type 10).
-- Registered under its own id, not EmpireManager: AceEvent keeps one handler per
-- (receiver, message), so EmpireManager:RegisterMessage here would replace
-- Triage.lua's EM_BANK_CLOSED handler (tab greying, bulk abort, cache reset).
EmpireManager.RegisterMessage("EmpireManager_Restock", "EM_BANK_CLOSED", function()
    local f = EmpireManagerRestockConfirmDialog
    if f and f:IsShown() then
        f:Hide()
    end
end)

-------------------------------------------------------------------------------
-- Bag consolidation for floored items (shared by PrepMailFloors and the pre-
-- Triage-scan step). Merges partial stacks of a single itemID: reagent-bag
-- (bag 5) merges only within the reagent bag, normal bags (0-4) within
-- themselves (WoW rejects reagent<->normal pickup merges). Smallest onto
-- largest, one move per BAG_UPDATE_DELAYED settle so timing is safe.
-------------------------------------------------------------------------------

-- Run `fn` after next BAG_UPDATE_DELAYED settles (fallback timer if it doesn't).
local function afterSettle(addon, fn)
    local listener = addon:AcquireListener()
    local fired = false
    local function go()
        if fired then
            return
        end
        fired = true
        listener:UnregisterAllEvents()
        addon:ReleaseListener(listener)
        fn()
    end
    listener:SetScript("OnEvent", function()
        listener:UnregisterAllEvents()
        C_Timer.After(0.05, go)
    end)
    listener:RegisterEvent("BAG_UPDATE_DELAYED")
    C_Timer.NewTimer(1.0, go)
end

-- Merge partial stacks of `id` into full ones. Calls onDone when no more
-- merges help (pool of both spaces down to <2 mergeable stacks).
-- Stacks whose count exactly equals the bags floor are treated as untouchable
-- (already the floor), so consolidation preserves a naturally-aligned floor
-- stack instead of destroying it and recreating one via carve. Guards against
-- the "merge overflow" case (dst hits maxStack, cursor spills leftover back
-- into a source that used to be a clean floor stack).
function EmpireManager:ConsolidateBagStacksFor(id, onDone)
    local maxStack = (select(8, C_Item.GetItemInfo(id))) or 1
    if maxStack < 1 then
        maxStack = 1
    end
    local floor = self:RestockFloorTarget(id, "bags") or 0
    local isReagent = self:ItemFitsBag(id, 5)
    local function firstEmptyReagentSlot()
        local n = C_Container.GetContainerNumSlots(5) or 0
        for slot = 1, n do
            if not C_Container.GetContainerItemInfo(5, slot) then
                return slot
            end
        end
        return nil
    end
    -- Guard: a move the game refused leaves the stacks as they were. Same
    -- layout as before the last move = stop, instead of retrying forever.
    local lastSig
    local function step()
        local reagents, normals = {}, {}
        local stacks = FindBagStacks(id)
        local parts = {}
        for _, s in ipairs(stacks) do
            parts[#parts + 1] = s.bag .. ":" .. s.slot .. ":" .. s.count
        end
        local sig = table.concat(parts, ",")
        if sig == lastSig then
            onDone()
            return
        end
        lastSig = sig
        for _, s in ipairs(stacks) do
            if s.count < maxStack and (floor <= 0 or s.count ~= floor) then
                if s.bag == 5 then
                    reagents[#reagents + 1] = s
                else
                    normals[#normals + 1] = s
                end
            end
        end
        -- Bridge the reagent/normal pool split: WoW rejects pickup merges from
        -- normal bags into the reagent bag (and vice versa), but ACCEPTS a whole-
        -- stack move into an empty reagent slot when the item is a crafting
        -- reagent. Relocate one normal-bag stack per pass so it can join the
        -- reagent pool on the next step().
        if isReagent and #normals > 0 then
            local emptySlot = firstEmptyReagentSlot()
            if emptySlot then
                local src = normals[1]
                C_Container.PickupContainerItem(src.bag, src.slot)
                C_Container.PickupContainerItem(5, emptySlot)
                ClearCursor()
                afterSettle(self, step)
                return
            end
        end
        -- Merge within the larger same-space pool this pass; recursion alternates
        -- pools as counts shift, so both spaces converge to a single partial each.
        local pool = (#normals >= #reagents) and normals or reagents
        if #pool < 2 then
            onDone()
            return
        end
        table.sort(pool, function(a, b)
            return a.count < b.count
        end)
        local src, dst = pool[1], pool[#pool] -- smallest onto largest
        C_Container.PickupContainerItem(src.bag, src.slot)
        C_Container.PickupContainerItem(dst.bag, dst.slot)
        ClearCursor()
        afterSettle(self, step)
    end
    step()
end

-- Consolidate every bags-floor itemID targeting the current character.
-- Called BEFORE a user-initiated Triage scan so the classifier and display see
-- one clean stack per floored item instead of many partials. Idempotent - a
-- second run with all stacks already at max is a no-op.
function EmpireManager:ConsolidateBagsFloors(onDone)
    onDone = onDone or function() end
    local list = self.db.global.restockList
    if not list or #list == 0 then
        onDone()
        return
    end
    local guid = self.playerGUID
    local ids, seen = {}, {}
    for _, e in ipairs(list) do
        if e.dest == "bags" and e.itemID and not seen[e.itemID] then
            local targets = false
            if e.chars then
                for _, g in ipairs(e.chars) do
                    if g == guid then
                        targets = true
                        break
                    end
                end
            elseif e.char == guid then
                targets = true
            end
            if targets then
                ids[#ids + 1] = e.itemID
                seen[e.itemID] = true
            end
        end
    end
    if #ids == 0 then
        onDone()
        return
    end
    local i = 0
    local function nextId()
        i = i + 1
        local id = ids[i]
        if not id then
            onDone()
            return
        end
        self:ConsolidateBagStacksFor(id, nextId)
    end
    nextId()
end

