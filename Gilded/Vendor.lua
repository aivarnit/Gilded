-- Gilded: vendor prices (what vendors pay / charge) and merchant activity for the ledger.
local _, G = ...
G = G or _G.Gilded
local V = {}
G.Vendor = V

-- A SavedVariables price can predate a hotfix. Only the game can verify
-- vendor profit, so recheck flip candidates once per session.
local verified = {}
function V:Verified(id) return verified[G.BaseID(id)] end
function V:LearnSell(itemID, copper)
  if itemID and copper and copper >= 0 then
    G.db.vendorSell[itemID], verified[itemID] = copper, copper
  end
end

-- Copper a vendor pays for ONE of this item, or nil if unknown (item not loaded yet).
function V:Sell(itemID, noRequest)
  if not itemID then return end
  itemID = G.BaseID(itemID) -- every variant sells to vendors for the same price
  local v = G.db.vendorSell[itemID]
  if v then return v end
  local s = _G.GildedSyncData
  v = s and s.vendorSell and s.vendorSell[itemID]
  if v then return v end
  local name, _, _, _, _, _, _, _, _, _, sellPrice = G.ItemInfo(itemID)
  if name then
    self:LearnSell(itemID, sellPrice or 0)
    return sellPrice or 0
  end
  if not noRequest then G.RequestItem(itemID) end
end

-- Copper per unit to buy from a merchant (learned whenever you open a merchant that sells it).
function V:Buy(itemID)
  return itemID and G.db.vendorBuy[itemID]
end

-- ---------------------------------------------------------------- merchant tracking
local merchantOpen = false
local snapshot, lastMoney = {}, 0
local buybacks = {} -- asked for, not in your bags yet: { key, qty, t }

