-- Gilded: buy engine. Searches one item, works out what is worth buying under a price cap,
-- then buys only when you click (Blizzard requires a click for every purchase).
local _, G = ...
G = G or _G.Gilded
local B = {}
G.Buyer = B

-- state: idle | searching | checking | ready | buying | pricing | confirm | done
B.state = "idle"
B.sent = {} -- gear purchases sent to the auction house, by auction id, until it says they went through

local FRESH = 20    -- a resale check older than this many seconds is done again before buying
local MAX_PAGES = 5 -- extra pages of listings to read for that check

-- byBuyout: the order Blizzard's own list of one item's auctions uses
local function sorts(byBuyout)
  local orders = Enum and Enum.AuctionHouseSortOrder
  local order = orders and orders.Price or 0
  if byBuyout then order = orders and orders.Buyout or 4 end
  return { { sortOrder = order, reverseSort = false } }
end

local function setStatus(text, actionLabel)
  B.text, B.actionLabel = text, actionLabel
  G:Fire("BUYER")
end

-- opts = { maxUnit = copper (buy only strictly below this), qty = max units or nil for all, reason = "flip"|"shop",
--   deal = a BoE row's deal: check that the resale still pays before offering to buy }
function B:Start(itemID, opts)
  if not G.Scanner.ahOpen then setStatus("Open the auction house to buy.") return end
  self.itemID, self.opts = itemID, opts or {}
  self.state = "searching"
  self.commodity, self.pick, self.itemKey, self.check = nil, nil, nil, nil
  setStatus("Searching " .. G.ItemName(itemID) .. "...")
  self.itemKey = G.SearchKey(itemID)
  -- named gear reads the list page by page, so it needs the order to be by buyout
  G.SendSearch(itemID, sorts(G.Suffix(itemID) ~= 0))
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
  if B.opts.maxTotal and cost > B.opts.maxTotal then
    B:Cancel()
    setStatus("Total exceeds your shopping budget. Cancelled.")
    return
  end
  B.pick = { qty = qty, cost = cost }
  B.state = "ready"
  setStatus(("%s x%d for %s (avg %s)"):format(G.ItemName(itemID), qty, G.Money(cost), G.Money(cost / qty)), "Buy")
end)

-- Named gear: before offering to buy, look at every copy listed now and work out whether the
-- resale still pays. This only ever changes the text and the button; buying stays your click.
local function offer(complete)
  local pick, c = B.pick, B.check
  B.state, c.time = "ready", time()
  local text = ("%s x%d for %s"):format(G.ItemName(B.itemID), pick.qty, G.Money(pick.cost))
  local unsure = not complete or c.result.unsure > 0
  if c.result.pays then
    setStatus(text .. (unsure and " |cffffd100(couldn't check every listing)|r" or ""), "Buy")
    return
  end
  local r = c.result
  local warning = "|cffff5555No longer pays:|r " .. (r.rival and ("another is listed at " .. G.MoneyShort(r.rival)) or ("sells at ~" .. G.MoneyShort(r.resale)))
    .. (". You'd pay %s and get %s after the AH cut."):format(G.MoneyShort(pick.cost), G.MoneyShort(r.net))
  -- the button comes a moment later, so a click meant for "Buy" can't land on it
  c.warned = true
  setStatus(warning)
  C_Timer.After(1, function()
    if B.check == c and B.state == "ready" then setStatus(warning, "Buy anyway") end
  end)
end

