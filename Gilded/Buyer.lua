-- Gilded: buy engine. Searches one item, works out what is worth buying under a price cap,
-- then buys only when you click (Blizzard requires a click for every purchase).
local _, G = ...
G = G or _G.Gilded
local B = {}
G.Buyer = B

-- state: idle | searching | ready | buying | pricing | confirm | done
B.state = "idle"
B.sent = {} -- gear purchases sent to the auction house, by auction id, until it says they went through

local function sorts()
  local order = Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price or 0
  return { { sortOrder = order, reverseSort = false } }
end

local function setStatus(text, actionLabel)
  B.text, B.actionLabel = text, actionLabel
  G:Fire("BUYER")
end

-- opts = { maxUnit = copper (buy only strictly below this), qty = max units or nil for all, reason = "flip"|"shop" }
function B:Start(itemID, opts)
  if not G.Scanner.ahOpen then setStatus("Open the auction house to buy.") return end
  self.itemID, self.opts = itemID, opts or {}
  self.state = "searching"
  self.commodity, self.pick, self.itemKey = nil, nil, nil
  setStatus("Searching " .. G.ItemName(itemID) .. "...")
  local key = G.SearchKey(itemID)
  self.itemKey = key
  C_AuctionHouse.SendSearchQuery(key, sorts(), true)
  if G.Suffix(itemID) ~= 0 then
    -- if the AH doesn't take the variant's suffix, search the base item and pick the variant out
    C_Timer.After(3, function()
      if B.state == "searching" and B.itemID == itemID then
        pcall(C_AuctionHouse.SendSearchQuery, G.SearchKey(itemID, true), sorts(), true)
      end
    end)
  end
  C_Timer.After(8, function()
    if B.state == "searching" and B.itemID == itemID then
      setStatus("No results for " .. G.ItemName(itemID) .. ". It may have sold, or needs a search in the normal AH window.")
      B.state = "idle"
    end
  end)
end

function B:Cancel()
  if (self.state == "confirm" or self.state == "pricing") and self.commodity and C_AuctionHouse.CancelCommoditiesPurchase then
    C_AuctionHouse.CancelCommoditiesPurchase()
  end
  self.state = "idle"
  setStatus(nil)
end

-- commodity (stackable trade goods): buy all units below the cap in one purchase
G:On("COMMODITY_SEARCH_RESULTS_UPDATED", function(itemID)
  if B.state ~= "searching" or itemID ~= B.itemID then return end
  B.commodity = true
  local cap, maxQty = B.opts.maxUnit, B.opts.qty
  local qty, cost = 0, 0
  local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
    if r then
      if cap and r.unitPrice >= cap then break end
      local avail = (r.quantity or 0) - (r.numOwnerItems or 0) -- never buy your own listings
      if maxQty then avail = math.min(avail, maxQty - qty) end
      if avail > 0 then
        qty = qty + avail
        cost = cost + avail * r.unitPrice
      end
      if maxQty and qty >= maxQty then break end
    end
  end
  if qty == 0 then
    B.state = "idle"
    setStatus("Nothing left under " .. G.Money(cap) .. " for " .. G.ItemName(itemID) .. ".")
    return
  end
  B.pick = { qty = qty, cost = cost }
  B.state = "ready"
  setStatus(("%s x%d for %s (avg %s)"):format(G.ItemName(itemID), qty, G.Money(cost), G.Money(cost / qty)), "Buy")
end)

-- regular items (gear etc.): one auction at a time, cheapest first
G:On("ITEM_SEARCH_RESULTS_UPDATED", function(itemKey)
  if B.state ~= "searching" or not itemKey or itemKey.itemID ~= G.BaseID(B.itemID) then return end
  B.commodity = false
  local cap = B.opts.maxUnit
  local want = B.opts.auctionID -- a specific auction (clicked in the item window)
  local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    -- a named item must be proven to be that name, or a cheap wrong one could be bought
    local sure = G.Suffix(B.itemID) == 0 or (r and r.itemLink) or itemKey.itemSuffix == G.Suffix(B.itemID)
    if r and sure and r.buyoutAmount and not r.containsOwnerItem and (not want or r.auctionID == want) and G.ResultMatches(r, B.itemID) then
      local units = G.AuctionUnits(B.itemID, r.quantity)
      local unit = r.buyoutAmount / units
      if cap and unit >= cap then break end
      B.pick = { auctionID = r.auctionID, cost = r.buyoutAmount, qty = units }
      B.state = "ready"
      setStatus(("%s x%d for %s"):format(G.ItemName(B.itemID), B.pick.qty, G.Money(B.pick.cost)), "Buy")
      return
    end
  end
  B.state = "idle"
  setStatus("Nothing left under " .. G.Money(cap) .. " for " .. G.ItemName(B.itemID) .. ".")
end)

