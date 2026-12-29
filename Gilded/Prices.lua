-- Gilded: price database. Merges your own in-game scans with Gilded Sync data.
local _, G = ...
G = G or _G.Gilded
local P = {}
G.Prices = P

-- Model 2: lower quantity-weighted median. A single cheap unit cannot set
-- the market when the majority is at a different price. Two-way ties stay conservative.
function P.Stats(listings)
  if not listings or #listings == 0 then return end
  table.sort(listings, function(a, b) return a[1] < b[1] end)
  local total = 0
  for _, l in ipairs(listings) do total = total + l[2] end
  local remaining = math.ceil(total / 2)
  for _, l in ipairs(listings) do
    remaining = remaining - l[2]
    if remaining <= 0 then
      return math.max(1, math.floor(listings[1][1])), math.max(1, math.floor(l[1] + 0.5)), total
    end
  end
end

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
    if G.Suffix(itemID) == 0 and (row[3] or 0) > 0 and row[1] and row[1] > 0 and row[4] then sample[#sample + 1] = { itemID, row[1], G.Day(row[4]) } end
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
      if row[1] and (row[3] or 0) > 0 and row[4] and row[4] > time() - 3 * 3600 then seen[itemID] = row[1] end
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

-- The first eight fields remain readable by older clients. Field 9 is
-- observation time, not publication time. A scan wins ties.
function P:FeedTime(row)
  local s = sync()
  return row and row[9] or (s and s.time) or 0
end

function P:PreferFeed(scanTime, feedTime)
  if not feedTime then return false end
  if not scanTime or G.settings.source == "sync" then return true end
  return G.settings.source ~= "scan" and feedTime > scanTime
end

-- When a new-format snapshot omits a formerly listed item, its oldest
-- endpoint is the conservative time at which the absence was observed.
local oldest = setmetatable({}, { __mode = "k" })
function P:SnapshotTime(items)
  if not items then return nil end
  if oldest[items] == nil then
    local stamp
    for _, row in pairs(items) do
      if row[9] then stamp = math.min(stamp or row[9], row[9]) end
    end
    oldest[items] = stamp or false
  end
  return oldest[items] or nil
end

function P:MissingTime(id)
  local house = self:ActiveHouse()
  local h = house and sync().houses[house]
  if h then
    if G.Suffix(id) ~= 0 then return self:SnapshotTime(h.named) end
    return self:SnapshotTime(h.items)
  end
end

function P:Get(itemID, allowPairs)
  if not itemID then return end
  local mine, row = G.db.prices[itemID], self:SyncRow(itemID)
  -- Older installs may have only the saved listing pairs. A zero-quantity
  -- observation is authoritative and must never fall back to these pairs.
  if allowPairs and not mine and not row then
    local rows = G.Scanner:ListingsOf(itemID)
    if rows and rows[1] then
      local low, market, qty = self.Stats(rows)
      mine = { low, market, qty, (next(G.Scanner.listings) and G.Scanner.listingsTime) or G.db.cheapTime }
    end
  end
  local mt = mine and mine[4] or (row and row[9] and G.db.cheapTime)
  local ft = row and self:FeedTime(row) or (mine and self:MissingTime(itemID))
  if self:PreferFeed(mt, ft) then
    if not row or (row[1] or 0) <= 0 or (row[3] or 0) <= 0 then return end
    return { min = row[1], market = (row[2] or 0) > 0 and row[2] or row[1], qty = row[3],
             t = ft, src = "sync", flipQty = row[4], flipProfit = row[5] }
  elseif mine and (mine[3] or 0) > 0 and (mine[1] or 0) > 0 then
    return { min = mine[1], market = mine[2] or mine[1], qty = mine[3], t = mt, src = "scan" }
  end
end

-- One number for "what is this worth on the AH" before cut.
function P:Value(itemID)
  local p = self:Get(itemID)
  if not p then return nil end
  if G.settings.valueBy == "market" then return p.market or p.min end
  return p.min or p.market
end

-- Positive quantities can be split. Negative quantities in the wire format
-- identify whole-stack buyouts. Only the matching snapshot may supply depth.
function P:Depth(id, p)
  if p.src == "scan" then
    local rows = G.Scanner:ListingsOf(id)
    if rows and rows[1] and math.floor(rows[1][1]) == p.min
       and ((next(G.Scanner.listings) and G.Scanner.listingsTime) or G.db.cheapTime) == p.t then return rows end
  else
    local row = self:SyncRow(id)
    if row[10] then
      local rows = {}
      for j = 10, #row - 1, 2 do
        local q = row[j+1]
        rows[#rows+1] = { row[j], math.abs(q), q < 0 }
      end
      return rows
    end
  end
  -- Older snapshots prove only the first unit's price.
  return { { p.min, 1 } }
end

-- Total copper required, including any unavoidable excess in a whole stack.
-- Never fill an unseen tail at the cheapest known price.
function P:BuyCost(id, quantity, vendor)
  local need = math.ceil(quantity or 1)
  if need <= 0 then return 0 end
  local p = self:Get(id)
  local cost, bought, maxUnit = 0, 0, nil
  if p then
    local levels = self:Depth(id, p)
    if levels[1] and levels[1][3] then
      -- Indivisible lots: cheapest per unit may mean buying far too many.
      -- Retain the cheapest combination for each reachable quantity.
      local options = { [0] = { cost = 0, qty = 0 } }
      for _, lot in ipairs(levels) do
        local nextOptions = {}
        for q, old in pairs(options) do nextOptions[q] = old end
        for q, old in pairs(options) do
          if q < need then
            local n = math.min(need, q + lot[2])
            local value = old.cost + math.floor(lot[1] * lot[2] + 0.5)
            if not nextOptions[n] or value < nextOptions[n].cost then
              nextOptions[n] = { cost = value, qty = q + lot[2], cap = lot[1] }
            end
          end
        end
        options = nextOptions
      end
      local best, plan
      for q, option in pairs(options) do
        if q == need or vendor then
          local total = option.cost + (need - q) * (vendor or 0)
          if not best or total < best then best, plan = total, option end
        end
      end
      if not plan then return nil, "insufficient depth" end
      local via = plan.qty == 0 and "vendor" or (plan.qty < need and "mixed" or "ah")
      return math.ceil(best), via, plan.qty, plan.cap, plan.cost
    end
    for _, l in ipairs(levels) do
      local unit, qty = l[1], l[2]
      if vendor and unit >= vendor then break end
      local take = math.min(need, qty)
      maxUnit = unit
      cost, bought, need = cost + unit * take, bought + take, need - take
      if need <= 0 then return math.ceil(cost - 0.000001), "ah", bought, maxUnit, math.ceil(cost - 0.000001) end
    end
  end
  if vendor then return math.ceil(cost + need * vendor - 0.000001), bought > 0 and "mixed" or "vendor", bought, maxUnit, math.ceil(cost - 0.000001) end
  return nil, p and "insufficient depth" or "unavailable"
end

-- ---------------------------------------------------------------- storing scans
-- Daily candle per item: { low, market, open, close, high, listed }. Index 1 (lowest price
-- seen that day) and 2 (market) are what older versions stored, so old data still works.
function P:Observe(itemID, min, market, qty, t, legacy)
  if not min or min <= 0 then return end
  local h = G.db.history[itemID]
  if not h then h = {}; G.db.history[itemID] = h end
  local day = G.Day(t)
  local c = h[day]
  -- Slots 7-9: last observed time, sample count and sum (model 2).
  if c and c[7] and (legacy or t <= c[7]) then return end
  if not c or (not legacy and not c[7]) then
    h[day] = { math.min(min, c and c[1] or min), market or min, min, min, min, qty }
    if not legacy then h[day][7], h[day][8], h[day][9] = t, 1, market or min end
    return
  end
  if not c[3] then c[3] = c[1] end               -- open (upgrade old entries)
  if min < c[1] then c[1] = min end              -- low
  if legacy then
    c[2] = market or c[2]
  else
    c[7], c[8], c[9] = t, c[8] + 1, c[9] + (market or min)
    c[2] = math.floor(c[9] / c[8] + 0.5)
  end
  c[4] = min                                     -- close: latest
  if min > (c[5] or c[1]) then c[5] = min end    -- high
  if not c[5] then c[5] = math.max(c[1], c[3]) end
  if qty then c[6] = qty end                     -- listed: latest
end

function P:StoreScan(byItem, scanTime)
  local prices = G.db.prices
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
    if not byItem[itemID] and row[4] and row[4] <= scanTime then row[3], row[4] = 0, scanTime end
  end
  return n
end

function P:PruneHistory()
  local cutoff = time() - 24 * 3600
  for itemID, list in pairs(G.db.sales or {}) do
    for i = #list, 1, -1 do if list[i][1] < cutoff then table.remove(list, i) end end
    if #list == 0 then G.db.sales[itemID] = nil end
  end
  local keep = G.Day() - (G.settings.historyDays or 30) + 1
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
      for day, market, low, listed, extra in text:gmatch("(%w+)%.(%w+)%.(%w*)%.(%w+)([^;]*)") do
        local stamp, count = extra:match("^%.(%w+)%.(%w+)%.%w+$")
        market = tonumber(market, 36)
        days[tonumber(day, 36)] = { low ~= "" and tonumber(low, 36) or market, market, nil, nil, nil, tonumber(listed, 36),
          stamp and tonumber(stamp, 36), count and tonumber(count, 36) }
      end
    end
    unpacked[itemID] = days
  end
  return days or nil
end

-- All known days for an item: { [day] = { low, market, open, close, high, listed } } or nil.
-- Prefer broader daily coverage. Break ties by observation time, retaining both lows.
function P:Days(itemID)
  local mine, shared = G.db.history[itemID], sharedDays(itemID)
  if not shared then return mine end
  if not mine then return shared end
  local out = {}
  for day, v in pairs(shared) do out[day] = v end
  for day, v in pairs(mine) do
    local other = shared[day]
    if not other then out[day] = v
    else
      local a, b = v[8] or 0, other[8] or 0
      local chosen = (a > b or (a == b and (v[7] or 0) >= (other[7] or 0))) and v or other
      local latest = (v[7] or 0) >= (other[7] or 0) and v or other
      out[day] = { math.min(v[1], other[1]), chosen[2], v[3], v[4], v[5], latest[6], chosen[7], chosen[8] }
    end
  end
  return out
end

-- 30-day average of daily market values (used in tooltips and deal checks).
local function modelDays(id)
  local days = P:Days(id)
  if not days then return end
  local current
  for day, v in pairs(days) do
    if v[7] then current = current or {}; current[day] = v end
  end
  -- Legacy-only installs can still use their old history. Never pool both models.
  return current or days
end

function P:HistoryAvg(itemID)
  local h = modelDays(itemID)
  if not h then return nil end
  local sum, n = 0, 0
  local today = G.Day()
  for day, v in pairs(h) do
    if day > today - 30 and day <= today then sum = sum + (v[2] or v[1]); n = n + 1 end
  end
  if n == 0 then return nil end
  return math.floor(sum / n), n
end

-- ---------------------------------------------------------------- usual price (for AH flips)
-- What an item normally sells for. Past days only (today's cheap listings would drag the
-- average down and hide the very deals we're looking for). Median of daily market values,
-- so one odd day doesn't skew it. Falls back to today's market value.
-- Returns price, source ("history" | "market"), days used.
function P:Reference(itemID, lookback)
  local h = modelDays(itemID)
  local today = G.Day()
  if h then
    local vals = {}
    for day, v in pairs(h) do
      if day < today and day >= today - (lookback or 14) then vals[#vals + 1] = v[2] or v[1] end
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
  for day, v in pairs(modelDays(itemID)) do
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
    if row[1] and row[1] > 0 then self:Observe(itemID, row[1], row[2], row[3], self:FeedTime(row), not row[9]) end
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
-- Both sources infer sales from missing stock. Cancellations can look like sales.
-- In-game: an estimate from comparing two of your scans (also counts expired auctions, so it
-- runs a little high). Returns { perDay, perHour, hours, src } or nil when unknown.
-- src: "feed", "scan" or "estimate" (gear with a suffix, see namedSales).
local salesOut = {}

-- Listings measure supply, not demand. Do not allocate base-item sales to a
-- suffix. Require at least two hours of observations for that exact key.
local function namedSales(key)
  local s, row = sync(), P:SyncRow(key)
  if not (row and row[7] and s.namedSince) then return end
  local hours = math.min(24, (P:FeedTime(row) - s.namedSince) / 3600)
  if hours < 2 then return end
  local piece = P:SyncRow(G.BaseID(key))
  salesOut.perDay, salesOut.perHour = row[7], row[6] or 0
  salesOut.hours, salesOut.src = hours, "estimate"
  salesOut.counted, salesOut.pieceDay = row[7], piece and piece[7] or nil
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
  if s and house and since and self:FeedTime(row) > since then
    local hours = (self:FeedTime(row) - since) / 3600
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
  local prefix = "~"
  return color .. prefix .. fmtCount(sales.perDay) .. "|r", sales.perDay
end

function P:SalesLines(itemID, listed, add)
  local sales = self:Sales(itemID)
  if not sales then add("Sales speed", "|cff9d9d9dnot known yet|r"); return end
  local window = sales.src == "feed" and (sales.hours >= 23.5 and "last 24h" or ("last %dh"):format(math.floor(sales.hours + 0.5)))
    or ("est. from your scans, %s"):format(sales.hours >= 1 and (math.floor(sales.hours * 10 + 0.5) / 10 .. "h") or (math.floor(sales.hours * 60) .. " min"))
  if sales.src == "estimate" then
    add("Sold (estimate)", ("~%s/day"):format(fmtCount(sales.perDay)))
    if sales.pieceDay then add("This piece, any suffix", ("%s/day"):format(fmtCount(sales.pieceDay))) end
    if sales.hours >= 1 then add("This exact suffix", ("%s in the last %dh"):format(fmtCount(sales.counted), math.floor(sales.hours + 0.5))) end
  else
    add("Sold (estimate)", ("%s/day  (%s/hour, %s)"):format(fmtCount(sales.perDay), fmtCount(sales.perHour), window))
  end
  add("Inferred removals", "May include cancellations")
  local days = self:SupplyDays(itemID, listed)
  if days and listed and listed > 0 then
    local txt = days == math.huge and "|cffff5555nothing selling|r"
      or (days < 1 and ("|cff33ff99under a day|r") or ((days <= 3 and "|cffffd100" or "|cffff5555") .. ("about %s days|r"):format(fmtCount(days))))
    add(("%d listed lasts"):format(listed), txt)
  end
end


-- Compare a realistic sale with today's ask. A lone expensive listing does
-- not override a lower established reference.
function P:ExpectedSale(id)
  local p = self:Get(id)
  if not p then return nil end
  local usual, source = self:Reference(id)
  return source == "history" and math.min(p.min, usual) or p.min
end

-- On-demand only. Avoid walking the ledger for every search or crafting row.
function P:Diagnostics(id, add)
  local p, scan, feed = self:Get(id), G.db.prices[id], self:SyncRow(id)
  add("Selected snapshot", p and (p.src .. ", " .. G.Ago(p.t)) or "Unavailable")
  if scan then add("Scan", G.Ago(scan[4])) end
  if feed then add(feed[9] and "Feed observation" or "Legacy feed publication", G.Ago(self:FeedTime(feed))) end
  if sync() and sync().time then add("Published", G.Ago(sync().time)) end
  add("Available", p and G.Commas(p.qty) or "0 known")
  add("Lowest / market", G.Money(p and p.min) .. " / " .. G.Money(p and p.market))
  add("Buy 20 (AH)", G.Money((self:BuyCost(id, 20))))
  for _, n in ipairs({7, 14}) do
    local price, src, days = self:Reference(id, n)
    add(n .. "d median", src == "history" and (G.Money(price) .. " (" .. days .. " days)") or "Too little history")
  end
  local avg, count = self:HistoryAvg(id)
  add("30d mean", avg and (G.Money(avg) .. " (" .. count .. " days)") or "Unknown")
  add("Estimated sale before cut", G.Money(self:ExpectedSale(id)))
  local agree, days = self:Agreement(id)
  add("Price confidence", (days >= 3 and agree >= 0.75 * days and "High" or (agree >= 2 and "Medium" or "Low")))
  local spent, bought, received, sold = 0, 0, 0, 0
  for _, e in ipairs(G.db.ledger) do
    if e.item == id and e.t >= time() - 30 * 86400 then
      if e.kind == "ahbuy" then spent, bought = spent + e.amount, bought + e.qty end
      if e.kind == "ahsale" then received, sold = received + e.amount, sold + e.qty end
    end
  end
  if bought > 0 then add("Your 30d average buy", G.Money(spent / bought)) end
  if sold > 0 then add("Your 30d average sale (net)", G.Money(received / sold) .. " (" .. sold .. " sold)") end
  self:SalesLines(id, p and p.qty, add)
end