local function recheck(itemKey)
  local c, pick, rows = B.check, B.pick, {}
  for i = 1, C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0 do
    rows[#rows + 1] = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
  end
  c.result = G.Names.Recheck(B.itemID, B.opts.deal, rows, pick.cost, pick.auctionID)
  local AH = C_AuctionHouse
  if not c.result.pays or not AH.HasFullItemSearchResults or AH.HasFullItemSearchResults(itemKey) then return offer(true) end
  -- long lists come in pages; a cheaper copy could be on the next one, until the prices listed
  -- pass the resale price
  local last = rows[#rows]
  if last and last.buyoutAmount and last.buyoutAmount >= B.opts.deal.resale then return offer(true) end
  if c.pages >= MAX_PAGES or not AH.RequestMoreItemSearchResults then return offer(false) end
  c.pages = c.pages + 1
  B.state = "checking"
  setStatus("Checking what else is listed...")
  local page = c.pages
  C_Timer.After(4, function()
    if B.check == c and B.state == "checking" and c.pages == page then offer(false) end
  end)
  AH.RequestMoreItemSearchResults(itemKey)
end
G:On("ITEM_SEARCH_RESULTS_ADDED", function(itemKey)
  if B.state == "checking" and itemKey and itemKey.itemID == G.BaseID(B.itemID)
    and (itemKey.itemSuffix or 0) == (B.check.itemKey.itemSuffix or 0) then recheck(itemKey) end
end)

-- regular items (gear etc.): one auction at a time, cheapest first
local function onItemResults(itemKey)
  if B.state ~= "searching" or not itemKey or itemKey.itemID ~= G.BaseID(B.itemID) then return end
  B.commodity = false
  local cap = B.opts.maxUnit
  local want = B.opts.auctionID -- a specific auction (clicked in the item window)
  local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    if r and r.buyoutAmount and not r.containsOwnerItem and (not want or r.auctionID == want) and G.ResultMatches(r, B.itemID) then
      local units = G.AuctionUnits(B.itemID, r.quantity)
      local unit = r.buyoutAmount / units
      if cap and unit >= cap then break end
      if B.opts.maxTotal and r.buyoutAmount > B.opts.maxTotal then
        B:Cancel()
        setStatus("Stack exceeds your shopping budget. Cancelled.")
        return
      end
      B.pick = { auctionID = r.auctionID, cost = r.buyoutAmount, qty = units }
      if B.opts.deal then
        B.check = { pages = 0, itemKey = itemKey }
        return recheck(itemKey)
      end
      B.state = "ready"
      setStatus(("%s x%d for %s"):format(G.ItemName(B.itemID), B.pick.qty, G.Money(B.pick.cost)), "Buy")
      return
    end
  end
  if G.Suffix(B.itemID) ~= 0 then
    if (itemKey.itemSuffix or 0) ~= 0 then return end -- the AH window's search for another name
    -- cheaper names can fill the first page; rows are sorted by price, so stop at the cap
    local last = n > 0 and C_AuctionHouse.GetItemSearchResultInfo(itemKey, n)
    if last and not (cap and last.buyoutAmount and last.buyoutAmount >= cap) and G.MoreResults(itemKey) then return end
  end
  B.state = "idle"
  setStatus("Nothing left under " .. G.Money(cap) .. " for " .. G.ItemName(B.itemID) .. ".")
end
G:On("ITEM_SEARCH_RESULTS_UPDATED", onItemResults)
G:On("ITEM_SEARCH_RESULTS_ADDED", onItemResults)

-- Called from a button click (hardware event).
function B:Action()
  if self.state == "ready" and self.pick then
    local c = self.check
    if c and c.warned and not self.actionLabel then return end -- the warning only just appeared
    if c and time() - c.time > FRESH then return self:Start(self.itemID, self.opts) end -- look again, then ask again
    if self.commodity then
      self.state = "pricing"
      C_AuctionHouse.StartCommoditiesPurchase(self.itemID, self.pick.qty)
      setStatus("Getting final price...")
    else
      -- PlaceBid only sends the request; the auction house answers with an event (below)
      local pick, itemID = self.pick, self.itemID
      self.state = "buying"
      self.sent[pick.auctionID] = { itemID = itemID, qty = pick.qty, cost = pick.cost, shop = self.opts.reason == "shop" }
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
    G.Seller:NotePaid(self.itemID, self.pick.cost / self.pick.qty, self.opts.reason == "shop")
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
  G.Seller:NotePaid(p.itemID, p.cost / p.qty, p.shop)
  G.Scanner.bought[p.itemID] = (G.Scanner.bought[p.itemID] or 0) + p.qty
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
  if B.opts.maxTotal and (not totalPrice or totalPrice > B.opts.maxTotal) then
    B:Cancel()
    setStatus("Total exceeds your shopping budget. Cancelled.")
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
