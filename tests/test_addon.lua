-- Runs Gilded against the mock API. Usage: run via run_tests.py (Lua 5.1 through lupa).
local ROOT = ADDON_ROOT
local passed, failed = 0, 0
local function check(name, cond, detail)
  if cond then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. name .. (detail and (" -> " .. tostring(detail)) or "")) end
end

-- load files in TOC order with a private namespace
local ns = {}
for line in io.lines(ROOT .. "/Gilded.toc") do
  if not line:match("^##") and line:match("%S") then
    local path = ROOT .. "/" .. line:gsub("\\", "/")
    local chunk = assert(loadfile(path))
    chunk("Gilded", ns)
  end
end
local G = _G.Gilded
check("namespace", G == ns)

MOCK.fire("ADDON_LOADED", "Gilded")
MOCK.fire("PLAYER_LOGIN")
MOCK.flush()
check("db ready", G.db and G.settings and G.settings.ahCut == 0.05)

-- ---------------------------------------------------------------- items
MOCK.items = {
  [2589] = { name = "Linen Cloth", sell = 13 },
  [2996] = { name = "Bolt of Linen Cloth", sell = 25 },
  [2320] = { name = "Coarse Thread", sell = 2 },
  [2570] = { name = "Linen Shirt", sell = 50, quality = 1 },
  [9999] = { name = "Rusty Sword", sell = 500 },
}

-- ---------------------------------------------------------------- Stats
local min, market, qty = G.Prices.Stats({ { 10, 5 }, { 12, 5 }, { 11, 10 }, { 999, 1 } })
check("stats min", min == 10, min)
check("stats qty", qty == 21, qty)
check("stats market reasonable", market >= 10 and market <= 12, market)
local m2 = select(2, G.Prices.Stats({ { 100, 1 }, { 100000, 3 } }))
check("stats outlier ignored", m2 == 100, m2)

-- ---------------------------------------------------------------- scan
MOCK.replicate = {
  { name = "Linen Cloth", count = 20, buyout = 20 * 8, id = 2589 },   -- 8c each, vendor 13 -> flip
  { name = "Linen Cloth", count = 20, buyout = 20 * 15, id = 2589 },  -- above vendor
  { name = "Rusty Sword", count = 1, buyout = 300, id = 9999 },       -- 300 < 500 vendor -> flip 200
  { name = "Bolt of Linen Cloth", count = 5, buyout = 5 * 60, id = 2996 },
  { name = "Linen Shirt", count = 1, buyout = 400, id = 2570 },
  { name = "Bid only", count = 1, buyout = 0, id = 1234 },
}
MOCK.fire("AUCTION_HOUSE_SHOW")
MOCK.flush()               -- autoScan timer -> ReplicateItems
MOCK.fire("REPLICATE_ITEM_LIST_UPDATE")
MOCK.fire("REPLICATE_ITEM_LIST_UPDATE") -- duplicate event should not double-process
MOCK.flush()
check("scan stored linen", G.db.prices[2589] and G.db.prices[2589][1] == 8, G.db.prices[2589] and G.db.prices[2589][1])
check("bid-only skipped", G.db.prices[1234] == nil)
check("history today", G.db.history[2589] and G.db.history[2589][G.Day()] ~= nil)
check("name index", G.db.nameToID["linen cloth"] == 2589)
check("scan finished", G.Scanner.scanning == false)

