-- Gilded: price database. Merges your own in-game scans with Gilded Sync data.
local _, G = ...
G = G or _G.Gilded
local P = {}
G.Prices = P

-- Market value from a list of listings { {unit, qty}, ... }:
-- weighted average of the cheapest 25% of units, then drop anything above 1.5x that
-- average and recompute. Robust against a single troll listing at 9999g.
function P.Stats(listings)
  if not listings or #listings == 0 then return end
  table.sort(listings, function(a, b) return a[1] < b[1] end)
  local total = 0
  for i = 1, #listings do total = total + listings[i][2] end
  local want = math.max(1, math.ceil(total * 0.25))
  local function avgUpTo(limitPrice)
    local n, sum = 0, 0
    for i = 1, #listings do
      local unit, qty = listings[i][1], listings[i][2]
      if limitPrice and unit > limitPrice then break end
      local take = math.min(qty, want - n)
      if take <= 0 then break end
      n = n + take
      sum = sum + unit * take
    end
    if n == 0 then return nil end
    return sum / n
  end
  local avg = avgUpTo(nil)
  local market = avgUpTo(avg * 1.5) or avg
  return math.floor(listings[1][1]), math.floor(market + 0.5), total
end

-- ---------------------------------------------------------------- houses (sync data)
local function sync() return _G.GildedSyncData end

