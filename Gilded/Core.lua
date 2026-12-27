-- Gilded: core namespace, saved variables, events, helpers, slash commands.
local ADDON, G = ...
G = G or {}
_G.Gilded = G
G.name = ADDON or "Gilded"
G.version = "1.13.0"

local DEFAULTS = {
  prices = {},       -- [itemID] = { min, market, qty, t }   (from your own in-game scans)
  history = {},      -- [itemID] = { [dayNumber] = { min, market } }
  vendorSell = {},   -- [itemID] = copper a vendor pays you per unit
  vendorBuy = {},    -- [itemID] = copper per unit when bought from a merchant
  nameToID = {},     -- [lowercase item name] = itemID (used to resolve sale mails)
  recipes = {},      -- [key] = { name, prof, out, outQty, reagents = { [itemID] = qty }, chars = { [charKey] = true } }
  ledger = {},       -- array of { t, kind, item, name, qty, amount, char, src }
  returned = {},     -- [itemID] = { n, t }: came back from the auction house unsold, not listed again yet
  neverList = {},    -- [itemID] = true: left out of the listing queue (Lister.lua)
  posts = {},        -- your auctions not sold or returned yet, with their deposits (see Ledger.lua)
  shopping = {},     -- [itemID] = qty wanted
  sales = {},        -- [itemID] = { {t, sold, seconds}, ... } estimated from your scans (24h)
  lastScan = 0,
  lastScanResult = nil, -- { t, auctions, items, note }
  minimap = { angle = 200, hide = false },
  settings = {
    house = "auto",        -- old, shared by all characters: now GildedCharDB.house (see Prices.lua)
    matchedHouse = nil,    -- old: now GildedCharDB.matchedHouse
    source = "auto",       -- "auto" (freshest), "scan", "sync"
    ahCut = 0.05,          -- 5% faction AH, set 0.15 for a neutral (Blackwater) AH
    buyTolerance = 0.10,   -- shopping list: pay up to market +10%
    minFlipProfit = 100,   -- copper; hide flips worth less than this
    ahf = {                -- AH flip filters (also on the AH Flips tab)
      disc = 0.30,         -- a deal is at least 30% under the usual price
      maxPrice = 0,        -- skip listings above this many copper each (0 = any)
      minSales = 1,        -- item sells at least this many a day (0 = any)
      maxDays = 3,         -- you can resell what you buy within this many days (0 = any)
      minDays = 3,         -- days of price history needed (0 = allow today's market)
      steady = true,       -- skip items whose daily price swings more than 2x
      minTotal = 10000,    -- total profit of the flip at least this many copper (1g)
    },
    names = {              -- BoE filters (also on the tab)
      maxPrice = 0,        -- skip gear listed above this (copper, 0 = any)
      minProfit = 0.60,    -- profit after the AH cut, as a share of the price
      minConf = 2,         -- price data: 1 = any estimate, 2 = medium or better, 3 = high only
      minSales = 0,        -- sells at least this many a day (0 = any, also when unknown)
      near = false,        -- also show gear that misses just one of these
      suffixes = {},       -- ["of the Tiger"] = true: only these (empty = all)
    },
    sellDuration = 2,      -- Sell tab: 1 = 2h, 2 = 8h, 3 = 24h
    autoList = true,       -- line up what you bought to resell, and what came back, when you open the AH
    itemView = true,       -- open Gilded's item window when you pick an item in the AH
    autoScan = true,       -- full scan when you open the AH (if 15 min have passed)
    tooltip = true,
    hideBlizzSellPrice = true, -- Gilded's Vendor line replaces Blizzard's "Sell Price"
    historyDays = 30,
    valueBy = "min",       -- value items by current lowest buyout ("min") or "market"
  },
}

local function deepDefaults(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" then
      if type(dst[k]) ~= "table" then dst[k] = {} end
      deepDefaults(dst[k], v)
    elseif dst[k] == nil then
      dst[k] = v
    end
  end
end
G.deepDefaults = deepDefaults

-- ---------------------------------------------------------------- events
local frame = CreateFrame("Frame")
G.eventFrame = frame
local handlers = {}

-- Registering an event this client doesn't have throws an error, which would stop the
-- rest of the file from loading. Forever runs a modern client, so some Classic-only
-- events don't exist; skip those quietly.
local function eventExists(event)
  if C_EventUtils and C_EventUtils.IsEventValid then return C_EventUtils.IsEventValid(event) end
  return true
end

G.errors = {}
function G:Error(where, err)
  local msg = tostring(where) .. ": " .. tostring(err)
  for _, e in ipairs(self.errors) do if e == msg then return end end
  table.insert(self.errors, msg)
  if #self.errors > 20 then table.remove(self.errors, 1) end
  self:Print("|cffff5555error|r in " .. msg .. "  (/gilded diag shows all)")
end

function G:On(event, fn)
  if not handlers[event] then
    if not eventExists(event) then return false end
    local ok = pcall(frame.RegisterEvent, frame, event)
    if not ok then return false end
    handlers[event] = {}
  end
  table.insert(handlers[event], fn)
  return true
end

frame:SetScript("OnEvent", function(_, event, ...)
  local list = handlers[event]
  if not list then return end
  for i = 1, #list do
    local ok, err = pcall(list[i], ...)
    if not ok then G:Error(event, err) end
  end
end)

-- simple internal message bus (UI refresh etc.)
local listeners = {}
function G:Listen(msg, fn) listeners[msg] = listeners[msg] or {}; table.insert(listeners[msg], fn) end
function G:Fire(msg, ...)
  local l = listeners[msg]
  if not l then return end
  for i = 1, #l do pcall(l[i], ...) end
end

-- ---------------------------------------------------------------- long jobs, a slice per frame
-- The game stands still while an addon works, so anything that goes through a whole auction house
-- runs as a job: it calls G.Breathe(n) as it goes (n = how much it just did, roughly in items), and
-- that hands the frame back once a few milliseconds are used up. Outside a job Breathe does nothing.
-- Don't call Breathe under a pcall: Lua can't pause there.
local BUDGET = 5 -- milliseconds a frame
local clock = debugprofilestop or (GetTimePreciseSec and function() return GetTimePreciseSec() * 1000 end)
local current, began, work -- the job running now, when this slice began, work since the clock was last read
function G.Breathe(n)
  if not current or coroutine.running() ~= current then return end
  work = work + (n or 1)
  if work < (clock and 20 or 1500) then return end
  work = 0
  if not clock or clock() - began >= BUDGET then coroutine.yield() end
end
-- One slice. Returns done, result; errors in the job come out here.
function G.Step(job)
  local outer, outerBegan, outerWork = current, began, work
  current, began, work = job, clock and clock() or 0, 0
  local ok, result = coroutine.resume(job)
  current, began, work = outer, outerBegan, outerWork
  if not ok then error(result, 0) end
  return coroutine.status(job) == "dead", result
end
-- Run fn a slice per frame, then done(ok, result).
function G.Spread(where, fn, done)
  local job = coroutine.create(fn)
  local function slice()
    local ok, finished, result = pcall(G.Step, job)
    if ok and not finished then C_Timer.After(0, slice) return end
    if not ok then G:Error(where, finished) end
    if done then done(ok, result) end
  end
  slice()
end

-- ---------------------------------------------------------------- helpers
function G:Print(...)
  local msg = table.concat({ ... }, " ")
  DEFAULT_CHAT_FRAME:AddMessage("|cffe6b422Gilded|r: " .. msg)
end

function G.Now() return time() end
function G.Day(t) return math.floor((t or time()) / 86400) end

function G.CharKey()
  local name = UnitName("player") or "?"
  local realm = (GetRealmName and GetRealmName()) or ""
  return name .. "-" .. realm
end

-- Money with Blizzard's gold/silver/copper coin icons ("1[g] 2[s] 3[c]").
-- plain = "text" gives "1g 2s 3c" (chat-safe / CSV); nil shows "?".
local GOLD_ICON = "|TInterface\\MoneyFrame\\UI-GoldIcon:0:0:2:0|t"
local SILVER_ICON = "|TInterface\\MoneyFrame\\UI-SilverIcon:0:0:2:0|t"
local COPPER_ICON = "|TInterface\\MoneyFrame\\UI-CopperIcon:0:0:2:0|t"

function G.Coins(copper)
  copper = math.floor((copper or 0) + 0.5)
  local neg = copper < 0
  if neg then copper = -copper end
  local out
  local blizz = (C_CurrencyInfo and C_CurrencyInfo.GetCoinTextureString) or GetCoinTextureString
  if blizz and copper > 0 then
    local ok, txt = pcall(blizz, copper)
    if ok and txt and txt ~= "" then out = txt end
  end
  if not out then
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    local parts = {}
    if g > 0 then parts[#parts + 1] = g .. GOLD_ICON end
    if s > 0 then parts[#parts + 1] = s .. SILVER_ICON end
    if c > 0 or #parts == 0 then parts[#parts + 1] = c .. COPPER_ICON end
    out = table.concat(parts, " ")
  end
  return neg and ("-" .. out) or out
end

-- Short form for tables, stat boxes and chart axes: at most two coin units, thousands
-- separators, so columns never cut a price off. 2,400[g] / 749[g] 70[s] / 12[s] 5[c] / 8[c]
local function commas(n)
  local s = tostring(n)
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end
G.Commas = commas
function G.MoneyShort(copper)
  if copper == nil then return "|cff808080?|r" end
  copper = math.floor(copper + 0.5)
  local neg = copper < 0
  if neg then copper = -copper end
  local out
  if copper >= 1000000 then                       -- 100g+: gold only
    out = commas(math.floor(copper / 10000 + 0.5)) .. GOLD_ICON
  elseif copper >= 10000 then                     -- 1g-100g: gold + silver
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100 + 0.5)
    if s == 100 then g, s = g + 1, 0 end
    out = g .. GOLD_ICON .. (s > 0 and (" " .. s .. SILVER_ICON) or "")
  elseif copper >= 100 then                       -- 1s-1g: silver + copper
    local s, c = math.floor(copper / 100), copper % 100
    out = s .. SILVER_ICON .. (c > 0 and (" " .. c .. COPPER_ICON) or "")
  else
    out = copper .. COPPER_ICON
  end
  return neg and ("-" .. out) or out
end

function G.Money(copper, plain)
  if copper == nil then return "|cff808080?|r" end
  if plain == "text" then
    copper = math.floor(copper + 0.5)
    local neg = copper < 0
    if neg then copper = -copper end
    local g, s, c = math.floor(copper / 10000), math.floor((copper % 10000) / 100), copper % 100
    local parts = {}
    if g > 0 then parts[#parts + 1] = g .. "g" end
    if s > 0 or g > 0 then parts[#parts + 1] = s .. "s" end
    parts[#parts + 1] = c .. "c"
    return (neg and "-" or "") .. table.concat(parts, " ")
  end
  return G.Coins(copper)
end

function G.Ago(t)
  if not t or t == 0 then return "never" end
  local d = time() - t
  if d < 60 then return "just now" end
  if d < 3600 then return math.floor(d / 60) .. "m ago" end
  if d < 86400 then return math.floor(d / 3600) .. "h ago" end
  return math.floor(d / 86400) .. "d ago"
end

-- Item info that works on both C_Item and the old globals.
local GetItemInfoCompat = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemInfoInstantCompat = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant

-- ---------------------------------------------------------------- item variants
-- Random-enchantment items ("Iridium Chain of the Bear" vs "...of Fire Protection") share one
-- item ID but sell for very different prices. Gilded keys their prices by a variant key: the
-- item ID plus the name's code, packed into one number (plain item IDs stay as they are).
-- WoW: Forever leaves the link's suffix field empty and keeps the name as a bonus ID, so
-- "suffix" in this addon means whichever of the two the link carries.
-- The Gilded app passes these keys straight through from the feed.
local VKEY, VOFF = 1048576, 40000
function G.VariantKey(itemID, suffix)
  suffix = tonumber(suffix) or 0
  if not itemID or suffix == 0 then return itemID end
  return itemID + (suffix + VOFF) * VKEY
end
function G.BaseID(key)
  if not key then return end
  if key < VKEY then return key end
  return key % VKEY
end
function G.Suffix(key)
  if not key or key < VKEY then return 0 end
  return math.floor(key / VKEY) - VOFF
end
-- The bonus ID that is the item's name, if one is. Other bonuses exist too, so a new one only
-- counts when the link's own text shows a name after the plain item's.
local function nameBonus(id, f, link)
  local n = tonumber(f[13]) or 0
  if n == 0 then return end
  local known = G.db and G.db.suffixNames
  for i = 14, 13 + n do
    local b = tonumber(f[i])
    if b and known and known[b] then return b end
  end
  if n == 1 and G.Names.Extract(link:match("|h%[(.-)%]|h"), (G.ItemInfo(id))) then return tonumber(f[14]) end
end
-- item:ID:enchant:gem1:gem2:gem3:gem4:suffix:unique:level:spec:mask:context:numBonus:bonus...
function G.KeyFromLink(link)
  if not link then return end
  local id, rest = link:match("item:(%d+)([%-:%d]*)")
  id = tonumber(id)
  if not id then return end
  local f, i = {}, 0
  for v in (rest .. ":"):gmatch("([^:]*):") do i = i + 1; f[i] = v end
  -- rest starts with ":", so f[1] is empty: f[2] enchant, f[3..6] gems, f[7] suffix, f[13] number of bonus IDs
  local suffix = tonumber(f[7]) or 0
  if suffix == 0 then suffix = nameBonus(id, f, link) end
  local key = G.VariantKey(id, suffix)
  if key ~= id and G.db then
    G.db.variantLinks = G.db.variantLinks or {}
    if not G.db.variantLinks[key] then G.db.variantLinks[key] = link:match("|H(item:[^|]+)|h") or link:match("(item:[%-:%d]+)") end
  end
  return key
end

-- Weapons and armor: every copy can have its own suffix or item level. Known without loading the
-- item; nil if the client doesn't say.
function G.IsGear(key)
  if not GetItemInfoInstantCompat then return G.Suffix(key) ~= 0 end
  local class = select(6, GetItemInfoInstantCompat(G.BaseID(key)))
  if class == nil then return nil end
  return class == 2 or class == 4
end

-- Search the AH for a (variant) key. The AH numbers names differently from item links, so a
-- named item is searched by item ID across all its names, the way Blizzard's own sell screen
-- does, and its rows are picked out by their links. Other gear too: the AH files it under its item
-- level, so the normal search finds nothing without that.
function G.SearchKey(key) return C_AuctionHouse.MakeItemKey(G.BaseID(key)) end
function G.SendSearch(key, sorts)
  local AH = C_AuctionHouse
  local sell = (G.Suffix(key) ~= 0 or G.IsGear(key)) and AH.SendSellSearchQuery
  local ok, err = pcall(sell or AH.SendSearchQuery, G.SearchKey(key), sorts, true)
  G.Seller:Trace(("asked for %s with the %s search, sort %s%s"):format(tostring(G.BaseID(key)), sell and "sell" or "normal",
    tostring(sorts[1] and sorts[1].sortOrder), ok and "" or ", refused: " .. tostring(err)))
  return ok, err
end
-- Results come in pages. Asks for the next one; false when there are no more.
function G.MoreResults(itemKey)
  local AH = C_AuctionHouse
  if not (AH.HasFullItemSearchResults and AH.RequestMoreItemSearchResults) then return false end
  local ok, full = pcall(AH.HasFullItemSearchResults, itemKey)
  return ok and not full and (pcall(AH.RequestMoreItemSearchResults, itemKey))
end
-- Whether a result row is that variant. A named item must be proven by the row's link, or a
-- cheap wrong one could be bought.
function G.ResultMatches(row, key)
  if G.Suffix(key) == 0 then return true end
  return row ~= nil and row.itemLink ~= nil and G.KeyFromLink(row.itemLink) == key
end

-- The AH's own number for a name -> our key, learned from result rows that show both.
local ahKeys = {}
function G.LearnItemKey(row)
  local k = row and row.itemKey
  if k and row.itemLink and (k.itemSuffix or 0) ~= 0 then
    ahKeys[k.itemID .. ":" .. k.itemSuffix] = G.KeyFromLink(row.itemLink)
  end
end
-- Our key for an AH item key; the plain item plus true while its name isn't known yet.
function G.KeyFromItemKey(itemKey)
  if not itemKey or not itemKey.itemID then return end
  if (itemKey.itemSuffix or 0) == 0 then return itemKey.itemID end
  local key = ahKeys[itemKey.itemID .. ":" .. itemKey.itemSuffix]
  return key or itemKey.itemID, not key
end

-- How many fit in one stack (nil until the item's data has loaded).
function G.MaxStack(key)
  local stack = select(8, G.ItemInfo(key))
  if not stack then G.RequestItem(key) end
  return stack
end

-- Units in one item auction (not commodities). For items that don't stack, the AH's quantity
-- field isn't a stack size, so each auction is one item. Unknown stack size: assume one, which
-- errs toward the higher price (never makes a listing look cheaper than it is).
function G.AuctionUnits(key, quantity)
  local stack = G.MaxStack(key)
  if stack and stack > 1 then return math.max(quantity or 1, 1) end
  return 1
end

-- A link for a named piece: the one we saw, or one built from its codes. In WoW: Forever the name
-- is the link's only bonus ID (item:10159::::::::60:1486::1:1:12754 = Mercurial Cloak of the Defender).
function G.VariantLink(key)
  local seen = G.db and G.db.variantLinks and G.db.variantLinks[key]
  if seen then return seen end
  local name = G.Suffix(key)
  if name > 0 then return ("item:%d::::::::::::1:%d"):format(G.BaseID(key), name) end
end

-- Show an item (or variant) in a tooltip.
function G.SetTooltipItem(tt, key)
  local link = key and key >= VKEY and G.VariantLink(key)
  if link and tt.SetHyperlink then tt:SetHyperlink(link) else tt:SetItemByID(G.BaseID(key)) end
end

function G.ItemInfo(itemID)
  if not itemID then return end
  if itemID >= VKEY then
    -- named gear from the download has no link yet: build the one the game uses for it
    local link = G.VariantLink(itemID)
    if link then
      local r = { GetItemInfoCompat(link) }
      if r[1] then return unpack(r) end
    end
    return GetItemInfoCompat(itemID % VKEY)
  end
  return GetItemInfoCompat(itemID)
end

-- The game drops item names from its cache now and then, so Gilded keeps its own copy of
-- every name (and quality) it has seen: names never flicker back to "item:12345".
local nameCache = {}
function G.CachedName(key)
  local c = nameCache[key]
  if c then return c[1], c[2] end
  local n = G.db and G.db.itemNames and G.db.itemNames[key]
  if n then
    local q, name = n:match("^(%d)|(.*)$")
    if name then nameCache[key] = { name, tonumber(q) }; return name, tonumber(q) end
  end
end
local function rememberName(key, name, quality)
  local c = nameCache[key]
  if c and c[1] == name and c[2] == quality then return end
  nameCache[key] = { name, quality }
  if G.db then
    G.db.itemNames = G.db.itemNames or {}
    G.db.itemNames[key] = (quality or 1) .. "|" .. name
  end
end
G.RememberName = rememberName

function G.ItemName(itemID)
  local name, _, quality = G.ItemInfo(itemID)
  if name then
    rememberName(itemID, name, quality)
  else
    name, quality = G.CachedName(itemID)
    if not name then
      G.RequestItem(itemID)
      return "item:" .. tostring(itemID), nil
    end
  end
  local color = ITEM_QUALITY_COLORS and quality and ITEM_QUALITY_COLORS[quality]
  if color and color.hex then return color.hex .. name .. "|r", name end
  return name, name
end

function G.ItemIcon(itemID)
  if GetItemInfoInstantCompat then
    local _, _, _, _, icon = GetItemInfoInstantCompat(G.BaseID(itemID))
    if icon then return icon end
  end
  return "Interface\\Icons\\INV_Misc_QuestionMark"
end

function G.IDFromName(name)
  if not name then return end
  local id = G.db and G.db.nameToID[name:lower()]
  if id then return id end
  if GetItemInfoInstantCompat then
    local iid = GetItemInfoInstantCompat(name)
    if type(iid) == "number" then return iid end
  end
end

function G.IDFromLink(link)
  if not link then return end
  return tonumber(link:match("item:(%d+)"))
end

-- Ask the client to load item data; G fires "ITEMS_LOADED" (throttled) when some arrive.
local pending = {}
function G.RequestItem(itemID)
  itemID = G.BaseID(itemID)
  if not itemID or pending[itemID] then return end
  pending[itemID] = true
  if C_Item and C_Item.RequestLoadItemDataByID then
    C_Item.RequestLoadItemDataByID(itemID)
  end
end

local loadedTimer
G:On("GET_ITEM_INFO_RECEIVED", function(itemID, success)
  if itemID then pending[itemID] = nil end
  if itemID and success then
    local name, _, quality, _, _, _, _, _, _, _, sellPrice = G.ItemInfo(itemID)
    if name and G.db then G.db.nameToID[name:lower()] = itemID; rememberName(itemID, name, quality) end
    if sellPrice and G.db then G.Vendor:LearnSell(itemID, sellPrice) end
  end
  if not loadedTimer then
    loadedTimer = true
    C_Timer.After(0.5, function() loadedTimer = nil; G:Fire("ITEMS_LOADED") end)
  end
end)

-- Background loader: asks the client for item data a batch at a time so vendor prices
-- become known for everything on the AH (the client only knows sell prices for items
-- it has loaded). Fires "ITEMS_LOADED" as data arrives.
local loadQueue, loadQueued, loading = {}, {}, false
G.loadTotal, G.loadDone = 0, 0
local BATCH, INTERVAL, MOST = 40, 0.2, 200 -- asks at most 40 and looks at most at 200 a time
local loadNames = {}
local function pump()
  local n, looked = 0, 0
  while n < BATCH and looked < MOST and #loadQueue > 0 do
    looked = looked + 1
    local id = table.remove(loadQueue)
    loadQueued[id] = nil
    G.loadDone = G.loadDone + 1
    local wantName = loadNames[id]
    loadNames[id] = nil
    if wantName or not G.db.vendorSell[id] then
      local name, _, quality, _, _, _, _, _, _, _, sellPrice = G.ItemInfo(id)
      if name then
        G.Vendor:LearnSell(id, sellPrice or 0)
        G.RememberName(id, name, quality)
      else G.RequestItem(id); n = n + 1 end
    end
  end
  if #loadQueue > 0 then C_Timer.After(INTERVAL, pump)
  else loading = false; C_Timer.After(1, function() G:Fire("ITEMS_LOADED") end) end
end
-- names = true: load these even if their vendor price is already known (for their names)
function G.QueueItemLoads(ids, names)
  local added = 0
  for _, id in ipairs(ids) do
    if not names then id = G.BaseID(id) end -- all its suffixes have one vendor price
    if names then loadNames[id] = true end
    if not loadQueued[id] and (names or not G.db.vendorSell[id]) then
      loadQueued[id] = true
      loadQueue[#loadQueue + 1] = id
      added = added + 1
    end
  end
  if added == 0 then return end
  if not loading then G.loadTotal, G.loadDone = #loadQueue, 0 else G.loadTotal = G.loadTotal + added end
  if not loading then loading = true; C_Timer.After(0, pump) end
end
function G.LoadingItems() return loading and (G.loadTotal - G.loadDone) or 0 end

function G.CountOwned(itemID)
  if C_Item and C_Item.GetItemCount then return C_Item.GetItemCount(itemID, true) or 0 end
  if GetItemCount then return GetItemCount(itemID, true) or 0 end
  return 0
end

-- ---------------------------------------------------------------- init
G:On("ADDON_LOADED", function(name)
  if name ~= G.name then return end
  GildedDB = GildedDB or {}
  deepDefaults(GildedDB, DEFAULTS)
  GildedCharDB = GildedCharDB or {}
  G.db = GildedDB
  G.cdb = GildedCharDB
  G.settings = GildedDB.settings
  -- migrate 1.5.0 AH flip settings
  local S = G.settings
  if S.ahFlipDiscount then S.ahf.disc = S.ahFlipDiscount; S.ahFlipDiscount = nil end
  if S.ahFlipMinSales then S.ahFlipMinSales = nil end
  G:Fire("DB_READY")
end)

G:On("PLAYER_LOGIN", function()
  if G.Prices and G.Prices.PruneHistory then G.Prices:PruneHistory() end
  local sync = _G.GildedSyncData
  if sync and sync.time then
    G:Print("live prices loaded from Gilded Sync (" .. G.Ago(sync.time) .. "). Type |cffffd100/gilded|r to open.")
  else
    G:Print("loaded. Type |cffffd100/gilded|r to open. Open the auction house to scan prices.")
  end
end)

-- ---------------------------------------------------------------- slash
SLASH_GILDED1 = "/gilded"
SLASH_GILDED2 = "/gld"
SlashCmdList.GILDED = function(msg)
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  local cmd, rest = msg:match("^(%S*)%s*(.-)$")
  if cmd == "" then G.UI:Toggle()
  elseif cmd == "scan" then G.Scanner:Start(true)
  elseif cmd == "flips" then G.UI:Show("flips")
  elseif cmd == "ahflips" then G.UI:Show("ahflips")
  elseif cmd == "names" then G.UI:Show("names")
  elseif cmd == "sell" then G.UI:Show("sell")
  elseif cmd == "craft" then G.UI:Show("craft")
  elseif cmd == "shop" then G.UI:Show("shop")
  elseif cmd == "ledger" then G.UI:Show("ledger")
  elseif cmd == "bags" then G.UI:Show("bags")
  elseif cmd == "house" then G.Prices:ReportHouse()
  elseif cmd == "diag" then G:Diag()
  elseif cmd == "check" then G.Seller:PrintTrace()
  elseif cmd == "minimap" then G.Minimap:ToggleHidden()
  elseif cmd == "recipes" then G.Crafting.Capture("trade"); G:Diag()
  elseif cmd == "dock" then local ok, err = pcall(G.AHTab.Dock, G.AHTab); if not ok then G:Error("dock", err) end
  elseif cmd == "debug" then G.debug = not G.debug; G:Print("debug " .. (G.debug and "on" or "off"))
  elseif cmd == "price" and rest ~= "" then
    local id = tonumber(rest) or G.IDFromLink(rest) or G.IDFromName(rest)
    if not id then G:Print("unknown item: " .. rest) return end
    local p = G.Prices:Get(id)
    G:Print(G.ItemName(id) .. ": min " .. G.Money(p and p.min) .. ", market " .. G.Money(p and p.market)
      .. ", vendor " .. G.Money(G.Vendor:Sell(id)) .. (p and (" (" .. p.src .. ", " .. G.Ago(p.t) .. ")") or ""))
  else
    G:Print("/gilded [scan | flips | ahflips | names | craft | shop | sell | ledger | bags | house | minimap | price <item> | check | diag]")
  end
end

-- ---------------------------------------------------------------- diagnostics
function G:Diag()
  local build, _, _, iface = GetBuildInfo()
  self:Print(("version %s, client %s (interface %s)"):format(self.version, tostring(build), tostring(iface)))
  local AH = C_AuctionHouse or {}
  self:Print("full scan API: " .. (AH.ReplicateItems and "yes" or "|cffff5555missing|r")
    .. ", AH open: " .. tostring(self.Scanner and self.Scanner.ahOpen))
  local r = self.db.lastScanResult
  if r then
    self:Print(("last scan %s: %d auctions, %d items. %s"):format(G.Ago(r.t), r.auctions or 0, r.items or 0, r.note or ""))
  else
    self:Print("last scan: none finished yet (started " .. G.Ago(self.db.lastScan) .. ")")
  end
  local n, v = 0, 0
  for _ in pairs(self.db.prices) do n = n + 1 end
  for _ in pairs(self.db.vendorSell) do v = v + 1 end
  self:Print(("prices stored: %d, vendor prices known: %d, recipes: %d"):format(n, v, (function() local c = 0 for _ in pairs(self.db.recipes) do c = c + 1 end return c end)()))
  local cd = self.Crafting and self.Crafting.diag
  if cd then
    self:Print(("professions: modern API %s, classic API %s, enchanting API %s"):format(cd.modern or "?", cd.classic or "?", cd.craft or "?"))
    if cd.attempts > 0 then
      self:Print(("last recipe capture %s: %s, %d new, %d total"):format(G.Ago(cd.t), cd.result or "?", cd.added or 0, cd.total or 0))
    else
      self:Print("recipe capture: no profession window opened this session")
    end
  end
  if self.UI and self.UI.bgSource then
    self:Print(("window background: %s, border: %s, panel border: %s"):format(self.UI.bgSource,
      tostring(self.UI.borderSource or "own"), tostring(self.UI.insetSource or "own")))
  end
  if #self.errors == 0 then self:Print("no errors this session.")
  else for _, e in ipairs(self.errors) do self:Print("|cffff5555" .. e .. "|r") end end
end
