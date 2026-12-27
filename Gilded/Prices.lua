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

-- Forever has one auction house per region, ruleset and side. Blizzard's data calls four of them
-- plain "Alliance Auction House", so name them here. Ids: Erorus on Blizzard's API forum
-- (us.forums.blizzard.com/en/blizzard/t/60822). Hardcore (112, 115, 118) isn't in the data yet.
local HOUSES = {} -- [id] = { ruleset, side }
local IDS = {     -- [ruleset] = { Alliance, Horde, Blackwater }
  ["PvP"] = { 110, 113, 116 }, ["PvE"] = { 111, 114, 117 }, ["Hardcore"] = { 112, 115, 118 },
  ["RP"] = { 119, 120, 121 }, ["RP-PvP"] = { 123, 124, 125 },
}
local SIDES = { "Alliance", "Horde", "Blackwater" }
for ruleset, ids in pairs(IDS) do
  for i, id in ipairs(ids) do HOUSES[id] = { ruleset, SIDES[i] } end
end

function P:HouseName(id)
  local s, known = sync(), HOUSES[id]
  local h = s and s.houses and s.houses[id]
  local name = h and h.name
  -- newer feeds already say "US PvP Alliance"; older ones only "Alliance Auction House"
  if known and not (name and name:find(known[1] .. " " .. known[2], 1, true)) then name = known[1] .. " " .. known[2] end
  return (name or "House") .. " (#" .. tostring(id) .. ")"
end

-- This character's own auction house, from the game itself: ruleset + faction. nil if the client
-- can't say. Asked every time, because the rules may not be ready right at login.
function P:DetectHouse()
  local rules, R = C_GameRules and C_GameRules.IsGameRuleActive, Enum and Enum.GameRule
  if not (rules and R and R.PvPRuleset and R.RPRuleset and UnitFactionGroup) then return nil end
  local function on(rule)
    if not rule then return false end
    local ok, active = pcall(rules, rule)
    return ok and active
  end
  local pvp, rp = on(R.PvPRuleset), on(R.RPRuleset)
  local ruleset = on(R.HardcoreRuleset) and "Hardcore" or (rp and (pvp and "RP-PvP" or "RP")) or (pvp and "PvP" or "PvE")
  local side = UnitFactionGroup("player")
  return (side == "Alliance" and IDS[ruleset][1]) or (side == "Horde" and IDS[ruleset][2]) or nil
end

