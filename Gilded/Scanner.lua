-- Gilded: full auction house scan (C_AuctionHouse.ReplicateItems, allowed once per 15 min).
local _, G = ...
G = G or _G.Gilded
local S = {}
G.Scanner = S

S.ahOpen = false
S.scanning = false
S.listings = {}   -- session: [itemID] = { {unit, qty}, ... } from the latest scan
S.lastCount = 0

local THROTTLE = 15 * 60
local CHUNK = 1500

function S:CanScan()
  return (time() - (G.db.lastScan or 0)) >= THROTTLE
end

function S:SecondsUntilScan()
  return math.max(0, THROTTLE - (time() - (G.db.lastScan or 0)))
end

function S:Start(manual)
  if not self.ahOpen then if manual then G:Print("open the auction house to scan.") end return end
  if self.scanning then return end
  if not (C_AuctionHouse and C_AuctionHouse.ReplicateItems) then
    G:Print("this client has no full-scan API; prices will come from Gilded Sync only.")
    return
  end
  if not self:CanScan() then
    if manual then
      local s = self:SecondsUntilScan()
      G:Print(("Blizzard allows one full scan every 15 minutes. Next scan in %dm %ds."):format(math.floor(s / 60), s % 60))
    end
    return
  end
  self.scanning = true
  self.processing = false
  self.status = "Waiting for auction data..."
  G:Fire("SCAN_STATUS")
  G.db.lastScan = time()
  C_AuctionHouse.ReplicateItems()
  -- Backup for clients where the "data ready" event is missing or late: poll the count
  -- and process once it stops growing.
  local lastN, polls = -1, 0
  local function poll()
    if not S.scanning or S.processing then return end
    polls = polls + 1
    local n = C_AuctionHouse.GetNumReplicateItems and C_AuctionHouse.GetNumReplicateItems() or 0
    if n > 0 and n == lastN then S:Process() return end
    lastN = n
    if polls >= 45 then
      S.scanning = false
      S.status = "Scan got no data from the server. Try again in 15 minutes."
      G.db.lastScanResult = { t = time(), auctions = 0, items = 0, note = "no data from server" }
      G:Fire("SCAN_STATUS")
      return
    end
    C_Timer.After(2, poll)
  end
  C_Timer.After(3, poll)
end

local debounce
G:On("REPLICATE_ITEM_LIST_UPDATE", function()
  if not S.scanning or S.processing then return end
  -- the event can fire several times; process once things settle
  if debounce then debounce:Cancel() end
  debounce = C_Timer.NewTimer(1.0, function() debounce = nil; S:Process() end)
end)