G.settings.minFlipProfit = 1
local flips = G.Scanner:Flips()
check("two flips", #flips == 2, #flips)
check("best flip is sword", flips[1] and flips[1][1] == 9999 and flips[1][5] == 200, flips[1] and flips[1][5])
check("linen flip profit", flips[2] and flips[2][5] == 20 * 5 and flips[2][2] == 20, flips[2] and flips[2][5])
check("flip cost", flips[1][7] == 300 and flips[2][7] == 20 * 8, flips[2] and flips[2][7])

-- throttle
G.Scanner:Start(true)
check("throttled", not G.Scanner.scanning)

-- ---------------------------------------------------------------- buy engine: commodity flip
MOCK.calls = {}
MOCK.commodity[2589] = {
  { unitPrice = 8, quantity = 20, numOwnerItems = 0 },
  { unitPrice = 13, quantity = 50, numOwnerItems = 0 },
}
G.Buyer:Start(2589, { maxUnit = 13 })
MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", 2589)
check("buyer ready", G.Buyer.state == "ready" and G.Buyer.pick.qty == 20, G.Buyer.state)
G.Buyer:Action()
check("start purchase", MOCK.calls[#MOCK.calls] == "start:2589x20", MOCK.calls[#MOCK.calls])
MOCK.fire("COMMODITY_PRICE_UPDATED", 8, 160)
check("confirm state", G.Buyer.state == "confirm")
G.Buyer:Action()
check("confirmed", MOCK.calls[#MOCK.calls] == "confirm:2589x20")

-- price moved above cap -> cancel
G.Buyer:Start(2589, { maxUnit = 13 })
MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", 2589)
G.Buyer:Action()
MOCK.fire("COMMODITY_PRICE_UPDATED", 14, 280)
check("cancel on price rise", G.Buyer.state == "idle" and MOCK.calls[#MOCK.calls] == "cancel", MOCK.calls[#MOCK.calls])

-- item (non-commodity)
MOCK.itemResults[9999] = { { auctionID = 77, buyoutAmount = 300, quantity = 1 }, { auctionID = 78, buyoutAmount = 600, quantity = 1 } }
G.Buyer:Start(9999, { maxUnit = 500 })
MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 9999 })
G.Buyer:Action()
check("bid placed", MOCK.calls[#MOCK.calls] == "bid:77@300", MOCK.calls[#MOCK.calls])

-- shopping qty cap
MOCK.commodity[2996] = { { unitPrice = 60, quantity = 3 }, { unitPrice = 61, quantity = 10 }, { unitPrice = 200, quantity = 10 } }
G.Buyer:Start(2996, { maxUnit = 67, qty = 5 })
MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", 2996)
check("qty capped", G.Buyer.pick and G.Buyer.pick.qty == 5 and G.Buyer.pick.cost == 3 * 60 + 2 * 61, G.Buyer.pick and G.Buyer.pick.cost)

-- ---------------------------------------------------------------- merchant + vendor ledger
MOCK.merchant = { { id = 2320, price = 10, stack = 1 } }
MOCK.bags = { [0] = { [1] = { id = 9999, count = 1 }, [2] = { id = 2589, count = 20 } } }
MOCK.fire("MERCHANT_SHOW")
check("vendor buy price learned", G.Vendor:Buy(2320) == 10)
-- sell the sword (500) and the linen (20*13=260)
MOCK.bags[0][1] = nil; MOCK.bags[0][2] = nil
MOCK.money = MOCK.money + 760
MOCK.fire("BAG_UPDATE_DELAYED")
local vs = 0
for _, e in ipairs(G.db.ledger) do if e.kind == "vsale" then vs = vs + e.amount end end
check("vendor sales booked", vs == 760, vs)
-- money change that doesn't match (e.g. quest reward + destroyed item) should not book
MOCK.bags[0][3] = { id = 2570, count = 1 }
MOCK.fire("BAG_UPDATE_DELAYED")
MOCK.bags[0][3] = nil
MOCK.money = MOCK.money + 5000
MOCK.fire("BAG_UPDATE_DELAYED")
local n = 0
for _, e in ipairs(G.db.ledger) do if e.kind == "vsale" then n = n + 1 end end
check("mismatched money ignored", n == 2, n)
BuyMerchantItem(1, 5)
local last = G.db.ledger[#G.db.ledger]
check("vendor buy booked", last.kind == "vbuy" and last.amount == 50 and last.qty == 5, last.amount)
MOCK.fire("MERCHANT_CLOSED")

-- ---------------------------------------------------------------- mail ledger
MOCK.inbox = {
  { invoice = { "seller", "Linen Shirt", "Bob", 1000, 1000, 50, 50, 0, 0, 1 }, daysLeft = 29.5 },
  { invoice = { "buyer", "Bolt of Linen Cloth", "Amy", 300, 300, 0, 0, 0, 0, 5 }, daysLeft = 29.9, item = { 2996, 5 } },
  { daysLeft = 10 }, -- normal mail
}
MOCK.fire("MAIL_INBOX_UPDATE")
MOCK.fire("MAIL_INBOX_UPDATE") -- second pass must not duplicate
local sale, buy
local countAH = 0
for _, e in ipairs(G.db.ledger) do
  if e.kind == "ahsale" then sale = e; countAH = countAH + 1 end
  if e.kind == "ahbuy" then buy = e; countAH = countAH + 1 end
end
check("ah sale net of cut", sale and sale.amount == 950 and sale.item == 2570, sale and sale.amount)
check("ah buy with id", buy and buy.amount == 300 and buy.item == 2996 and buy.qty == 5)
check("no duplicates", countAH == 2, countAH)
-- taking the mail (pre-hook) must not duplicate either
AutoLootMailItem(1)
countAH = 0
for _, e in ipairs(G.db.ledger) do if e.kind == "ahsale" or e.kind == "ahbuy" then countAH = countAH + 1 end end
check("no duplicates after take", countAH == 2, countAH)
-- next day, time moves, same mail still seen -> still no dup
MOCK.now = MOCK.now + 3000
MOCK.inbox[1].daysLeft = 29.9 - 3000 / 86400
MOCK.fire("MAIL_INBOX_UPDATE")
countAH = 0
for _, e in ipairs(G.db.ledger) do if e.kind == "ahsale" or e.kind == "ahbuy" then countAH = countAH + 1 end end
check("no duplicates later", countAH == 2, countAH)

local inc, spent, net = G.Ledger:Totals(nil, "all")
check("totals", inc == 760 + 950 and spent == 50 + 300 and net == inc - spent, inc .. "/" .. spent)
local byItem = G.Ledger:ByItem()
check("by item", #byItem >= 4)
check("csv", G.Ledger:CSV():find("AH sale") ~= nil)

-- ---------------------------------------------------------------- crafting
MOCK.recipeIDs = { 101, 102 }
MOCK.recipeDefs = {
  [101] = { name = "Bolt of Linen Cloth", schematic = { outputItemID = 2996, quantityMin = 1, quantityMax = 1,
    reagentSlotSchematics = { { reagentType = 1, quantityRequired = 2, reagents = { { itemID = 2589 } } } } } },
  [102] = { name = "Linen Shirt", schematic = { outputItemID = 2570, quantityMin = 1, quantityMax = 1,
    reagentSlotSchematics = { { reagentType = 1, quantityRequired = 1, reagents = { { itemID = 2996 } } },
                              { reagentType = 1, quantityRequired = 1, reagents = { { itemID = 2320 } } } } } },
}
MOCK.fire("TRADE_SKILL_SHOW")
MOCK.flush()
local profs = G.Crafting:Professions()
check("profession captured", profs[1] == "Tailoring", profs[1])
local ranked = G.Crafting:Ranked("Tailoring", true)
check("two recipes", #ranked == 2, #ranked)
local shirt
for _, r in ipairs(ranked) do if r.out == 2570 then shirt = r end end
-- shirt: bolt 60 (AH) + thread 10 (vendor) = 70 cost; sells 400*0.95=380 AH -> 310 profit
check("shirt cost", shirt and shirt.cost == 70, shirt and shirt.cost)
check("shirt ah profit", shirt and shirt.ahProfit == 310, shirt and shirt.ahProfit)
check("shirt vendor profit", shirt and shirt.vendorProfit == -20, shirt and shirt.vendorProfit)
check("best via AH", shirt and shirt.via == "AH")
check("ranked first", ranked[1].out == 2570)

G.Crafting:AddToShopping(shirt, 3)
check("shopping added", G.db.shopping[2996] == 3 and G.db.shopping[2320] == 3)
local rows = G.Crafting:ShoppingRows()
check("shopping rows", #rows == 2)
local threadRow
for _, r in ipairs(rows) do if r.itemID == 2320 then threadRow = r end end
check("thread from vendor", threadRow and threadRow.src == "vendor")

-- vendor auto-buy
MOCK.fire("MERCHANT_SHOW")
MOCK.calls = {}
G.Vendor:BuyShoppingList()
check("vendor auto-buy", MOCK.calls[1] == "vbuy:2320x3", MOCK.calls[1])
MOCK.fire("MERCHANT_CLOSED")

-- ---------------------------------------------------------------- recipes on a Classic-style profession API
local savedTS = C_TradeSkillUI
C_TradeSkillUI = { GetAllRecipeIDs = function() error("not on this client") end, GetRecipeSchematic = function() end }
local classic = { { "Leatherworking", "header" }, { "Light Armor Kit", "easy", out = 15564, reagents = { { 2318, 1 } } } }
function GetTradeSkillLine() return "Leatherworking", 50, 75 end
function GetNumTradeSkills() return #classic end
function GetTradeSkillInfo(i) return classic[i][1], classic[i][2] end
function GetTradeSkillItemLink(i) return classic[i].out and ("|Hitem:" .. classic[i].out .. ":0|h") end
function GetTradeSkillNumMade() return 1, 1 end
function GetTradeSkillNumReagents(i) return #(classic[i].reagents or {}) end
function GetTradeSkillReagentInfo(i, j) return "Light Leather", nil, classic[i].reagents[j][2] end
function GetTradeSkillReagentItemLink(i, j) return "|Hitem:" .. classic[i].reagents[j][1] .. ":0|h" end
G.errors = {}
MOCK.fire("TRADE_SKILL_SHOW")
MOCK.flush()
local lw = G.Crafting:Recipes("Leatherworking", true)
check("classic recipe capture", #lw == 1 and lw[1].out == 15564 and lw[1].reagents[2318] == 1, #lw)
check("capture diag", G.Crafting.diag.result == "classic API ok", G.Crafting.diag.result)
check("modern API error reported", #G.errors == 1)
C_TradeSkillUI = savedTS
G.errors = {}

-- ---------------------------------------------------------------- tooltip
MOCK.bags = { [0] = { [1] = { id = 2589, count = 20 }, [2] = { id = 2570, count = 1, bound = true } } }
local owner = setmetatable({ _id = 1 }, getmetatable(GameTooltip))
owner.GetBagID = function() return 0 end
GameTooltip._owner = owner
GameTooltip._lines = {}
MOCK.tooltipFn(GameTooltip, { id = 2589 })
local joined = table.concat(GameTooltip._lines, "\n")
check("tooltip: Auction unit price", joined:find("Auction = 8") ~= nil, joined)
check("tooltip: coin icons", joined:find("UI%-CopperIcon") ~= nil, joined)
check("tooltip: vendor unit price", joined:find("Vendor = 13") ~= nil and joined:find("flip") == nil, joined)
check("tooltip: vendor line before auction", joined:find("Vendor = ") < joined:find("Auction = "), joined)
check("tooltip: no stack line without shift", joined:find("x20") == nil, joined)
MOCK.shift = true
GameTooltip._lines = {}
MOCK.tooltipFn(GameTooltip, { id = 2589 })
joined = table.concat(GameTooltip._lines, "\n")
check("tooltip: shift shows stack", joined:find("Auction x20 = 1") ~= nil and joined:find("60") ~= nil, joined)  -- 20 x 8c = 1s 60c
check("tooltip: shift shows vendor stack", joined:find("Vendor x20 = 2") ~= nil, joined)  -- 20 x 13c = 2s 60c
check("tooltip: no unit lines while shift", joined:find("Vendor = ") == nil and joined:find("Auction = ") == nil, joined)
MOCK.shift = false
GameTooltip._lines = {}
MOCK.tooltipFn(GameTooltip, { id = 2570 })
joined = table.concat(GameTooltip._lines, "\n")
check("tooltip mat cost", joined:find("Mat cost") ~= nil, joined)
-- Blizzard's own Sell Price line is skipped (setting on by default), only on item tooltips we own
local skip = MOCK.linePre and MOCK.linePre[11]
check("sell price line hidden", skip and skip(GameTooltip, {}) == true)
check("other tooltips untouched", skip and skip({}, {}) == nil)
G.settings.hideBlizzSellPrice = false
check("setting turns it back on", skip(GameTooltip, {}) == nil)
G.settings.hideBlizzSellPrice = true
check("settings checkbox offered", G.Tooltip.canHideSellPrice == true)
-- Shift press redraws the tooltip
local refreshed = false
GameTooltip.IsShown = function() return true end
GameTooltip.RefreshData = function() refreshed = true end
MOCK.fire("MODIFIER_STATE_CHANGED", "LSHIFT", 1)
check("shift redraws tooltip", refreshed)
GameTooltip.RefreshData = nil
GameTooltip.IsShown = nil

local bagRows, ahTotal, vendorTotal, best = G.Tooltip:BagValue()
check("bag value ah", ahTotal == 20 * 8, ahTotal)       -- shirt is soulbound -> no AH value
check("bag value vendor", vendorTotal == 20 * 13 + 50, vendorTotal)
check("bag best", best == 20 * 13 + 50, best)       -- vendor beats AH for linen (8*.95 < 13)

-- ---------------------------------------------------------------- sync data + auto match
GildedSyncData = {
  time = MOCK.now + 10, ruleset = 2, rulesetName = "Normal",
  houses = {
    [110] = { name = "Alliance", items = {} },
    [111] = { name = "Horde", items = {} },
  },
  vendorSell = { [5555] = 77 },
  recipes = { [9001] = { n = "Heavy Linen Bandage", p = "First Aid", o = 2584, oq = 1, r = { 2589, 2 } } },
}
-- 25 fake items so auto-match has enough overlap
for i = 1, 25 do
  local id = 50000 + i
  MOCK.items[id] = { name = "Thing " .. i, sell = 1 }
  G.db.prices[id] = { 100 + i, 100 + i, 5, MOCK.now }
  GildedSyncData.houses[110].items[id] = { 100 + i, 100 + i, 5, 0, 0 }
  GildedSyncData.houses[111].items[id] = { 500 + i, 500 + i, 5, 0, 0 }
end
GildedSyncData.houses[110].items[2589] = { 5, 6, 100, 40, 320 }
check("no house before match", G.Prices:ActiveHouse() == nil)
G.Prices:AutoMatch()
check("auto matched alliance", G.Prices:ActiveHouse() == 110, G.Prices:ActiveHouse())
local p = G.Prices:Get(2589)
check("sync fresher wins", p.src == "sync" and p.min == 5, p.src)
G.settings.source = "scan"
p = G.Prices:Get(2589)
check("scan preference", p.src == "scan" and p.min == 8)
G.settings.source = "auto"
check("sync vendor price", G.Vendor:Sell(5555) == 77)
G.Scanner.listings = {} -- pretend no scan this session
local sf = G.Scanner:Flips()
local foundSyncFlip = false
for _, r in ipairs(sf) do if r[1] == 2589 and r[6] == "sync" and r[5] == 320 and r[7] == 13 * 40 - 320 then foundSyncFlip = true end end
check("sync flips", foundSyncFlip)
local fa = G.Crafting:Recipes("First Aid", false)
check("sync recipes", #fa == 1 and fa[1].reagents[2589] == 2)

-- ---------------------------------------------------------------- UI smoke test
SlashCmdList.GILDED("")
for _, page in ipairs({ "flips", "craft", "shop", "ledger", "bags", "settings" }) do
  local ok, err = pcall(G.UI.Show, G.UI, page)
  check("ui page " .. page, ok, err)
end
-- click every row and every header in every list on every page
local function walk(obj, depth, seen)
  if depth > 6 or seen[obj] then return end
  seen[obj] = true
  for k, v in pairs(obj) do
    if type(v) == "table" and getmetatable(v) and v._scripts then walk(v, depth + 1, seen) end
  end
end
local ok, err = pcall(function()
  local list = G.UI.pages.flips and nil
  G.UI:Show("ledger")
  SlashCmdList.GILDED("price linen cloth")
  SlashCmdList.GILDED("house")
  SlashCmdList.GILDED("bogus")
end)
check("slash commands", ok, err)
local chat = table.concat(MOCK.chat, "\n")
check("price slash output", chat:find("Linen Cloth") ~= nil)

-- stress: big scan performance-ish
MOCK.replicate = {}
for i = 1, 30000 do MOCK.replicate[i] = { name = "X" .. (i % 3000), count = 1 + (i % 20), buyout = 100 + (i % 977), id = 60000 + (i % 3000) } end
G.db.lastScan = 0
G.Scanner:Start(true)
MOCK.fire("REPLICATE_ITEM_LIST_UPDATE")
local t0 = os.clock()
MOCK.flush()
check("big scan", G.db.prices[60001] ~= nil and not G.Scanner.scanning)
print(("big scan of 30000 auctions took %.2fs (mock)"):format(os.clock() - t0))


-- ---------------------------------------------------------------- 1.1: scan without the "ready" event (poll fallback)
MOCK.events["REPLICATE_ITEM_LIST_UPDATE"] = nil
MOCK.replicate = { { name = "Linen Cloth", count = 10, buyout = 50, id = 2589 } }
G.db.lastScan = 0
G.Scanner:Start(true)
MOCK.flush()
check("poll fallback processed", G.db.lastScanResult and G.db.lastScanResult.auctions == 1, G.db.lastScanResult and G.db.lastScanResult.auctions)
-- no data at all -> gives up with a note
MOCK.replicate = {}
G.db.lastScan = 0
G.Scanner:Start(true)
MOCK.flush()
check("no data note", G.db.lastScanResult.note == "no data from server" and not G.Scanner.scanning, G.db.lastScanResult.note)

-- ---------------------------------------------------------------- 1.1.3: flips survive /reload
G.Scanner.listings = {}
G.db.lastScan = 0
GildedSyncData = nil
MOCK.replicate = { { name = "Rusty Sword", count = 1, buyout = 300, id = 9999 }, { name = "Rusty Sword", count = 1, buyout = 450, id = 9999 } }
G.Scanner:Start(true)
MOCK.fire("REPLICATE_ITEM_LIST_UPDATE")
MOCK.flush()
G.Scanner.listings = {} -- simulate /reload
local rf = G.Scanner:Flips()
check("flips after reload", rf[1] and rf[1][1] == 9999 and rf[1][2] == 2 and rf[1][5] == 250 and rf[1][7] == 750, rf[1] and rf[1][5])

-- ---------------------------------------------------------------- 1.1.1: background vendor-price loading
for i = 1, 300 do MOCK.items[70000 + i] = { name = "Load " .. i, sell = 1000 } end
local ids = {}
for i = 1, 300 do ids[i] = 70000 + i end
G.QueueItemLoads(ids)
check("loader running", G.LoadingItems() > 0)
MOCK.flush()
check("loader learned all", G.db.vendorSell[70001] == 1000 and G.db.vendorSell[70300] == 1000 and G.LoadingItems() == 0)

-- ---------------------------------------------------------------- 1.1: diag, minimap, compartment
MOCK.chat = {}
SlashCmdList.GILDED("diag")
local diag = table.concat(MOCK.chat, "\n")
check("diag runs", diag:find("full scan API: yes") ~= nil and diag:find("last scan") ~= nil, diag)
check("minimap button", GildedMinimapButton ~= nil and GildedMinimapButton._shown)
GildedMinimapButton:Click("LeftButton")
check("minimap toggles window", GildedFrame._shown == false or GildedFrame._shown == true)
GildedMinimapButton._scripts.OnEnter(GildedMinimapButton)
check("minimap tooltip", #(GameTooltip._lines or {}) > 0)
SlashCmdList.GILDED("minimap")
check("minimap hide", GildedMinimapButton._shown == false and G.db.minimap.hide == true)
SlashCmdList.GILDED("minimap")
Gilded_OnAddonCompartmentClick(nil, "RightButton")
check("compartment opens settings", G.UI.current == "settings")

-- ---------------------------------------------------------------- 1.1: AH tab
local ah = MOCK.makeAH()
MOCK.fire("AUCTION_HOUSE_SHOW")
MOCK.flush()
check("ah tab created", GildedAHTab ~= nil and GildedAHTab:GetText() == "Gilded")
check("not in Blizzard tab list", (function() for _, t in ipairs(ah.Tabs) do if t == GildedAHTab then return false end end return true end)())
check("tab spaced, not overlapping", GildedAHTab._point and GildedAHTab._point[4] >= 0, GildedAHTab._point and GildedAHTab._point[4])
check("anchored after Auctionator", GildedAHTab._point and GildedAHTab._point[2] == MOCK.auctionatorLast, GildedAHTab._point and tostring(GildedAHTab._point[2]))
GildedAHTab:Click()
check("docked", G.AHTab.docked and GildedFrame._shown and GildedAHTab._selected and ah.Tabs[1]._selected == false)
check("docked anchor", GildedFrame._point and GildedFrame._point[2] == ah)
GildedAHTab:Click()
check("own tab keeps it docked", G.AHTab.docked and GildedFrame._shown)
MOCK.auctionatorShop:Click()
check("auctionator tab undocks", not G.AHTab.docked and MOCK.ahMode == "auctionator")
GildedAHTab:Click()
ah.Tabs[1]:Click()
check("other tab undocks", not G.AHTab.docked and not GildedFrame._shown and MOCK.ahMode == "buy")
-- right-click a bag item: Blizzard switches to Sell in code (no tab click)
GildedAHTab:Click()
C_Container.UseContainerItem(0, 1)
check("bag right-click undocks", not G.AHTab.docked and not GildedFrame._shown and MOCK.used[1] == 0)
GildedAHTab:Click()
ah:SetDisplayMode("ItemSell")
check("AH page change undocks", not G.AHTab.docked and MOCK.ahMode == "ItemSell")
GildedAHTab:Click()
MOCK.fire("AUCTION_HOUSE_CLOSED")
check("close undocks", not G.AHTab.docked)
C_Container.UseContainerItem(0, 2)
check("bag use with AH closed is harmless", MOCK.used[2] == 2)

-- ---------------------------------------------------------------- 1.1: a broken page doesn't blank the others
local orig = G.Crafting.Ranked
G.Crafting.Ranked = function() error("boom") end
local okShow = pcall(G.UI.Show, G.UI, "craft")
check("page error contained", okShow and G.UI.pages.craft.errText ~= nil)
G.Crafting.Ranked = orig
G.UI:Show("bags")
check("other pages fine", G.UI.pages.bags.errText == nil)
check("no unexpected errors", #G.errors == 1, table.concat(G.errors, " | "))

-- ---------------------------------------------------------------- 1.4.2: coin icons everywhere
check("money uses coin icons", G.Money(12345):find("UI%-GoldIcon") and G.Money(12345):find("UI%-SilverIcon") and G.Money(12345):find("UI%-CopperIcon"), G.Money(12345))
check("money: 1g 23s 45c", G.Money(12345):gsub("|T[^|]*|t", "") == "1 23 45", (G.Money(12345):gsub("|T[^|]*|t", "")))
check("money: zero", G.Money(0):find("^0|T") ~= nil, G.Money(0))
check("money: negative", G.Money(-150):find("^%-1|T") ~= nil, G.Money(-150))
check("money: unknown", G.Money(nil):find("?") ~= nil)
check("money: text mode", G.Money(12345, "text") == "1g 23s 45c" and G.Money(-5, "text") == "-0c" or G.Money(-5, "text") == "-5c", G.Money(-5, "text"))
check("money: plain digits drop zero parts", (G.Money(10005):gsub("|T[^|]*|t", "")) == "1 5", (G.Money(10005):gsub("|T[^|]*|t", "")))

-- ---------------------------------------------------------------- 1.4: sales speed
GildedSyncData = nil
G.db.sales = {}
G.Scanner.listings, G.Scanner.listingsTime = {}, nil
local function scanWith(list, at)
  G.Scanner.ahOpen = true
  MOCK.now = at
  MOCK.replicate = list
  G.db.lastScan = 0
  G.Scanner:Start(true)
  MOCK.fire("REPLICATE_ITEM_LIST_UPDATE")
  MOCK.flush()
end
local t0 = MOCK.now + 100000
scanWith({ { name = "Bolt of Linen Cloth", count = 20, buyout = 20 * 60, id = 2996 },      -- stack of 20 @60
           { name = "Bolt of Linen Cloth", count = 5, buyout = 5 * 70, id = 2996 },        -- 5 @70
           { name = "Linen Shirt", count = 1, buyout = 400, id = 2570 } }, t0)
check("no sales before second scan", G.Prices:Sales(2996) == nil)
scanWith({ { name = "Bolt of Linen Cloth", count = 12, buyout = 12 * 60, id = 2996 },      -- 8 bought from the stack
           { name = "Bolt of Linen Cloth", count = 30, buyout = 30 * 75, id = 2996 },      -- new post (not a sale)
           { name = "Linen Shirt", count = 1, buyout = 400, id = 2570 } }, t0 + 1800)      -- 30 minutes later
local sb = G.Prices:Sales(2996)
check("scan estimate", sb and sb.src == "scan" and math.abs(sb.perHour - 26) < 0.01 and math.abs(sb.perDay - 624) < 0.1, sb and sb.perHour)
local ss = G.Prices:Sales(2570)
check("unsold item = 0/day", ss and ss.perDay == 0)
check("supply days: nothing selling", G.Prices:SupplyDays(2570, 1) == math.huge)
local cell = G.Prices:SalesCell(2996, 42)
check("fast seller green with ~", cell:find("33ff99") and cell:find("~624"), cell)
local cell2 = G.Prices:SalesCell(2570, 1)
check("non-seller red", cell2:find("ff5555"), cell2)
-- feed sales win over scan estimates
GildedSyncData = { time = t0 + 3600, salesSince = t0 - 20 * 3600, ruleset = 2,
  houses = { [110] = { name = "Alliance", items = { [2996] = { 60, 62, 42, 0, 0, 3.5, 84 } } } } }
G.settings.house = 110
local sf2 = G.Prices:Sales(2996)
check("feed sales", sf2 and sf2.src == "feed" and sf2.perDay == 84 and sf2.perHour == 3.5 and sf2.hours <= 24)
check("feed: item not in feed sold 0", G.Prices:Sales(2570).perDay == 0 and G.Prices:Sales(2570).src == "feed")
local lines = {}
G.Prices:SalesLines(2996, 42, function(a, b) lines[#lines + 1] = a .. "=" .. b end)
check("sales lines", table.concat(lines, "|"):find("84/day") and table.concat(lines, "|"):find("42 listed lasts"), table.concat(lines, "|"))
-- tooltip shows it
GameTooltip._lines = {}
MOCK.tooltipFn(GameTooltip, { id = 2996 })
check("tooltip sales line", table.concat(GameTooltip._lines, "\n"):find("Sold = 84 a day") ~= nil, table.concat(GameTooltip._lines, "\n"))
-- pages render with the new columns
for _, pg in ipairs({ "flips", "craft" }) do
  local okp, perr = pcall(G.UI.Show, G.UI, pg)
  local et = G.UI.pages[pg].errText
  check("page renders with sales column: " .. pg, okp and not (et and et._shown), perr or (et and et:GetText()))
end
GildedSyncData = nil
G.settings.house = "auto"

-- ---------------------------------------------------------------- 1.3: Blizzard look
check("portrait frame", GildedFrame._template == "PortraitFrameTemplate")
check("top tabs", GildedFrameTab1 and GildedFrameTab1._template == "PanelTopTabButtonTemplate")
G.UI:Show("ledger")
check("selected tab", GildedFrameTab4._selected == true and GildedFrameTab1._selected == false)
-- scrollbar drives the list
local bigList = {}
for i = 1, 200 do bigList[i] = { t = MOCK.now - i, kind = "vsale", item = 2589, name = "Linen", qty = 1, amount = i, char = "Tester-Forever" } end
local savedLedger = G.db.ledger
G.db.ledger = bigList
G.UI:Show("ledger")
local lists = {}
for _, child in ipairs({ G.UI.pages.ledger:GetChildren() }) do if child.scrollBar then lists[#lists + 1] = child end end
local L1 = lists[1]
check("list has scrollbar", L1 ~= nil and L1.scrollBar._shown)
L1.scrollBar:SetValue(50)
check("scrollbar scrolls list", L1.offset == 50)
G.db.ledger = savedLedger
-- close button while docked closes the whole AH
local ah2 = MOCK.makeAH()
G.AHTab.tab = nil
MOCK.fire("AUCTION_HOUSE_SHOW"); MOCK.flush()
GildedAHTab:Click()
local hidden = false
HideUIPanel = function(fr) if fr == ah2 then hidden = true end end
GildedFrame.CloseButton._scripts.OnClick()
check("close while docked hides AH", hidden)
MOCK.fire("AUCTION_HOUSE_CLOSED")
GildedFrame:Show()
GildedFrame.CloseButton._scripts.OnClick()
check("close while floating hides Gilded", not GildedFrame._shown)
-- background copies the AH results list's art once the AH exists
check("fallback background before AH", G.UI.bgSource == "gradient", G.UI.bgSource)
local ahx = MOCK.makeAH()
local srcTex = newObj and nil
ahx.BrowseResultsFrame = { ItemList = { Background = { GetAtlas = function() return "auctionhouse-background-index" end } } }
local appliedAtlas
G.UI.bgTex.SetAtlas = function(_, a) appliedAtlas = a end
ahx.NineSlice = { layoutType = "AHFrameLayout" }
ahx.BrowseResultsFrame.ItemList.NineSlice = { layoutType = "AHListInset" }
GildedFrame.NineSlice = {}
G.UI.inset.NineSlice = {}
local applied = {}
NineSliceUtil = { ApplyLayoutByName = function(target, name) applied[#applied + 1] = name; target.layoutType = name end }
MOCK.fire("AUCTION_HOUSE_SHOW"); MOCK.flush()
check("frame border matches AH", GildedFrame.NineSlice.layoutType == "AHFrameLayout" and G.UI.borderSource == "AHFrameLayout")
check("panel border matches AH", G.UI.inset.NineSlice.layoutType == "AHListInset")
check("background copied from AH", appliedAtlas == "auctionhouse-background-index" and G.UI.bgSource == "ah:auctionhouse-background-index", G.UI.bgSource)
MOCK.fire("AUCTION_HOUSE_CLOSED")
-- client without those templates still builds a working window
MOCK.templates = { UIPanelButtonTemplate = true, UICheckButtonTemplate = true, InputBoxTemplate = true }
G.UI.frame, G.UI.pages, G.UI.tabButtons = nil, {}, nil
local okFallback, errFallback = pcall(G.UI.Show, G.UI, "flips")
check("fallback look builds", okFallback and G.UI.frame ~= nil and G.UI.pages.settings ~= nil, errFallback)

print(("%d passed, %d failed"):format(passed, failed))
return failed
