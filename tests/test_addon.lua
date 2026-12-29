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

-- the posting calls as the addon hooked them; later tests put their own in place
local hookedPost = { item = C_AuctionHouse.PostItem, confirm = C_AuctionHouse.ConfirmPostItem, commodity = C_AuctionHouse.PostCommodity }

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
check("cheap minority cannot set market", m2 == 100000, m2)
check("expensive minority cannot set market", select(2, G.Prices.Stats({ { 100, 3 }, { 100000, 1 } })) == 100)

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
  { invoice = { "seller", "Linen Shirt", "Bob", 1000, 1000, 50, 50, 0, 0, 0, 1 }, daysLeft = 29.5 },
  { invoice = { "buyer", "Bolt of Linen Cloth", "Amy", 300, 300, 0, 0, 0, 0, 0, 5 }, daysLeft = 29.9, item = { 2996, 5 } },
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

-- ---------------------------------------------------------------- cost and profit in the profession window
do
  local form = CreateFrame("Frame", nil, UIParent)
  form.Reagents, form.OptionalReagents = CreateFrame("Frame"), CreateFrame("Frame")
  form.OptionalReagents:Hide()
  function form:Init(info)
    self.currentRecipeInfo = info
    self.recipeSchematic = info and MOCK.recipeDefs[info.recipeID].schematic
  end
  function form:GetRecipeInfo() return self.currentRecipeInfo end
  ProfessionsFrame = { CraftingPage = { SchematicForm = form } }
  MOCK.fire("ADDON_LOADED", "Blizzard_Professions")
  local CP = G.CraftPanel
  local function plain(fs) return (fs:GetText():gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")) end
  local function anchorOf(f) local a; f.SetPoint = function(_, ...) a = { ... } end; return function() return a end end
  local anchor = anchorOf(CP.frame)

  form:Init({ recipeID = 102 })
  check("panel shows craft cost", CP.frame:IsShown() and plain(CP.cost) == "To craft: " .. G.Coins(70), plain(CP.cost))
  check("panel shows AH profit", CP.profit:IsShown() and plain(CP.profit) == "Profit: " .. G.Coins(310), plain(CP.profit))
  check("panel sits under the reagents", anchor()[2] == form.Reagents and anchor()[3] == "BOTTOMLEFT")
  CP.frame._scripts.OnEnter(CP.frame)

  -- new prices redraw it; a loss has a minus sign
  local saved = G.db.prices[2570]
  G.db.prices[2570] = { 40, 40, 5, time() }
  G:Fire("PRICES_UPDATED")
  check("a loss is shown as one", plain(CP.profit) == "Profit: -" .. G.Coins(32), plain(CP.profit))
  G.db.prices[2570] = nil
  G:Fire("PRICES_UPDATED")
  check("no AH price for the item", plain(CP.profit) == "Profit: no auction price", plain(CP.profit))
  G.db.prices[2570] = saved

  -- makes several: the profit covers the whole craft
  local shirtDef = MOCK.recipeDefs[102].schematic
  shirtDef.quantityMin, shirtDef.quantityMax = 2, 2
  form:Init({ recipeID = 102 })
  check("profit counts everything one craft makes", plain(CP.profit) == "Profit: " .. G.Coins(690), plain(CP.profit))
  shirtDef.quantityMin, shirtDef.quantityMax = 1, 1

  -- a reagent without a price: say so instead of a cost that is too low
  MOCK.recipeDefs[103] = { schematic = { outputItemID = 2570, reagentSlotSchematics = {
    { reagentType = 1, quantityRequired = 1, reagents = { { itemID = 2996 } } },
    { reagentType = 1, quantityRequired = 1, reagents = { { itemID = 987654 } } } } } }
  form:Init({ recipeID = 103 })
  check("missing reagent price", plain(CP.cost) == "To craft: missing price" and plain(CP.profit) == "Profit: ?", plain(CP.cost) .. " / " .. plain(CP.profit))
  CP.frame._scripts.OnEnter(CP.frame)

  -- enchants make no item: cost only, beside the slot that takes the item
  MOCK.recipeDefs[104] = { schematic = { reagentSlotSchematics = { { reagentType = 1, quantityRequired = 2, reagents = { { itemID = 2996 } } } } } }
  form.enchantSlot = CreateFrame("Frame")
  form.OptionalReagents:Show()
  form:Init({ recipeID = 104 })
  check("enchant shows cost only", plain(CP.cost) == "To craft: " .. G.Coins(120) and not CP.profit:IsShown(), plain(CP.cost))
  check("enchant panel beside its slot", anchor()[2] == form.OptionalReagents and anchor()[3] == "TOPLEFT")

  form:Init(nil)
  check("nothing selected, nothing shown", not CP.frame:IsShown())
  check("panel raised no errors", #G.errors == 0, G.errors[1])
  MOCK.recipeDefs[103], MOCK.recipeDefs[104] = nil, nil
  ProfessionsFrame = nil
  CP.frame:Hide(); CP.form = nil
end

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
do -- the feed's vendor price (2g 50s) is out of date: the game says 50s. Real rows from 2026-12-29.
  local items, vs = GildedSyncData.houses[110].items, GildedSyncData.vendorSell
  local rows = {
    [273130] = { 5600, 5654, 160, 159, 3031646 }, [273131] = { 5098, 5460, 518, 512, 9540447 },
    [273125] = { 5600, 5865, 593, 592, 10907753 }, [273128] = { 6849, 6856, 198, 197, 3539342 },
    [273127] = { 6267, 6273, 480, 465, 8052292 }, [273129] = { 11800, 20451, 162, 59, 204547 },
  }
  local function listed()
    local n, negative = 0, 0
    local list, outdated = G.Scanner:Flips()
    for _, r in ipairs(list) do
      if rows[r[1]] then n = n + 1 end
      if r[7] < 0 then negative = negative + 1 end
    end
    return n, negative, outdated
  end
  for id, row in pairs(rows) do
    items[id], vs[id], G.db.vendorSell[id] = row, 25000, 25000 -- stale even on disk
    MOCK.items[id] = { name = "Component " .. id, sell = 5000 }
  end
  local n, negative = listed()
  check("unverified flips wait for game data", n == 0 and negative == 0, n)
  MOCK.flush()
  local n2, negative2, outdated = listed()
  check("outdated vendor price: flips left out", n2 == 0 and negative2 == 0 and outdated == 6, n2 .. "/" .. tostring(outdated))
  for id in pairs(rows) do vs[id] = 5000 end
  check("mismatched aggregates remain impossible even after vendor correction", listed() == 0)
  for id in pairs(rows) do items[id] = { 4500, 4500, 1, 1, 500 } end
  check("corrected price and aggregate restore real flips", listed() == 6)
  for id in pairs(rows) do items[id], vs[id], MOCK.items[id], G.db.vendorSell[id] = nil, nil, nil, nil end
end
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
-- random-enchantment variants are priced separately
do
  local bear = "|cff1eff00|Hitem:15526:0:0:0:0:0:-21:12345:60|h[Iridium Chain of the Bear]|h|r"
  local fire = "|cff1eff00|Hitem:15526:0:0:0:0:0:-14:999:60|h[Iridium Chain of Fire Protection]|h|r"
  local kb, kf = G.KeyFromLink(bear), G.KeyFromLink(fire)
  check("variant keys differ", kb ~= kf and kb ~= 15526 and G.BaseID(kb) == 15526 and G.Suffix(kb) == -21, tostring(kb))
  check("plain links keep the item ID", G.KeyFromLink("|Hitem:2589:0:0:0:0:0:0:0|h[Linen Cloth]|h") == 2589)
  check("variant link remembered", G.db.variantLinks[kb]:find("item:15526") ~= nil)
  MOCK.replicate = { { name = "Iridium Chain", count = 1, buyout = 5767, id = 15526, link = fire },
                     { name = "Iridium Chain", count = 1, buyout = 22900, id = 15526, link = bear },
                     { name = "Iridium Chain", count = 1, buyout = 23000, id = 15526, link = bear } }
  G.db.lastScan = 0
  G.Scanner:Start(true)
  MOCK.flush()
  local L = G.Scanner:CurrentListings()
  check("scan splits variants", L[kb] and #L[kb] == 2 and L[kf] and #L[kf] == 1 and L[15526] == nil)
  check("variant prices separate", G.Prices:Get(kb).min == 22900 and G.Prices:Get(kf).min == 5767)
  check("variant vendor price = base", G.Vendor:Sell(kb) == G.Vendor:Sell(15526))
  G.SendSearch(kb, {})
  check("named items are searched across all names", MOCK.calls[#MOCK.calls] == "sellsearch:15526")
  G.SendSearch(2589, {})
  check("plain items keep the normal search", MOCK.calls[#MOCK.calls] == "search:2589")
  check("result matching by link", G.ResultMatches({ itemLink = bear }, kb) and not G.ResultMatches({ itemLink = fire }, kb) and not G.ResultMatches({}, kb))
end
-- WoW: Forever: the name is a bonus ID and the suffix field is empty. The first link is from the
-- real game (build 1.60.1); the others are made from it.
do
  local real = "|cnIQ2:|Hitem:10159::::::::60:1486::1:1:12754:1:28:5248:::::|h[Mercurial Cloak of the Defender]|h|r"
  local function link(id, name, bonuses)
    return ("|cnIQ2:|Hitem:%d::::::::60:1486::1:%s:1:28:5248:::::|h[%s]|h|r"):format(id, bonuses, name)
  end
  MOCK.items[10159] = { name = "Mercurial Cloak", sell = 5000, stack = 1, quality = 2 }
  MOCK.items[10160] = { name = "Sword of Omens", sell = 5000, stack = 1, quality = 2 }
  G.ItemInfo(10159)
  -- before anything is learned
  check("bonus that isn't a name: plain item", G.KeyFromLink(link(10160, "Sword of Omens", "1:777")) == 10160)
  check("no bonus: plain item", G.KeyFromLink("|Hitem:10159::::::::60:1486::1::1:28:5248:::::|h[Mercurial Cloak]|h") == 10159)
  local k = G.KeyFromLink(real)
  check("real Forever link: name read from the bonus ID", G.BaseID(k) == 10159 and G.Suffix(k) == 12754, k)
  G.Names.Learn(k, real)
  check("real Forever link: of the Defender", G.Names.NameOf(k) == "of the Defender", G.Names.NameOf(k))
  check("learned name found among other bonuses", G.Suffix(G.KeyFromLink(link(10160, "Sword of Omens of the Defender", "2:777:12754"))) == 12754)
  check("learned name found without link text", G.KeyFromLink("item:10159::::::::60:1486::1:1:12754") == k)

  -- a name seen before the plain item has loaded isn't saved for good
  local early = link(10161, "Hat of Omens", "1:778")
  G.Names.Learn(G.KeyFromLink(early), early)
  check("unchecked names aren't kept", G.db.suffixNames[778] == nil)

  local knight = link(10159, "Mercurial Cloak of the Knight", "1:12755")
  local kn = G.KeyFromLink(knight)
  MOCK.replicate = { { name = "Mercurial Cloak", count = 1, buyout = 100, id = 10159, link = knight },
                     { name = "Mercurial Cloak", count = 1, buyout = 9000, id = 10159, link = real } }
  G.db.lastScan = 0
  G.Scanner:Start(true)
  MOCK.flush()
  check("scan prices Forever names apart", G.Prices:Get(k).min == 9000 and G.Prices:Get(kn).min == 100)

  -- buying: other names fill the first page, the wanted one is on the second
  local AH, pages, full = C_AuctionHouse, 0, false
  local savedFull, savedMore = AH.HasFullItemSearchResults, AH.RequestMoreItemSearchResults
  AH.HasFullItemSearchResults = function() return full end
  AH.RequestMoreItemSearchResults = function() pages = pages + 1; full = true; return true end
  local function row(id, buyout, l, suffix)
    return { auctionID = id, buyoutAmount = buyout, quantity = 1, itemLink = l, itemKey = { itemID = 10159, itemSuffix = suffix } }
  end
  local wasOpen = G.Scanner.ahOpen
  G.Scanner.ahOpen = true
  G.Buyer:Start(k, { maxUnit = 9500 })
  MOCK.itemResults[10159] = { row(1, 100, knight, 501) }
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 10159, itemSuffix = 501 })
  check("buyer ignores the AH's search for another name", G.Buyer.state == "searching" and pages == 0)
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 10159, itemSuffix = 0 })
  check("buyer asks for the next page", G.Buyer.state == "searching" and pages == 1)
  MOCK.itemResults[10159][2] = row(2, 9000, real, 502)
  MOCK.fire("ITEM_SEARCH_RESULTS_ADDED", { itemID = 10159, itemSuffix = 0 })
  check("buyer finds it there", G.Buyer.state == "ready" and G.Buyer.pick.auctionID == 2)
  G.Buyer:Cancel()
  full = false
  G.Buyer:Start(kn, { maxUnit = 50 })
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 10159, itemSuffix = 0 })
  check("no more pages once past the cap", G.Buyer.state == "idle" and pages == 1)

  -- picked in Blizzard's window: the AH's own number for the name isn't the bonus ID
  local plain, unknown = G.KeyFromItemKey({ itemID = 10159, itemSuffix = 502 })
  check("unknown AH number: plain item for now", plain == 10159 and unknown == true)
  G.ItemView:Open(plain, { source = "ah", noSearch = true })
  G.ItemView.unnamed = 502
  MOCK.itemResults[10159] = { row(2, 9000, real, 502) }
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 10159, itemSuffix = 502 })
  check("item window switches to the name", G.ItemView.itemID == k and #G.ItemView.live.rows == 1, G.ItemView.itemID)
  check("AH number remembered", G.KeyFromItemKey({ itemID = 10159, itemSuffix = 502 }) == k)
  G.Scanner.ahOpen = wasOpen
  G.ItemView.itemID = nil

  -- the resale check reads Forever names too, and stops paging once prices pass the resale
  local B, base = G.Buyer, { itemID = 10159, itemSuffix = 0 }
  G.Scanner.ahOpen = true
  local function buy(...)
    B:Cancel(); full, pages = false, 0
    MOCK.itemResults[10159] = { ... }
    B:Start(k, { maxUnit = 9500, qty = 1, deal = { resale = 20000, known = { 9000 } } })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", base)
  end
  buy(row(1, 100, knight, 501), row(2, 9000, real, 502), row(3, 25000, knight, 501))
  check("Forever: another name isn't competition", B.state == "ready" and B.actionLabel == "Buy" and pages == 0, B.text)
  buy(row(1, 100, knight, 501), row(2, 9000, real, 502))
  check("Forever: reads on below the resale price", B.state == "checking" and pages == 1, B.state)
  MOCK.itemResults[10159][3] = row(4, 9100, real, 502)
  MOCK.fire("ITEM_SEARCH_RESULTS_ADDED", base)
  check("Forever: new copy of the same name warns", B.state == "ready" and B.text:find("No longer pays") and B.check.result.rival == 9100, B.text)
  buy(row(2, 9000, real, 502), row(5, 9100, nil, 502), row(3, 25000, knight, 501))
  check("Forever: a row without a link is only unsure", B.actionLabel == "Buy" and B.text:find("couldn't check every listing"), B.text)
  B:Cancel()
  G.Scanner.ahOpen = wasOpen
  AH.HasFullItemSearchResults, AH.RequestMoreItemSearchResults, MOCK.itemResults = savedFull, savedMore, {}
  -- leave nothing behind for the tests that count listings
  for _, t in ipairs({ G.db.prices, G.db.history, G.db.cheap }) do t[k], t[kn] = nil, nil end
  G.db.suffixNames = nil
end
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
-- older app: sales columns present but no salesSince
GildedSyncData.salesSince = nil
local old1 = G.Prices:Sales(2996)
check("feed sales without salesSince (older app)", old1 and old1.src == "feed" and old1.perDay == 84, old1 and old1.src)
GildedSyncData.time = GildedSyncData.time + 1
GildedSyncData.houses[110].items[2996] = { 60, 62, 42, 0, 0 } -- no sales columns at all
local old2 = G.Prices:Sales(2996)
check("no sales columns -> not feed", not old2 or old2.src ~= "feed", old2 and old2.src)
GildedSyncData.time = GildedSyncData.time + 1
GildedSyncData.houses[110].items[2996] = { 60, 62, 42, 0, 0, 0, 0 } -- columns, but all zero
local old3 = G.Prices:Sales(2996)
check("all-zero sales columns = no data yet", not old3 or old3.src ~= "feed", old3 and old3.src)
GildedSyncData.houses[110].items[2996] = { 60, 62, 42, 0, 0, 3.5, 84 }
GildedSyncData.salesSince = t0 - 20 * 3600
local lines = {}
G.Prices:SalesLines(2996, 42, function(a, b) lines[#lines + 1] = a .. "=" .. b end)
check("sales lines", table.concat(lines, "|"):find("84/day") and table.concat(lines, "|"):find("42 listed lasts"), table.concat(lines, "|"))
-- tooltip shows it
GameTooltip._lines = {}
MOCK.tooltipFn(GameTooltip, { id = 2996 })
check("tooltip sales line", table.concat(GameTooltip._lines, "\n"):find("Sold (est.) = 84 a day", 1, true) ~= nil, table.concat(GameTooltip._lines, "\n"))
-- pages render with the new columns
for _, pg in ipairs({ "flips", "craft" }) do
  local okp, perr = pcall(G.UI.Show, G.UI, pg)
  local et = G.UI.pages[pg].errText
  check("page renders with sales column: " .. pg, okp and not (et and et._shown), perr or (et and et:GetText()))
end
GildedSyncData = nil
G.settings.house = "auto"

-- ---------------------------------------------------------------- 1.6.1: vendor flip hide list
MOCK.items[5530] = { name = "Blinding Powder", sell = 125 }
MOCK.items[9998] = { name = "Old Mace", sell = 500 }
G.Vendor:LearnSell(5530, 125)
G.Vendor:LearnSell(9998, 500)
G.Scanner.listings = { [5530] = { { 100, 420 } }, [9998] = { { 300, 2 } } }
G.Scanner.listingsTime = MOCK.now
G.settings.source = "scan"
local function flipIDs() local t = {} for _, r in ipairs(G.Scanner:Flips()) do t[r[1]] = true end return t end
local ids = flipIDs()
check("Blinding Powder hidden by default", not ids[5530] and ids[9998])
G.Scanner:HideFlip(9998, true)
check("right-click hides an item", not flipIDs()[9998])
G.Scanner:UnhideAllFlips()
ids = flipIDs()
check("show hidden brings them back (incl. Blinding Powder)", ids[9998] and ids[5530])
G.Scanner:HideFlip(5530, true)
check("can hide Blinding Powder again", not flipIDs()[5530])
G.settings.source = "auto"
G.Scanner.listings = {}

-- ---------------------------------------------------------------- 1.6: AH flips (realistic) + filters
GildedSyncData = nil
G.settings.house = "auto"
G.cdb.matchedHouse = nil
G.settings.minFlipProfit = 1
local F = G.settings.ahf
check("filter defaults", F.disc == 0.30 and F.minSales == 1 and F.maxDays == 3 and F.minDays == 3 and F.steady == true)
local function resetF() F.disc, F.maxPrice, F.minSales, F.maxDays, F.minDays, F.steady, F.minTotal = 0.30, 0, 0, 0, 3, true, 0 end
resetF()
local today = G.Day()
MOCK.items[4306] = { name = "Silk Cloth", sell = 2 }
G.db.history[4306] = { [today - 3] = { 95, 100 }, [today - 2] = { 98, 102 }, [today - 1] = { 90, 98 }, [today] = { 40, 50 } }
local ref, refSrc, days, swing = G.Prices:Reference(4306)
check("usual price ignores today", ref == 100 and refSrc == "history" and days == 3 and swing < 1.1, ref)
G.Scanner.listings = { [4306] = { { 40, 5 }, { 65, 10 }, { 71, 3 }, { 100, 50 } } }
G.Scanner.listingsTime = MOCK.now
local function find(list, id) for _, r in ipairs(list) do if r[1] == id then return r end end end
-- deals <= 70; next real listing is 71 -> resell at 70 (not the old 100); after 5% cut 66.5
local silk = find(G.Scanner:AHFlips(), 4306)
check("resell capped by competition", silk and silk[4] == 70 and silk[12] == 71 and silk[11] == 100, silk and silk[4])
check("profit uses the capped price", silk and silk[2] == 15 and math.abs(silk[5] - (26.5 * 5 + 1.5 * 10)) < 0.01, silk and silk[5])
F.disc = 0.50
local silk2 = find(G.Scanner:AHFlips(), 4306)
check("stricter deal %", silk2 and silk2[2] == 5 and silk2[4] == 64, silk2 and silk2[4])
resetF()
F.maxPrice = 50
local silk3 = find(G.Scanner:AHFlips(), 4306)
check("max price filter", silk3 and silk3[2] == 5 and silk3[3] == 40, silk3 and silk3[2])
F.minTotal = 10000
local _, whySmall = G.Scanner:AHFlips()
check("flips under 1g total hidden", find(G.Scanner:AHFlips(), 4306) == nil and whySmall.small == 1)
F.minTotal = 100
check("flips over the minimum shown", find(G.Scanner:AHFlips(), 4306) ~= nil)
resetF()
F.minDays = 7
check("history filter", find(G.Scanner:AHFlips(), 4306) == nil)
resetF()
G.db.history[4306][today - 4] = { 300, 400 } -- one wild day: ignored
check("one spike day doesn't count as unsteady", find(G.Scanner:AHFlips(), 4306) ~= nil)
local savedH = G.db.history[4306]
G.db.history[4306] = { [today - 1] = { 100, 100 }, [today - 2] = { 300, 300 }, [today - 3] = { 90, 90 },
                       [today - 4] = { 320, 320 }, [today - 5] = { 100, 110 }, [today - 6] = { 280, 280 } }
check("steady filter hides swingy prices", find(G.Scanner:AHFlips(), 4306) == nil)
G.db.history[4306] = savedH
-- the whole market moved down (Flask of Supreme Power: ~35g for weeks, 25g everywhere today)
local savedP = G.db.prices[4306]
G.db.prices[4306] = { 40, 52, 200, time() }       -- market value fell to 52 vs usual 100
local _, whyDrop = G.Scanner:AHFlips()
check("falling market isn't a flip", find(G.Scanner:AHFlips(), 4306) == nil and whyDrop.dropping == 1)
G.db.prices[4306] = { 40, 95, 30, time() }        -- market fine, but the cheap stock is most of what's listed
check("cheap stock dumped = falling", find(G.Scanner:AHFlips(), 4306) == nil)
G.db.prices[4306] = { 40, 95, 400, time() }       -- a few cheap ones under a big normal-priced wall
check("real flip still shows", find(G.Scanner:AHFlips(), 4306) ~= nil)
F.steady = false
G.db.prices[4306] = { 40, 52, 200, time() }
check("Steady off shows falling items", find(G.Scanner:AHFlips(), 4306) ~= nil)
F.steady = true
G.db.prices[4306] = savedP
F.steady = false
check("steady off shows it", find(G.Scanner:AHFlips(), 4306) ~= nil)
G.db.history[4306][today - 4] = nil
resetF()
F.minSales = 1
check("sales filter hides unknown sellers", find(G.Scanner:AHFlips(), 4306) == nil)
G.db.sales[4306] = { { MOCK.now, 6, 3600 } } -- 6/hour = 144/day
local silk4 = find(G.Scanner:AHFlips(), 4306)
check("sales filter passes fast sellers", silk4 ~= nil and math.abs(silk4[14] - 144) < 0.01, silk4 and silk4[14])
F.maxDays = 3
check("resell-in filter keeps quick ones", find(G.Scanner:AHFlips(), 4306) ~= nil and math.abs(find(G.Scanner:AHFlips(), 4306)[13] - 15 / 144) < 0.001)
G.db.sales[4306] = { { MOCK.now, 1, 86400 } } -- 1/day -> 15 days to resell
check("resell-in filter hides slow ones", find(G.Scanner:AHFlips(), 4306) == nil)
G.db.sales[4306] = nil
resetF()
-- no competition above the deals: resell at the usual price
G.Scanner.listings = { [4306] = { { 40, 5 } } }
local silk5 = find(G.Scanner:AHFlips(), 4306)
check("no competition -> usual price", silk5 and silk5[4] == 100 and silk5[12] == nil, silk5 and silk5[4])
G.Scanner.listings = { [4306] = { { 40, 5 }, { 65, 10 }, { 71, 3 }, { 100, 50 } } }
-- an empty list says why
F.minSales = 1
local none, why = G.Scanner:AHFlips()
check("filters report what they hide", #none == 0 and why.nosales == 1, why and why.nosales)
G.UI:Show("ahflips")
local sumText = ""
for _, r in ipairs({ G.UI.pages.ahflips:GetRegions() }) do end
check("empty tip shown", G.UI.pages.ahflips.emptyTip and G.UI.pages.ahflips.emptyTip._shown and G.UI.pages.ahflips.emptyTip:GetText():find("Gilded app"))
_G.GildedSyncData = { time = time() - 3 * 86400, houses = {} }
G.UI.pages.ahflips:Refresh()
check("stale feed called out", G.UI.pages.ahflips.emptyTip:GetText():find("last updated 3d ago"), G.UI.pages.ahflips.emptyTip:GetText())
_G.GildedSyncData = { time = time(), houses = {} }
G.UI.pages.ahflips:Refresh()
check("fresh feed: scan tip", G.UI.pages.ahflips.emptyTip:GetText():find("Sales speed"))
_G.GildedSyncData = nil
F.minDays = 7
local _, why2 = G.Scanner:AHFlips()
check("history reason counted first", why2.history == 1 and why2.nosales == 0)
resetF()

-- page: filter bar + click opens the item window; alt+click buys
G.Scanner.ahOpen = true
G.UI:Show("ahflips")
local pageList
for _, child in ipairs({ G.UI.pages.ahflips:GetChildren() }) do if child.data then pageList = child end end
check("AH flips page renders", pageList ~= nil and #pageList.data > 0 and not (G.UI.pages.ahflips.errText and G.UI.pages.ahflips.errText._shown))
local row = find(pageList.data, 4306)
local opened
local savedOpen = G.ItemView.Open
G.ItemView.Open = function(self, id, ctx) opened = { id, ctx } end
for _, rb in ipairs(pageList.rows) do if rb.data == row then rb:Click("LeftButton") end end
G.ItemView.Open = savedOpen
check("click opens item window with deal price", opened and opened[1] == 4306 and opened[2].dealMax == 70 and opened[2].resale == 70)
local savedStart = G.Buyer.Start
local startArgs
G.Buyer.Start = function(self, id, opts) startArgs = { id, opts } end
MOCK.alt = true
for _, rb in ipairs(pageList.rows) do if rb.data == row then rb:Click("LeftButton") end end
MOCK.alt = false
G.Buyer.Start = savedStart
check("alt+click buys deals only", startArgs and startArgs[2].maxUnit == 71 and startArgs[2].qty == 15)

-- ---------------------------------------------------------------- 1.6: daily candles
G.Prices:Observe(4306, 50, 60, 30, MOCK.now)
G.Prices:Observe(4306, 45, 58, 25, MOCK.now + 60)
G.Prices:Observe(4306, 55, 62, 20, MOCK.now + 120)
local c = G.db.history[4306][G.Day(MOCK.now)]
check("candle low/high/open/close", c[1] == 40 and c[4] == 55 and c[5] >= 55 and c[6] == 20 and c[2] == 60, table.concat({ c[1], c[3] or -1, c[4], c[5], c[6] }, ","))
local cs = G.Prices:Candles(4306, 7)
check("candles sorted, old entries upgraded", #cs == 4 and cs[1][1] < cs[4][1] and cs[1][4] == cs[1][2], #cs)

-- ---------------------------------------------------------------- 1.7: item page inside the main window
G.UI:Show("ahflips")
G.ItemView:Open(4306, { dealMax = 70, resale = 70, source = "ahflip" })
check("item page opens in the main window", G.UI.current == "item" and G.UI.pages.item._shown and GildedFrame._shown and G.ItemView.itemID == 4306)
check("no separate item window", _G.GildedItemFrame == nil)
check("came-from tab stays highlighted", GildedFrameTab2._selected == true)
check("header price (short form)", G.ItemView.priceText:GetText():find("Icon") ~= nil, G.ItemView.priceText:GetText())
check("stats filled", G.ItemView.stats[1]:GetText():find("Icon") ~= nil and G.ItemView.stats[4]:GetText() ~= "")
check("chart drawn", G.ItemView.drawn and #G.ItemView.drawn.candles >= 3 and G.ItemView.texPool.used > 10, G.ItemView.texPool.used)
check("listings from scan", #G.ItemView.list.data == 4 and G.ItemView.listSource:GetText():find("scan"), tostring(G.ItemView.listSource:GetText()))
check("range toggles", G.ItemView.rangeButtons[14].line._shown and not G.ItemView.rangeButtons[7].line._shown)
-- deal rows are tinted, not given an extra column
local tr = G.ItemView.list.rowTint({ unit = 50 })
local tn = G.ItemView.list.rowTint({ unit = 99 })
check("deal rows tinted", tr ~= nil and tn == nil)
-- live commodity results replace the scan rows
MOCK.commodity[4306] = { { unitPrice = 41, quantity = 2, numOwnerItems = 0, timeLeftSeconds = 7200 },
                         { unitPrice = 66, quantity = 4, numOwnerItems = 4 }, { unitPrice = 69, quantity = 6, numOwnerItems = 0 } }
MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", 4306)
check("live listings", #G.ItemView.list.data == 3 and G.ItemView.listSource:GetText():find("live"))
local lrow
for _, x in ipairs(G.ItemView.list.data) do if x.unit == 69 then lrow = x end end
local buyArgs
G.Buyer.Start = function(self, id, opts) buyArgs = { id, opts } end
G.ItemView:BuyRow(lrow)
check("click listing buys up to it (skipping yours)", buyArgs and buyArgs[2].maxUnit == 70 and buyArgs[2].qty == 8, buyArgs and buyArgs[2].qty)
G.Buyer.Start = savedStart
G.ItemView.rangeButtons[7]:Click()
check("range switch", G.ItemView.range == 7 and #G.ItemView.drawn.pts > 0)
check("line chart by default", G.ItemView.mode == "line" and G.ItemView.modeButtons.line.line._shown and G.ItemView.linePool.used > 0)
local lastPt = G.ItemView.drawn.pts[#G.ItemView.drawn.pts]
check("line ends at the current price today", lastPt[1] == G.Day())
G.ItemView.modeButtons.candles:Click()
check("candle mode", G.ItemView.mode == "candles" and G.settings.chartMode == "candles" and G.ItemView.texPool.used > 5)
G.ItemView.modeButtons.line:Click()
-- the price scale fits the data: every point lands inside the plot
local okY = true
for _, p in ipairs(G.ItemView.drawn.pts) do local y = G.ItemView.drawn.Y(p[2]); if y < 20 or y > G.ItemView.drawn.h - 20 then okY = false end end
local ys = {} for _, p in ipairs(G.ItemView.drawn.pts) do ys[#ys+1] = math.floor(G.ItemView.drawn.Y(p[2])) .. ":" .. p[2] end
check("points fill the chart height", okY, table.concat(ys, " "))
-- Back returns to where you came from
G.ItemView.backButton:Click()
check("Back returns to AH Flips", G.UI.current == "ahflips" and not G.UI.pages.item._shown)
-- empty history
MOCK.items[999001] = { name = "Nothing", sell = 0 }
G.UI:Show("bags")
G.ItemView:Open(999001, {})
check("empty chart message", G.ItemView.emptyText._shown and G.ItemView.emptyText:GetText():find("No price history"))
G.ItemView.backButton:Click()
check("Back returns to Bags", G.UI.current == "bags")
-- candles read like a trading chart (Flask of Supreme Power: ~34g yesterday, 25g today)
do
  local td = G.Day()
  G.db.history[13512] = { [td - 2] = { 362987, 363446 }, [td - 1] = { 339999, 345850, 354999, 344988, 354999, 184 },
                          [td] = { 249998, 251322, 249998, 249998, 249998, 325 } }
  local cs = G.Prices:Candles(13512, 7)
  local y, t = cs[2], cs[3]
  check("candle opens at the day before's close", t[4] == 344988 and y[4] == 362987, t[4])
  check("drop day is red (close under open)", t[5] < t[4])
  check("wick covers the move", t[2] <= 249998 and t[6] >= 344988)
  check("rise day is green", cs[1][5] >= cs[1][4])
  G.db.history[13512] = nil
end
-- items that don't stack: the AH's quantity isn't a stack size (Traveler's Backpack: 17g99 shown as 1g50)
do
  MOCK.items[4500] = { name = "Traveler's Backpack", sell = 8750, stack = 1 }
  MOCK.itemResults[4500] = { { buyoutAmount = 179998, quantity = 12, timeLeft = 2, auctionID = 1 },
                             { buyoutAmount = 169997, quantity = 6, timeLeft = 2, auctionID = 2 },
                             { buyoutAmount = 182500, quantity = 2, timeLeft = 1, auctionID = 3 } }
  G.UI:Show("bags")
  G.ItemView:Open(4500, {})
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 4500 })
  local lo = math.huge
  for _, r in ipairs(G.ItemView.list.data) do lo = math.min(lo, r.unit) end
  check("non-stacking listing = whole price", lo == 169997 and G.ItemView.list.data[1].qty == 1, lo)
  check("header shows the market price", G.ItemView.market and G.ItemView.market >= 169997 and G.ItemView.subText:GetText():find("Market price"))
  check("unknown stack size never looks cheaper", G.AuctionUnits(987654, 12) == 1)
  MOCK.items[4501] = { name = "Stackable", stack = 20 }
  check("stackable items divide by quantity", G.AuctionUnits(4501, 12) == 12)
  local buyArgs
  local savedB = G.Buyer.Start
  G.ItemView.backButton:Click()
  MOCK.itemResults[4500] = nil
end
-- search: find any item with a price by name, ID or link; open it; Back returns to the results
do
  local sb = G.UI.searchBox
  local function type_(text) sb:SetText(text); sb:GetScript("OnTextChanged")(sb, true); sb:GetScript("OnEnterPressed")(sb) end
  G.UI:Show("craft")
  MOCK.items[4500] = MOCK.items[4500] or { name = "Traveler's Backpack", stack = 1 }
  G.db.prices[4500] = { 169998, 170712, 53, time() - 600 }
  G.db.prices[4499] = nil
  type_("travel")
  check("typing opens search results", G.UI.current == "search" and G.UI.pages.search._shown)
  local rows = G.UI.searchList.data
  local found
  for _, r in ipairs(rows) do if r.itemID == 4500 then found = r end end
  check("search finds by partial name", found and found.min == 169998 and found.market == 170712 and found.qty == 53)
  type_("BACKPACK travel")
  check("all words, any order, any case", #G.UI.searchList.data >= 1 and G.UI.searchList.data[1].itemID == 4500)
  type_("4500")
  check("search by item ID", G.UI.searchList.data[1].itemID == 4500)
  type_("|cffffffff|Hitem:4500::::::::60|h[Traveler's Backpack]|h|r")
  check("search by pasted link", G.UI.searchList.data[1].itemID == 4500)
  type_("zzqx no such item")
  check("no matches says so", #G.UI.searchList.data == 0)
  type_("travel")
  G.ItemView:Open(4500, { source = "search" })
  check("click opens the item page", G.UI.current == "item")
  G.ItemView.backButton:Click()
  check("Back returns to the search results", G.UI.current == "search" and #G.UI.searchList.data >= 1)
  sb:GetScript("OnEscapePressed")(sb)
  check("Esc clears and returns to where you were", G.UI.current == "craft" and sb:GetText() == "")
  type_("travel")
  G.UI:Show("bags")
  check("switching tabs clears the box", sb:GetText() == "" and G.UI.current == "bags")
  -- typing alone doesn't search; Enter does
  G.UI:Show("bags")
  for _, t in ipairs({ "t", "tr", "tra", "trav" }) do sb:SetText(t); sb:GetScript("OnTextChanged")(sb, true) end
  MOCK.flush(1)
  check("typing doesn't search", G.UI.current == "bags")
  sb:GetScript("OnEnterPressed")(sb)
  check("Enter searches", G.UI.current == "search" and #G.UI.searchList.data >= 1)
  -- names are kept even when the game forgets them
  G.RememberName(777001, "Forgotten Shard", 3)
  check("remembered name survives a cache miss", select(2, G.ItemName(777001)) == "Forgotten Shard")
  G.UI:Show("bags")
end
-- history that ships with the addon: used for days this computer hasn't recorded
do
  local td, savedS, savedM = G.Day(), _G.GildedSyncData, G.cdb.matchedHouse
  local function b36(n) local d, s = "0123456789abcdefghijklmnopqrstuvwxyz", ""
    while n > 0 do local r = n % 36; s = d:sub(r + 1, r + 1) .. s; n = (n - r) / 36 end; return s end
  local function row(ago, market, low, q) return b36(td - ago) .. "." .. b36(market) .. "." .. (low and b36(low) or "") .. "." .. b36(q) end
  _G.GildedSyncData = { time = time(), houses = { [110] = { name = "A", items = { [31337] = { 95, 100, 9 } } }, [111] = { name = "B", items = { [31337] = { 5, 5, 1 } } } } }
  _G.GildedHistoryData = { houses = { [110] = { [31337] = row(3, 100, 90, 5) .. ";" .. row(2, 110, nil, 6) .. ";" .. row(1, 105, 101, 7) },
                                      [111] = { [31337] = row(1, 5, nil, 1) } } }
  G.cdb.matchedHouse = 110
  G.db.history[31337] = nil
  local usual, src, n = G.Prices:Reference(31337)
  check("shipped history gives a usual price at once", usual == 105 and src == "history" and n == 3, tostring(usual) .. " " .. tostring(n))
  local cs = G.Prices:Candles(31337, 30)
  check("shipped history on the chart", #cs == 3 and cs[1][2] == 90 and cs[2][3] == 110 and cs[3][7] == 7)
  G.db.history[31337] = { [td - 1] = { 300, 300 } }
  check("merge retains lower observed low", G.Prices:Days(31337)[td - 1][1] == 101 and G.Prices:Days(31337)[td - 2][1] == 110)
  check("shipped history isn't copied into saved data", G.db.history[31337][td - 2] == nil)
  G.db.history[31337] = nil
  G.cdb.matchedHouse = 111
  check("each auction house has its own history", G.Prices:Days(31337)[td - 1][1] == 5 and G.Prices:Days(31337)[td - 2] == nil)
  _G.GildedHistoryData, _G.GildedSyncData, G.cdb.matchedHouse = nil, savedS, savedM
end
-- which auction house: ruleset + faction from the game, one set of scan data per house
do
  local db, c, S = G.db, G.cdb, G.settings
  local saved = { sync = _G.GildedSyncData, house = c.house, matched = c.matchedHouse, listings = G.Scanner.listings }
  local keep = {}
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "syncHistoryTime", "dataHouse", "otherHouses", "scansSorted" }) do keep[k] = db[k]; db[k] = nil end
  db.prices, db.history, db.sales = {}, {}, {}
  local rules, side = {}, "Alliance"
  Enum.GameRule = { PvPRuleset = 1, RPRuleset = 2, HardcoreRuleset = 3 }
  C_GameRules = { IsGameRuleActive = function(r) return rules[r] or false end }
  UnitFactionGroup = function() return side end
  c.house, c.matchedHouse = nil, nil
  for _, t in ipairs({ { {}, "Alliance", 111 }, { {}, "Horde", 114 }, { { true }, "Alliance", 110 }, { { true }, "Horde", 113 },
                       { { [2] = true }, "Alliance", 119 }, { { true, true }, "Horde", 124 }, { {}, "Neutral", nil } }) do
    rules, side = t[1], t[2]
    check("detects house " .. tostring(t[3]), G.Prices:DetectHouse() == t[3], G.Prices:DetectHouse())
  end
  rules, side = {}, "Alliance"
  local function items(f) local o = {}; for i = 1, 40 do o[70000 + i] = { f(i), f(i), 5, 0, 0 } end; return o end
  local houses = { [110] = { name = "Alliance Auction House", items = items(function(i) return i <= 14 and 1000 or 3000 end) },
                   [111] = { name = "Alliance Auction House", items = items(function() return 1000 end) },
                   [117] = { name = "Blackwater Auction House", items = items(function() return 9000 end) } }
  _G.GildedSyncData = { time = time(), houses = houses }
  check("houses have real names", G.Prices:HouseName(110) == "PvP Alliance (#110)" and G.Prices:HouseName(117) == "PvE Blackwater (#117)", G.Prices:HouseName(110))
  check("used without a scan", G.Prices:ActiveHouse() == 111)
  _G.GildedSyncData = { time = time(), houses = { [110] = houses[110] } }
  check("never another house's prices", G.Prices:ActiveHouse() == nil and G.Prices:HouseProblem():find("PvE Alliance", 1, true) ~= nil)
  local function seen(p, n) local o = {}; for i = 1, 40 do o[70000 + i] = i <= n and p or 77777 end; return o end
  G.Prices:AutoMatch(seen(1000, 40)) -- 35% of the wrong house's prices agree by chance
  check("a chance match with the only house is ignored", c.matchedHouse == nil)
  _G.GildedSyncData = { time = time(), houses = houses }
  G.Prices:AutoMatch(seen(1000, 14)) -- both agree equally
  check("no clear lead, no match", c.matchedHouse == nil)
  -- old saved data came from the wrong house (110): put aside, not mixed in and not lost
  S.matchedHouse = 110
  db.prices[70001] = { 5, 5, 5, time() }
  db.history[70001] = { [G.Day() - 1] = { 5, 5 } }
  local bear = G.VariantKey(70001, 9)
  db.prices[bear], db.history[bear] = { 50, 50, 1, time() }, { [G.Day() - 1] = { 60, 60 } }
  G.Prices:FollowHouse()
  check("named gear is kept, history too", db.prices[bear] and db.history[bear][G.Day() - 1][1] == 60)
  check("wrong house's data put aside", db.dataHouse == 111 and db.otherHouses[110].history[70001] ~= nil and db.history[70001] == nil)
  check("but the scan itself wasn't the wrong part", db.prices[70001] and db.prices[70001][1] == 5)
  db.prices[70001] = { 1000, 1000, 1, time() - 1 }
  -- already upgraded, with the data still aside: brought back once, unless it belongs there
  local function b36(n) local d, s = "0123456789abcdefghijklmnopqrstuvwxyz", ""
    while n > 0 do local r = n % 36; s = d:sub(r + 1, r + 1) .. s; n = (n - r) / 36 end; return s end
  local function hist(p) local o = {}; for i = 1, 60 do o[71000 + i] = b36(G.Day()) .. "." .. b36(p) .. ".." .. b36(3) end; return o end
  _G.GildedHistoryData = { houses = { [110] = hist(700), [111] = hist(200) } }
  local function aside(p) local o = {}; for i = 1, 60 do o[71000 + i] = { p, p, 3, time() } end; return o end
  db.scansSorted, db.otherHouses[110] = nil, { prices = aside(700), history = {}, sales = {} }
  G.Prices:FollowHouse()
  check("scans from the other house stay there", db.prices[71001] == nil and db.otherHouses[110].prices[71001] ~= nil)
  db.scansSorted, db.otherHouses[110] = nil, { prices = aside(200), history = {}, sales = {}, cheap = { [71001] = { 200, 3 } }, cheapTime = time() }
  G.Prices:FollowHouse()
  check("this house's scans come back", db.prices[71001][1] == 200 and db.cheap[71001][1] == 200 and next(db.otherHouses[110].prices) == nil)
  _G.GildedHistoryData = nil
  -- a Blackwater scan switches over, the next one at home switches back
  G.Prices:AutoMatch(seen(9000, 40))
  check("Blackwater recognized", G.Prices:ActiveHouse() == 117 and db.prices[70001] == nil)
  G.Prices:AutoMatch(seen(1000, 40))
  check("and back home", G.Prices:ActiveHouse() == 111 and db.prices[70001][1] == 1000 and db.dataHouse == 111)
  -- memory: named gear and history of other rulesets are let go, Blackwater's stays
  houses[110].named, houses[111].named, houses[117].named = {}, {}, {}
  _G.GildedHistoryData = { houses = { [110] = {}, [111] = {}, [117] = {} } }
  G.Prices:DropOthers()
  check("other rulesets' bulk is dropped", houses[110].named == nil and houses[111].named and houses[117].named
    and _G.GildedHistoryData.houses[110] == nil and _G.GildedHistoryData.houses[111] and _G.GildedHistoryData.houses[117])
  _G.GildedHistoryData = nil
  -- an alt on the Horde side
  local main = c
  G.cdb, side = {}, "Horde"
  G.Prices:FollowHouse()
  check("alts on another house get their own data", db.dataHouse == 114 and next(db.prices) == nil)
  G.cdb, side = main, "Alliance"
  G.Prices:FollowHouse()
  check("and the main's data is back", db.prices[70001][1] == 1000)
  -- the old shared pick from the list of identical names
  S.house, c.house, c.matchedHouse = 110, nil, nil
  MOCK.fire("PLAYER_LOGIN"); MOCK.flush()
  check("a pick for another ruleset is dropped", c.house == "auto" and G.Prices:ActiveHouse() == 111)
  S.house, c.house = 117, nil
  MOCK.fire("PLAYER_LOGIN"); MOCK.flush()
  check("a Blackwater pick is kept", c.house == 117 and G.Prices:ActiveHouse() == 117)
  S.house, S.matchedHouse = "auto", nil
  C_GameRules, UnitFactionGroup, Enum.GameRule = nil, nil, nil
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "syncHistoryTime", "dataHouse", "otherHouses", "scansSorted" }) do db[k] = keep[k] end
  _G.GildedSyncData, c.house, c.matchedHouse, G.Scanner.listings = saved.sync, saved.house, saved.matched, saved.listings
end
-- gear the client hadn't loaded: read again until its suffix is known
do
  local db, SC = G.db, G.Scanner
  local keep, listings, when, rep, last = {}, SC.listings, SC.listingsTime, MOCK.replicate, db.lastScan
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "lastScanResult", "variantLinks", "suffixNames" }) do keep[k] = db[k] end
  db.prices, db.history, db.sales, db.suffixNames = {}, {}, {}, {}
  local link, open = C_AuctionHouse.GetReplicateItemLink, SC.ahOpen
  MOCK.items[90050] = { name = "Late Cloak", sell = 100, stack = 1, quality = 2 }
  MOCK.replicate = { { name = "Late Cloak", count = 1, buyout = 700, id = 90050 }, { name = "Late Cloak", count = 1, buyout = 900, id = 90050 },
                     { name = "Never Cloak", count = 1, buyout = 800, id = 90051 } }
  local asks = 0
  C_AuctionHouse.GetReplicateItemLink = function(i)
    asks = asks + 1
    if i == 0 and asks > 5 then return "|Hitem:90050::::::::60:1::1:1:12754:|h[Late Cloak of the Defender]|h" end
    if i == 1 then return "|Hitem:90050::::::::60:1:::|h[Late Cloak]|h" end
  end
  SC.ahOpen, SC.scanning, SC.processing = true, true, false
  SC:Process()
  MOCK.flush()
  local key = G.VariantKey(90050, 12754)
  check("late suffix read on a later pass", db.prices[key] and db.prices[key][1] == 700 and db.prices[90050] ~= nil, asks)
  check("moved, not copied", SC.listings[key] and #SC.listings[key] == 1 and #SC.listings[90050] == 1 and SC.listings[90050][1][1] == 900)
  check("gives up on gear that never loads", not SC.scanning and db.lastScanResult.noLink == 1 and SC.listings[90051] ~= nil)
  C_AuctionHouse.GetReplicateItemLink, SC.ahOpen, MOCK.replicate, SC.listings, SC.listingsTime, db.lastScan = link, open, rep, listings, when, last
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "lastScanResult", "variantLinks", "suffixNames" }) do db[k] = keep[k] end
  MOCK.items[90050] = nil
  G:Fire("PRICES_UPDATED")
end
-- BoE from the download alone: no scan, no names learned yet
do
  local db, N, S = G.db, G.Names, G.settings
  local keep = {}
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "suffixNames", "variantLinks", "itemNames" }) do keep[k] = db[k]; db[k] = nil end
  db.prices, db.history, db.sales = {}, {}, {}
  local saved = { sync = _G.GildedSyncData, hist = _G.GildedHistoryData, house = G.cdb.house, listings = G.Scanner.listings,
                  source = S.source, names = S.names }
  G.Scanner.listings, S.source = {}, "auto"
  S.names = { maxPrice = 0, minProfit = 0.6, minConf = 1, minSales = 0, near = false, suffixes = {} }
  local words = { [12754] = "of the Defender", [12718] = "of the Bear", [12719] = "of Spirit", [12720] = "of the Owl" }
  local worth = { [12754] = 1, [12718] = 4, [12719] = 1, [12720] = 2 }
  local today = G.Day()
  local function b36(n) local d, s = "0123456789abcdefghijklmnopqrstuvwxyz", ""
    while n > 0 do local r = n % 36; s = d:sub(r + 1, r + 1) .. s; n = (n - r) / 36 end; return s end
  local named, hist, items = {}, {}, {}
  for i = 1, 12 do
    local base = 90000 + i
    MOCK.items[base] = { name = "Test Cloak " .. i, sell = 100, stack = 1, quality = 2 }
    for code, x in pairs(worth) do
      local key, p = G.VariantKey(base, code), 10000 * i * x
      named[key] = { p, p, 3, 0, 0, 0.5, 6, p + 100 }
      hist[key] = b36(today - 3) .. "." .. b36(p) .. ".." .. b36(2) .. ";" .. b36(today - 2) .. "." .. b36(p) .. ".." .. b36(2) .. ";" .. b36(today - 1) .. "." .. b36(p) .. ".." .. b36(2)
    end
    items[base] = { 10000 * i, 10000 * i, 12, 0, 0, 1, 9 }
  end
  local deal = G.VariantKey(90005, 12718) -- usually 20g, one copy at 6g
  named[deal] = { 60000, 60000, 4, 0, 0, 0.5, 6, 199000 }
  -- the game turns a link with the code into the full name
  MOCK.linkInfo = function(id)
    local base, code = tostring(id):match("^item:(%d+)::::::::::::1:(%d+)$")
    if not base then return nil end
    return MOCK.items[tonumber(base)].name .. " " .. words[tonumber(code)], "link", 2, 1, 1, "Armor", "Cloth", 1, "", "icon", 100
  end
  G.cdb.house = 111
  _G.GildedSyncData = { time = time() - 600, salesSince = time() - 90000, namedSince = time() - 90000, houses = { [111] = { name = "x", items = items, named = named } } }
  _G.GildedHistoryData = { houses = { [111] = hist } }
  N:LearnCodes()
  check("codes get their names from the game", db.suffixNames[12754] == "of the Defender" and db.suffixNames[12718] == "of the Bear", db.suffixNames[12754])
  local rows = N:Deals()
  check("downloaded BoE deal without a scan", #rows == 1 and rows[1].key == deal and rows[1].cheapest == 60000 and rows[1].resale > 120000 and rows[1].resale < 199000, rows[1] and rows[1].resale)
  check("with days of history behind it", rows[1] and rows[1].est.days == 3 and rows[1].est.agree == 3 and rows[1].conf >= 2, rows[1] and rows[1].conf)
  -- Demand for this suffix comes only from its own observed removals.
  check("exact suffix estimate and copies", rows[1] and rows[1].sold == 6 and rows[1].listed == 4)
  check("estimate is marked", G.Prices:SalesCell(deal, 4):find("~6", 1, true) ~= nil)
  local said = {}
  G.Prices:SalesLines(deal, 4, function(a, b) said[#said + 1] = a .. "=" .. b end)
  check("tooltip separates exact from base", said[1] == "Sold (estimate)=~6/day" and said[2] == "This piece, any suffix=9/day", said[1])
  local sync = _G.GildedSyncData
  sync.namedSince = sync.time + 5
  check("no demand inferred from unsold inventory", N.SoldPerDay(deal) == nil)
  S.names.minSales = 1
  check("unknown demand fails minimum", #N:Deals() == 0)
  S.names.minSales = 0
  check("no demand assigned to unknown suffix", G.Prices:Sales(G.VariantKey(90005, 5)) == nil)
  sync.namedSince = time() - 90000
  check("price of an exact name", G.Prices:Get(deal).min == 60000 and G.Prices:Get(90005).min == 50000 and G.Prices:Get(G.VariantKey(90005, 5)) == nil)
  G.UI:Show("names")
  check("tab draws from the download", select(2, N.Listings()) == "sync")
  db.cheap, db.cheapTime = { [deal] = { 150000, 1 } }, time()
  rows = N:Deals()
  check("a newer scan of your own wins", select(2, N.Listings()) == "scan" and #rows == 0, #rows)
  MOCK.linkInfo = nil
  for _, k in ipairs({ "prices", "history", "sales", "cheap", "cheapTime", "suffixNames", "variantLinks", "itemNames" }) do db[k] = keep[k] end
  _G.GildedSyncData, _G.GildedHistoryData, G.cdb.house, G.Scanner.listings, S.source, S.names = saved.sync, saved.hist, saved.house, saved.listings, saved.source, saved.names
  for i = 1, 12 do MOCK.items[90000 + i] = nil end
  G:Fire("PRICES_UPDATED")
end
-- short money
check("short money: big gold", (G.MoneyShort(23996969):gsub("|T[^|]*|t", "")) == "2,400")
check("short money: gold+silver", (G.MoneyShort(74969):gsub("|T[^|]*|t", "")) == "7 50")
check("short money: silver+copper", (G.MoneyShort(1205):gsub("|T[^|]*|t", "")) == "12 5")
check("short money: copper", (G.MoneyShort(8):gsub("|T[^|]*|t", "")) == "8")
check("short money: rounding up silver", (G.MoneyShort(19999):gsub("|T[^|]*|t", "")) == "2")
-- Blizzard AH: picking an item opens the window
local ahz = MOCK.makeAH()
ahz.SelectBrowseResult = function() end
MOCK.fire("AUCTION_HOUSE_SHOW"); MOCK.flush()
ahz:SelectBrowseResult({ itemKey = { itemID = 4306 } })
check("AH pick opens item page", G.ItemView.itemID == 4306 and G.ItemView.ctx.source == "ah" and G.UI.current == "item" and GildedFrame._shown)
G.settings.itemView = false
ahz:SelectBrowseResult({ itemKey = { itemID = 2589 } })
check("setting off: AH pick ignored", G.ItemView.itemID == 4306)
G.settings.itemView = true
MOCK.fire("AUCTION_HOUSE_CLOSED")
check("closes with the AH", not GildedFrame._shown)
-- Ctrl+click in another list
G.UI:Show("flips")
G.Scanner.listings = { [9999] = { { 300, 1 } } }
G.Scanner.listingsTime = MOCK.now
G.UI:Refresh()
local fl
for _, child in ipairs({ G.UI.pages.flips:GetChildren() }) do if child.data then fl = child end end
MOCK.ctrl = true
local bought = false
G.Buyer.Start = function() bought = true end
for _, rb in ipairs(fl.rows) do if rb.data and rb.data[1] == 9999 then rb:Click("LeftButton") end end
MOCK.ctrl = false
G.Buyer.Start = savedStart
check("ctrl+click opens item page, doesn't buy", G.ItemView.itemID == 9999 and G.UI.current == "item" and not bought)
G.ItemView.backButton:Click()
check("Back after ctrl+click returns to Vendor Flips", G.UI.current == "flips")
G.Scanner.listings = {}

-- ---------------------------------------------------------------- 1.3: Blizzard look
check("portrait frame", GildedFrame._template == "PortraitFrameTemplate")
check("top tabs", GildedFrameTab1 and GildedFrameTab1._template == "PanelTopTabButtonTemplate")
G.UI:Show("ledger")
check("selected tab", GildedFrameTab7._selected == true and GildedFrameTab1._selected == false)
check("AH Flips tab right after Vendor Flips", GildedFrameTab2:GetText() == "AH Flips" and GildedFrameTab1:GetText() == "Vendor Flips")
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

-- ---------------------------------------------------------------- 1.11: named gear
do
  local N, F = G.Names, G.settings.names
  check("name from link text", N.Extract("Iridium Chain of the Bear", "Iridium Chain") == "of the Bear")
  check("name without the base item", N.Extract("Girdle of Might of Frozen Wrath") == "of Frozen Wrath")
  check("name in another language", N.Extract("Kette des Baeren", "Kette") == "des Baeren")
  check("plain item has no name", N.Extract("Linen Cloth", "Linen Cloth") == nil)

  -- a market with known truth: 40 pieces, 8 names, asking prices scattered +-25%
  math.randomseed(7)
  local names = { { -1, "of Healing", 5 }, { -2, "of the Falcon", 3 }, { -3, "of the Bear", 1.5 }, { -4, "of the Owl", 1 },
                  { -5, "of the Whale", 1 }, { -6, "of the Eagle", 1 }, { -7, "of Spirit", 0.5 }, { -8, "of the Gorilla", 0.4 } }
  local function link(id, n) return ("|cff1eff00|Hitem:%d:0:0:0:0:0:%d:1:60|h[Relic %d %s]|h|r"):format(id, n[1], id, n[2]) end
  local truth = {}
  local function market()
    MOCK.replicate, truth = {}, {}
    for id = 30001, 30040 do
      MOCK.items[id] = { name = "Relic " .. id, sell = 4000, stack = 1, quality = 2 }
      local worth = 5000 * (1 + (id % 9))
      for i, n in ipairs(names) do
        if (id + i) % 3 ~= 0 then
          truth[G.VariantKey(id, n[1])] = worth * n[3]
          table.insert(MOCK.replicate, { name = "Relic " .. id, count = 1, id = id, link = link(id, n),
            buyout = math.floor(worth * n[3] * (0.75 + math.random() * 0.5)) })
        end
      end
    end
  end
  local function scan()
    for k in pairs(G.db.prices) do if G.Suffix(k) ~= 0 then G.db.prices[k] = nil end end
    G.Scanner.listings, G.Scanner.ahOpen, G.db.lastScan = {}, true, 0
    G.Scanner:Start(true); MOCK.flush()
  end
  local function row(key) for _, r in ipairs((N:Deals())) do if r.key == key then return r end end end
  market(); scan()
  local n, bad, worst = 0, 0, 0
  for key, want in pairs(truth) do
    local e = N:Estimate(key)
    if e then
      local off = math.abs(math.log(e.price / want))
      n = n + 1; worst = math.max(worst, off)
      if off > math.log(1.5) then bad = bad + 1 end
    end
  end
  check("values nearly every named item", n >= 200, n)
  check("estimates within 1.5x of the truth", bad <= n * 0.05, bad .. "/" .. n .. " worst x" .. math.exp(worst))
  local fair = N:Deals()
  check("a fair market has almost no deals", #fair <= 2, #fair)

  -- the wand from the video: right name, priced like any other
  local wand = G.VariantKey(30010, -1)
  local function price(key, copper)
    for _, a in ipairs(MOCK.replicate) do if G.KeyFromLink(a.link) == key then a.buyout = copper end end
  end
  price(wand, 27000) -- worth about 125000
  scan()
  local r = row(wand)
  check("underpriced name found", r ~= nil and r.name == "of Healing" and r.cheapest == 27000, r and r.cheapest)
  check("its own low price doesn't drag the estimate", r and r.est.price > 80000, r and r.est.price)
  check("profit is after the AH cut", r and math.abs(r.profit - (r.resale * 0.95 - 27000)) < 1)

  -- one absurd listing must not create deals or move values
  local before = r.est.price
  price(G.VariantKey(30010, -3), 99990000)
  scan()
  r = row(wand)
  check("troll listing barely moves the estimate", r and r.est.price < before * 1.35 and r.est.price > before / 1.35, r and r.est.price / before)
  local fake = 0
  for _, d in ipairs((N:Deals())) do if d.key ~= wand then fake = fake + 1 end end
  check("troll listing makes no fake deals", fake <= 2, fake)

  -- filters and near misses
  F.maxPrice = 10000
  local _, hid = N:Deals()
  check("price filter hides it", row(wand) == nil and hid.price >= 1)
  F.near = true
  check("near miss shown with the reason", row(wand) and row(wand).near and row(wand).miss.price == true)
  F.maxPrice, F.near = 0, false

  -- a second listing of the same thing caps the resell price
  table.insert(MOCK.replicate, { name = "Relic 30010", count = 1, id = 30010, link = link(30010, names[1]), buyout = 90000 })
  scan()
  r = row(wand)
  check("resell price capped by the next listing", r and r.resale == 89999, r and r.resale)

  -- the 24h deposit is learned from the game; it comes back on a sale, so profit stays
  local noDeposit = r.profit
  MOCK.bags = { [0] = { [1] = { id = 30020, count = 1 } } }
  ItemLocation = { CreateFromBagAndSlot = function(_, b, s) return { b, s } end }
  C_AuctionHouse.CalculateItemDeposit = function(_, d) return ({ 100, 400, 1200 })[d] end -- 2h, 8h, 24h
  N:LearnDeposit()
  r = row(wand)
  check("deposit learned", r and r.deposit == 1200 and r.profit == noDeposit, r and r.deposit)

  -- the boots from the video: affordable to buy, not to list
  G.UI:Show("names")
  local depositCol
  for _, c in ipairs(G.UI.pages.names.list.columns or {}) do if c.title == "Deposit" then depositCol = c end end
  check("deposit column found", depositCol ~= nil)
  local savedMoney = MOCK.money
  MOCK.money = r.cheapest + 1199
  check("deposit red when you couldn't list it", depositCol and depositCol.text(r):find("^|cffff5555") ~= nil)
  MOCK.money = r.cheapest + 1200
  check("deposit normal when you can", depositCol and depositCol.text(r):find("|cffff5555") == nil)
  MOCK.money = savedMoney

  -- live feed loaded, but it has no names: that's unknown, not "nothing sells"
  local savedSync, savedHouse = GildedSyncData, G.settings.house
  GildedSyncData = { time = MOCK.now, salesSince = MOCK.now - 86400, houses = { [77] = { name = "T", items = { [30010] = { 1, 1, 1, 0, 0, 2, 9 } } } } }
  G.settings.house = 77
  check("feed without names isn't zero sales", (G.Prices:Sales(wand) or {}).src ~= "feed" and G.Prices:Sales(30010).perDay == 9)
  GildedSyncData, G.settings.house = savedSync, savedHouse

  -- page renders, and clicking buys the right name only
  G.UI:Show("names")
  local page = G.UI.pages.names
  check("named gear page renders", not (page.errText and page.errText._shown) and #page.list.data >= 1, page.errText and page.errText:GetText())

  -- suffix filter: tick any number of suffixes, none means all
  do
    local pick, rows = page.suffix, function() return page.list.data end
    local function find(name) for _, x in ipairs(pick.list.data) do if x.name == name then return x end end end
    local function tick(name)
      for _, b in ipairs(pick.list.rows) do if b.data and b.data.name == name then b:Click("LeftButton") return true end end
    end
    check("tab is called BoE", G.UI.tabButtons.names:GetText() == "BoE")
    local everything = #rows()
    check("suffix filter starts on any", pick:GetText() == "Suffix: any" and not pick.box:IsShown())
    pick:Click()
    check("suffix list has every name", pick.box:IsShown() and #pick.list.data >= 8 and find("of Healing").listed > 0, #pick.list.data)
    local sorted = true
    for i = 2, #pick.list.data do sorted = sorted and pick.list.data[i - 1].name < pick.list.data[i].name end
    check("suffix list is alphabetical, no doubles", sorted)
    check("ticking another suffix hides the wand", tick("of the Owl") and row(wand) == nil and pick:GetText() == "of the Owl")
    local _, hid = N:Deals()
    local hiddenNow = hid.unknown + hid.conf + hid.profit + hid.rival
    F.suffixes["of the Owl"] = nil
    local _, hidAll = N:Deals()
    check("missed counts only cover the picked suffixes", hiddenNow <= hidAll.unknown + hidAll.conf + hidAll.profit + hidAll.rival)
    F.suffixes["of the Owl"] = true
    check("several at once", tick("of Healing") and row(wand) ~= nil and pick:GetText() == "Suffix: 2 picked")
    local only = true
    for _, x in ipairs(rows()) do only = only and F.suffixes[x.name] == true end
    check("page shows only the picked ones", only and #rows() >= 1)
    check("unticking removes it", tick("of the Owl") and pick:GetText() == "of Healing" and F.suffixes["of the Owl"] == nil)
    MOCK.shift = true; tick("of Healing"); MOCK.shift = false
    check("Shift+click ticks too, it isn't an item", next(F.suffixes) == nil)
    pick.find:SetText("HEAL"); pick.find._scripts.OnTextChanged(pick.find)
    check("find box narrows the list", #pick.list.data == 1 and find("of Healing") ~= nil, #pick.list.data)
    pick.find:SetText(""); pick.find._scripts.OnTextChanged(pick.find)
    F.suffixes["of Nothing Listed"] = true
    page:Refresh()
    check("a picked suffix stays in the list when none are for sale", find("of Nothing Listed") and find("of Nothing Listed").listed == 0)
    check("empty page says it's the suffix filter", #rows() == 0 and page.tip:GetText():find("suffixes you picked") ~= nil, page.tip:GetText())
    pick.clear:Click()
    check("show all clears it", next(F.suffixes) == nil and #rows() == everything and pick:GetText() == "Suffix: any")
    pick.box:Hide()
  end

  G.Buyer:Start(wand, { maxUnit = 50000, qty = 1 })
  MOCK.itemResults[30010] = { { auctionID = 1, buyoutAmount = 100, quantity = 1 } }
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 30010, itemSuffix = 0 })
  check("won't buy a listing whose name is unknown", G.Buyer.state ~= "ready", G.Buyer.state)
  G.Buyer:Start(wand, { maxUnit = 50000, qty = 1 })
  MOCK.itemResults[30010] = { { auctionID = 2, buyoutAmount = 100, quantity = 1, itemLink = link(30010, names[8]) },
                              { auctionID = 3, buyoutAmount = 27000, quantity = 1, itemLink = link(30010, names[1]) } }
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 30010, itemSuffix = 0 })
  check("picks the right name", G.Buyer.state == "ready" and G.Buyer.pick.auctionID == 3)
  G.Buyer:Cancel()

  -- recheck before buying: a new cheaper copy can make the resale not worth it
  do
    local B, base = G.Buyer, { itemID = 30010, itemSuffix = 0 }
    local function live(...) MOCK.itemResults[30010] = { ... } end
    local function copy(id, buyout, n, extra)
      local a = { auctionID = id, buyoutAmount = buyout, quantity = 1, itemLink = link(30010, n or names[1]) }
      for k, v in pairs(extra or {}) do a[k] = v end
      return a
    end
    local function results(key) MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", key or base) end
    local function bids() local c = 0; for _, x in ipairs(MOCK.calls) do if x:find("^bid:") then c = c + 1 end end return c end
    -- the scan had copies at 27000 and 90000, so the plan is to resell at 89999
    local d = row(wand)
    local function buy(...)
      B:Cancel(); live(...)
      B:Start(wand, { maxUnit = math.floor(d.maxBuy) + 1, qty = 1, reason = "names", deal = d.deal })
      results()
    end
    check("row carries what the recheck needs", d.deal.resale == 89999 and #d.deal.known == 2, d.deal.resale)
    local before = bids()

    buy(copy(3, 27000), copy(4, 90000))
    check("nothing new: normal buy", B.state == "ready" and B.actionLabel == "Buy" and not B.text:find("No longer pays"), B.text)
    buy(copy(3, 27000), copy(5, 28000), copy(4, 90000))
    check("new cheaper copy: warned, no button yet", B.state == "ready" and B.text:find("No longer pays") and B.actionLabel == nil, B.text)
    check("numbers after the AH cut", B.check.result.rival == 28000 and math.abs(B.check.result.net - 27999 * 0.95) < 0.01, B.check.result.net)
    B:Action()
    check("a click meant for Buy can't land on the warning", bids() == before)
    MOCK.flush(1)
    check("then you can still choose to buy", B.actionLabel == "Buy anyway")
    check("the recheck never buys by itself", bids() == before)
    B:Action()
    check("buy anyway is your click", MOCK.calls[#MOCK.calls] == "bid:3@27000" and bids() == before + 1, MOCK.calls[#MOCK.calls])
    check("buy anyway waits for the auction house too", B.state == "buying" and not (G.db.paid and G.db.paid[wand]), B.state)
    MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 3)
    check("and is saved once accepted", B.state == "done" and G.db.paid[wand].unit == 27000, B.text)
    G.db.paid[wand] = nil

    -- break-even: 27000 / 0.95 = 28421.05, and you list 1c under the other copy
    buy(copy(3, 27000), copy(5, 28422))
    check("1c short of break-even warns", not B.check.result.pays)
    buy(copy(3, 27000), copy(5, 28423))
    check("just over break-even doesn't", B.check.result.pays and B.actionLabel == "Buy")
    local savedCut = G.settings.ahCut
    G.settings.ahCut = 0.15
    buy(copy(3, 27000), copy(5, 30000))
    check("uses the AH cut from settings", not B.check.result.pays)
    G.settings.ahCut = savedCut

    buy(copy(3, 27000), copy(5, 100, names[8]))
    check("another name isn't competition", B.actionLabel == "Buy" and B.check.result.pays)
    buy(copy(3, 27000), copy(5, 27500, nil, { containsOwnerItem = true }))
    check("your own listing isn't competition", B.actionLabel == "Buy")
    buy(copy(3, 27000), { auctionID = 5, quantity = 1, minBid = 100, itemLink = link(30010, names[1]) })
    check("bid-only auction isn't competition", B.actionLabel == "Buy")
    G.db.suffixNames[-91] = "of Healing"
    buy(copy(3, 27000), copy(5, 28000, { -91, "of Healing" }))
    check("same name under a second id is", not B.check.result.pays)
    buy(copy(3, 27000), { auctionID = 5, buyoutAmount = 27500, quantity = 1 })
    check("says so when a cheap listing has no name", B.actionLabel == "Buy" and B.text:find("couldn't check every listing"), B.text)

    -- a copy the scan already had isn't news; a second one at the same price is
    local two = { resale = 80000, known = { 27000, 27500 } }
    local function pays(...) return N.Recheck(wand, two, { ... }, 27000, 3).pays end
    check("a deal the scan already had doesn't warn", pays(copy(3, 27000), copy(5, 27500)))
    check("a second one at that price does", not pays(copy(3, 27000), copy(5, 27500), copy(6, 27500)))
    check("another at the price you pay does", not pays(copy(3, 27000), copy(5, 27000)))

    -- long lists: read the next page before offering to buy
    MOCK.nextPage = true
    buy(copy(3, 27000))
    check("asks for more listings first", B.state == "checking" and B.actionLabel == nil and MOCK.calls[#MOCK.calls] == "more:30010", B.state)
    B:Action()
    check("can't buy while checking", bids() == before + 1)
    live(copy(3, 27000), copy(5, 28000)); MOCK.nextPage = false
    MOCK.fire("ITEM_SEARCH_RESULTS_ADDED", base)
    check("warns about a copy on the next page", B.state == "ready" and B.text:find("No longer pays"), B.text)
    MOCK.nextPage = true
    buy(copy(3, 27000))
    MOCK.flush(4)
    check("no answer: says it couldn't check everything", B.actionLabel == "Buy" and B.text:find("couldn't check every listing"), B.text)
    MOCK.nextPage = false

    -- the price sat there a while: the click looks again instead of buying
    buy(copy(3, 27000))
    MOCK.now = MOCK.now + 60
    live(copy(3, 27000), copy(5, 28000))
    B:Action()
    check("old check: the click searches again", B.state == "searching" and bids() == before + 1, B.state)
    results(); MOCK.flush(1)
    check("and finds the new copy", B.actionLabel == "Buy anyway")
    MOCK.now = MOCK.now - 60

    -- both ways of buying from the item window check too
    B:Cancel()
    G.ItemView:Open(wand, { dealMax = d.maxBuy, resale = d.resale, source = "names", deal = d.deal })
    G.ItemView.dealsButton:Click(); results(); MOCK.flush(1)
    check("Buy deals warns", B.actionLabel == "Buy anyway", B.text)
    G.ItemView:BuyRow({ auctionID = 3, unit = 27000, qty = 1 }); results(); MOCK.flush(1)
    check("clicking a listing warns", B.actionLabel == "Buy anyway" and B.pick.auctionID == 3, B.text)
    B:Cancel()
    G.UI:Show("names")
    local opts
    local savedS = B.Start
    B.Start = function(_, _, o) opts = o end
    MOCK.alt = true
    for _, rb in ipairs(page.list.rows) do if rb.data and rb.data.key == wand then rb:Click("LeftButton") end end
    MOCK.alt = false
    B.Start = savedS
    check("Alt+click passes the deal on", opts and opts.deal and opts.deal.resale == 89999)
  end

  -- price data: High needs several past days of this exact item that agree
  do
    local today = G.Day()
    local function days(...)
      G.db.history[wand] = {}
      for i, p in ipairs({ ... }) do G.db.history[wand][today - i] = { p, p } end
      G:Fire("PRICES_UPDATED")
      return N:Estimate(wand)
    end
    local e = days()
    local model = e.price
    check("lots of gear but no past days: not High", e.conf == 2, e.conf)
    check("two days aren't enough", days(model, model).conf == 2)
    e = days(model, model * 1.1, model * 0.9)
    check("three days that agree: High", e.conf == 3 and e.agree == 3 and e.days == 3, e.conf)
    e = days(model, model * 3, model * 0.3, model * 1.8)
    check("days that disagree: not High", e.conf == 2 and e.agree < 3, e.agree)
    check("days far from the name's value: not High", days(model * 3, model * 3, model * 3).conf == 2)
    G.db.history[wand] = nil
    G:Fire("PRICES_UPDATED")

    -- another bargain is competition: you'd have to sell under it
    local extra = { name = "Relic 30010", count = 1, id = 30010, link = link(30010, names[1]), buyout = 27500 }
    table.insert(MOCK.replicate, extra)
    scan()
    local _, h = N:Deals()
    check("a second bargain hides the deal and says why", row(wand) == nil and h.rival >= 1, h.rival)
    extra.buyout = 27000
    scan()
    check("so does one at the same price", row(wand) == nil)
    extra.buyout = 60000
    scan()
    r = row(wand)
    check("resale is under the cheapest other copy", r and r.resale == 59999 and r.listed == 3, r and r.resale)
    table.remove(MOCK.replicate)
    scan()

    -- Sold/day: unknown until scans cover two hours
    local function sales(...) G.db.sales[wand] = { ... } end
    F.minSales = 1
    sales()
    _, h = N:Deals()
    check("unknown speed hidden by the filter", row(wand) == nil and h.nosales >= 1)
    sales({ MOCK.now, 1, 900 })
    check("one gone in 15 minutes isn't 96 a day", row(wand) == nil and N.SoldPerDay(wand) == nil)
    sales({ MOCK.now, 0, 4 * 3600 }, { MOCK.now, 0, 4 * 3600 })
    _, h = N:Deals()
    check("slow seller hidden", row(wand) == nil and h.slowsales >= 1)
    F.near = true
    check("near miss for slow sales", row(wand) and row(wand).miss.slowsales == true)
    F.near = false
    sales({ MOCK.now, 1, 4 * 3600 })
    check("fast enough seller shown", row(wand) and math.abs(row(wand).sold - 6) < 0.01)
    F.minSales = 0
    sales()
    check("any: unknown speed still shown", row(wand) and row(wand).sold == nil)

    -- copies you bought yourself aren't sales
    local prev = { [wand] = { { 27000, 1 }, { 90000, 1 } } }
    G.Scanner.EstimateSales(prev, { [wand] = { { 90000, 1 } } }, 7200, MOCK.now, { [wand] = 1 })
    check("your own purchase isn't a sale", G.db.sales[wand][1][2] == 0)
    sales()
    G.Scanner.EstimateSales(prev, { [wand] = {} }, 7200, MOCK.now, { [wand] = 1 })
    check("someone else's is", G.db.sales[wand][1][2] == 1)
    G.db.sales[wand] = nil
    G.Scanner.bought = {}
    G.Buyer.sent[77] = { itemID = wand, qty = 1, cost = 27000 }
    MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 77)
    check("purchases are remembered until the next scan", G.Scanner.bought[wand] == 1)
    G.db.paid[wand] = nil
    scan()
    check("and then forgotten", next(G.Scanner.bought) == nil)

    -- the row and its tooltip draw with and without sales data
    G.UI:Show("names")
    local cols = {}
    for _, c in ipairs(page.list.columns) do cols[c.title] = c end
    check("column says Price data", cols["Price data"] ~= nil and cols["Sure"] == nil)
    check("unknown speed shows ?", cols["Est/day"].text(row(wand)):find("?", 1, true) ~= nil)
    for _, known in ipairs({ false, true }) do
      if known then sales({ MOCK.now, 1, 4 * 3600 }) end
      page:Refresh()
      local ok, err
      for _, rb in ipairs(page.list.rows) do
        if rb.data and rb.data.key == wand then ok, err = pcall(rb:GetScript("OnEnter"), rb) end
      end
      check("tooltip draws, sales known: " .. tostring(known), ok, err)
    end
    G.db.sales[wand] = nil
  end

  -- too little data: no guess
  MOCK.replicate = { { name = "Relic 30001", count = 1, id = 30001, link = link(30001, names[1]), buyout = 100 } }
  scan()
  for k in pairs(G.db.history) do if G.Suffix(k) ~= 0 then G.db.history[k] = nil end end
  G:Fire("PRICES_UPDATED")
  local _, h = N:Deals()
  check("no guess without data", N:Estimate(G.VariantKey(30001, -1)) == nil and h.unknown == 1)

  -- speed with a busy auction house
  MOCK.replicate = {}
  for id = 31001, 32500 do
    MOCK.items[id] = { name = "Relic " .. id, sell = 4000, stack = 1 }
    for i = 1, 4 do local n = names[(id + i * 3) % 8 + 1]
      table.insert(MOCK.replicate, { name = "Relic " .. id, count = 1, id = id, link = link(id, n), buyout = 10000 + (id * i) % 7000 }) end
  end
  scan()
  G:Fire("PRICES_UPDATED")
  local t = os.clock()
  N:Deals()
  print(("named gear: 6000 auctions valued in %.2fs"):format(os.clock() - t))
end

-- ---------------------------------------------------------------- 1.12: Sell tab
do
  local S = G.Seller
  check("sell: listings last 8h by default", G.settings.sellDuration == 2, G.settings.sellDuration)
  S:SetDuration(3)
  local function L(...) local o = {}; for i, v in ipairs({ ... }) do o[i] = { unit = v[1], qty = v[2] or 1, mine = v[3] } end return o end
  local function price(listings, value, paid) local s = S.Suggest(listings, value, "its usual price", paid, 0.05); return s and s.price, s end
  -- pricing rules
  check("sell: 1c under the cheapest", price(L({ 1000 }, { 1100 }), 1000) == 999)
  check("sell: matches your own listing", price(L({ 1000, 1, true }, { 1100 }), 1000) == 1000)
  check("sell: skips a lone bargain", price(L({ 100 }, { 1000 }, { 1100 }), 1000) == 999)
  check("sell: lots of cheap stock is the market", price(L({ 100, 50 }, { 1000, 5 }), 1000) == 99)
  check("sell: doesn't chase a silly price", price(L({ 99990000 }), 1000) == 1000)
  check("sell: none listed uses the usual price", price({}, 1000) == 1000)
  check("sell: no data, no guess", price({}, nil) == nil)
  local floor, info = price(L({ 500 }, { 510 }), 520, 950)
  check("sell: never below what you paid", floor == 1000 and info.raised and info.ahead == 2, floor)
  C_AuctionHouse.SupportsCopperValues = function() return false end
  check("sell: whole silver where required", price(L({ 12345 }), 12000) == 12300 and price(L({ 500 }), 500, 950) == 1000)
  C_AuctionHouse.SupportsCopperValues = function() return true end

  -- a client that records posts
  local posts, nextConfirm = {}, false
  local function rec(kind) return function(loc, d, q, a, b)
    posts[#posts + 1] = { kind = kind, slot = loc[2], dur = d, qty = q, price = b or a, bid = b and a }
    local c = nextConfirm; nextConfirm = false; return c end end
  C_AuctionHouse.PostItem = function(loc, d, q, bid, buyout) posts[#posts + 1] = { kind = "item", slot = loc[2], dur = d, qty = q, price = buyout, bid = bid }; local c = nextConfirm; nextConfirm = false; return c end
  C_AuctionHouse.ConfirmPostItem = function(loc, d, q, bid, buyout) posts[#posts + 1] = { kind = "confirm", slot = loc[2], dur = d, qty = q, price = buyout } end
  C_AuctionHouse.PostCommodity = rec("commodity")
  C_AuctionHouse.IsSellItemValid = function(loc) return loc[2] ~= 9 end
  C_AuctionHouse.GetItemCommodityStatus = function(loc) return loc[2] == 1 and 2 or 1 end
  C_AuctionHouse.CalculateItemDeposit = function(_, d, q) return ({ 100, 400, 1200 })[d] * q end
  C_AuctionHouse.CalculateCommodityDeposit = function(_, d, q) return d * q end
  ItemLocation = { CreateFromBagAndSlot = function(_, b, s) return { b, s } end }

  local owl = "|cff1eff00|Hitem:40001:0:0:0:0:0:-4:1:60|h[Cap of the Owl]|h|r"
  local bear = "|cff1eff00|Hitem:40001:0:0:0:0:0:-3:1:60|h[Cap of the Bear]|h|r"
  local kOwl, kBear = G.KeyFromLink(owl), G.KeyFromLink(bear)
  MOCK.items[40001] = { name = "Cap", sell = 300, stack = 1, quality = 2 }
  MOCK.items[40002] = { name = "Light Feather", sell = 5 }
  MOCK.items[40003] = { name = "Quest Thing", sell = 0 }
  MOCK.bags = { [0] = { [1] = { id = 40002, count = 20 }, [2] = { id = 40001, count = 1, link = owl }, [3] = { id = 40001, count = 1, link = bear },
                        [4] = { id = 9999, count = 1, bound = true }, [9] = { id = 40003, count = 1 } } }
  MOCK.money, MOCK.itemResults, MOCK.commodity = 100000, {}, {}
  G.Scanner.listings, G.db.ledger, G.db.paid = {}, {}, {}
  G.Scanner.ahOpen = true
  G.UI:Show("sell")
  local page = G.UI.pages.sell
  check("sell page renders", not (page.errText and page.errText._shown), page.errText and page.errText:GetText())
  local seen = {}
  for _, r in ipairs(page.list.data) do seen[r.itemID] = r end
  check("lists only what can be auctioned", seen[40002] and seen[kOwl] and seen[kBear] and not seen[9999] and not seen[40003] and #page.list.data == 3, #page.list.data)

  -- what you paid follows the name, not the plain item
  G.db.ledger = { { t = MOCK.now, kind = "ahbuy", item = 40001, name = "Cap of the Owl", qty = 1, amount = 5000 } }
  check("paid: right name only from the ledger", S:Row(kBear).paid == nil)
  S:NotePaid(kBear, 4000)
  check("paid: remembered from buying here", S:Row(kBear).paid == 4000)
  S:NotePaid(kBear, 9000); S:UndoPaid()
  check("paid: undone when the purchase fails", S:Row(kBear).paid == 4000)
  G.db.paid[kBear].t = MOCK.now - 20 * 86400
  check("paid: old purchases stop counting", S:Row(kBear).paid == nil)
  S:NotePaid(kBear, 4000)

  -- pick gear: nothing can be posted until live listings are in
  S:Select(kBear)
  S:Post()
  check("no post before the live check", #posts == 0 and S.state == "checking")
  MOCK.itemResults[40001] = {}
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 40001, itemSuffix = -3 })
  check("empty search by name isn't trusted yet", S.state == "checking")
  MOCK.itemResults[40001] = { { auctionID = 1, buyoutAmount = 100, quantity = 1, itemLink = owl }, { auctionID = 2, buyoutAmount = 8000, quantity = 1, itemLink = bear } }
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 40001, itemSuffix = 0 })
  check("priced against its own name", S.state == "ready" and S.price == 7999, S.price)
  local i = S:Info()
  check("deposit for each length", i.deposits[1] == 100 and i.deposits[3] == 1200 and i.deposit == 1200)
  check("profit after the cut", math.abs(i.profit - (7999 * 0.95 - 4000)) < 1)
  S:Post(); S:Post()
  check("posts the right item once", #posts == 1 and posts[1].kind == "item" and posts[1].slot == 3 and posts[1].dur == 3 and posts[1].price == 7999 and posts[1].bid == nil, #posts)
  MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 77)
  S:Post()
  check("no double post while bags catch up", #posts == 1)
  MOCK.bags[0][3] = nil
  MOCK.flush(1)
  check("done: selection cleared, message kept", S.key == nil and S.message:find("Posted"), S.message)

  -- below cost needs a second click
  S:NotePaid(kOwl, 5000)
  S:Select(kOwl)
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 40001, itemSuffix = 0 })
  check("won't suggest a loss", S.price == math.ceil(5000 / 0.95), S.price)
  S:SetPrice(2000)
  posts = {}
  S:Post()
  check("loss: first click only warns", #posts == 0 and S:ButtonText() == "Post at a loss")
  S:SetPrice(1900)
  check("loss: changing the price asks again", S:ButtonText() == "Post")
  S:Post(); S:Post()
  check("loss: second click posts", #posts == 1 and posts[1].price == 1900)
  MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 5)
  check("refusal reported, can retry", S.state == "ready" and S.message:find("didn't accept"))

  -- the game's own confirmation
  S:SetPrice(20000); posts, nextConfirm = {}, true
  S:Post()
  check("game asks to confirm", S.state == "confirm" and S:ButtonText() == "Confirm" and #posts == 1)
  S:SetPrice(21000)
  check("changing the price drops the confirm", S.state == "ready" and S:ButtonText() == "Post")
  nextConfirm = true; S:Post(); S:Post()
  check("confirm posts what was asked", posts[#posts].kind == "confirm" and posts[#posts].price == 21000 and S.state == "posting")
  S:Clear()

  -- the boots: can't afford the deposit
  S:Select(kOwl)
  MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 40001, itemSuffix = 0 })
  MOCK.money, posts = 500, {}
  S:Post()
  check("too poor for the 24h deposit", #posts == 0 and S:Info().problem:find("deposit"))
  S:SetDuration(2)
  check("8h fits", S:Info().problem == nil)
  S:SetDuration(3); MOCK.money = 100000

  -- feathers: queue ahead, whole stack as a commodity
  G.db.paid = {}
  S:Select(40002)
  MOCK.commodity[40002] = { { unitPrice = 100, quantity = 1500, numOwnerItems = 0 } }
  MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", 40002)
  check("commodity priced, whole pile", S.price == 99 and S.qty == 20, S.price)
  S:SetPrice(120)
  check("counts what's cheaper ahead", S:Info().ahead == 1500)
  S:SetQty(500)
  check("amount capped at what you have", S.qty == 20)
  posts = {}; S:Post()
  check("commodity posted per unit", #posts == 1 and posts[1].kind == "commodity" and posts[1].qty == 20 and posts[1].price == 120)
  MOCK.fire("AUCTION_HOUSE_CLOSED")
  check("closing the AH resets", S.key == nil and S.state == "idle")
  check("sell page still fine", not (page.errText and page.errText._shown), page.errText and page.errText:GetText())
  MOCK.bags = {}
end

-- ---------------------------------------------------------------- identical sales are separate sales
do
  MOCK.items[41000] = { name = "Copper Ore", sell = 5 }
  G.db.nameToID["copper ore"] = 41000
  -- a mail sent at a fixed moment: what the game reports as days left shrinks as time passes
  local function mail(sentAt, kind, amount)
    local item = kind == "buyer" and { 41000, 20 } or nil
    return { sentAt = sentAt, invoice = { kind or "seller", "Copper Ore", "Bob", amount or 1000, amount or 1000, 50, 50, 0, 0, 0, 20 }, item = item }
  end
  local function look(...)
    MOCK.inbox = { ... }
    for _, m in ipairs(MOCK.inbox) do m.daysLeft = 30 - (MOCK.now - m.sentAt) / 86400 end
    MOCK.fire("MAIL_INBOX_UPDATE")
  end
  local function booked(kind)
    local n = 0
    for _, e in ipairs(G.db.ledger) do if e.kind == (kind or "ahsale") and e.item == 41000 then n = n + 1 end end
    return n
  end
  local function reset() G.db.ledger, G.db.mailSeen = {}, {}; look() end

  reset()
  local a, b = mail(MOCK.now - 1800), mail(MOCK.now - 1200)
  look(a, b)
  check("mail: two identical sales both count", booked() == 2 and G.Ledger:Totals() == 1900, booked())
  look(a, b); look(b, a)
  check("mail: looking again adds nothing", booked() == 2, booked())
  AutoLootMailItem(1); MOCK.fire("MAIL_INBOX_UPDATE")
  AutoLootMailItem(1); MOCK.fire("MAIL_INBOX_UPDATE")
  check("mail: looting both adds nothing", booked() == 2, booked())

  reset()
  look(mail(MOCK.now - 60), mail(MOCK.now - 60), mail(MOCK.now - 60))
  check("mail: three in the same second all count", booked() == 3, booked())

  -- the first is looted before the second arrives
  reset()
  look(mail(MOCK.now))
  AutoLootMailItem(1); MOCK.fire("MAIL_INBOX_UPDATE")
  MOCK.now = MOCK.now + 1800
  local second = mail(MOCK.now)
  look(second)
  check("mail: same sale again after looting counts", booked() == 2, booked())
  -- the inbox can look empty for a moment, or belong to another character
  look(); look(second)
  check("mail: a mail that comes back is not counted twice", booked() == 2, booked())

  -- the mailbox stays open and the game doesn't refresh the days left
  MOCK.now = MOCK.now + 1500
  MOCK.fire("MAIL_INBOX_UPDATE")
  check("mail: stale days left is not a new mail", booked() == 2, booked())

  -- more mail than the game shows at once: hidden mail isn't gone
  local realNum = GetInboxNumItems
  GetInboxNumItems = function() return #MOCK.inbox, #MOCK.inbox + 1 end
  look()
  GetInboxNumItems = realNum
  MOCK.inbox = { second }; second.daysLeft = 30
  MOCK.fire("MAIL_INBOX_UPDATE")
  check("mail: hidden by a full mailbox is not counted twice", booked() == 2, booked())

  reset()
  look(mail(MOCK.now - 900, "buyer"), mail(MOCK.now - 600, "buyer"))
  check("mail: two identical purchases both count", booked("ahbuy") == 2, booked("ahbuy"))
  MOCK.inbox = {}
end

-- ---------------------------------------------------------------- gear purchases wait for the auction house
do
  local B, S = G.Buyer, G.Seller
  MOCK.items[41001] = { name = "Iron Helm", sell = 100 }
  G.Scanner.ahOpen = true
  G.db.ledger = {}
  G.db.paid = { [41001] = { unit = 200, t = MOCK.now } }
  local function paid() return G.db.paid[41001].unit end
  local function click(auctionID)
    MOCK.itemResults[41001] = { { auctionID = auctionID, buyoutAmount = 900, quantity = 1 } }
    B:Start(41001, { maxUnit = 1000 })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 41001 })
    B:Action()
  end
  local function says(word) return (B.text or ""):find(word) ~= nil end

  click(501)
  check("buy: not bought until the auction house says so", not says("Bought") and paid() == 200, B.text)
  local bids = #MOCK.calls
  B:Action()
  check("buy: a second click doesn't bid again", #MOCK.calls == bids)
  MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
  check("buy: rejected", B.state == "idle" and says("didn't accept") and paid() == 200, B.text)

  click(502)
  MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 999)
  check("buy: someone else's auction id is ignored", B.state == "buying" and paid() == 200)
  MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 502)
  check("buy: accepted", B.state == "done" and says("Bought") and B.actionLabel == "Next" and paid() == 900, B.text)

  -- no answer, then a late one
  G.db.paid[41001].unit = 200
  click(503)
  MOCK.flush(10)
  check("buy: no answer is not a purchase", B.state == "idle" and says("No answer") and paid() == 200, B.text)
  MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 503)
  check("buy: a late answer still counts", paid() == 900 and says("Bought"), B.text)

  -- moved on to something else before the answer came
  G.db.paid[41001].unit = 200
  click(504)
  B:Start(2589, { maxUnit = 13 })
  MOCK.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 504)
  check("buy: answer after moving on keeps the new search", paid() == 900 and B.state == "searching" and B.itemID == 2589, B.state)
  B:Cancel()
  G.db.paid = {}
end

-- ---------------------------------------------------------------- lost deposits and flips
do
  local L = G.Ledger
  local owl = "|cff1eff00|Hitem:42001:0:0:0:0:0:-4:1:60|h[Band of the Owl]|h|r"
  local bear = "|cff1eff00|Hitem:42001:0:0:0:0:0:-3:1:60|h[Band of the Bear]|h|r"
  MOCK.items[42001] = { name = "Band", sell = 300, stack = 1, quality = 2 }
  MOCK.items[42002] = { name = "Silk Cloth", sell = 5 }
  G.db.nameToID["silk cloth"], G.db.nameToID["band"] = 42002, 42001
  local silk = "|cffffffff|Hitem:42002|h[Silk Cloth]|h|r"
  C_Item.GetItemLink = function(loc) return loc.link end
  C_AuctionHouse.CalculateItemDeposit = function(_, d, q) return ({ 100, 400, 1200 })[d] * q end
  C_AuctionHouse.CalculateCommodityDeposit = function(_, d, q) return d * q end
  local HOUR = 3600
  local function look(...)
    MOCK.inbox = { ... }
    for _, m in ipairs(MOCK.inbox) do m.daysLeft = 30 - (MOCK.now - m.at) / 86400 end
    MOCK.fire("MAIL_INBOX_UPDATE")
  end
  local function bought(link, id, n, price, name) return { at = MOCK.now, item = { id, n }, link = link, invoice = { "buyer", name, "Amy", price, price, 0, 0, 0, 0, 0, n } } end
  local function sold(name, n, gross, deposit) return { at = MOCK.now, invoice = { "seller", name, "Bob", gross, gross, deposit, gross * 0.05, 0, 0, 0, n } } end
  local function back(why, link, id, n, money) return { at = MOCK.now, item = { id, n }, link = link, money = money, subject = "Auction " .. why .. ": " .. link:match("%[(.-)%]") } end
  local function post(link, dur, price) hookedPost.item({ link = link }, dur, 1, nil, price); MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 1) end
  local function reset() G.db.ledger, G.db.mailSeen, G.db.posts = {}, {}, {}; look() end
  local function flip(name) for _, r in ipairs(L:Flips()) do if r.name == name then return r end end end
  local function lost() local n, sum = 0, 0; for _, e in ipairs(G.db.ledger) do if e.kind == "ahdeposit" then n, sum = n + 1, sum + e.amount end end return n, sum end

  -- bought, expired, cancelled, sold on the third try
  reset()
  look(bought(bear, 42001, 1, 5000, "Band"))
  check("flip: bought gear keeps its full name", G.db.ledger[1].name == "Band of the Bear" and G.Suffix(G.db.ledger[1].item) ~= 0, G.db.ledger[1].name)
  check("flip: not sold yet", L.FlipStatus(flip("Band of the Bear")) == "Not sold yet")
  post(bear, 3, 9000)
  check("deposit noted when listing", #G.db.posts == 1 and G.db.posts[1].deposit == 1200)
  local r = flip("Band of the Bear")
  check("flip: listed", L.FlipStatus(r) == "Listed" and r.risk == 1200)
  MOCK.now = MOCK.now + 25 * HOUR
  check("flip: ended, look in the mail", L.FlipStatus(flip("Band of the Bear")) == "Check mail")
  look(back("expired", bear, 42001, 1))
  local n, sum = lost()
  check("expired: deposit booked as lost", n == 1 and sum == 1200 and #G.db.posts == 0, sum)
  MOCK.fire("MAIL_INBOX_UPDATE"); AutoLootMailItem(1); MOCK.fire("MAIL_INBOX_UPDATE")
  check("expired: booked once", lost() == 1)
  check("flip: didn't sell", L.FlipStatus(flip("Band of the Bear")) == "Didn't sell" and flip("Band of the Bear").profit == -1200)
  check("flip: break-even covers lost deposits", L.BreakEven(flip("Band of the Bear")) == math.ceil(6200 / 0.95), L.BreakEven(flip("Band of the Bear")))
  post(bear, 2, 8500)
  MOCK.now = MOCK.now + HOUR
  look(back("canceled", bear, 42001, 1))
  n, sum = lost()
  check("cancelled: deposit booked as lost", n == 2 and sum == 1600, sum)
  post(bear, 3, 8000)
  MOCK.now = MOCK.now + 5 * HOUR
  look(sold("Band", 1, 8000, 1200)) -- the invoice may leave out the "of the ..." part
  r = flip("Band of the Bear")
  check("flip: sold, all costs in", r.left == 0 and r.paid == 5000 and r.lost == 1600 and r.tries == 2 and r.cut == 400 and r.got == 7600 and r.profit == 1000, r.profit)
  check("sale takes the listing's full name", G.db.ledger[#G.db.ledger].name == "Band of the Bear")
  local inc, spent = L:Totals()
  check("totals count lost deposits", inc == 7600 and spent == 6600, spent)
  check("profit by item counts them too", #L:ByItem() == 1 and L:ByItem()[1].profit == 1000)
  check("csv: lost deposit", L:CSV():find('Lost deposit,"Band of the Bear",1,-1200,"expired"', 1, true) ~= nil, L:CSV())
  check("csv: flips", L:FlipsCSV():find(',5000,1600,2,400,7600,1000,Sold,', 1, true) ~= nil, L:FlipsCSV())

  -- the Sell tab's minimum covers lost deposits too
  do
    local S = G.Seller
    local vkey = G.KeyFromLink(bear)
    reset()
    G.RememberName(vkey, "Band of the Bear", 2)
    MOCK.bags = { [0] = { [1] = { id = 42001, count = 1, link = bear } } }
    look(bought(bear, 42001, 1, 5000, "Band"))
    check("sell: break-even before any loss", S:Row(vkey).breakEven == math.ceil(5000 / 0.95), S:Row(vkey).breakEven)
    post(bear, 3, 9000); MOCK.now = MOCK.now + 25 * HOUR
    look(back("expired", bear, 42001, 1))
    G.Scanner.listings = { [vkey] = { { 3000, 1 } } }
    local row = S:Row(vkey)
    check("sell: break-even includes the lost deposit", row.lost == 1200 and row.breakEven == math.ceil(6200 / 0.95) and row.breakEven == L.BreakEven(flip("Band of the Bear")), row.breakEven)
    check("sell: never suggests less than that", not row.price or row.price >= row.breakEven, row.price)
    S.key, S.price, S.qty = vkey, 6000, 1; S:Reprice(); S.price = 6000
    check("sell: warns between the price paid and break-even", S:Info().loss and math.abs(S:Info().profit - (5700 - 6200)) < 1)
    S:Clear()
    flip("Band of the Bear").buy.kept = true; G:Fire("LEDGER_UPDATED")
    check("sell: a kept item has no lost deposits to win back", S:Row(vkey).lost == 0)
    MOCK.bags, G.Scanner.listings = {}, {}
  end

  -- two names of one item, sold under the plain name: the price tells them apart
  reset()
  look(bought(bear, 42001, 1, 1000, "Band"), bought(owl, 42001, 1, 2000, "Band"))
  post(bear, 3, 5000); post(owl, 3, 7000)
  look(sold("Band", 1, 7000, 1200))
  check("sale matched by price", flip("Band of the Owl").left == 0 and flip("Band of the Bear").left == 1)
  reset()
  look(bought(bear, 42001, 1, 1000, "Band"), bought(owl, 42001, 1, 2000, "Band"))
  look(sold("Band", 1, 7000, 1200))
  check("can't tell which: no guess", flip("Band of the Owl").left == 1 and flip("Band of the Bear").left == 1)

  -- sold to a vendor, then got back
  do
    local vkey = G.KeyFromLink(bear)
    local function vendor(n) L:Add("vsale", vkey, n or 1, 300 * (n or 1), "merchant", MOCK.now, "Band of the Bear") end
    reset()
    look(bought(bear, 42001, 1, 5000, "Band"))
    MOCK.now = MOCK.now + 60
    look(bought(bear, 42001, 1, 4000, "Band"))
    MOCK.now = MOCK.now + 60; vendor()
    MOCK.now = MOCK.now + 60; vendor()
    local fl = L:Flips()
    check("vendor: both sold", L.FlipStatus(fl[1]) == "Sold (vendor)" and L.FlipStatus(fl[2]) == "Sold (vendor)")
    L:Restore(fl[1])
    fl = L:Flips()
    check("restore: the clicked one is unsold, the other stays sold", fl[1].left == 1 and fl[1].got == 0 and fl[2].left == 0 and fl[2].got == 300, L.FlipStatus(fl[1]))
    check("restore: the vendor's money is out of the totals", L:Totals() == 300)
    MOCK.now = MOCK.now + 60
    look(sold("Band of the Bear", 1, 8000, 1200))
    check("restore: a later sale counts for it", L:Flips()[1].left == 0 and L.FlipStatus(L:Flips()[1]) == "Sold" and L:Flips()[1].got == 7600)
    -- one sale of two pieces, one restored
    reset()
    look(bought(bear, 42001, 1, 5000, "Band"))
    MOCK.now = MOCK.now + 60
    look(bought(bear, 42001, 1, 4000, "Band"))
    MOCK.now = MOCK.now + 60; vendor(2)
    L:Restore(L:Flips()[1])
    fl = L:Flips()
    check("restore: only its share of a bigger sale", fl[1].left == 1 and fl[2].left == 0 and L:Totals() == 300, L:Totals())

    -- vendor buyback undoes the sale by itself
    reset()
    look(bought(bear, 42001, 1, 5000, "Band"))
    MOCK.merchant, MOCK.money = {}, 100000
    G.db.vendorSell[42001] = 300
    MOCK.bags = { [0] = { [1] = { id = 42001, count = 1, link = bear } } }
    MOCK.now = MOCK.now + 60
    MOCK.fire("MERCHANT_SHOW")
    MOCK.bags[0][1] = nil; MOCK.money = MOCK.money + 300
    MOCK.fire("BAG_UPDATE_DELAYED")
    check("buyback: sold first", #L:Flips() == 1 and L:Flips()[1].left == 0)
    MOCK.buyback = { { link = bear, price = 300, count = 1 } }
    BuybackItem(1)
    MOCK.fire("BAG_UPDATE_DELAYED")
    check("buyback: nothing until it arrives", L:Flips()[1].left == 0)
    MOCK.bags[0][1] = { id = 42001, count = 1, link = bear }; MOCK.money = MOCK.money - 300
    MOCK.fire("BAG_UPDATE_DELAYED")
    check("buyback: unsold again, totals even", L:Flips()[1].left == 1 and L:Totals() == 0)
    MOCK.bags[0][1] = nil; MOCK.money = MOCK.money + 300
    MOCK.fire("BAG_UPDATE_DELAYED")
    check("buyback: selling it again counts once", L:Totals() == 300)
    MOCK.fire("MERCHANT_CLOSED")

    -- clicking the status
    G.UI:Show("ledger")
    local page, view, list = G.UI.pages.ledger, nil, nil
    for _, c in ipairs({ page:GetChildren() }) do
      if c._text == "Transactions" then view = c end
      if c.columns and c.columns[9] then list = c end
    end
    view:Click()
    local row = list.rows[1]
    row.buttons[9]:Click()
    check("status: first click only asks", row.cells[9]._text:find("Restore?", 1, true) ~= nil and L:Totals() == 300, row.cells[9]._text)
    MOCK.flush(5)
    check("status: the question goes away", row.cells[9]._text:find("Sold (vendor)", 1, true) ~= nil, row.cells[9]._text)
    row.buttons[9]:Click(); row.buttons[9]:Click()
    check("status: second click restores", row.cells[9]._text:find("Not sold yet", 1, true) ~= nil and L:Totals() == 0, row.cells[9]._text)
    row.buttons[9]:Click()
    check("status: nothing to restore, nothing happens", row.cells[9]._text:find("Not sold yet", 1, true) ~= nil)
    view:Click(); view:Click()
    MOCK.bags = {}
  end

  -- goods sold in parts, across two purchases
  reset()
  look(bought(silk, 42002, 10, 1000, "Silk Cloth"))
  MOCK.now = MOCK.now + 600
  look(bought(silk, 42002, 20, 4000, "Silk Cloth"))
  hookedPost.commodity({ link = silk }, 3, 30, 300); MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 2)
  MOCK.now = MOCK.now + HOUR
  look(sold("Silk Cloth", 15, 4500, 45))
  local fl = L:Flips()
  check("sold stack counts every unit", G.db.ledger[#G.db.ledger].qty == 15, G.db.ledger[#G.db.ledger].qty)
  check("oldest purchase sells first", fl[1].left == 0 and fl[2].left == 15 and fl[1].got == 2850 and fl[2].got == 1425)
  check("part sold: profit on that part", fl[2].profit == 1425 - 1000 and L.FlipStatus(fl[2]) == "Listed", fl[2].profit)
  MOCK.now = MOCK.now + 24 * HOUR
  look(back("expired", silk, 42002, 15))
  check("only the unsold part's deposit is lost", select(2, lost()) == 45 and L:Flips()[2].lost == 45, select(2, lost()))

  -- listed without Gilded: say so instead of guessing
  reset()
  look(bought(bear, 42001, 1, 5000, "Band"))
  look(back("expired", bear, 42001, 1))
  r = flip("Band of the Bear")
  check("unknown deposit is marked", r.unknown and r.lost == 0 and r.tries == 1)
  AutoLootMailItem(1) -- taken, and no inbox update after it
  -- the game gives the deposit back: nothing lost
  post(bear, 3, 9000); MOCK.now = MOCK.now + 25 * HOUR
  look(back("expired", bear, 42001, 1, 1200))
  check("returned deposit isn't lost", lost() == 1 and #G.db.posts == 0)
  AutoLootMailItem(1)
  -- another player's mail with that subject
  local fake = back("expired", bear, 42001, 1); fake.canReply = true; fake.at = MOCK.now - 4000
  look(fake)
  check("player mail ignored", lost() == 1)
  -- the attachment's name loads late; taking it books it anyway
  post(bear, 3, 9000); MOCK.now = MOCK.now + 25 * HOUR
  local slow = back("expired", bear, 42001, 1); slow.unloaded = true
  look(slow)
  check("waits for the item's name", lost() == 1)
  slow.unloaded = nil; MOCK.fire("MAIL_INBOX_UPDATE")
  check("booked once it has loaded", lost() == 2 and select(2, lost()) == 1200)
  -- refused or never answered posts don't count
  hookedPost.item({ link = bear }, 3, 1, nil, 9000); MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
  MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 3)
  check("refused listing not noted", #G.db.posts == 0)
  hookedPost.item({ link = bear }, 3, 1, nil, 9000); hookedPost.confirm({ link = bear }, 3, 1, nil, 9000); MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 4)
  check("confirmed listing noted once", #G.db.posts == 1)

  -- a sale booked by 1.12 is still in the mailbox after updating: don't book it again
  reset()
  MOCK.now = MOCK.now + 9 * HOUR
  G.db.ledgerSeen = { ["ahsale|Silk Cloth|Bob|950|1"] = { MOCK.now } }
  L:MoveMarks()
  look(sold("Silk Cloth", 15, 1000, 0))
  check("no double booking after the update", #G.db.ledger == 0)

  -- the game may not know the buyer's name yet when the mail is first read
  reset()
  MOCK.now = MOCK.now + HOUR
  look(bought(bear, 42001, 1, 70000, "Band"), bought(bear, 42001, 1, 69900, "Band"))
  local sale = sold("Band of the Bear", 1, 100000, 1200)
  sale.invoice[3] = nil
  look(sale)
  sale.invoice[3] = "Bob"; MOCK.fire("MAIL_INBOX_UPDATE")
  local function sales() local n = 0; for _, e in ipairs(G.db.ledger) do if e.kind == "ahsale" then n = n + 1 end end return n end
  check("late buyer name: one sale", sales() == 1, sales())
  sale.invoice[3] = "Unknown"; MOCK.fire("MAIL_INBOX_UPDATE")
  check("name gone again: still one sale", sales() == 1, sales())
  local other = sold("Band of the Bear", 1, 100000, 1200); other.invoice[3] = "Amy"
  look(sale, other)
  check("another buyer, same price: a second sale", sales() == 2, sales())
  -- mailbox opened again hours later, still showing the old days left
  MOCK.now = MOCK.now + 3 * HOUR
  MOCK.fire("MAIL_INBOX_UPDATE")
  check("old days left after hours: nothing new", sales() == 2, sales())
  look(sale, other)
  check("and once refreshed", sales() == 2, sales())

  -- entries 1.12.1 counted twice are taken out, real pairs stay
  reset()
  local t = MOCK.now - 5 * HOUR
  local function had(when, amount) table.insert(G.db.ledger, { t = when, kind = "ahsale", item = 42001, name = "Band of the Bear", qty = 1, amount = amount, char = "Tester-Forever" }) end
  had(t, 95000); had(t + 2, 95000)                 -- one mail, read without and with the name
  had(t, 50000); had(t + 60, 50000)                -- two mails, two buyers
  G.db.ledgerSeen = { ["ahsale|Band of the Bear||95000|1"] = { t }, ["ahsale|Band of the Bear|Bob|95000|1"] = { t + 2 },
    ["ahsale|Band of the Bear|Bob|50000|1"] = { t }, ["ahsale|Band of the Bear|Amy|50000|1"] = { t + 60 } }
  G.db.ledgerRemoved = nil
  L:MoveMarks()
  check("double entry removed, real sales kept", sales() == 3 and L:Totals() == 195000 and #G.db.ledgerRemoved == 1 and G.db.ledgerSeen == nil, L:Totals())
  L:MoveMarks()
  check("cleaning up again changes nothing", sales() == 3)
  sale = sold("Band of the Bear", 1, 100000, 1200); sale.at = t
  look(sale)
  check("that mail still isn't new", sales() == 3, sales())

  -- the page
  reset()
  look(bought(bear, 42001, 1, 5000, "Band"), back("expired", bear, 42001, 1))
  table.insert(G.db.ledger, { t = MOCK.now, kind = "ahbuy", item = 42001, name = "Band of the Owl", qty = 1, amount = 10, char = "Tester-Forever" })
  G.UI:Show("ledger")
  local page, view, filter, flips = G.UI.pages.ledger, nil, nil, nil
  for _, c in ipairs({ page:GetChildren() }) do
    if c._text == "Transactions" then view = c elseif c._text == "All sources" then filter = c end
    if c.columns and c.columns[9] then flips = c end
  end
  local tx = page.errText
  for _, c in ipairs({ page:GetChildren() }) do
    if c.columns and c.columns[2].title == "Type" then
      for _, e in ipairs(c.data) do if e.name == "Band of the Owl" then tx = c.columns[3].text(e) end end
    end
  end
  check("ledger shows the full gear name for older entries", type(tx) == "string" and tx:find("Band of the Owl") ~= nil, tx)
  for _, c in ipairs({ page:GetChildren() }) do
    if c.columns and c.columns[2].title == "Type" then
      local n = #G.db.ledger
      c.rows[1]:Click("RightButton")
      check("plain right-click removes nothing", #G.db.ledger == n)
      local e = c.rows[1].data
      MOCK.shift = true; c.rows[1]:Click("RightButton"); MOCK.shift = false
      check("shift+right-click removes the entry", #G.db.ledger == n - 1)
      table.insert(G.db.ledger, e)
    end
  end
  view:Click()
  check("flips view", flips._shown and view._text == "Flips" and filter._text == "All flips" and #flips.data == 2, #flips.data)
  for _, row in ipairs(flips.rows) do
    if row.data then
      row._scripts.OnEnter(row)
      for _, c in ipairs(row.cells) do check("flip cell filled", c._text ~= nil and c._text ~= "") end
    end
  end
  local breakEven = flips.columns[6]
  check("break-even has its own column", breakEven.title == "Break even" and breakEven.sort(flips.data[1]) ~= nil)
  check("break-even rounds up", breakEven.text({ left = 1, qty = 1, paid = 1234500, lost = 0, got = 0 }):find("^|cffe6b422130|") ~= nil, breakEven.text({ left = 1, qty = 1, paid = 1234500, lost = 0, got = 0 }))
  local first = flips.rows[1]
  local buy = first.data.buy
  first:Click("RightButton")
  check("kept item leaves the flips", buy.kept and #flips.data == 1)
  filter:Click("RightButton")
  check("kept filter", filter._text == "Kept" and #flips.data == 1)
  flips.rows[1]:Click("RightButton")
  check("and can come back", buy.kept == nil and #flips.data == 0)
  view:Click(); view:Click()
  check("ledger page fine in every view", view._text == "Transactions" and filter._text == "All sources" and not (page.errText and page.errText._shown), page.errText and page.errText:GetText())
  reset()
end

-- ---------------------------------------------------------------- Shift+click searches the AH
do
  local ah = MOCK.makeAH()
  local BUY, ITEM, SELL = {}, {}, {}
  AuctionHouseFrameDisplayMode = { Buy = BUY, ItemBuy = ITEM, ItemSell = SELL }
  local box = CreateFrame("EditBox", nil, ah)
  local focused, category
  box.SetFocus = function() focused = true end
  ah.SearchBar = { SearchBox = box }
  -- like Blizzard's: refuses text unless the Buy tab is up
  ah.SetSearchText = function(self, text)
    if self.mode ~= BUY and self.mode ~= ITEM then return false end
    box:SetText(text)
    return true
  end
  ah.SetDisplayMode = function(self, m) self.mode = m end
  ah.GetCategoriesList = function() return { SetSelectedCategory = function(_, c) category = c end } end
  local savedOpen, savedStart = G.Scanner.ahOpen, G.Buyer.Start
  local bought
  G.Buyer.Start = function() bought = true end
  local function reset(mode) ah.mode, focused, category, bought = mode, false, "Weapons", false; box:SetText("") end
  local function lists(page)
    local out = {}
    for _, c in ipairs({ page:GetChildren() }) do if c.columns then out[#out + 1] = c end end
    return out
  end
  local function shiftClick(list, row)
    list:SetData({ row })
    MOCK.shift = true; list.rows[1]:Click("LeftButton"); MOCK.shift = false
  end

  G.Scanner.ahOpen = true
  -- one row per list, shaped the way each tab builds it; the page needn't have real data
  local cases = {
    { "flips", { 2589, 1, 5, 13, 8, "scan", 5 } }, { "ahflips", { 2589, 1, 5, 13, 8, "scan", 5, 9, "history", 12, 13 } },
    { "shop", { itemID = 2589, need = 1, have = 0, unit = 5, total = 5, src = "ah" } },
    { "sell", { itemID = 2589, count = 1 } }, { "bags", { itemID = 2589, count = 1, vendorTotal = 13 } },
    { "search", { itemID = 2589, name = "Linen Cloth" } },
    { "craft", { out = 2589, name = "Recipe name", reagents = {}, known = true, cost = 1, best = 1 } },
  }
  MOCK.items[2589] = MOCK.items[2589] or { name = "Linen Cloth", sell = 13 }
  for _, c in ipairs(cases) do
    local l = lists(G.UI.pages[c[1]])
    check("search: " .. c[1] .. " has a list", #l > 0)
    for _, list in ipairs(l) do
      reset(BUY)
      shiftClick(list, c[2])
      check("search: Shift+click on " .. c[1], box:GetText() == "Linen Cloth" and focused and not bought, box:GetText())
    end
  end
  check("search: category cleared", category == nil)

  -- names: the full "of the ..." name, never just the ending
  check("search: ledger keeps the full gear name", G.UI.RowName({ item = 2589, name = "Linen Cloth of the Owl" }) == "Linen Cloth of the Owl")
  check("search: ledger entry with no item id", G.UI.RowName({ name = "Band of the Owl" }) == "Band of the Owl")
  check("search: named gear row", G.UI.RowName({ key = 2589, name = "of the Owl" }) == "Linen Cloth")
  check("search: no color codes", not G.UI.RowName({ itemID = 2589 }):find("|"))
  check("search: name not loaded yet", G.UI.RowName({ key = 777123, name = "of the Owl" }) == nil)

  -- from the auction house's Sell tab, it switches to Buy first
  reset(SELL)
  G.AHTab:Search("Linen Cloth")
  check("search: switches to the Buy tab", ah.mode == BUY and box:GetText() == "Linen Cloth")
  -- an open item page stays up until you search
  reset(ITEM)
  G.AHTab:Search("Linen Cloth")
  check("search: item page left alone", ah.mode == ITEM and box:GetText() == "Linen Cloth")

  -- the item page: its heading, and its listings (which must not buy)
  reset(BUY)
  G.ItemView:Open(2589, { noSearch = true })
  G.ItemView.head:Click("LeftButton")
  check("search: plain click on the heading does nothing", box:GetText() == "")
  MOCK.shift = true; G.ItemView.head:Click("LeftButton"); MOCK.shift = false
  check("search: item heading", box:GetText() == "Linen Cloth")
  reset(BUY)
  shiftClick(G.ItemView.list, { unit = 5, qty = 1, commodity = true })
  check("search: a listing searches, never buys", box:GetText() == "Linen Cloth" and not bought)

  -- docked over the auction house: Gilded steps beside it and stays open
  G.AHTab.tab = nil
  G.AHTab:Create()
  G.AHTab:Dock()
  reset(BUY)
  G.AHTab:Search("Linen Cloth")
  check("search: undocks and stays open", not G.AHTab.docked and G.UI.frame:IsShown() and box:GetText() == "Linen Cloth")

  -- nothing breaks with the auction house closed or the name unknown
  G.Scanner.ahOpen = false
  reset(BUY)
  G.AHTab:Search("Linen Cloth")
  check("search: AH closed says so", box:GetText() == "" and MOCK.chat[#MOCK.chat]:find("open the auction house"))
  G.Scanner.ahOpen = true
  G.AHTab:Search(nil)
  check("search: unknown name says so", box:GetText() == "" and MOCK.chat[#MOCK.chat]:find("still loading"))
  G.Scanner.ahOpen, G.Buyer.Start = savedOpen, savedStart
end

-- ---------------------------------------------------------------- the listing queue
do
  local Q, S = G.Lister, G.Seller
  G.errors = {}
  local bear = "|cff1eff00|Hitem:43001:0:0:0:0:0:-3:1:60|h[Hood of the Bear]|h|r"
  local kBear = G.KeyFromLink(bear)
  G.RememberName(kBear, "Hood of the Bear", 2)
  MOCK.items[43001] = { name = "Hood", sell = 300, stack = 1, quality = 2 }
  MOCK.items[43002] = { name = "Ring", sell = 10, stack = 1 }
  MOCK.items[43003] = { name = "Wool", sell = 5 }
  MOCK.items[43004] = { name = "Junk Axe", sell = 5000, stack = 1 }
  MOCK.items[43005] = { name = "My Hat", sell = 10, stack = 1 }
  MOCK.items[43006] = { name = "Mat", sell = 1 }
  local posts, refuse = {}, false
  local function at(loc) return MOCK.bags[loc[1]][loc[2]] end
  C_Item.GetItemLink = function(loc) local s = at(loc); return s.link or ("|cffffffff|Hitem:" .. s.id .. "|h[" .. MOCK.items[s.id].name .. "]|h|r") end
  local function post(kind) return function(loc, d, q, a, b) posts[#posts + 1] = { id = at(loc).id, dur = d, qty = q, price = b or a, loc = loc, kind = kind } return false end end
  C_AuctionHouse.PostItem, C_AuctionHouse.PostCommodity = post("item"), post("commodity")
  hooksecurefunc(C_AuctionHouse, "PostItem", function(loc, d, q, _, p) hookedPost.item(loc, d, q, nil, p) end)
  hooksecurefunc(C_AuctionHouse, "PostCommodity", function(loc, d, q, p) hookedPost.commodity(loc, d, q, p) end)
  C_AuctionHouse.IsSellItemValid = function() return true end
  C_AuctionHouse.GetItemCommodityStatus = function(loc) local id = at(loc).id; return (id == 43003 or id == 43006) and 2 or 1 end
  C_AuctionHouse.CalculateItemDeposit = function(_, d, q) return ({ 100, 400, 1200 })[d] * q end
  C_AuctionHouse.CalculateCommodityDeposit = function(_, d, q) return d * q end
  ItemLocation = { CreateFromBagAndSlot = function(_, b, s) return { b, s } end }
  MOCK.itemResults = {
    [43001] = { { auctionID = 1, buyoutAmount = 9000, quantity = 1, itemLink = bear } },
    [43002] = { { auctionID = 2, buyoutAmount = 5000, quantity = 1 } },
    [43004] = { { auctionID = 3, buyoutAmount = 2000, quantity = 1 } },
    [43005] = { { auctionID = 4, buyoutAmount = 3000, quantity = 1 } } }
  MOCK.commodity = { [43003] = { { unitPrice = 200, quantity = 50, numOwnerItems = 0 } }, [43006] = { { unitPrice = 50, quantity = 50, numOwnerItems = 0 } } }
  local function bought(id, name, qty, amount, ago) return { t = MOCK.now - (ago or 60), kind = "ahbuy", item = id, name = name, qty = qty, amount = amount } end
  local function setup()
    Q:Stop(); S:Clear(); MOCK.flush(30)
    G.db.ledger = { bought(kBear, "Hood of the Bear", 1, 4000), bought(43002, "Ring", 2, 4000), bought(43003, "Wool", 10, 1000),
      bought(43004, "Junk Axe", 1, 1000), bought(43006, "Mat", 5, 100) }
    G.db.posts, G.db.returned, G.db.neverList, G.db.paid, G.db.shopping = {}, {}, {}, {}, {}
    S:NotePaid(43006, 20, true) -- bought from the shopping list
    G:Fire("LEDGER_UPDATED")
    MOCK.bags = { [0] = { { id = 43001, count = 1, link = bear }, { id = 43002, count = 1 }, { id = 43002, count = 1 }, { id = 43003, count = 15 },
      { id = 43004, count = 1 }, { id = 43005, count = 1 }, { id = 43006, count = 5 } } }
    MOCK.money, posts = 100000, {}
    G.settings.sellDuration, G.settings.autoList, G.settings.autoScan = 2, true, false
  end
  -- the game's answers
  local function results()
    MOCK.flush(1)
    local id = S.key and G.BaseID(S.key)
    if S.state ~= "checking" then return end
    if MOCK.commodity[id] then MOCK.fire("COMMODITY_SEARCH_RESULTS_UPDATED", id)
    else MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = id, itemSuffix = 0 }) end
    MOCK.flush(1)
  end
  local function settle() for _ = 1, 12 do results() end end
  local function accept()
    local p = posts[#posts]
    local s = at(p.loc)
    s.count = s.count - p.qty
    if s.count <= 0 then MOCK.bags[p.loc[1]][p.loc[2]] = nil end
    MOCK.fire("AUCTION_HOUSE_AUCTION_CREATED", 1)
    settle()
  end

  setup()
  MOCK.fire("AUCTION_HOUSE_SHOW")
  settle()
  check("queue: starts by itself and waits for a click", Q.state == "on" and Q.key == kBear and #posts == 0 and Q.frame:IsShown(), Q.state)
  check("queue: counts only what it should list", #Q:Plan() == 4, #Q:Plan())
  Q:Click(); Q:Click()
  check("queue: one click, one listing, 8h", #posts == 1 and posts[1].id == 43001 and posts[1].dur == 2 and posts[1].price == 8999, #posts)
  accept()
  check("queue: moves on without posting", #posts == 1 and Q.key == 43002 and S.state == "ready", Q.key)
  Q:Click(); accept(); Q:Click(); accept()
  check("queue: both rings, one each", #posts == 3 and posts[2].id == 43002 and posts[3].id == 43002 and posts[3].qty == 1)
  check("queue: own supply stays (10 of 15)", Q.key == 43003 and S.qty == 10, S.qty)
  Q:Click(); accept()
  check("queue: done, vendor item held back", Q.state == "done" and #posts == 4 and posts[4].qty == 10 and Q.held[43004] == "a vendor pays more", Q.state)
  check("queue: never lists your own things or mats", MOCK.bags[0][6] and MOCK.bags[0][7].count == 5 and MOCK.bags[0][4].count == 5)
  Q:Click()
  check("queue: closes", Q.state == "off" and not Q.frame:IsShown())

  -- nobody bought it: it comes back in the mail and is lined up again, also things you never bought here
  setup(); G.db.ledger = {}; G:Fire("LEDGER_UPDATED")
  check("queue: nothing to do", #Q:Plan() == 0)
  MOCK.inbox = { { item = { 43005, 1 }, subject = "Auction expired: My Hat", daysLeft = 30 } }
  MOCK.fire("MAIL_INBOX_UPDATE"); MOCK.fire("MAIL_INBOX_UPDATE")
  check("queue: unsold item lined up once", #Q:Plan() == 1 and Q:Plan()[1].key == 43005 and Q:Plan()[1].qty == 1 and G.db.returned[43005].n == 1)
  MOCK.inbox = {}; MOCK.fire("MAIL_INBOX_UPDATE")
  Q:Start(); settle(); Q:Click(); accept()
  check("queue: relisted, then forgotten", #posts == 1 and posts[1].id == 43005 and G.db.returned[43005] == nil and Q.state == "done")

  -- skip, never, pause, stale prices, refusal
  setup(); Q:Start(); settle()
  Q:Skip()
  settle()
  check("queue: skip", Q.key == 43002 and #posts == 0)
  Q:Skip(true); settle()
  check("queue: never list", G.db.neverList[43002] and Q.key == 43003)
  S:Select(43005); settle()
  check("queue: pauses when you pick something else", Q.state == "paused" and S.key == 43005)
  Q:Click(); settle()
  check("queue: continues", Q.state == "on" and Q.key == 43003 and S.state == "ready" and #posts == 0, Q.key)
  MOCK.now = MOCK.now + 120
  MOCK.commodity[43003][1].unitPrice = 150
  Q:Click()
  check("queue: old prices are checked again first", #posts == 0)
  settle()
  check("queue: new price", S.price == 149, S.price)
  Q:Click()
  MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 1); settle()
  check("queue: refusal stays on the item", Q.key == 43003 and S.state == "ready" and G.db.posts[1] == nil and Q.frame.note:GetText():find("didn't accept"))

  -- no answer to the price check: tried twice, then left alone
  setup(); G.db.ledger = { bought(43002, "Ring", 1, 4000) }; G:Fire("LEDGER_UPDATED")
  local cheap, results0 = G.db.cheap, MOCK.itemResults
  G.db.cheap, G.db.cheapTime, G.Scanner.listings, MOCK.itemResults = { [43002] = { 7000, 1 } }, MOCK.now - 3600, {}, {}
  Q:Start(); MOCK.flush(1)
  check("queue: known price shows at once, no click yet", S.state == "checking" and Q.frame.price:GetText():find("checking what's listed now, prices from 1h ago") and Q.frame.post:GetText() == "Checking...", Q.frame.price:GetText())
  Q:Click()
  check("queue: a click in the first moment does nothing", #posts == 0)
  MOCK.flush(2)
  check("queue: no need to wait after 2 seconds", S.state == "checking" and Q.frame.post:GetText() == "List now", Q.frame.post:GetText())
  Q:Click()
  check("queue: lists without waiting", #posts == 1 and posts[1].price == 6999 and S.state == "posting", S.state)
  MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 1); Q:Stop(); posts = {}
  Q:Start(); MOCK.flush(20)
  check("queue: no answer: the last known price, clearly marked, still one click", Q.state == "on" and Q.unchecked == 43002 and S.price == 6999 and #posts == 0
    and Q.frame.price:GetText():find("not checked live, prices from 1h ago") and Q.frame.post:GetText() == "List anyway", Q.frame.price:GetText())
  Q:Click()
  check("queue: unchecked price lists on click", #posts == 1 and posts[1].price == 6999)
  MOCK.fire("AUCTION_HOUSE_SHOW_ERROR", 1); Q:Stop(); posts, G.db.cheap = {}, {}
  Q:Start(); MOCK.flush(20)
  MOCK.itemResults, G.db.cheap = results0, cheap
  check("queue: no answer and no known price: keeps the item and says so", Q.state == "stuck" and Q.key == 43002 and #posts == 0
    and Q.frame.price:GetText():find("didn't answer") and Q.frame.post:GetText() == "Try again" and not Q:Busy(), Q.state)
  Q:Click(); settle()
  check("queue: try again", Q.state == "on" and S.state == "ready" and #posts == 0)
  Q:Stop()
  -- one that gets no answer doesn't hold up the others, and comes back after them
  setup(); G.db.ledger = { bought(43002, "Ring", 1, 4000), bought(43003, "Wool", 10, 1000) }; G:Fire("LEDGER_UPDATED")
  Q:Start(); Q.tries[43002] = 3; Q:Next(); settle()
  check("queue: does the others first", Q.key == 43003 and S.state == "ready", Q.key)
  Q:Click(); accept(); MOCK.flush(1)
  check("queue: then comes back to it", Q.state == "stuck" and Q.key == 43002 and #posts == 1, Q.state)
  -- plain gear: the AH only finds it with the search that ignores item level
  local instant = G.IsGear
  G.IsGear = function(key) return G.BaseID(key) == 43002 end
  local before43 = MOCK.itemResults
  MOCK.itemResults = {}
  Q:Click(); MOCK.flush(1)
  check("queue: gear uses the sell search", MOCK.calls[#MOCK.calls] == "sellsearch:43002", MOCK.calls[#MOCK.calls])
  MOCK.itemResults = before43
  MOCK.itemResults[43002] = { { auctionID = 8, buyoutAmount = 100, quantity = 1, itemLink = "|cff1eff00|Hitem:43002:0:0:0:0:0:-3:1:60|h[Ring of the Bear]|h|r" }, { auctionID = 9, buyoutAmount = 6000, quantity = 1 } }
  settle()
  check("queue: other suffixes of it don't count", S.price == 5999, S.price)
  G.IsGear = instant
  MOCK.itemResults[43002] = { { auctionID = 2, buyoutAmount = 5000, quantity = 1 } }
  Q:Stop()
  -- gear with a suffix, the ways the real AH can answer
  do
    local AH, rows, full, has = C_AuctionHouse, nil, true, true
    local other = "|cff1eff00|Hitem:43001:0:0:0:0:0:-4:1:60|h[Hood of the Owl]|h|r"
    local function row(price, link, suffix) return { auctionID = price, buyoutAmount = price, quantity = 1, itemLink = link, itemKey = { itemID = 43001, itemLevel = 20, itemSuffix = suffix or 0 } } end
    local saved = { AH.HasFullItemSearchResults, AH.HasSearchResults, AH.RequestMoreItemSearchResults, AH.GetItemKeyFromItem }
    AH.HasFullItemSearchResults, AH.HasSearchResults = function() return full end, function() return has end
    local asked = 0
    AH.RequestMoreItemSearchResults = function() asked = asked + 1; return false end
    AH.GetItemKeyFromItem = function() return { itemID = 43001, itemLevel = 20, itemSuffix = 77 } end
    local ev, evOther = { itemID = 43001, itemLevel = 0, itemSuffix = 0 }, { itemID = 43001, itemLevel = 20, itemSuffix = 77 }
    local function pick(r) MOCK.timers = {}; MOCK.itemResults[43001] = r; S:Select(kBear) end
    setup()
    pick({ row(5000, other, 78), row(6000, bear, 77) })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", evOther)
    check("suffix: whatever key the event carries", S.live and #S.live == 1 and S.price == 5999, S.price)
    pick({ row(5000, other, 78), row(6100, nil, 77) })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev)
    check("suffix: known by the AH's own number when the link isn't loaded", S.price == 6099, S.price)
    pick({ row(5000, other, 78), row(6200, bear, 77) })
    MOCK.flush(1)
    check("suffix: leftovers aren't trusted right away", S.state == "checking")
    MOCK.flush(3)
    check("suffix: results without an event are found", S.state == "ready" and S.price == 6199, S.price)
    pick({ row(5000, other, 78) })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev)
    check("suffix: none listed is an answer", S.state == "ready" and S.live and #S.live == 0)
    full = false
    pick({ row(5000, other, 78) })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev); MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev)
    check("suffix: asks for the next page once", asked == 1 and S.state == "checking", asked)
    MOCK.itemResults[43001] = { row(5000, other, 78), row(5100, other, 78), row(6300, bear, 77) }
    MOCK.fire("ITEM_SEARCH_RESULTS_ADDED", ev)
    check("suffix: found on the next page", S.price == 6299, S.price)
    full = true
    pick({ { auctionID = 1, buyoutAmount = 5000, quantity = 1 } })
    MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev)
    check("suffix: unreadable rows are not 'none listed'", S.state == "checking")
    has = false
    pick({}); MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", ev)
    check("suffix: the only one on the market is a quick answer", S.state == "ready" and S.live and #S.live == 0, S.state)
    pick({}); MOCK.fire("ITEM_SEARCH_RESULTS_UPDATED", evOther); MOCK.flush(3)
    check("suffix: also when the event names another key", S.state == "ready" and S.live and #S.live == 0, S.state)
    pick({}); MOCK.flush(20)
    check("suffix: no answer at all", S.state == "ready" and not S.live)
    local lines = #MOCK.chat
    SlashCmdList.GILDED("check")
    check("check command says what was asked", MOCK.chat[lines + 1]:find("Hood") and MOCK.chat[lines + 2]:find("sell search, sort 4"), MOCK.chat[lines + 2])
    AH.HasFullItemSearchResults, AH.HasSearchResults, AH.RequestMoreItemSearchResults, AH.GetItemKeyFromItem = unpack(saved, 1, 4)
    MOCK.itemResults[43001] = { { auctionID = 1, buyoutAmount = 9000, quantity = 1, itemLink = bear } }
    S:Clear()
  end
  -- the full scan waits for the queue
  setup(); Q:Start(); settle()
  G.settings.autoScan, G.db.lastScan = true, 0
  local function scans() local n = 0; for _, c in ipairs(MOCK.calls) do if c == "replicate" then n = n + 1 end end return n end
  local before = scans()
  MOCK.fire("AUCTION_HOUSE_SHOW"); MOCK.flush(1)
  check("scan: waits while you're listing", scans() == before and Q:Busy())
  Q:Stop(); MOCK.flush(2)
  check("scan: starts when the queue is closed", scans() == before + 1, scans() - before)
  -- closing the AH takes the list away: nothing is stored
  local stored = G.db.cheap
  MOCK.replicate = {}
  for n = 1, 4000 do MOCK.replicate[n] = { name = "Wool", count = 1, buyout = 100, id = 43003 } end
  G.Scanner:Process()
  G.Scanner.ahOpen, MOCK.replicate = false, {}
  MOCK.flush(1)
  check("scan: half a scan is dropped", G.db.cheap == stored and not G.Scanner.scanning and not G.Scanner.processing, G.Scanner.status)
  G.Scanner.ahOpen, G.settings.autoScan = true, false
  -- jobs hand the frame back, and an error in one is reported
  local n, ended = 0, nil
  G.Spread("t", function() for _ = 1, 4000 do n = n + 1; G.Breathe() end return "x" end, function(ok, r) ended = ok and r end)
  check("job: first slice only", n == 1500 and not ended, n)
  MOCK.flush(0)
  check("job: finishes", n == 4000 and ended == "x")
  G.errors = {}
  G.Spread("t", function() error("oops") end, function(ok) ended = ok end)
  check("job: errors are reported", ended == false and #G.errors == 1)
  G.errors = {}
  setup(); G.db.ledger = { bought(43002, "Ring", 1, 4000) }; G:Fire("LEDGER_UPDATED")
  -- can't pay the deposit
  Q:Start(); MOCK.money = 10; settle()
  check("queue: no gold for the deposit", Q.held[43002] == "not enough gold for the deposit")
  -- a market below break-even is listed at break-even
  setup(); G.db.ledger = { bought(43002, "Ring", 1, 9500) }; G:Fire("LEDGER_UPDATED"); Q:Start(); settle()
  check("queue: never below break-even", S.price == 10000, S.price)
  MOCK.fire("AUCTION_HOUSE_CLOSED"); MOCK.flush(1)
  check("queue: closing the AH ends it", Q.state == "off" and S.key == nil and not Q.frame:IsShown())
  G.settings.autoList = false
  MOCK.fire("AUCTION_HOUSE_SHOW"); MOCK.flush(1)
  check("queue: can be turned off", Q.state == "off")
  -- settings saved with the old 24h default move to 8h once
  G.db.sellDurationMoved, G.settings.sellDuration = nil, 3; G:Fire("DB_READY")
  check("queue: old 24h default moves to 8h", G.settings.sellDuration == 2)
  G.settings.sellDuration = 3; G:Fire("DB_READY")
  check("queue: your own choice stays", G.settings.sellDuration == 3)
  check("queue: no errors", #G.errors == 0, G.errors[1])
  MOCK.bags, MOCK.inbox = {}, {}
end

-- Pricing model 2: isolated US PvP Alliance snapshots. Keep sales even when
-- stock vanishes, but never book a free craft or resurrect an old buyout.
do
  local P, S, C = G.Prices, G.Scanner, G.Crafting
  local now = time()
  local mat, output, stack = 810001, 810002, 810003
  local items = {
    [mat] = {0, 0, 0, 0, 0, 1, 3, 0, now - 100},
    [output] = {500000, 500000, 1, 0, 0, 0, 0, 0, now - 100},
    [stack] = {50, 50, 10, 0, 0, 0, 0, 0, now - 100, 50, -10},
  }
  G.cdb.house, G.settings.source, G.settings.ahCut = 110, "auto", 0.05
  G.db.prices, G.db.history, G.db.cheap, G.db.cheapTime, G.db.sales = {}, {}, {}, nil, {}
  S.listings, S.listingsTime = {}, nil
  GildedSyncData = { time = now, salesSince = now - 90000, vendorSell = {}, houses = { [110] = { items = items } } }
  local recipe = { out = output, outQty = 1, reagents = { [mat] = 10 } }
  C:Evaluate(recipe)
  check("empty row is not a price", not P:Get(mat) and not P:Value(mat) and not P:BuyCost(mat))
  check("empty row preserves demand", P:Sales(mat).perDay == 3)
  check("unpriced craft has no profit", recipe.missing and not recipe.best and not recipe.ahProfit and not recipe.vendorProfit)
  G.db.vendorBuy[mat] = 300
  check("vendor used when AH empty", C:Evaluate(recipe).cost == 3000 and not recipe.missing)
  G.db.vendorBuy[mat] = nil
  check("whole stack requires full buyout", P:BuyCost(stack, 1) == 500)
  items[stack] = {50, 50, 11, 0, 0, 0, 0, 0, now - 100, 50, -10, 60, -1}
  check("small whole lot can cost less than the lowest unit price stack", P:BuyCost(stack, 1) == 60)
  items[mat] = {10000, 100000, 10, 0, 0, 1, 3, 0, now - 100, 10000, 1, 100000, 9}
  C:Evaluate(recipe)
  check("craft consumes price tiers", recipe.cost == 910000 and recipe.ahProfit == -435000, recipe.cost)
  check("depth shortage blocks quote", not P:BuyCost(mat, 11))
  local mixed, via, n = P:BuyCost(mat, 10, 20000)
  check("AH plus vendor split", mixed == 190000 and via == "mixed" and n == 1)
  G.db.shopping = { [mat] = 10 }
  local shop = C:ShoppingRows()[1]
  check("shopping uses depth and preserves highest tier", shop.total == 910000 and shop.maxUnit == 100000)
  local data = {}
  P:Diagnostics(mat, function(k, v) data[k] = v end)
  check("observation and publication visible separately", data["Feed observation"] and data.Published and data["Price confidence"] == "Low")
  local rows = { [mat] = {{ 20000, 1 }, { 90000, 9 }} }
  P:StoreScan(rows, now - 50)
  S.listings, S.listingsTime = rows, now - 50
  check("new publication does not outrank fresher scan", P:Get(mat).src == "scan" and P:BuyCost(mat, 10) == 830000)
  P:StoreScan({}, now - 20)
  check("negative observation supersedes stale feed", not P:Get(mat) and G.db.prices[mat][4] == now - 20)
  G.settings.source = "sync"
  items[mat][4], items[mat][5] = 1, 5000
  G.Vendor:LearnSell(mat, 15000)
  GildedSyncData.vendorSell[mat] = 15000
  check("explicit sync finds flip even with newer scan", #S:Flips() == 1 and S:Flips()[1][7] == 10000)
  G.settings.source = "auto"
  items[mat][9] = now - 10
  check("restock clears absence", P:Get(mat).src == "sync")
  local low, market = P.Stats({ { 10000, 1 }, { 100000, 4 } })
  check("bargain leaves market intact", low == 10000 and market == 100000)
  check("round half up", select(2, P.Stats({ { 12.5, 2 } })) == 13)
  local d = G.Day() - 1
  G.db.history[mat] = { [d - 1] = {1, 1}, [d - 2] = {1, 1} }
  P:Observe(mat, 100, 100, 5, d * 86400 + 10)
  P:Observe(mat, 50, 900, 4, d * 86400 + 10)
  P:Observe(mat, 90, 110, 6, d * 86400 + 20)
  check("duplicates and legacy excluded from mean", P:HistoryAvg(mat) == 105 and G.db.history[mat][d][8] == 2)
  check("no mixed-model reference", select(2, P:Reference(mat)) == "market")
  local function b36(n)
    local chars, result = "0123456789abcdefghijklmnopqrstuvwxyz", ""
    repeat local pos = n % 36 + 1; result = chars:sub(pos, pos) .. result; n = math.floor(n / 36) until n == 0
    return result
  end
  GildedHistoryData = {houses = {[110] = {[mat] = b36(d) .. ".3c.2s.9." .. b36(d * 86400 + 15) .. ".3.a0"}}}
  local day = P:Days(mat)[d]
  check("history combines wider coverage with newer quantity", day[1] == 90 and day[2] == 120 and day[6] == 6, day[2])
  S.EstimateSales({[mat] = {{100, 20}}}, {[mat] = {{99, 20}}}, 3600, now)
  check("matched repricing is not a sale", G.db.sales[mat][1][2] == 0)
end

-- Source-specific gold and confirmed player trades.
do
  local L = G.Ledger
  G.db.ledger, G.db.posts = {}, {}
  local function chat(msg, line)
    MOCK.fire("CHAT_MSG_MONEY", msg, "", "", "", "", "", "", "", "", "", line)
  end
  YOU_LOOT_MONEY = "You loot %s"
  LOOT_MONEY_SPLIT = "Your share of the loot is %s."
  YOU_LOOT_MONEY_GUILD = "You loot %s (%s deposited to guild bank)"
  chat("You loot 1 Gold, 2 Silver, 3 Copper", 42)
  chat("You loot 1 Gold, 2 Silver, 3 Copper", 42)
  chat("Your share of the loot is 3 Silver, 4 Copper.", 43)
  chat("You loot 5 Copper (1 Gold deposited to guild bank)", 44)
  chat("Someone loots 100 Gold", 45)
  chat("You loot 6|TInterface\\MoneyFrame\\UI-SilverIcon:12|t", 46)
  MOCK.fire("PLAYER_MONEY")
  check("loot excludes guild deposits, duplicate chat and unrelated gold", #L:Entries("loot") == 4 and L:Totals(nil, "loot") == 11112, L:Totals(nil, "loot"))
  YOU_LOOT_MONEY, GOLD_AMOUNT = "Ihr plündert %s.", "%d Gold"
  chat("Ihr plündert 2 Gold.", 47)
  check("localized loot", L:Totals(nil, "loot") == 31112)
  MOCK.fire("QUEST_TURNED_IN", 1234, 200, 5000)
  MOCK.fire("QUEST_TURNED_IN", 4321, 100, 0)
  check("reward counted without XP or zero payout", L:Totals(nil, "quest") == 5000 and #L:Entries("quest") == 1)
  check("raw total, no invented item profit", L:Totals(nil, "raw") == 36112 and #L:ByItem() == 0)
  MOCK.now = MOCK.now + 3600
  SlashCmdList.GILDED("gold")
  check("session report", MOCK.chat[#MOCK.chat]:find("per hour", 1, true))
  ERR_TRADE_COMPLETE, ERR_TRADE_CANCELLED = "Trade complete", "Trade cancelled"
  local paid, received, given, taken = 0, 0, {}, {}
  GetUnitName = function() return "Partner-Forever" end
  GetPlayerTradeMoney = function() return paid end
  GetTargetTradeMoney = function() return received end
  local function info(x) if x then return x[1], "icon", x[2] end end
  GetTradePlayerItemInfo = function(i) return info(given[i]) end
  GetTradeTargetItemInfo = function(i) return info(taken[i]) end
  local function link(x) return x and ("|Hitem:" .. x[3] .. "|h[" .. x[1] .. "]|h") end
  GetTradePlayerItemLink = function(i) return link(given[i]) end
  GetTradeTargetItemLink = function(i) return link(taken[i]) end
  local function open()
    MOCK.fire("TRADE_SHOW")
    MOCK.fire("TRADE_ACCEPT_UPDATE", 1, 0)
  end
  local function done()
    MOCK.fire("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)
    MOCK.fire("UI_INFO_MESSAGE", 1, ERR_TRADE_COMPLETE)
  end
  received = 20000
  open(); MOCK.fire("TRADE_CLOSED"); MOCK.flush(); done()
  open(); MOCK.fire("UI_ERROR_MESSAGE", 1, ERR_TRADE_CANCELLED); done()
  open(); MOCK.fire("TRADE_REQUEST_CANCEL"); done()
  check("cancel and timeout never pay", #L:Entries("trade") == 0)
  local cloth = { "Linen Cloth", 2, 2589 }
  L:Add("ahbuy", 2589, 2, 200, "mail", nil, "Linen Cloth")
  given = {cloth, [7] = {"Not traded", 1, 995}}
  open(); received = 300; MOCK.fire("TRADE_ACCEPT_UPDATE", 1, 1)
  MOCK.fire("TRADE_CLOSED"); given, received = {}, 0; done()
  local e = L:Entries("trade")[1]
  check("trade snapshots final offer and omits enchant slot", e and e.item == 2589 and e.qty == 2 and e.amount == 300 and #e.trade.given == 1)
  check("direct sale settles flip without AH cut", L:Flips()[1].profit == 100)
  paid, taken = 150, {cloth}
  open(); done()
  check("direct purchase item profit", L:ByItem(nil, "trade")[1].profit == 150)
  paid, received, taken = 40, 90, {}
  open(); done()
  given, taken, paid, received = {cloth}, {{"Ore, fine", 1, 2770}}, 0, 0
  open(); done()
  check("barter records both items", #L:Entries("trade") == 4 and #L:ByItem(nil, "trade") == 1)
  local got, spent, net = L:Totals(nil, "trade")
  check("trade gross and net", got == 390 and spent == 190 and net == 200)
  local csv = L:CSV("trade", true)
  check("trade export includes partner, sides, signed cost", csv:find("Partner%-Forever") and csv:find('"1x Ore, fine"',1,true) and csv:find(",-150,",1,true) and not csv:find("Quest"))
  L:Add("quest", nil, 1, 200, "raw", nil, "Other toon").char = "Other-Forever"
  check("character and source filters agree", L:Totals(nil,"raw",true) == 36112 and not L:CSV("raw",true):find("Other toon"))
  G.UI:Show("ledger")
  check("ledger renders new sources", not G.UI.pages.ledger.errText or not G.UI.pages.ledger.errText._shown)
  check("no event errors", #G.errors == 0, G.errors[1])
end

print(("%d passed, %d failed"):format(passed, failed))
return failed