function S:Process()
  if self.processing then return end
  self.processing = true
  local total = C_AuctionHouse.GetNumReplicateItems() or 0
  local byItem, names = {}, G.db.nameToID
  local scanTime = time()
  local i = 0
  self.status = ("Reading %d auctions..."):format(total)
  G:Fire("SCAN_STATUS")

  local function step()
    local stop = math.min(i + CHUNK, total)
    while i < stop do
      local ok, name, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = pcall(C_AuctionHouse.GetReplicateItemInfo, i)
      if not ok then name, count, buyout, itemID = nil, nil, nil, nil end
      if not itemID and C_AuctionHouse.GetReplicateItemLink then
        itemID = G.IDFromLink(C_AuctionHouse.GetReplicateItemLink(i))
      end
      if itemID and buyout and buyout > 0 and count and count > 0 then
        local list = byItem[itemID]
        if not list then list = {}; byItem[itemID] = list end
        list[#list + 1] = { buyout / count, count }
        if name and name ~= "" then names[name:lower()] = itemID end
      end
      i = i + 1
    end
    if i < total then
      self.status = ("Reading auctions %d / %d"):format(i, total)
      G:Fire("SCAN_STATUS")
      C_Timer.After(0, step)
    else
      -- sales estimate: compare with the previous scan this session
      if next(self.listings) and self.listingsTime then
        S.EstimateSales(self.listings, byItem, scanTime - self.listingsTime, scanTime)
      end
      -- keep a copy of every listing for the flip finder (Stats sorts in place, which is fine)
      self.listings = byItem
      self.listingsTime = scanTime
      local n = G.Prices:StoreScan(byItem, scanTime) -- also sorts each item's listings, cheapest first
      -- keep the cheapest listings per item so flips survive /reload and logout
      local cheap = {}
      for itemID, listings in pairs(byItem) do
        local row = {}
        for j = 1, math.min(#listings, 8) do
          row[#row + 1] = math.floor(listings[j][1] * 100 + 0.5) / 100
          row[#row + 1] = listings[j][2]
        end
        cheap[itemID] = row
      end
      G.db.cheap = cheap
      G.db.cheapTime = scanTime
      self.lastCount = total
      self.scanning, self.processing = false, false
      self.status = ("Scanned %d auctions, %d items."):format(total, n)
      G.db.lastScanResult = { t = scanTime, auctions = total, items = n }
      G:Print(self.status)
      G.Prices:AutoMatch()
      local missing = {}
      for itemID in pairs(byItem) do if not G.db.vendorSell[itemID] then missing[#missing + 1] = itemID end end
      G.QueueItemLoads(missing)
      G:Fire("SCAN_STATUS")
      G:Fire("PRICES_UPDATED")
    end
  end
  step()
end

local function loadKnownVendorPrices()
  local missing = {}
  for itemID in pairs(G.db.cheap or G.db.prices) do
    if not G.db.vendorSell[itemID] then missing[#missing + 1] = itemID end
  end
  G.QueueItemLoads(missing)
end
G:On("PLAYER_LOGIN", function() C_Timer.After(15, loadKnownVendorPrices) end)

G:On("AUCTION_HOUSE_SHOW", function()
  loadKnownVendorPrices()
  S.ahOpen = true
  G:Fire("AH", true)
  if G.settings.autoScan then C_Timer.After(1, function() S:Start(false) end) end
end)
G:On("AUCTION_HOUSE_CLOSED", function()
  S.ahOpen = false
  if S.scanning and not S.processing then S.scanning = false; S.status = "Scan cancelled (AH closed)." end
  G:Fire("AH", false)
end)

-- ---------------------------------------------------------------- vendor flips
-- Returns a list of { itemID, qty, cheapestAH, vendor, profit, src, cost } sorted by profit.
-- Uses every listing from your latest in-game scan; falls back to Gilded Sync's
-- precomputed flip counts when you haven't scanned this session.
function S:Flips()
  local out, minProfit = {}, G.settings.minFlipProfit or 0
  local seen = {}
  -- listings: this session's full scan, or the cheapest listings saved from the last one
  local source = self.listings
  if not next(source) and G.db.cheap and next(G.db.cheap) then
    source = {}
    for itemID, row in pairs(G.db.cheap) do
      local l = {}
      for j = 1, #row, 2 do l[#l + 1] = { row[j], row[j + 1] } end
      source[itemID] = l
    end
  end
  local useScan = next(source) ~= nil
  local sync = _G.GildedSyncData
  local syncFresher = sync and sync.time and sync.time > (G.db.lastScan or 0) and G.Prices:ActiveHouse()
  local scanTime = next(self.listings) and G.db.lastScan or (G.db.cheapTime or 0)
  syncFresher = syncFresher and sync.time > scanTime
  if useScan and not (G.settings.source == "sync" or (G.settings.source == "auto" and syncFresher)) then
    for itemID, listings in pairs(source) do
      local vendor = G.db.vendorSell[itemID] or G.Vendor:Sell(itemID, true)
      if vendor and vendor > 0 then
        local qty, profit, cheapest, cost = 0, 0, nil, 0
        for j = 1, #listings do
          local unit, n = listings[j][1], listings[j][2]
          if unit < vendor then
            qty = qty + n
            profit = profit + (vendor - unit) * n
            cost = cost + unit * n
            cheapest = cheapest and math.min(cheapest, unit) or unit
          end
        end
        if qty > 0 and profit >= minProfit then
          out[#out + 1] = { itemID, qty, cheapest, vendor, profit, "scan", cost }
          seen[itemID] = true
        end
      end
    end
  elseif syncFresher then
    local items = sync.houses[G.Prices:ActiveHouse()].items
    for itemID, row in pairs(items) do
      local fq, fp = row[4], row[5]
      local vendor = G.Vendor:Sell(itemID)
      if fq and fq > 0 and fp and fp >= minProfit and vendor then
        out[#out + 1] = { itemID, fq, row[1], vendor, fp, "sync", vendor * fq - fp }
      end
    end
  end
  table.sort(out, function(a, b) return a[5] > b[5] end)
  return out
end

-- ---------------------------------------------------------------- auction house flips
-- Listings well under an item's usual price, to buy and relist. To keep this honest:
--  * the resell price is capped at 1c under the next listing that isn't a deal (what you
--    could really sell for today), never an old high price;
--  * filters (AH Flips tab): deal %, max price, sales speed, resell time, price history,
--    steady prices.
-- Row: { itemID, qty, cheapest, resale, profit, "scan", cost, maxBuy, refSrc, resaleNet,
--        usual, nextListing, daysToSell, perDay, histDays, swing }
function S:CurrentListings()
  local source = self.listings
  if not next(source) and G.db.cheap and next(G.db.cheap) then
    source = {}
    for itemID, row in pairs(G.db.cheap) do
      local l = {}
      for j = 1, #row, 2 do l[#l + 1] = { row[j], row[j + 1] } end
      source[itemID] = l
    end
  end
  return source
end

function S:AHFlips()
  local out = {}
  local F = G.settings.ahf or {}
  local disc = F.disc or 0.30
  local cut = G.settings.ahCut or 0.05
  local minProfit = G.settings.minFlipProfit or 0
  for itemID, listings in pairs(self:CurrentListings()) do
    local usual, refSrc, histDays, swing = G.Prices:Reference(itemID)
    local ok = usual and usual > 0
    if ok and (F.minDays or 0) > 0 and (refSrc ~= "history" or (histDays or 0) < F.minDays) then ok = false end
    if ok and F.steady and swing and swing > 2 then ok = false end
    local perDay
    if ok and (F.minSales or 0) > 0 then
      local sales = G.Prices:Sales(itemID)
      perDay = sales and sales.perDay
      if not perDay or perDay < F.minSales then ok = false end
    end
    if ok then
      table.sort(listings, function(x, y) return x[1] < y[1] end)
      local maxBuy = usual * (1 - disc)
      -- what you could really sell for: just under the first listing that isn't a deal
      local nextListing
      for j = 1, #listings do
        if listings[j][1] > maxBuy then nextListing = listings[j][1]; break end
      end
      local resale = usual
      if nextListing and nextListing - 1 < resale then resale = nextListing - 1 end
      local resaleNet = resale * (1 - cut)
      local qty, cost, profit, cheapest = 0, 0, 0, nil
      for j = 1, #listings do
        local unit, n = listings[j][1], listings[j][2]
        if unit > maxBuy then break end
        if unit < resaleNet and ((F.maxPrice or 0) == 0 or unit <= F.maxPrice) then
          qty = qty + n
          cost = cost + unit * n
          profit = profit + (resaleNet - unit) * n
          cheapest = cheapest and math.min(cheapest, unit) or unit
        end
      end
      if qty > 0 and profit >= minProfit then
        if not perDay then
          local sales = G.Prices:Sales(itemID)
          perDay = sales and sales.perDay
        end
        local daysToSell = (perDay and perDay > 0) and (qty / perDay) or nil
        if not ((F.maxDays or 0) > 0 and (not daysToSell or daysToSell > F.maxDays)) then
          out[#out + 1] = { itemID, qty, cheapest, resale, profit, "scan", cost, maxBuy, refSrc, resaleNet,
                            usual, nextListing, daysToSell, perDay, histDays, swing }
        end
      end
    end
  end
  table.sort(out, function(x, y) return x[5] > y[5] end)
  return out
end

-- Per item and price, how many units disappeared between two scans. A stack that shrank
-- at the same price was partly bought. Counts expired auctions too (scans can't tell), so
-- it's an estimate; the live feed uses auction ids and is exact.
function S.EstimateSales(prev, cur, dt, now)
  if not dt or dt < 300 or dt > 6 * 3600 then return end
  local sales = G.db.sales
  local cutoff = now - 24 * 3600
  for itemID, old in pairs(prev) do
    local before, after = {}, {}
    for _, l in ipairs(old) do local k = math.floor(l[1] * 100 + 0.5); before[k] = (before[k] or 0) + l[2] end
    for _, l in ipairs(cur[itemID] or {}) do local k = math.floor(l[1] * 100 + 0.5); after[k] = (after[k] or 0) + l[2] end
    local sold = 0
    for k, q in pairs(before) do
      local gone = q - (after[k] or 0)
      if gone > 0 then sold = sold + gone end
    end
    local list = sales[itemID]
    if not list then list = {}; sales[itemID] = list end
    list[#list + 1] = { now, sold, dt }
    for i = #list, 1, -1 do if list[i][1] < cutoff then table.remove(list, i) end end
  end
end