function P:HouseIDs()
  local s, ids = sync(), {}
  if s and s.houses then
    for id, h in pairs(s.houses) do
      if h.items and next(h.items) then ids[#ids + 1] = id end
    end
  end
  table.sort(ids)
  return ids
end

function P:HouseName(id)
  local s = sync()
  local h = s and s.houses and s.houses[id]
  if not h then return "house " .. tostring(id) end
  return (h.name or "House") .. " (#" .. id .. ")"
end

function P:ActiveHouse()
  local s = sync()
  if not s or not s.houses then return nil end
  local set = G.settings.house
  if set ~= "auto" and s.houses[set] then return set end
  local m = G.settings.matchedHouse
  if m and s.houses[m] then return m end
  local ids = self:HouseIDs()
  if #ids == 1 then return ids[1] end
  return nil -- unknown until you scan once in game (auto-match) or pick one in Settings
end

-- After an in-game scan, find the sync house whose prices agree most with what you saw.
function P:AutoMatch()
  local s = sync()
  if not s or not s.houses then return end
  -- old downloaded prices can't tell similar houses apart: keep a match that's already made
  if G.settings.matchedHouse and s.houses[G.settings.matchedHouse] and (s.time or 0) < time() - 12 * 3600 then return end
  local best, bestScore, bestN = nil, -1, 0
  for id, h in pairs(s.houses) do
    local n, agree = 0, 0
    for itemID, row in pairs(h.items or {}) do
      local mine = G.db.prices[itemID]
      if mine and mine[1] and row[1] and mine[4] and mine[4] > (time() - 3 * 3600) then
        n = n + 1
        local diff = math.abs(row[1] - mine[1]) / math.max(mine[1], 1)
        if diff <= 0.10 then agree = agree + 1 end
      end
    end
    if n >= 20 then
      local score = agree / n
      if score > bestScore then best, bestScore, bestN = id, score, n end
    end
  end
  if best and bestScore >= 0.3 then
    local changed = G.settings.matchedHouse ~= best
    G.settings.matchedHouse = best
    if changed then
      G:Print(("matched your auction house to %s (%d%% of %d items agree)."):format(self:HouseName(best), math.floor(bestScore * 100), bestN))
      self:RecordSyncHistory()
    end
  end
end

function P:ReportHouse()
  local ids = self:HouseIDs()
  if #ids == 0 then G:Print("no Gilded Sync data loaded. Prices come from your in-game scans only.") return end
  local active = self:ActiveHouse()
  G:Print("sync data from " .. G.Ago(sync().time) .. "; active house: " .. (active and self:HouseName(active) or "|cffff5555not chosen yet|r (scan once in game, or pick one in Settings)"))
  for _, id in ipairs(ids) do
    local n = 0
    for _ in pairs(sync().houses[id].items) do n = n + 1 end
    G:Print("  " .. self:HouseName(id) .. ": " .. n .. " items")
  end
end

-- ---------------------------------------------------------------- lookup
-- Returns { min, market, qty, t, src, flipQty, flipProfit } or nil.
local cache = {}
function P:Get(itemID)
  if not itemID then return end
  local mine = G.db.prices[itemID]
  local s, house = sync(), self:ActiveHouse()
  local theirs = s and house and s.houses[house].items[itemID]
  local srcSetting = G.settings.source
  local useSync
  if srcSetting == "sync" then useSync = theirs ~= nil
  elseif srcSetting == "scan" then useSync = (mine == nil) and theirs ~= nil
  else useSync = theirs ~= nil and (not mine or (s.time or 0) > (mine[4] or 0)) end
  local out = cache
  if useSync then
    out.min, out.market, out.qty, out.t, out.src = theirs[1], theirs[2], theirs[3], s.time, "sync"
    out.flipQty, out.flipProfit = theirs[4], theirs[5]
    return out
  elseif mine then
    out.min, out.market, out.qty, out.t, out.src = mine[1], mine[2], mine[3], mine[4], "scan"
    out.flipQty, out.flipProfit = nil, nil
    return out
  end
end

-- One number for "what is this worth on the AH" before cut.
function P:Value(itemID)
  local p = self:Get(itemID)
  if not p then return nil end
  if G.settings.valueBy == "market" then return p.market or p.min end
  return p.min or p.market
end

-- What it costs to buy one now.
function P:BuyCost(itemID)
  local p = self:Get(itemID)
  return p and (p.min or p.market) or nil
end

-- ---------------------------------------------------------------- storing scans
-- Daily candle per item: { low, market, open, close, high, listed }. Index 1 (lowest price
-- seen that day) and 2 (market) are what older versions stored, so old data still works.
function P:Observe(itemID, min, market, qty, t)
  if not min or min <= 0 then return end
  local h = G.db.history[itemID]
  if not h then h = {}; G.db.history[itemID] = h end
  local day = G.Day(t)
  local c = h[day]
  if not c then
    h[day] = { min, market or min, min, min, min, qty }
    return
  end
  if not c[3] then c[3] = c[1] end               -- open (upgrade old entries)
  if min < c[1] then c[1] = min end              -- low
  c[2] = market or c[2]                          -- market: latest
  c[4] = min                                     -- close: latest
  if min > (c[5] or c[1]) then c[5] = min end    -- high
  if not c[5] then c[5] = math.max(c[1], c[3]) end
  if qty then c[6] = qty end                     -- listed: latest
end

function P:StoreScan(byItem, scanTime)
  local prices, history = G.db.prices, G.db.history
  local day = G.Day(scanTime)
  local n = 0
  for itemID, listings in pairs(byItem) do
    local min, market, qty = P.Stats(listings)
    if min then
      prices[itemID] = { min, market, qty, scanTime }
      self:Observe(itemID, min, market, qty, scanTime)
      n = n + 1
    end
  end
  -- items that had listings before but none now: mark them as not listed
  for itemID, row in pairs(prices) do
    if not byItem[itemID] and row[4] and row[4] < scanTime then row[3] = 0 end
  end
  return n
end

function P:PruneHistory()
  local cutoff = time() - 24 * 3600
  for itemID, list in pairs(G.db.sales or {}) do
    for i = #list, 1, -1 do if list[i][1] < cutoff then table.remove(list, i) end end
    if #list == 0 then G.db.sales[itemID] = nil end
  end
  local keep = G.Day() - (G.settings.historyDays or 30)
  for itemID, h in pairs(G.db.history) do
    local any = false
    for day in pairs(h) do
      if day < keep then h[day] = nil else any = true end
    end
    if not any then G.db.history[itemID] = nil end
  end
end

-- ---------------------------------------------------------------- shared history
-- Daily prices that come with the addon (Data\\HistoryData.lua), so a new install starts with
-- weeks of history. Packed per item as "day.market.low.listed;..." in base 36 and unpacked
-- the first time an item is looked at. See gilded_sync.py.
local unpacked, unpackedHouse = {}, nil
local function sharedDays(itemID)
  local d, house = _G.GildedHistoryData, P:ActiveHouse()
  local items = d and house and d.houses and d.houses[house]
  if not items then return nil end
  if unpackedHouse ~= house then unpacked, unpackedHouse = {}, house end
  local days = unpacked[itemID]
  if days == nil then
    days = false
    local text = items[itemID]
    if text then
      days = {}
      for day, market, low, listed in text:gmatch("(%w+)%.(%w+)%.(%w*)%.(%w+)") do
        market = tonumber(market, 36)
        days[tonumber(day, 36)] = { low ~= "" and tonumber(low, 36) or market, market, nil, nil, nil, tonumber(listed, 36) }
      end
    end
    unpacked[itemID] = days
  end
  return days or nil
end

-- All known days for an item: { [day] = { low, market, open, close, high, listed } } or nil.
-- What this computer recorded wins; the shared history fills the days it doesn't have.
function P:Days(itemID)
  local mine, shared = G.db.history[itemID], sharedDays(itemID)
  if not shared then return mine end
  if not mine then return shared end
  local out = {}
  for day, v in pairs(shared) do out[day] = v end
  for day, v in pairs(mine) do out[day] = v end
  return out
end

-- 30-day average of daily market values (used in tooltips and deal checks).
function P:HistoryAvg(itemID)
  local h = self:Days(itemID)
  if not h then return nil end
  local sum, n = 0, 0
  for _, v in pairs(h) do sum = sum + (v[2] or v[1]); n = n + 1 end
  if n == 0 then return nil end
  return math.floor(sum / n), n
end

-- ---------------------------------------------------------------- usual price (for AH flips)
-- What an item normally sells for. Past days only (today's cheap listings would drag the
-- average down and hide the very deals we're looking for). Median of daily market values,
-- so one odd day doesn't skew it. Falls back to today's market value.
-- Returns price, source ("history" | "market"), days used.
function P:Reference(itemID)
  local h = self:Days(itemID)
  local today = G.Day()
  if h then
    local vals = {}
    for day, v in pairs(h) do
      if day < today and day >= today - 14 then vals[#vals + 1] = v[2] or v[1] end
    end
    if #vals >= 1 then
      table.sort(vals)
      local mid = math.floor((#vals + 1) / 2)
      local med = (#vals % 2 == 1) and vals[mid] or (vals[mid] + vals[mid + 1]) / 2
      -- how much the price moves on a typical day: a typical high day (75th percentile)
      -- over a typical low day (25th), so one odd spike or dip doesn't count
      local function q(f) return vals[math.max(1, math.min(#vals, math.floor(f * (#vals - 1) + 1.5)))] end
      local swing = q(0.25) > 0 and (q(0.75) / q(0.25)) or math.huge
      if #vals >= 2 then return math.floor(med + 0.5), "history", #vals, swing end
    end
  end
  local p = self:Get(itemID)
  if p and (p.market or p.min) then return p.market or p.min, "market", 0, 1 end
end

-- How many of the past days Reference uses were within 25% of their median. Returns agreeing, days.
function P:Agreement(itemID)
  local usual, src, total = self:Reference(itemID)
  if src ~= "history" then return 0, 0 end
  local today, agree = G.Day(), 0
  for day, v in pairs(self:Days(itemID)) do
    local price = v[2] or v[1]
    if day < today and day >= today - 14 and price >= usual * 0.75 and price <= usual * 1.25 then agree = agree + 1 end
  end
  return agree, total
end

-- Days of history for an item: { {day, low, market, open, close, high, listed}, ... } sorted
-- Candles read like a trading chart: each day opens where the day before closed, so the body
-- shows how far the price moved since yesterday (green up, red down). The wick is the day's
-- full range of lowest-listing prices. Close = the last lowest listing seen that day.
function P:Candles(itemID, days)
  local h = self:Days(itemID)
  local out = {}
  if not h then return out end
  local first = G.Day() - (days or 30) + 1
  local all = {}
  for day in pairs(h) do all[#all + 1] = day end
  table.sort(all)
  local prevClose
  for _, day in ipairs(all) do
    local c = h[day]
    local low, market = c[1], c[2] or c[1]
    local close = c[4] or low
    local open = prevClose or c[3] or close
    local high = math.max(c[5] or low, open, close)
    low = math.min(low, open, close)
    if day >= first then out[#out + 1] = { day, low, market, open, close, high, c[6] } end
    prevClose = close
  end
  return out
end

-- Keep a daily price history from the live feed too (not only from your own scans), so
-- the usual price is known even on days you don't scan.
function P:RecordSyncHistory()
  local s, house = _G.GildedSyncData, self:ActiveHouse()
  if not (s and s.time and house and s.houses[house]) then return end
  if (G.db.syncHistoryTime or 0) >= s.time then return end
  for itemID, row in pairs(s.houses[house].items) do
    if row[1] and row[1] > 0 then self:Observe(itemID, row[1], row[2], row[3], s.time) end
  end
  G.db.syncHistoryTime = s.time
end
G:On("PLAYER_LOGIN", function() C_Timer.After(5, function() P:RecordSyncHistory() end) end)

-- ---------------------------------------------------------------- sales speed
-- How fast an item sells. Live feed: real counts from auction ids (bought + a few cancelled).
-- In-game: an estimate from comparing two of your scans (also counts expired auctions, so it
-- runs a little high). Returns { perDay, perHour, hours, src } or nil when unknown.
local salesOut = {}
function P:Sales(itemID)
  local s, house = _G.GildedSyncData, self:ActiveHouse()
  -- Blizzard's data often leaves out the name on random-enchantment gear. A named item that
  -- isn't in the feed is unknown there, not unsold: use your own scans instead.
  if s and house and G.Suffix(itemID) ~= 0 and not s.houses[house].items[itemID] then s = nil end
  if s and house and s.salesSince and s.time and s.time > s.salesSince then
    local hours = (s.time - s.salesSince) / 3600
    if hours >= 0.9 then
      local row = s.houses[house].items[itemID]
      salesOut.perHour = row and row[6] or 0
      salesOut.perDay = row and row[7] or 0
      salesOut.hours, salesOut.src = math.min(hours, 24), "feed"
      return salesOut
    end
  elseif s and house and not s.salesSince and self:FeedHasSales(house) then
    -- Older Gilded apps copy the feed's sales numbers but not when tracking began.
    -- The feed has run far longer than a day, so treat them as full 24-hour counts.
    local row = s.houses[house].items[itemID]
    salesOut.perHour = row and row[6] or 0
    salesOut.perDay = row and row[7] or 0
    salesOut.hours, salesOut.src = 24, "feed"
    return salesOut
  end
  local samples = G.db.sales and G.db.sales[itemID]
  if samples and #samples > 0 then
    local sold, dt = 0, 0
    for _, x in ipairs(samples) do sold = sold + x[2]; dt = dt + x[3] end
    if dt >= 600 then
      salesOut.perHour = sold * 3600 / dt
      salesOut.perDay = salesOut.perHour * 24
      salesOut.hours, salesOut.src = dt / 3600, "scan"
      return salesOut
    end
  end
end

-- Does this house's feed data carry real sales counts?
local salesCheck = {}
function P:FeedHasSales(house)
  local s = _G.GildedSyncData
  if not s then return false end
  local key = tostring(s.time) .. ":" .. tostring(house)
  if salesCheck[key] == nil then
    local found = false
    local items = s.houses[house] and s.houses[house].items
    if items then
      -- columns present but every count zero = tracking just (re)started, not "nothing sells"
      for _, row in pairs(items) do
        if (row[7] or 0) > 0 then found = true; break end
      end
    end
    salesCheck[key] = found
  end
  return salesCheck[key]
end

-- Days the current listings would last at this sales speed (nil = unknown, math.huge = none sell)
function P:SupplyDays(itemID, listed)
  local sales = self:Sales(itemID)
  if not sales then return nil end
  if (listed or 0) == 0 then return 0 end
  if sales.perDay <= 0 then return math.huge end
  return listed / sales.perDay
end

local function fmtCount(n)
  if n >= 100 then return tostring(math.floor(n + 0.5)) end
  if n >= 10 then return tostring(math.floor(n + 0.5)) end
  return (("%.1f"):format(n):gsub("%.0$", ""))
end
P.FmtCount = fmtCount

-- Coloured "sold per day" text for tables: green sells through in a day, yellow 1-3 days,
-- red slower (or nothing sold). Prefix ~ marks an in-game estimate.
function P:SalesCell(itemID, listed)
  local sales = self:Sales(itemID)
  if not sales then return "|cff9d9d9d?|r", nil end
  local days = self:SupplyDays(itemID, listed)
  local color = "|cffff5555"
  if days and days <= 1 then color = "|cff33ff99" elseif days and days <= 3 then color = "|cffffd100" end
  local prefix = sales.src == "scan" and "~" or ""
  return color .. prefix .. fmtCount(sales.perDay) .. "|r", sales.perDay
end

function P:SalesLines(itemID, listed, add)
  local sales = self:Sales(itemID)
  if not sales then add("Sales speed", "|cff9d9d9dnot known yet|r"); return end
  local window = sales.src == "feed" and (sales.hours >= 23.5 and "last 24h" or ("last %dh"):format(math.floor(sales.hours + 0.5)))
    or ("est. from your scans, %s"):format(sales.hours >= 1 and (math.floor(sales.hours * 10 + 0.5) / 10 .. "h") or (math.floor(sales.hours * 60) .. " min"))
  add("Sold", ("%s/day  (%s/hour, %s)"):format(fmtCount(sales.perDay), fmtCount(sales.perHour), window))
  local days = self:SupplyDays(itemID, listed)
  if days and listed and listed > 0 then
    local txt = days == math.huge and "|cffff5555nothing selling|r"
      or (days < 1 and ("|cff33ff99under a day|r") or ((days <= 3 and "|cffffd100" or "|cffff5555") .. ("about %s days|r"):format(fmtCount(days))))
    add(("%d listed lasts"):format(listed), txt)
  end
end
