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
local REREADS = 15 -- extra passes over gear the client hadn't loaded yet, 2 seconds apart

-- Lists of listings known to be sorted, cheapest first: each needs that only once.
local sorted = setmetatable({}, { __mode = "k" })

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

-- Tell the pages how far the scan is, a few times a second at most.
local told = 0
local function progress(text)
  S.status = text
  local now = GetTime and GetTime() or time()
  if math.abs(now - told) < 0.25 then return end
  told = now
  G:Fire("SCAN_STATUS")
end

-- Closing the auction house can take the list away halfway. Half a scan would make everything
-- after it look sold out, so drop it.
local function gone(total)
  return not S.ahOpen and (C_AuctionHouse.GetNumReplicateItems() or 0) < total
end

-- A full scan can be 250,000 auctions, so all of this runs as jobs (see G.Breathe).
function S:Process()
  if self.processing then return end
  self.processing = true
  local AH = C_AuctionHouse
  local total = AH.GetNumReplicateItems() or 0
  local byItem, names = {}, G.db.nameToID
  -- gear not loaded by the client yet, so a suffix on it can't be read: { index, itemID, listing }
  local unread = {}
  local scanTime = time()
  self.status = ("Reading %d auctions..."):format(total)
  G:Fire("SCAN_STATUS")

  local function failed()
    self.scanning, self.processing = false, false
    self.status = "Scan cancelled."
    G:Fire("SCAN_STATUS")
  end

  local function read()
    local suffixed = {} -- link -> key, for links whose suffix is known: the same ones come by many times
    for i = 0, total - 1 do
      G.Breathe()
      if i % 500 == 0 then
        if gone(total) then return false end
        progress(("Reading auctions %d / %d"):format(i, total))
      end
      local ok, name, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = pcall(AH.GetReplicateItemInfo, i)
      if not ok then name, count, buyout, itemID = nil, nil, nil, nil end
      -- the link tells random-enchantment variants apart ("of the Bear" vs "of the Eagle")
      local link = AH.GetReplicateItemLink and AH.GetReplicateItemLink(i)
      local key = link and suffixed[link]
      if link and not key then
        key = G.KeyFromLink(link)
        if key and G.Suffix(key) ~= 0 then
          suffixed[link] = key
          G.Names.Learn(key, link)
        end
      end
      if key and (not itemID or G.BaseID(key) == itemID) then itemID = key end
      if itemID and buyout and buyout > 0 and count and count > 0 then
        local list = byItem[itemID]
        if not list then
          list = {}
          byItem[itemID] = list
        end
        local l = { buyout / count, count }
        list[#list + 1] = l
        if not link and G.IsGear(itemID) ~= false then unread[#unread + 1] = { i, itemID, l } end
        if name and name ~= "" and itemID == G.BaseID(itemID) and not list.named then
          list.named = true
          names[name:lower()] = itemID
        end
      end
    end
    for _, list in pairs(byItem) do list.named = nil end
    return not gone(total)
  end

  local function store()
    -- which auction house was this? First, so the scan is stored with that house's prices
    local seen = {}
    for itemID, listings in pairs(byItem) do
      G.Breathe(#listings / 10)
      local low = listings[1][1]
      for j = 2, #listings do low = math.min(low, listings[j][1]) end
      seen[itemID] = low
    end
    G.Prices:AutoMatch(seen)
    -- sales estimate: compare with the previous scan this session
    if next(self.listings) and self.listingsTime then
      S.EstimateSales(self.listings, byItem, scanTime - self.listingsTime, scanTime, self.bought)
    end
    self.bought = {}
    local n = G.Prices:StoreScan(byItem, scanTime) -- also sorts each item's listings, cheapest first
    -- keep a copy of every listing for the flip finder
    self.listings = byItem
    self.listingsTime = scanTime
    -- keep the cheapest listings per item so flips survive /reload and logout
    local cheap, missing = {}, {}
    for itemID, listings in pairs(byItem) do
      G.Breathe()
      sorted[listings] = true
      local row = {}
      for j = 1, math.min(#listings, 8) do
        row[#row + 1] = math.floor(listings[j][1] * 100 + 0.5) / 100
        row[#row + 1] = listings[j][2]
      end
      cheap[itemID] = row
      if not G.db.vendorSell[G.BaseID(itemID)] then missing[#missing + 1] = itemID end
    end
    G.db.cheap = cheap
    G.db.cheapTime = scanTime
    return { n = n, missing = missing }
  end

  local function finish()
    self.status = "Saving the scan..."
    G:Fire("SCAN_STATUS")
    G.Spread("scan", store, function(ok, r)
      if not ok then return failed() end
      self.lastCount = total
      self.scanning, self.processing = false, false
      self.status = ("Scanned %d auctions, %d items."):format(total, r.n)
      G.db.lastScanResult = { t = scanTime, auctions = total, items = r.n, noLink = #unread }
      G:Print(self.status)
      G.QueueItemLoads(r.missing)
      G:Fire("SCAN_STATUS")
      G:Fire("PRICES_UPDATED")
    end)
  end

  -- Read the links that were missing. A listing whose suffix turns up moves from the plain piece
  -- to that suffix. Stops when all are read, nothing more loads, or the auction house closes.
  local passes, idle = 0, 0
  local function reread()
    if #unread == 0 or passes >= REREADS or idle >= 3 or not S.ahOpen then return finish() end
    passes = passes + 1
    self.status = ("Reading %d pieces of gear that were still loading..."):format(#unread)
    G:Fire("SCAN_STATUS")
    G.Spread("scan", function()
      local left, moved = {}, {}
      for _, u in ipairs(unread) do
        G.Breathe()
        local ok, link = pcall(AH.GetReplicateItemLink, u[1])
        local key = ok and link and G.KeyFromLink(link)
        if not key then left[#left + 1] = u
        elseif G.BaseID(key) == u[2] and key ~= u[2] then
          G.Names.Learn(key, link)
          moved[u[2]] = moved[u[2]] or {}
          moved[u[2]][u[3]] = true
          local list = byItem[key]
          if not list then list = {}; byItem[key] = list end
          list[#list + 1] = u[3]
        end
      end
      for base, gone in pairs(moved) do
        G.Breathe(#byItem[base] / 10)
        local keep = {}
        for _, l in ipairs(byItem[base]) do if not gone[l] then keep[#keep + 1] = l end end
        byItem[base] = #keep > 0 and keep or nil
      end
      return left
    end, function(ok, left)
      if not ok then return failed() end
      idle = #left == #unread and idle + 1 or 0
      unread = left
      if #unread == 0 then finish() else C_Timer.After(2, reread) end
    end)
  end

  G.Spread("scan", read, function(ok, whole)
    if not (ok and whole) then return failed() end
    if #unread == 0 or not AH.GetReplicateItemLink then return finish() end
    local ids, had = {}, {}
    for _, u in ipairs(unread) do if not had[u[2]] then had[u[2]] = true; ids[#ids + 1] = u[2] end end
    G.QueueItemLoads(ids, true)
    C_Timer.After(1, reread)
  end)
end

local function loadKnownVendorPrices()
  local missing = {}
  for itemID in pairs(G.db.cheap or G.db.prices) do
    if not G.db.vendorSell[G.BaseID(itemID)] then missing[#missing + 1] = itemID end
  end
  G.QueueItemLoads(missing)
end
G:On("PLAYER_LOGIN", function() C_Timer.After(15, loadKnownVendorPrices) end)

-- The full scan waits until the listing queue is done: the auction house answers price checks late
-- or not at all while it sends a full scan. A queue left alone for a minute doesn't hold it up.
local visit = 0
local function autoScan(v)
  if v ~= visit or not S.ahOpen or not G.settings.autoScan then return end
  if G.Lister:Busy() then C_Timer.After(2, function() autoScan(v) end) return end
  S:Start(false)
end

G:On("AUCTION_HOUSE_SHOW", function()
  loadKnownVendorPrices()
  S.ahOpen = true
  G.Prices:FollowHouse()
  G:Fire("AH", true)
  visit = visit + 1
  local v = visit
  C_Timer.After(1, function() autoScan(v) end)
end)
G:On("AUCTION_HOUSE_CLOSED", function()
  S.ahOpen = false
  if S.scanning and not S.processing then S.scanning = false; S.status = "Scan cancelled (AH closed)." end
  G:Fire("AH", false)
end)

local function cheapestFirst(listings)
  if not sorted[listings] then
    table.sort(listings, function(x, y) return x[1] < y[1] end)
    sorted[listings] = true
  end
  return listings
end

-- ---------------------------------------------------------------- vendor flips
-- Returns a list of { itemID, qty, cheapestAH, vendor, profit, src, cost } sorted by profit.
-- Uses every listing from your latest in-game scan; falls back to Gilded Sync's
-- precomputed flip counts when you haven't scanned this session.
-- Also returns how many downloaded flips were left out because their vendor price is out of date.
local asked = {} -- [itemID] = true: vendor price requested from the game this session
function S:Flips()
  local out, minProfit = {}, G.settings.minFlipProfit or 0
  local outdated, unknown = 0, {}
  local function verify(id)
    id = G.BaseID(id)
    local price = G.Vendor:Verified(id)
    if not price and not asked[id] then
      asked[id] = true
      unknown[#unknown + 1] = id
    end
    return price
  end
  local source = self:CurrentListings()
  local scanTime = next(self.listings) and self.listingsTime or G.db.cheapTime
  local sync, house = _G.GildedSyncData, G.Prices:ActiveHouse()
  local items = house and sync.houses[house].items or {}
  local function useFeed(id)
    local ft = items[id] and G.Prices:FeedTime(items[id]) or G.Prices:SnapshotTime(items)
    return G.Prices:PreferFeed(scanTime, ft)
  end
  for itemID, listings in pairs(source) do
    G.Breathe()
    if not useFeed(itemID) and not S:IsFlipHidden(itemID) then
      local cached = G.db.vendorSell[G.BaseID(itemID)]
      local vendor = (not cached or listings[1][1] < cached) and verify(itemID)
      if vendor and vendor > 0 then
        local qty, cost = 0, 0
        cheapestFirst(listings)
        for _, l in ipairs(listings) do
          if l[1] >= vendor then break end
          qty, cost = qty + l[2], cost + l[1] * l[2]
        end
        local profit = qty * vendor - cost
        if qty > 0 and profit >= minProfit then
          out[#out + 1] = { itemID, qty, listings[1][1], vendor, profit, "scan", cost }
        end
      end
    end
  end
  for itemID, row in pairs(items) do
    G.Breathe()
    local fq, fp = row[4], row[5]
    if fq and fq > 0 and fp and fp >= minProfit and useFeed(itemID) and not S:IsFlipHidden(itemID) then
      local vendor = verify(itemID)
      local feedVendor = sync.vendorSell and sync.vendorSell[itemID]
      if not vendor then
        -- Waiting for item data. Never report provisional profit.
      elseif (feedVendor and feedVendor ~= vendor) or row[1] <= 0 or row[1] >= vendor
          or fq > row[3] or vendor * fq - fp < fq * row[1] then
        outdated = outdated + 1
      else
        out[#out + 1] = { itemID, fq, row[1], vendor, fp, "sync", vendor * fq - fp }
      end
    end
  end
  G.QueueItemLoads(unknown, true)
  table.sort(out, function(a, b) return a[5] > b[5] end)
  return out, outdated
end

-- ---------------------------------------------------------------- vendor flip hide list
-- Items whose data shows a vendor price but that Forever's vendors won't actually buy.
-- Right-click a row on Vendor Flips to add more; Settings can bring them all back.
S.NEVER_VENDORABLE = {
  [5530] = true, -- Blinding Powder
}
function S:IsFlipHidden(itemID)
  local hidden = G.db.flipHidden
  if hidden and hidden[itemID] ~= nil then return hidden[itemID] end
  return S.NEVER_VENDORABLE[itemID] == true
end
function S:HideFlip(itemID, hide)
  G.db.flipHidden = G.db.flipHidden or {}
  G.db.flipHidden[itemID] = hide and true or false
  G:Fire("PRICES_UPDATED")
end
function S:UnhideAllFlips()
  G.db.flipHidden = {}
  for id in pairs(S.NEVER_VENDORABLE) do G.db.flipHidden[id] = false end
  G:Fire("PRICES_UPDATED")
end

-- ---------------------------------------------------------------- auction house flips
-- Listings well under an item's usual price, to buy and relist. To keep this honest:
--  * the resell price is capped at 1c under the next listing that isn't a deal (what you
--    could really sell for today), never an old high price;
--  * filters (AH Flips tab): deal %, max price, sales speed, resell time, price history,
--    steady prices.
-- Row: { itemID, qty, cheapest, resale, profit, "scan", cost, maxBuy, refSrc, resaleNet,
--        usual, nextListing, daysToSell, perDay, histDays, swing }
local function unpackRow(row)
  local l = {}
  for j = 1, #row, 2 do l[#l + 1] = { row[j], row[j + 1] } end
  return l
end
-- One item's listings, without unpacking the whole saved scan (a tenth of a second or more).
function S:ListingsOf(itemID)
  if next(self.listings) then return self.listings[itemID] end
  local row = G.db.cheap and G.db.cheap[itemID]
  return row and unpackRow(row)
end
local saved, savedOf -- unpacked once
function S:CurrentListings()
  local source = self.listings
  if not next(source) and G.db.cheap and next(G.db.cheap) then
    if savedOf == G.db.cheap then return saved end
    source = {}
    local of = G.db.cheap
    for itemID, row in pairs(of) do
      G.Breathe()
      source[itemID] = unpackRow(row)
    end
    saved, savedOf = source, of
  end
  return source
end

-- A real flip is a few cheap listings while most of the stock still sits near the usual
-- price. When the whole market has moved down (today's market value is already well under
-- usual) or the cheap stock is a big share of everything listed, the price is falling:
-- you'd be buying into a drop, not a mistake.
function S.PriceDropping(itemID, usual, disc, dealUnits)
  local p = G.Prices:Get(itemID)
  if not p then return false end
  local market, listed = p.market, p.qty
  if market and market > 0 and market <= usual * (1 - disc / 2) then return true end
  if listed and listed > 0 and dealUnits >= listed * 0.3 then return true end
  return false
end

-- Returns rows, plus a count of deals each filter hid (so an empty list can say why).
function S:AHFlips()
  local out = {}
  local hidden = { history = 0, steady = 0, dropping = 0, nosales = 0, slowsales = 0, price = 0, resell = 0, small = 0 }
  local F = G.settings.ahf or {}
  local disc = F.disc or 0.30
  local cut = G.settings.ahCut or 0.05
  local minProfit = G.settings.minFlipProfit or 0
  for itemID, listings in pairs(self:CurrentListings()) do
    G.Breathe()
    local usual, refSrc, histDays, swing = G.Prices:Reference(itemID)
    local current = G.Prices:Get(itemID)
    if current and current.src == "sync" then
      -- Never offer a disappeared scan bargain against a newer feed.
      if current.min ~= math.floor(listings[1][1]) then usual = nil end
      listings = G.Prices:Depth(itemID, current)
    elseif not current and (G.db.prices[itemID] or G.Prices:SyncRow(itemID)) then
      usual = nil
    end
    if usual and usual > 0 then
      cheapestFirst(listings)
      local maxBuy = usual * (1 - disc)
      -- what you could really sell for: just under the first listing that isn't a deal
      local nextListing
      for j = 1, #listings do
        if listings[j][1] > maxBuy then nextListing = listings[j][1]; break end
      end
      local resale = usual
      if nextListing and nextListing - 1 < resale then resale = nextListing - 1 end
      local resaleNet = resale * (1 - cut)
      -- the deal itself, before filters (the price cap is a filter too)
      local qty, cost, profit, cheapest = 0, 0, 0, nil
      local anyDeal, overCap, dealUnits = false, false, 0
      for j = 1, #listings do
        local unit, n = listings[j][1], listings[j][2]
        if unit > maxBuy then break end
        if unit < resaleNet and (resaleNet - unit) * n > 0 then
          anyDeal = true
          dealUnits = dealUnits + n
          if (F.maxPrice or 0) == 0 or unit <= F.maxPrice then
            qty = qty + n
            cost = cost + unit * n
            profit = profit + (resaleNet - unit) * n
            cheapest = cheapest and math.min(cheapest, unit) or unit
          else
            overCap = true
          end
        end
      end
      if anyDeal then
        local reason
        if (F.minDays or 0) > 0 and (refSrc ~= "history" or (histDays or 0) < F.minDays) then reason = "history"
        elseif F.steady and swing and swing > 2 then reason = "steady"
        elseif F.steady and S.PriceDropping(itemID, usual, disc, dealUnits) then reason = "dropping"
        elseif qty == 0 and overCap then reason = "price"
        end
        local sales = G.Prices:Sales(itemID)
        local perDay = sales and sales.perDay
        if not reason and (F.minSales or 0) > 0 then
          if not perDay then reason = "nosales" elseif perDay < F.minSales then reason = "slowsales" end
        end
        local daysToSell = (perDay and perDay > 0) and (qty / perDay) or nil
        if not reason and (F.maxDays or 0) > 0 then
          if not perDay then reason = "nosales" elseif not daysToSell or daysToSell > F.maxDays then reason = "resell" end
        end
        if not reason and (qty == 0 or profit < minProfit) then reason = "skip" end
        if not reason and profit < (F.minTotal or 0) then reason = "small" end
        if reason then
          if hidden[reason] then hidden[reason] = hidden[reason] + 1 end
        else
          out[#out + 1] = { itemID, qty, cheapest, resale, profit, "scan", cost, maxBuy, refSrc, resaleNet,
                            usual, nextListing, daysToSell, perDay, histDays, swing }
        end
      end
    end
  end
  table.sort(out, function(x, y) return x[5] > y[5] end)
  return out, hidden
end

-- Per item and price, how many units disappeared between two scans. A stack that shrank
-- at the same price was partly bought. Counts expired auctions too (scans can't tell), so
-- it's an estimate; even the feed cannot distinguish every cancellation.
-- bought = { [itemID] = gear you bought yourself since the last scan }: not other people's demand.
S.bought = {}
function S.EstimateSales(prev, cur, dt, now, bought)
  if not dt or dt < 300 or dt > 6 * 3600 then return end
  local sales = G.db.sales
  local cutoff = now - 24 * 3600
  for itemID, old in pairs(prev) do
    G.Breathe(1 + #old / 5)
    local before, after = {}, {}
    for _, l in ipairs(old) do local k = math.floor(l[1] * 100 + 0.5); before[k] = (before[k] or 0) + l[2] end
    for _, l in ipairs(cur[itemID] or {}) do local k = math.floor(l[1] * 100 + 0.5); after[k] = (after[k] or 0) + l[2] end
    local sold, replacements = 0, {}
    for k, q in pairs(after) do
      local added = q - (before[k] or 0)
      if added > 0 then replacements[added] = (replacements[added] or 0) + 1 end
    end
    for k, q in pairs(before) do
      local gone = q - (after[k] or 0)
      if gone > 0 and (replacements[gone] or 0) > 0 then
        replacements[gone] = replacements[gone] - 1
      elseif gone > 0 then sold = sold + gone end
    end
    sold = math.max(0, sold - (bought and bought[itemID] or 0))
    local list = sales[itemID]
    if not list then list = {}; sales[itemID] = list end
    list[#list + 1] = { now, sold, dt }
    for i = #list, 1, -1 do if list[i][1] < cutoff then table.remove(list, i) end end
  end
end