-- The auction house this character trades on, whether or not we have data for it: picked in
-- Settings, else recognized from its last scan (that's how Blackwater is found), else detected.
function P:WantedHouse()
  local c = G.cdb
  if c.house and c.house ~= "auto" then return c.house end
  return c.matchedHouse or self:DetectHouse()
end

function P:ActiveHouse()
  local s = sync()
  if not s or not s.houses then return nil end
  local want = self:WantedHouse()
  -- known but not downloaded: no price is better than another auction house's price
  if want then return s.houses[want] and want or nil end
  local m = G.settings.matchedHouse -- from versions that kept one match for all characters
  if m and s.houses[m] then return m end
  local ids = self:HouseIDs()
  if #ids == 1 then return ids[1] end
  return nil -- unknown until you scan once in game (auto-match) or pick one in Settings
end

-- Why there are no live prices, or nil if there are.
function P:HouseProblem()
  local s = sync()
  if not s or not s.houses or self:ActiveHouse() then return nil end
  local want = self:WantedHouse()
  if not want then return "auction house not known yet: scan once, or pick it in Settings" end
  return "no data for " .. self:HouseName(want) .. ": set Auction houses to All in the Gilded app"
end

-- ---------------------------------------------------------------- scan data per house
-- Prices, history and sales in saved data belong to one auction house at a time (db.dataHouse).
-- When a character uses another house, its data is put aside in db.otherHouses and swapped back
-- later, so characters on different auction houses never mix prices.
local PER_HOUSE = { "prices", "history", "sales", "cheap", "cheapTime", "syncHistoryTime" }

-- Which auction house were these saved scan prices seen at? Compares each with the shared
-- history of the day it was scanned. nil when that isn't clear.
function P:ScanOwner(prices)
  local d, best, bestScore, second = _G.GildedHistoryData, nil, 0, 0
  if not (d and d.houses) then return nil end
  local sample = {}
  for itemID, row in pairs(prices or {}) do
    if G.Suffix(itemID) == 0 and row[1] and row[1] > 0 and row[4] then sample[#sample + 1] = { itemID, row[1], G.Day(row[4]) } end
    if #sample >= 1500 then break end
  end
  for id, items in pairs(d.houses) do
    local n, agree = 0, 0
    for _, x in ipairs(sample) do
      for day, market, low in (items[x[1]] or ""):gmatch("(%w+)%.(%w+)%.(%w*)%.%w+") do
        if tonumber(day, 36) == x[3] then
          low = tonumber(low ~= "" and low or market, 36)
          n = n + 1
          if math.abs(low - x[2]) / x[2] <= 0.10 then agree = agree + 1 end
          break
        end
      end
    end
    if n >= 50 then
      local score = agree / n
      if score > bestScore then best, bestScore, second = id, score, bestScore
      elseif score > second then second = score end
    end
  end
  return best and bestScore >= 0.3 and bestScore - second >= 0.08 and best or nil
end

-- Older versions could take their downloaded prices from the wrong house, but a scan always came
-- from the house the player stood in. So data put aside under that wrong house still holds real
-- scans, and all named gear (the download has none). Give those to the house they came from.
local function rescueScans(own)
  local db, S = G.db, G.settings
  if db.scansSorted then return end
  local old = (S.house ~= "auto" and S.house) or S.matchedHouse
  local from = old and db.otherHouses and db.otherHouses[old]
  if not from then
    if db.dataHouse ~= old then db.scansSorted = true end -- nothing was put aside
    return
  end
  db.scansSorted = true
  local owner = P:ScanOwner(from.prices) or own
  if owner == old then return end
  local to = db
  if owner ~= db.dataHouse then
    to = db.otherHouses[owner] or {}
    db.otherHouses[owner] = to
  end
  for _, k in ipairs({ "prices", "history", "sales" }) do to[k], from[k] = to[k] or {}, from[k] or {} end
  for itemID, row in pairs(from.prices) do
    local have = to.prices[itemID]
    if not have or (have[4] or 0) < (row[4] or 0) then to.prices[itemID] = row end
  end
  for itemID, list in pairs(from.sales) do to.sales[itemID] = to.sales[itemID] or list end
  if (from.cheapTime or 0) > (to.cheapTime or 0) then to.cheap, to.cheapTime = from.cheap, from.cheapTime end
  for itemID, days in pairs(from.history) do
    if G.Suffix(itemID) ~= 0 then -- other items' days are mixed with the wrong house's download
      local h = to.history[itemID] or {}
      to.history[itemID] = h
      for day, v in pairs(days) do h[day] = h[day] or v end
      from.history[itemID] = nil
    end
  end
  from.prices, from.sales, from.cheap, from.cheapTime = {}, {}, nil, nil
end

function P:UseHouse(id)
  local db, S = G.db, G.settings
  if not id or db.dataHouse == id then return false end
  if not db.dataHouse then
    -- data from versions that didn't track this: it belongs to the house they were using
    local old = (S.house ~= "auto" and S.house) or S.matchedHouse
    if not old or old == id then db.dataHouse = id return false end
    db.dataHouse = old
  end
  db.otherHouses = db.otherHouses or {}
  local aside, mine = {}, db.otherHouses[id] or {}
  for _, k in ipairs(PER_HOUSE) do aside[k], db[k] = db[k], mine[k] end
  db.prices, db.history, db.sales = db.prices or {}, db.history or {}, db.sales or {}
  db.otherHouses[db.dataHouse], db.otherHouses[id] = aside, nil
  db.dataHouse = id
  G.Scanner.listings, G.Scanner.listingsTime = {}, nil
  self:PruneHistory()
  return true
end

function P:FollowHouse()
  local id, sorted = self:WantedHouse() or self:ActiveHouse(), G.db.scansSorted
  local switched = self:UseHouse(id)
  if id then rescueScans(self:DetectHouse() or id) end
  if switched or sorted ~= G.db.scansSorted then G:Fire("PRICES_UPDATED") end
end

-- The pick in Settings used to be shared by all characters, from a list where several houses had
-- the same name. Keep it only where it fits the character.
local function movePick()
  local c, old = G.cdb, G.settings.house
  if c.house then return end
  local own = P:DetectHouse()
  c.house = "auto"
  if not old or old == "auto" or old == own then return end
  local a, b = own and HOUSES[own], HOUSES[old]
  if not own or (b and a[1] == b[1] and b[2] == "Blackwater") then c.house = old return end
  G:Print(("Settings had %s as your auction house, but this character uses %s. Switched to that one."):format(P:HouseName(old), P:HouseName(own)))
end

-- ---------------------------------------------------------------- recognizing a scan
-- Find the house whose prices agree most with what you just saw. seen = { [itemID] = lowest price },
-- or nil for the prices stored in the last 3 hours. Neighbouring houses agree on up to 40% of
-- prices by chance, so the winner needs a clear lead over the runner-up.
local MIN_AGREE, MIN_LEAD = 0.3, 0.08
function P:AutoMatch(seen)
  local s = sync()
  if not s or not s.houses then return end
  -- old downloaded prices can't tell similar houses apart: keep what's already known
  if self:WantedHouse() and (s.time or 0) < time() - 12 * 3600 then return end
  if not seen then
    seen = {}
    for itemID, row in pairs(G.db.prices) do
      if row[1] and row[4] and row[4] > time() - 3 * 3600 then seen[itemID] = row[1] end
    end
  end
  local best, bestScore, bestN, second, houses = nil, 0, 0, 0, 0
  for id, h in pairs(s.houses) do
    local n, agree = 0, 0
    for itemID, row in pairs(h.items or {}) do
      G.Breathe(0.2)
      local mine = seen[itemID]
      if mine and row[1] and row[1] > 0 then
        n = n + 1
        if math.abs(row[1] - mine) / math.max(mine, 1) <= 0.10 then agree = agree + 1 end
      end
    end
    if n >= 20 then
      houses = houses + 1
      local score = agree / n
      if score > bestScore then best, bestScore, bestN, second = id, score, n, bestScore
      elseif score > second then second = score end
    end
  end
  if not best or bestScore < MIN_AGREE or bestScore - second < MIN_LEAD then return end
  -- with nothing to compare against, even the wrong house can score this well
  local own = self:DetectHouse()
  if houses < 2 and own and own ~= best then return end
  local c = G.cdb
  if c.house and c.house ~= "auto" then
    if c.house ~= best then
      G:Print(("|cffff5555this scan looks like %s|r, but Settings says %s. Set it to Auto unless that's on purpose."):format(self:HouseName(best), self:HouseName(c.house)))
    end
    return
  end
  local changed = (c.matchedHouse or own) ~= best
  c.matchedHouse = best
  self:FollowHouse()
  if changed then
    G:Print(("matched your auction house to %s (%d%% of %d items agree)."):format(self:HouseName(best), math.floor(bestScore * 100), bestN))
    self:RecordSyncHistory()
  end
end

function P:ReportHouse()
  local own = self:DetectHouse()
  G:Print("this character's auction house: " .. (own and self:HouseName(own) or "the game doesn't say"))
  local ids = self:HouseIDs()
  if #ids == 0 then G:Print("no Gilded Sync data loaded. Prices come from your in-game scans only.") return end
  local active = self:ActiveHouse()
  local why = G.cdb.house and G.cdb.house ~= "auto" and "picked in Settings" or G.cdb.matchedHouse and "matched by your scan" or "automatic"
  G:Print("sync data from " .. G.Ago(sync().time) .. "; using: " .. (active and (self:HouseName(active) .. ", " .. why) or ("|cffff5555" .. self:HouseProblem() .. "|r")))
  for _, id in ipairs(ids) do
    local n = 0
    for _ in pairs(sync().houses[id].items) do n = n + 1 end
    G:Print("  " .. self:HouseName(id) .. ": " .. n .. " items")
  end
end

-- ---------------------------------------------------------------- lookup
-- The downloaded row for an item, from the house in use. Named gear is kept apart from plain items.
function P:SyncRow(key)
  local s, house = sync(), self:ActiveHouse()
  local h = s and house and s.houses[house]
  if not h then return nil end
  if G.Suffix(key) ~= 0 then return h.named and h.named[key] end
  return h.items[key]
end

-- Returns { min, market, qty, t, src, flipQty, flipProfit } or nil.
local cache = {}
function P:Get(itemID)
  if not itemID then return end
  local mine = G.db.prices[itemID]
  local s, theirs = sync(), self:SyncRow(itemID)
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
    G.Breathe(1 + #listings / 4)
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
-- The files hold every auction house. Once this character's ruleset is known, free the memory used by
-- the bulky parts of the others (named gear and history); a /reload loads them again.
function P:DropOthers()
  local own, s, d = HOUSES[self:DetectHouse() or 0], sync(), _G.GildedHistoryData
  if not own then return end
  local active = self:ActiveHouse()
  local function other(id) return id ~= active and (HOUSES[id] or own)[1] ~= own[1] end
  for id, h in pairs(s and s.houses or {}) do if other(id) then h.named = nil end end
  for id in pairs(d and d.houses or {}) do if other(id) then d.houses[id] = nil end end
end

-- a moment after login, once the game's ruleset can be read
G:On("PLAYER_LOGIN", function()
  C_Timer.After(5, function() 
    movePick(); P:FollowHouse(); P:RecordSyncHistory()
    P:DropOthers()
    local problem = P:HouseProblem()
    if problem then G:Print("|cffff5555no live prices:|r " .. problem .. ".") end
  end)
end)

-- ---------------------------------------------------------------- sales speed
-- How fast an item sells. Live feed: real counts from auction ids (bought + a few cancelled).
-- In-game: an estimate from comparing two of your scans (also counts expired auctions, so it
-- runs a little high). Returns { perDay, perHour, hours, src } or nil when unknown.
-- src: "feed", "scan" or "estimate" (gear with a suffix, see namedSales).
local salesOut = {}

-- One suffix on one piece sells too rarely to count on its own. The feed also counts the piece
-- with all its suffixes together, so start from that, shared out by copies listed, and mix in the
-- exact count as it builds up: the start weighs as much as one day of counting.
local function namedSales(key)
  local s, base = _G.GildedSyncData, G.BaseID(key)
  local all, piece = P:Sales(base), P:SyncRow(base)
  if not (all and all.src == "feed" and piece and (piece[3] or 0) > 0) then return nil end
  local row = P:SyncRow(key)
  local pieceDay, copies = all.perDay, row and row[3] or 1
  local perDay = pieceDay * math.min(1, copies / piece[3])
  local hours = row and s.namedSince and math.min(24, math.max(0, (s.time - s.namedSince) / 3600)) or 0
  local counted = hours > 0 and row[7] or 0
  perDay = (perDay + counted) / (1 + hours / 24)
  salesOut.perDay, salesOut.perHour, salesOut.hours, salesOut.src = perDay, perDay / 24, hours, "estimate"
  salesOut.counted, salesOut.pieceDay = counted, pieceDay
  return salesOut
end

function P:Sales(itemID)
  local s, house = _G.GildedSyncData, self:ActiveHouse()
  local row, since = self:SyncRow(itemID), s and s.salesSince
  if G.Suffix(itemID) ~= 0 then
    local est = namedSales(itemID)
    if est then return est end
    s = nil -- unknown there, not unsold: use your own scans
  end
  if s and house and since and s.time and s.time > since then
    local hours = (s.time - since) / 3600
    if hours >= 0.9 then
      salesOut.perHour = row and row[6] or 0
      salesOut.perDay = row and row[7] or 0
      salesOut.hours, salesOut.src = math.min(hours, 24), "feed"
      return salesOut
    end
  elseif s and house and not s.salesSince and self:FeedHasSales(house) then
    -- Older Gilded apps copy the feed's sales numbers but not when tracking began.
    -- The feed has run far longer than a day, so treat them as full 24-hour counts.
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
  local prefix = sales.src ~= "feed" and "~" or ""
  return color .. prefix .. fmtCount(sales.perDay) .. "|r", sales.perDay
end

function P:SalesLines(itemID, listed, add)
  local sales = self:Sales(itemID)
  if not sales then add("Sales speed", "|cff9d9d9dnot known yet|r"); return end
  local window = sales.src == "feed" and (sales.hours >= 23.5 and "last 24h" or ("last %dh"):format(math.floor(sales.hours + 0.5)))
    or ("est. from your scans, %s"):format(sales.hours >= 1 and (math.floor(sales.hours * 10 + 0.5) / 10 .. "h") or (math.floor(sales.hours * 60) .. " min"))
  if sales.src == "estimate" then
    add("Sold (estimate)", ("~%s/day"):format(fmtCount(sales.perDay)))
    add("This piece, any suffix", ("%s/day"):format(fmtCount(sales.pieceDay)))
    if sales.hours >= 1 then add("This exact suffix", ("%s in the last %dh"):format(fmtCount(sales.counted), math.floor(sales.hours + 0.5))) end
  else
    add("Sold", ("%s/day  (%s/hour, %s)"):format(fmtCount(sales.perDay), fmtCount(sales.perHour), window))
  end
  local days = self:SupplyDays(itemID, listed)
  if days and listed and listed > 0 then
    local txt = days == math.huge and "|cffff5555nothing selling|r"
      or (days < 1 and ("|cff33ff99under a day|r") or ((days <= 3 and "|cffffd100" or "|cffff5555") .. ("about %s days|r"):format(fmtCount(days))))
    add(("%d listed lasts"):format(listed), txt)
  end
end