local function bagSlots()
  local bags = { 0, 1, 2, 3, 4 }
  if Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag then bags[#bags + 1] = Enum.BagIndex.ReagentBag end
  return bags
end

local GetNumSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
local function itemAt(bag, slot)
  if C_Container and C_Container.GetContainerItemInfo then
    local info = C_Container.GetContainerItemInfo(bag, slot)
    if info then return (info.hyperlink and G.KeyFromLink(info.hyperlink)) or info.itemID, info.stackCount, info.isBound, info.hasNoValue end
  elseif GetContainerItemInfo then
    local _, count, _, _, _, _, link, _, noValue, itemID = GetContainerItemInfo(bag, slot)
    return (link and G.KeyFromLink(link)) or itemID, count, nil, noValue
  end
end
V.ItemAt = itemAt
V.BagSlots = bagSlots
V.GetNumSlots = GetNumSlots

local function countBags()
  local counts = {}
  for _, bag in ipairs(bagSlots()) do
    for slot = 1, (GetNumSlots(bag) or 0) do
      local id, count = itemAt(bag, slot)
      if id then counts[id] = (counts[id] or 0) + (count or 1) end
    end
  end
  return counts
end
V.CountBags = countBags

-- Merchant item info on both the old global and the newer C_MerchantFrame table API.
-- Returns price (per stack), stackCount, numAvailable, hasExtendedCost.
local function merchantInfo(i)
  if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
    local info = C_MerchantFrame.GetItemInfo(i)
    if info then return info.price, info.stackCount, info.numAvailable, info.hasExtendedCost end
    return
  end
  if GetMerchantItemInfo then
    local _, _, price, stack, numAvailable, _, _, extendedCost = GetMerchantItemInfo(i)
    if type(price) == "table" then local t = price; return t.price, t.stackCount, t.numAvailable, t.hasExtendedCost end
    return price, stack, numAvailable, extendedCost
  end
end
V.MerchantInfo = merchantInfo

local function learnMerchant()
  if not GetMerchantNumItems then return end
  for i = 1, GetMerchantNumItems() do
    local itemID = GetMerchantItemID and GetMerchantItemID(i)
    local price, stack, numAvailable, extendedCost = merchantInfo(i)
    if itemID and price and price > 0 and not extendedCost and (numAvailable == -1 or numAvailable == nil) then
      G.db.vendorBuy[itemID] = price / math.max(stack or 1, 1)
    end
  end
end

G:On("MERCHANT_SHOW", function()
  merchantOpen = true
  buybacks = {}
  snapshot = countBags()
  lastMoney = GetMoney()
  learnMerchant()
  G:Fire("MERCHANT", true)
end)
G:On("MERCHANT_UPDATE", learnMerchant)
G:On("MERCHANT_CLOSED", function()
  merchantOpen = false
  G:Fire("MERCHANT", false)
end)
function V:IsMerchantOpen() return merchantOpen end

-- Buying something back undoes its sale, once it has really arrived in your bags.
if hooksecurefunc and type(BuybackItem) == "function" then
  hooksecurefunc("BuybackItem", function(slot)
    local key = G.KeyFromLink(GetBuybackItemLink and GetBuybackItemLink(slot))
    local _, _, _, quantity = GetBuybackItemInfo(slot)
    if key then buybacks[#buybacks + 1] = { key = key, qty = math.max(quantity or 1, 1), t = time() } end
  end)
end
local function checkBuybacks(now)
  local arrived = {}
  for i = #buybacks, 1, -1 do
    local b = buybacks[i]
    local got = (now[b.key] or 0) - (snapshot[b.key] or 0) - (arrived[b.key] or 0)
    if got >= b.qty then
      arrived[b.key] = (arrived[b.key] or 0) + b.qty
      G.Ledger:BoughtBack(b.key, b.qty)
      table.remove(buybacks, i)
    elseif time() - b.t > 10 then
      table.remove(buybacks, i) -- refused: bags full or not enough gold
    end
  end
end

-- Sales to a vendor: bags shrank and money went up by about the vendor value.
G:On("BAG_UPDATE_DELAYED", function()
  if not merchantOpen then return end
  local now = countBags()
  checkBuybacks(now)
  local money = GetMoney()
  local gained = money - lastMoney
  if gained > 0 then
    local sold, expected = {}, 0
    for id, before in pairs(snapshot) do
      local diff = before - (now[id] or 0)
      if diff > 0 then
        local unit = V:Sell(id) or 0
        if unit > 0 then
          sold[#sold + 1] = { id, diff, unit * diff }
          expected = expected + unit * diff
        end
      end
    end
    -- only trust it if the money change matches what those items sell for
    if expected > 0 and math.abs(expected - gained) <= math.max(expected * 0.02, 2) then
      for _, s in ipairs(sold) do
        G.Ledger:Add("vsale", s[1], s[2], s[3], "merchant")
      end
    end
  end
  snapshot, lastMoney = now, money
end)

-- Purchases from a vendor.
if hooksecurefunc and type(BuyMerchantItem) == "function" then
  hooksecurefunc("BuyMerchantItem", function(index, quantity)
    local itemID = GetMerchantItemID and GetMerchantItemID(index)
    local price, stack = merchantInfo(index)
    if not itemID or not price or price <= 0 then return end
    stack = math.max(stack or 1, 1)
    quantity = quantity or stack
    local cost = price / stack * quantity
    G.Ledger:Add("vbuy", itemID, quantity, cost, "merchant")
    lastMoney = GetMoney() - cost -- keep the sale detector in sync
  end)
end

-- Buy every shopping-list item this merchant sells. Called from a button click.
function V:BuyShoppingList()
  if not merchantOpen then G:Print("open a merchant first.") return end
  local bought = 0
  for i = 1, GetMerchantNumItems() do
    local itemID = GetMerchantItemID(i)
    local want = itemID and G.db.shopping[itemID]
    if want and want > 0 then
      local need = want - G.CountOwned(itemID)
      if need > 0 then
        local _, _, ahQty = G.Crafting:ReagentCost(itemID, need)
        need = need - (ahQty or 0)
      end
      if need > 0 then
        local maxStack = (GetMerchantItemMaxStack and GetMerchantItemMaxStack(i)) or 20
        while need > 0 do
          local n = math.min(need, maxStack)
          BuyMerchantItem(i, n)
          need = need - n
          bought = bought + n
        end
      end
    end
  end
  G:Print(bought > 0 and ("bought " .. bought .. " vendor reagents.") or "this merchant sells nothing on your shopping list.")
end
