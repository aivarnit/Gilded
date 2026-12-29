-- Gilded: price lines on item tooltips, and total bag value.
local _, G = ...
G = G or _G.Gilded
local T = {}
G.Tooltip = T

local GRAY, GOLD = "|cff9d9d9d", "|cffe6b422"

local function stackCount(tooltip)
  local owner = tooltip.GetOwner and tooltip:GetOwner()
  if owner and owner.GetBagID and owner.GetID then
    local ok, bag = pcall(owner.GetBagID, owner)
    if ok and bag then
      local _, count = G.Vendor.ItemAt(bag, owner:GetID())
      return count
    end
  end
  if owner and owner.count then return owner.count end
end

-- Vendor / Auction:          price of one
-- Vendor x20 / Auction x20:  the whole stack (hold Shift)
-- plus how fast it sells and what it costs you to craft, when known.
function T:AddLines(tooltip, itemID)
  if not G.db or not G.settings.tooltip or not itemID then return end
  local count = stackCount(tooltip) or 1
  local unit = G.Prices:Value(itemID)
  local added = false

  -- Vendor, same style as Auction: one item, or the whole stack with Shift
  local vendor = G.Vendor:Sell(itemID)
  if vendor and vendor > 0 then
    if IsShiftKeyDown() and count > 1 then
      tooltip:AddDoubleLine("Vendor x" .. count, G.Coins(vendor * count), 1, 1, 1, 1, 1, 1)
    else
      tooltip:AddDoubleLine("Vendor", G.Coins(vendor), 1, 1, 1, 1, 1, 1)
    end
    added = true
  end
  if unit then
    if IsShiftKeyDown() and count > 1 then
      tooltip:AddDoubleLine("Auction x" .. count, G.Coins(unit * count), 1, 1, 1, 1, 1, 1)
    else
      tooltip:AddDoubleLine("Auction", G.Coins(unit), 1, 1, 1, 1, 1, 1)
    end
    added = true
  end
  local sales = G.Prices:Sales(itemID)
  if sales and (unit or sales.perDay > 0) then
    tooltip:AddDoubleLine("Sold (est.)", G.Prices.FmtCount(sales.perDay) .. " a day", 1, 1, 1, 1, 1, 1)
    added = true
  end
  local craftCost = T:CraftCost(itemID)
  if craftCost then
    if IsShiftKeyDown() and count > 1 then
      tooltip:AddDoubleLine("Mat cost x" .. count, G.Coins(craftCost * count), 1, 1, 1, 1, 1, 1)
    else
      tooltip:AddDoubleLine("Mat cost", G.Coins(craftCost), 1, 1, 1, 1, 1, 1)
    end
    added = true
  end
  if added then tooltip:Show() end
end

-- Pressing or releasing Shift redraws the tooltip so the stack price appears right away.
G:On("MODIFIER_STATE_CHANGED", function(key)
  if key and not key:find("SHIFT") then return end
  if not GameTooltip:IsShown() then return end
  if GameTooltip.RefreshData then
    pcall(GameTooltip.RefreshData, GameTooltip)
  else
    local owner = GameTooltip:GetOwner()
    local onEnter = owner and owner.GetScript and owner:GetScript("OnEnter")
    if onEnter and (not owner.IsMouseOver or owner:IsMouseOver()) then pcall(onEnter, owner) end
  end
end)

-- cheapest known recipe that makes this item
function T:CraftCost(itemID)
  local best
  for _, r in pairs(G.db.recipes) do
    if r.out == itemID then
      local c = 0
      for rid, q in pairs(r.reagents) do
        local u = G.Crafting:ReagentCost(rid, q)
        if not u then c = nil break end
        c = c + u
      end
      if c then
        c = c / math.max(r.outQty or 1, 1)
        if not best or c < best then best = c end
      end
    end
  end
  return best
end

