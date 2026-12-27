-- Gilded: what the name on random-enchantment gear is worth ("of the Bear", "of Healing"...).
-- The same wand can sell for 7g with one name and 36g with another, and most combinations are
-- too rare to have a price history of their own. So Gilded learns two things from every piece
-- of named gear you've scanned or downloaded:
--   * what each piece is worth, whatever its name;
--   * how much each name multiplies that, separately for each kind of gear (cloth, wands...).
-- Together they give a price for a combination that has hardly ever been listed. Everything
-- uses medians, so one 9999g listing changes nothing, and an item never helps set its own
-- estimate. These are asking prices, not sales, so they are estimates and shown as such.
local _, G = ...
G = G or _G.Gilded
local N = {}
G.Names = N

local MAX_AGE = 14 * 86400 -- ignore prices older than this
local MIN_NAME = 3         -- a name needs this many other pieces of gear before it counts
local MIN_OTHERS = 2       -- and the piece itself this many listings under other names
local AGREE_DAYS = 3       -- "High" needs this many past days of the exact item at about the same price
local SALES_HOURS = 2      -- scans covering less than this say too little about how fast gear sells
-- How much price data is behind an estimate. It says nothing about whether the item will sell.
N.CONF_LABEL = { "Low", "Medium", "High" }

-- ---------------------------------------------------------------- names
-- "Iridium Chain of the Bear" -> "of the Bear". baseName is the plain item's name if known.
function N.Extract(full, baseName)
  if not full or full == baseName then return end -- "Sword of Omen" itself has no name added
  if baseName and #full > #baseName and full:sub(1, #baseName) == baseName then
    local rest = full:sub(#baseName + 1):gsub("^[%s,]+", "")
    if rest ~= "" then return rest end
  end
  return full:match("^.*%S (of .+)$") -- English fallback while the plain item isn't loaded
end

-- Suffix ids mean the same name on every item, so one small table covers all gear. Only names
-- checked against the plain item's are kept, since a wrong one would stick.
function N.Learn(key, link)
  local id = G.Suffix(key)
  if id == 0 or not G.db then return end
  G.db.suffixNames = G.db.suffixNames or {}
  if G.db.suffixNames[id] then return end
  local text = link and link:match("|h%[(.-)%]|h")
  local base = G.ItemInfo(G.BaseID(key))
  if base then G.db.suffixNames[id] = N.Extract(text, base) else G.RequestItem(G.BaseID(key)) end
end

function N.NameOf(key)
  local id = G.Suffix(key)
  if id == 0 then return end
  local known = G.db.suffixNames and G.db.suffixNames[id]
  if known then return known end
  local base = G.ItemInfo(G.BaseID(key))
  local name = N.Extract(G.CachedName(key) or G.ItemInfo(key), base)
  if name and base then
    G.db.suffixNames = G.db.suffixNames or {}
    G.db.suffixNames[id] = name
  end
  return name
end

-- ---------------------------------------------------------------- downloaded gear
-- Named gear for sale in the download, for the auction house in use: { [key] = row } or nil.
local function downloaded()
  local s, house = _G.GildedSyncData, G.Prices:ActiveHouse()
  local h = s and house and s.houses[house]
  return h and h.named and next(h.named) and h.named or nil, s, house
end

-- What's for sale: your last scan, or the download when that's newer. The download only has the
-- two cheapest copies. Returns { [key] = { {price, qty}, ... } }, "scan" | "sync", time.
local fromSync, fromSyncOf = nil, nil
function N.Listings()
  local own, ownTime = G.Scanner:CurrentListings(), G.db.cheapTime or 0
  local named, s, house = downloaded()
  local source = G.settings.source
  if not named or (source == "scan" and next(own)) or (source ~= "sync" and next(own) and ownTime >= (s.time or 0)) then
    return own, "scan", ownTime
  end
  local of = tostring(s) .. tostring(house)
  if fromSyncOf ~= of then
    fromSync, fromSyncOf = {}, of
    for key, row in pairs(named) do
      local l = { { row[1], 1 } }
      if (row[8] or 0) > 0 then l[2] = { row[8], 1 } end
      fromSync[key] = l
    end
  end
  return fromSync, "sync", s.time
end

-- The download has codes, not names. Ask the game what each new code is called, using a few
-- pieces that carry it; pieces it hasn't loaded yet are requested and tried again.
local tries = 0
function N:LearnCodes()
  local named = downloaded()
  if not named then return end
  G.db.suffixNames = G.db.suffixNames or {}
  local asked, missing, learned = {}, false, false
  for key in pairs(named) do
    local code = G.Suffix(key)
    if not G.db.suffixNames[code] and (asked[code] or 0) < 3 then
      asked[code] = (asked[code] or 0) + 1
      if N.NameOf(key) then learned = true else missing = true; G.RequestItem(key) end
    end
  end
  if learned then G:Fire("PRICES_UPDATED") end
  tries = tries + 1
  if missing and tries < 10 then C_Timer.After(3, function() N:LearnCodes() end) end
end
G:On("PLAYER_LOGIN", function() C_Timer.After(5, function() tries = 0; N:LearnCodes() end) end)

-- "Armor:Cloth", "Weapon:Wand": a name can be great on cloth and worthless on plate.
local instant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local function kindOf(base)
  if not instant then return "?" end
  local _, class, sub = instant(base)
  return (class or "?") .. ":" .. (sub or "?")
end

-- ---------------------------------------------------------------- the model
local function median(t, low)
  local n = #t
  if n == 0 then return end
  table.sort(t)
  if n % 2 == 1 then return t[(n + 1) / 2] end
  if low then return t[n / 2] end -- cautious: the lower of the middle two
  return (t[n / 2] + t[n / 2 + 1]) / 2
end

local function push(t, k, v)
  local l = t[k]
  if not l then l = {}; t[k] = l end
  l[#l + 1] = v
end

-- Learning from the 20,000+ pieces in the download takes up to a second or so. N:Prepare does it a
-- slice per frame so the game doesn't freeze; N:Build finishes it on the spot when it's needed now.
local model, stale, building

local function build()
  local M = { obs = {}, byBase = {}, byName = {}, pooled = {}, mult = {}, pieces = 0, names = 0 }
  local cutoff, today = time() - MAX_AGE, G.Day()
  local keys = {}
  for key, row in pairs(G.db.prices) do
    if G.Suffix(key) ~= 0 and row[4] and row[4] >= cutoff then keys[key] = true end
  end
  for key in pairs(downloaded() or {}) do keys[key] = true end
  for key in pairs(keys) do
    G.Breathe()
    local name = N.NameOf(key)
    local price, src, days
    if name then price, src, days = G.Prices:Reference(key) end
    if price and price > 0 then
      local base = G.BaseID(key)
      local o = { key = key, base = base, name = name, kind = kindOf(base), log = math.log(price),
                  own = src == "history" and price or nil, days = days or 0 }
      o.group = o.kind .. "|" .. name
      M.obs[key] = o
      push(M.byBase, base, o)
    end
  end
  -- a piece seen under one name only says nothing about what names are worth
  local informative, kinds = {}, {}
  for _, list in pairs(M.byBase) do
    M.pieces = M.pieces + 1
    G.Breathe(#list / 8)
    if #list >= 2 then
      for _, o in ipairs(list) do
        informative[#informative + 1] = o
        push(M.byName, o.group, o)
        push(M.pooled, o.name, o)
        push(kinds, o.kind, o)
      end
    end
  end
  for _ in pairs(M.pooled) do M.names = M.names + 1 end

  -- alternate: value of each piece given the names, then of each name given the pieces
  local mult, worth = M.mult, {}
  for _ = 1, 8 do
    for base, list in pairs(M.byBase) do
      G.Breathe(#list / 8)
      local t = {}
      for i, o in ipairs(list) do t[i] = o.log - (mult[o.group] or 0) end
      worth[base] = median(t)
    end
    for group, list in pairs(M.byName) do
      G.Breathe(#list / 8)
      local t = {}
      for i, o in ipairs(list) do t[i] = o.log - worth[o.base] end
      mult[group] = median(t)
    end
    -- "x1" means a typical name for that kind of gear
    for _, list in pairs(kinds) do
      G.Breathe(#list / 4)
      local t = {}
      for i, o in ipairs(list) do t[i] = mult[o.group] end
      local mid = median(t)
      local done = {}
      for _, o in ipairs(list) do
        if not done[o.group] then done[o.group] = true; mult[o.group] = mult[o.group] - mid end
      end
    end
  end
  for base, list in pairs(M.byBase) do
    G.Breathe(#list / 8)
    local t = {}
    for i, o in ipairs(list) do t[i] = o.log - (mult[o.group] or 0) end
    worth[base] = median(t)
  end
  for _, o in ipairs(informative) do o.resid = o.log - worth[o.base] end
  -- sorted once here, so valuing each item is a short walk instead of a sort
  for _, lists in ipairs({ M.byName, M.pooled }) do
    for _, list in pairs(lists) do
      G.Breathe(#list / 4)
      table.sort(list, function(a, b) return a.resid < b.resid end)
      local seen, n = {}, 0
      for i, o in ipairs(list) do
        if not seen[o.base] then seen[o.base] = {}; n = n + 1 end
        table.insert(seen[o.base], i) -- where each piece sits, so it can be left out quickly
      end
      list.pieces, list.seen = n, seen
    end
  end
  M.est, M.why = {}, {} -- Estimate results, until prices change
  M.house = G.Prices:ActiveHouse()
  return M
end

-- One slice of the build in progress; true once the model is ready.
local function advance()
  building = building or coroutine.create(build)
  local ok, done, M = pcall(G.Step, building)
  if not ok then building = nil; error(done, 0) end
  if done then model, stale, building = M, nil, nil end
  return done
end
function N:Build()
  while not model do if not advance() then G.Breathe(1e6) end end -- inside a job: pause as well
  return model
end

local waiting
-- Get the model ready without a freeze, then call done().
function N:Prepare(done)
  if model then if done then done() end return end
  if waiting then waiting[#waiting + 1] = done or function() end return end
  waiting = { done }
  local function slice()
    local ok, ready = pcall(function() return model ~= nil or advance() end)
    if ok and not ready then C_Timer.After(0, slice) return end
    local call = waiting
    waiting = nil
    if not ok then G:Error("gear values", ready) end
    for _, f in pairs(call) do f() end
  end
  C_Timer.After(0, slice)
end

G:Listen("PRICES_UPDATED", function()
  stale, model, building = model or stale, nil, nil
  if G.Scanner.ahOpen then N:Prepare() end
end)
G:Listen("AH", function(open) if open then N:Prepare() end end)

-- How much a name multiplies the price, learned from other pieces only. Needs enough of
-- them; a premium based on few pieces is shrunk toward x1.
local function nameValue(list, skipBase)
  if not list then return nil, 0 end
  local pieces = list.pieces - (list.seen[skipBase] and 1 or 0)
  if pieces < MIN_NAME then return nil, pieces end
  local skip = list.seen[skipBase] or {}
  local n = #list - #skip
  local function nth(i) -- the i-th one that isn't skipBase
    for _, at in ipairs(skip) do if at <= i then i = i + 1 else break end end
    return list[i].resid
  end
  local m = (nth(math.floor((n + 1) / 2)) + nth(math.floor(n / 2) + 1)) / 2
  if m > 0 then m = m * pieces / (pieces + 2) end
  return m, pieces
end

-- Estimated price of a named item: { price, conf (1-3), mult, pieces, others, own, days, agree, src }
-- or nil plus "name" / "piece" when there isn't enough to go on.
-- conf 3 needs all of: plenty of other gear to learn from, several past days of this exact item
-- that agree with each other, and an estimate from its name that agrees with them.
-- soon = the values from just before the last price update will do while new ones are being learned
function N:Estimate(key, soon)
  local M = soon and not model and stale and stale.house == G.Prices:ActiveHouse() and stale or nil
  if M then self:Prepare() else M = self:Build() end
  if M.est[key] ~= nil then return M.est[key] or nil, M.why[key] end
  local est, why = self:Compute(M, key)
  M.est[key], M.why[key] = est or false, why
  return est, why
end
function N:Compute(M, key)
  local base, name = G.BaseID(key), N.NameOf(key)
  if not name then return nil, "name" end
  local me = M.obs[key]
  local own, days = me and me.own, me and me.days or 0
  local est, why
  local agree = 0
  if own then agree = G.Prices:Agreement(key) end
  local steady = agree >= AGREE_DAYS and agree * 3 >= days * 2
  local kind = kindOf(base)
  local m, pieces = nameValue(M.byName[kind .. "|" .. name], base)
  local mixed = false
  if not m then
    m, pieces = nameValue(M.pooled[name], base) -- the same name on other kinds of gear
    mixed = true
  end
  if m then
    local t = {}
    for _, o in ipairs(M.byBase[base] or {}) do
      if o.key ~= key then t[#t + 1] = o.log - (M.mult[o.group] or 0) end
    end
    local others = #t
    if others >= MIN_OTHERS then
      local conf = 1
      if not mixed and pieces >= 5 and others >= 3 then conf = 2 end
      local price = math.floor(math.exp(median(t, true) + m) + 0.5)
      if not mixed and pieces >= 10 and others >= 4 and steady and price <= own * 1.5 and own <= price * 1.5 then conf = 3 end
      est = { price = price, conf = conf, mult = math.exp(m),
              pieces = pieces, others = others, mixed = mixed, days = days, own = own, agree = agree, src = "names" }
    else
      why = "piece"
    end
  else
    why = "name"
  end
  if own and days >= 3 then
    -- its own price history is better evidence; when both exist, believe the lower one
    if not est then est = { price = own, conf = 1, days = days, own = own, agree = agree, src = "history" }
    else
      if own < est.price then est.price, est.src = own, "history" end
      if steady then est.conf = math.max(est.conf, 2) end
    end
  end
  return est, why
end

-- ---------------------------------------------------------------- deposit
-- Learn what share of the vendor price the AH asks as deposit by asking the game about the
-- most valuable listable item in your bags. No formula is hard-coded; unknown stays unknown.
-- Listings run 2h, 8h or 24h and the deposit grows with the time; gear needs the full 24h.
function N:LearnDeposit()
  local AH = C_AuctionHouse
  if not (AH and AH.CalculateItemDeposit and ItemLocation and ItemLocation.CreateFromBagAndSlot) then return end
  local best, bag, slot = 0, nil, nil
  for _, b in ipairs(G.Vendor.BagSlots()) do
    for s = 1, (G.Vendor.GetNumSlots(b) or 0) do
      local id, _, bound = G.Vendor.ItemAt(b, s)
      local v = id and not bound and G.Vendor:Sell(id, true)
      if v and v > best and G.MaxStack(id) == 1 then best, bag, slot = v, b, s end
    end
  end
  if best < 100 then return end -- rounding would drown the answer
  local ok, deposit = pcall(function()
    return AH.CalculateItemDeposit(ItemLocation:CreateFromBagAndSlot(bag, slot), 3, 1) -- 3 = the longest, 24h
  end)
  if ok and type(deposit) == "number" and deposit > 0 then G.db.depositRate24 = deposit / best end
end
function N:Deposit(key)
  local rate, v = G.db.depositRate24, G.Vendor:Sell(key, true)
  if rate and v then return math.max(1, math.floor(rate * v + 0.5)) end
end
G:Listen("AH", function(open)
  if open then C_Timer.After(2, function() if G.Scanner.ahOpen then N:LearnDeposit() end end) end
end)

-- ---------------------------------------------------------------- deals
-- Sales a day (an estimate from the download when it has the piece), or nil plus the hours of your
-- own scans so far when that's too little to go on: one copy
-- gone between two scans 15 minutes apart would otherwise read as 96 a day.
function N.SoldPerDay(key)
  local sales = G.Prices:Sales(key)
  if not sales then return nil, 0 end
  if sales.src == "scan" and sales.hours < SALES_HOURS then return nil, sales.hours end
  return sales.perDay
end

-- Every suffix worth offering in the filter: ones you've scanned before, ones listed now and
-- ones already picked. Rows: { name, listed = how many are for sale now }, by name.
function N:Suffixes()
  local seen, out = {}, {}
  local function add(name, n)
    if not name then return end
    local r = seen[name]
    if not r then r = { name = name, listed = 0 }; seen[name] = r; out[#out + 1] = r end
    r.listed = r.listed + n
  end
  for name in pairs(G.settings.names.suffixes) do add(name, 0) end
  for _, name in pairs(G.db.suffixNames or {}) do add(name, 0) end
  for key, listings in pairs((N.Listings())) do
    if G.Suffix(key) ~= 0 then
      local n = 0
      for _, l in ipairs(listings) do n = n + l[2] end
      add(N.NameOf(key), n)
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- Named gear listed under its estimated value. Rows: { key, name, qty, cheapest, resale, net,
-- profit, ret, deposit, est, conf, sold, listed, maxBuy, nextListing, miss = { field = true },
-- deal = what Recheck needs just before buying }.
-- profit is for ONE item that sells, after the AH cut. The deposit isn't part of it: you get it
-- back on a sale and lose it if the listing expires, but you need the gold to list at all.
function N:Deals()
  local F = G.settings.names
  local cut, minGain = G.settings.ahCut or 0.05, G.settings.minFlipProfit or 0
  local out, hidden = {}, { unknown = 0, price = 0, profit = 0, conf = 0, rival = 0, nosales = 0, slowsales = 0 }
  local current, from = N.Listings()
  -- the same name on the same piece competes, even when the client uses two ids for it
  local rivals = {}
  for key, listings in pairs(current) do
    G.Breathe(0.2)
    if G.Suffix(key) ~= 0 then
      local name = N.NameOf(key)
      if name then
        for _, l in ipairs(listings) do push(rivals, G.BaseID(key) .. "|" .. name, l[1]) end
      end
    end
  end
  for _, list in pairs(rivals) do table.sort(list) end

  local all = next(F.suffixes) == nil
  for key, listings in pairs(current) do
    G.Breathe()
    if G.Suffix(key) ~= 0 and #listings > 0 and (all or F.suffixes[N.NameOf(key) or ""]) then
      local est = self:Estimate(key)
      if not est then hidden.unknown = hidden.unknown + 1
      else
        local cheapest = math.huge
        for _, l in ipairs(listings) do cheapest = math.min(cheapest, l[1]) end
        local deposit = self:Deposit(key)
        local function limit(resale) return resale * (1 - cut) / (1 + F.minProfit) end
        -- buy one, sell it just under the cheapest copy left; other bargains are competition too
        local resale = est.price
        local known = rivals[G.BaseID(key) .. "|" .. N.NameOf(key)]
        local nextListing = known[1] < cheapest and known[1] or known[2]
        if nextListing and nextListing - 1 < resale then resale = nextListing - 1 end
        local net = resale * (1 - cut)
        local profit, maxBuy = net - cheapest, limit(resale)
        -- a bargain on its own, but not once you have to undercut the other copy
        local alone = est.price * (1 - cut) - cheapest
        if profit / cheapest < F.minProfit and alone >= minGain and alone / cheapest >= F.minProfit then hidden.rival = hidden.rival + 1 end
        if profit > 0 and profit >= minGain then
          local qty = 0
          for _, l in ipairs(listings) do if l[1] <= maxBuy then qty = qty + l[2] end end
          local miss, misses = {}, 0
          local function fail(what) miss[what] = true; misses = misses + 1; hidden[what] = hidden[what] + 1 end
          if (F.maxPrice or 0) > 0 and cheapest > F.maxPrice then fail("price") end
          if profit / cheapest < F.minProfit then
            miss.profit, misses = true, misses + 1
            if alone / cheapest < F.minProfit then hidden.profit = hidden.profit + 1 end -- else counted as rival
          end
          if est.conf < F.minConf then fail("conf") end
          local sold = N.SoldPerDay(key)
          if (F.minSales or 0) > 0 and (sold or 0) < F.minSales then
            fail(sold and "slowsales" or "nosales")
          end
          if misses == 0 or (F.near and misses == 1) then
            out[#out + 1] = { key = key, name = N.NameOf(key), qty = math.max(qty, 1), cheapest = cheapest, resale = resale,
              net = net, profit = profit, ret = profit / cheapest, deposit = deposit, est = est, conf = est.conf,
              sold = sold, listed = from == "sync" and math.max(#known, (G.Prices:Get(key) or {}).qty or 0) or #known, maxBuy = maxBuy, nextListing = nextListing, miss = miss, near = misses > 0,
              deal = { resale = resale, known = known } }
          end
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.near ~= b.near then return not a.near end
    if a.profit ~= b.profit then return a.profit > b.profit end
    return a.key < b.key
  end)
  return out, hidden
end

-- ---------------------------------------------------------------- recheck before buying
-- Does buying one at `cost` still pay, given what's listed right now? Copies the scan already
-- had are part of the deal's resale price, so only copies that weren't there lower it (matched
-- by price: scans have no auction ids).
-- deal = { resale =, known = { prices in the scan } }; rows = live search results.
-- Returns { pays, resale, net, rival = cheapest new copy or nil, unsure = cheap rows whose
-- name the game didn't give }.
function N.Recheck(key, deal, rows, cost, auctionID)
  local cut, base, name = G.settings.ahCut or 0.05, G.BaseID(key), N.NameOf(key)
  local known = {}
  for _, p in ipairs(deal.known or {}) do known[p] = (known[p] or 0) + 1 end
  local function isNew(price)
    if (known[price] or 0) > 0 then known[price] = known[price] - 1; return false end
    return true
  end
  isNew(cost) -- the copy being bought uses up its own place in the scan
  local function netAfter(price) return math.min(deal.resale, price - 1) * (1 - cut) end
  local rival, unsure = nil, 0
  for _, r in ipairs(rows) do
    local price = r.buyoutAmount
    if price and price > 0 and r.auctionID ~= auctionID and not r.containsOwnerItem then
      local rowKey = r.itemLink and G.KeyFromLink(r.itemLink)
      local same = false
      if rowKey then -- the client can use two ids for one name, so compare names too
        same = rowKey == key or (name ~= nil and G.BaseID(rowKey) == base and N.NameOf(rowKey) == name)
      elseif netAfter(price) <= cost then
        unsure = unsure + 1
      end
      if same and isNew(price) and (not rival or price < rival) then rival = price end
    end
  end
  local resale = deal.resale
  if rival and rival - 1 < resale then resale = rival - 1 else rival = nil end
  local net = resale * (1 - cut)
  return { pays = net > cost, resale = resale, net = net, rival = rival, unsure = unsure }
end