-- Called from a button click (hardware event).
function B:Action()
  if self.state == "ready" and self.pick then
    if self.commodity then
      self.state = "pricing"
      C_AuctionHouse.StartCommoditiesPurchase(self.itemID, self.pick.qty)
      setStatus("Getting final price...")
    else
      -- PlaceBid only sends the request; the auction house answers with an event (below)
      local pick, itemID = self.pick, self.itemID
      self.state = "buying"
      self.sent[pick.auctionID] = { itemID = itemID, qty = pick.qty, cost = pick.cost }
      setStatus("Buying " .. G.ItemName(itemID) .. " x" .. pick.qty .. "...")
      if not pcall(C_AuctionHouse.PlaceBid, pick.auctionID, pick.cost) then
        self.sent[pick.auctionID] = nil
        self.state = "idle"
        setStatus("Purchase failed. Try again from the list.")
        return
      end
      C_Timer.After(10, function()
        if B.state == "buying" and B.pick == pick then
          B.state = "idle"
          setStatus("No answer from the auction house. Check your mail before buying it again.")
        end
      end)
    end
  elseif self.state == "confirm" and self.pick then
    C_AuctionHouse.ConfirmCommoditiesPurchase(self.itemID, self.pick.qty)
    G.Seller:NotePaid(self.itemID, self.pick.cost / self.pick.qty)
    self.state = "done"
    setStatus("Bought " .. G.ItemName(self.itemID) .. " x" .. self.pick.qty .. ".")
  elseif self.state == "done" then
    self:Start(self.itemID, self.opts)
  end
end

-- The answer to PlaceBid. It counts even if it comes late or you have moved on to another item.
G:On("AUCTION_HOUSE_PURCHASE_COMPLETED", function(auctionID)
  local p = auctionID and B.sent[auctionID]
  if not p then return end
  B.sent[auctionID] = nil
  G.Seller:NotePaid(p.itemID, p.cost / p.qty)
  if (B.state == "buying" or B.state == "idle") and B.pick and B.pick.auctionID == auctionID then
    B.state = "done"
    setStatus("Bought " .. G.ItemName(p.itemID) .. " x" .. p.qty .. ". Click to look for more.", "Next")
  end
end)

G:On("AUCTION_HOUSE_SHOW_ERROR", function()
  if B.state ~= "buying" then return end
  B.state = "idle"
  setStatus("The auction house didn't accept it (probably already sold, or not enough gold).")
end)

G:On("COMMODITY_PRICE_UPDATED", function(unitPrice, totalPrice)
  if B.state ~= "pricing" or not B.pick then return end
  local cap = B.opts.maxUnit
  -- price moved (someone bought the cheap ones): refuse if it is no longer under the cap
  if cap and unitPrice and unitPrice >= cap then
    B:Cancel()
    setStatus("Price rose to " .. G.Money(unitPrice) .. " each, above your cap. Cancelled.")
    return
  end
  B.pick.cost = totalPrice
  B.state = "confirm"
  setStatus(("Confirm %s x%d for %s?"):format(G.ItemName(B.itemID), B.pick.qty, G.Money(totalPrice)), "Confirm")
end)

G:On("COMMODITY_PURCHASE_FAILED", function()
  if B.state == "confirm" or B.state == "done" or B.state == "pricing" then
    if B.state == "done" then G.Seller:UndoPaid() end
    B.state = "idle"
    setStatus("Purchase failed (listing gone or not enough gold).")
  end
end)

G:On("AUCTION_HOUSE_CLOSED", function() B.state = "idle"; B.text = nil end)