-- ---------------------------------------------------------------- hook tooltips
local function onItem(tooltip, data)
  if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
  local itemID = data and data.id
  -- the link tells random-enchantment variants apart
  local link = tooltip.GetItem and select(2, tooltip:GetItem())
  local key = link and G.KeyFromLink(link)
  if key and (not itemID or G.BaseID(key) == itemID) then itemID = key end
  pcall(T.AddLines, T, tooltip, itemID)
end

-- Hide Blizzard's own "Sell Price" line: our Vendor line shows the same price (and the stack
-- price with Shift). Modern clients let an addon skip one line type while the tooltip is
-- built, so nothing else in the tooltip is touched. Turn it off in Settings.
T.canHideSellPrice = false
if TooltipDataProcessor and TooltipDataProcessor.AddLinePreCall and Enum and Enum.TooltipDataLineType
   and Enum.TooltipDataLineType.SellPrice then
  TooltipDataProcessor.AddLinePreCall(Enum.TooltipDataLineType.SellPrice, function(tooltip)
    if G.db and G.settings.tooltip and G.settings.hideBlizzSellPrice ~= false
       and (tooltip == GameTooltip or tooltip == ItemRefTooltip) then
      return true -- skip this line
    end
  end)
  T.canHideSellPrice = true
end

if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
  TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, onItem)
else
  for _, tt in ipairs({ GameTooltip, ItemRefTooltip }) do
    tt:HookScript("OnTooltipSetItem", function(self) onItem(self, nil) end)
  end
end

-- ---------------------------------------------------------------- bag value
-- Returns rows { itemID, count, ahUnit, vendorUnit, ahTotal, vendorTotal, bound } and totals.
function T:BagValue()
  local counts, bound = {}, {}
  local V = G.Vendor
  for _, bag in ipairs(V.BagSlots()) do
    for slot = 1, (V.GetNumSlots(bag) or 0) do
      local id, count, isBound = V.ItemAt(bag, slot)
      if id then
        counts[id] = (counts[id] or 0) + (count or 1)
        if isBound then bound[id] = true end
      end
    end
  end
  local rows, ahTotal, vendorTotal, best = {}, 0, 0, 0
  for id, n in pairs(counts) do
    local ah
    if not bound[id] then
      local usual, source = G.Prices:Reference(id)
      ah = source == "history" and usual or G.Prices:Value(id)
    end
    local vendor = G.Vendor:Sell(id) or 0
    local r = { itemID = id, count = n, ahUnit = ah, vendorUnit = vendor,
      ahTotal = ah and ah * n or nil, vendorTotal = vendor * n, bound = bound[id] }
    rows[#rows + 1] = r
    ahTotal = ahTotal + (r.ahTotal or 0)
    vendorTotal = vendorTotal + r.vendorTotal
    -- "best" = sell each item wherever it pays more (AH after cut vs vendor)
    local ahNet = r.ahTotal and r.ahTotal * (1 - (G.settings.ahCut or 0.05)) or 0
    best = best + math.max(ahNet, r.vendorTotal)
  end
  table.sort(rows, function(a, b) return (a.ahTotal or a.vendorTotal) > (b.ahTotal or b.vendorTotal) end)
  return rows, ahTotal, vendorTotal, math.floor(best)
end

-- total on the backpack button tooltip
local function backpackTooltip(self)
  if not G.db or not G.settings.tooltip then return end
  local _, ah, vendor, best = T:BagValue()
  GameTooltip:AddLine(" ")
  GameTooltip:AddDoubleLine(GOLD .. "Gilded bag value|r", "", 1, 1, 1)
  GameTooltip:AddDoubleLine("  AH", G.Money(ah), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("  Vendor", G.Money(vendor), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("  Best of both, after cut", G.Money(best), 1, 1, 1, 1, 1, 1)
  GameTooltip:Show()
end
G:On("PLAYER_LOGIN", function()
  local btn = _G.MainMenuBarBackpackButton or (_G.BagsBar and _G.BagsBar.BackpackButton)
  if btn then btn:HookScript("OnEnter", backpackTooltip) end
end)
