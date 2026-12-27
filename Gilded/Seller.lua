-- Gilded: sell engine. Lists what you can auction from your bags, works out a price, and
-- posts one listing per click. It never posts by itself: every listing is your click, after
-- a fresh look at what's listed right now. Calls match Blizzard's own Forever sell window
-- (prices are per unit; durations are 1 = 2h, 2 = 8h, 3 = 24h).
local _, G = ...
G = G or _G.Gilded
local S = {}
G.Seller = S

S.DURATIONS = { "2h", "8h", "24h" }
local PAID_DAYS = 14   -- what you paid longer ago than this no longer sets a minimum
S.PAID_DAYS = PAID_DAYS
local BARGAIN = 0.6    -- listings under this share of the usual price are bargains, not the market
local TROLL = 1.5      -- don't chase a cheapest listing this far above the usual price

-- state: idle | checking | ready | confirm | posting | posted
S.state = "idle"

local function changed() G:Fire("SELLER") end

-- ---------------------------------------------------------------- what you paid
-- shop = bought from the shopping list, to craft with
function S:NotePaid(key, unit, shop)
  G.db.paid = G.db.paid or {}
  self.lastPaid = { key, G.db.paid[key] }
  G.db.paid[key] = { unit = unit, t = time(), shop = shop or nil }
end
function S:UndoPaid() -- the purchase fell through
  if self.lastPaid then G.db.paid[self.lastPaid[1]] = self.lastPaid[2]; self.lastPaid = nil end
end
G:Listen("DB_READY", function()
  for key, p in pairs(G.db.paid or {}) do if p.t < time() - PAID_DAYS * 86400 then G.db.paid[key] = nil end end
end)

-- Latest purchase per item from the ledger. Mail only gives the plain item id, so named gear
-- is matched by its full name; otherwise "of the Bear" would get the price of "of the Owl".
local function ledgerPrices()
  local byItem, byName, cutoff = {}, {}, time() - PAID_DAYS * 86400
  for _, e in ipairs(G.db.ledger) do
    if (e.kind == "ahbuy" or e.kind == "vbuy") and e.t >= cutoff and (e.qty or 0) > 0 then
      local p = { unit = e.amount / e.qty, t = e.t }
      if e.item and (not byItem[e.item] or e.t >= byItem[e.item].t) then byItem[e.item] = p end
      if e.name and (not byName[e.name] or e.t >= byName[e.name].t) then byName[e.name] = p end
    end
  end
  return byItem, byName
end
local function paidFor(key, byItem, byName)
  local own = G.db.paid and G.db.paid[key]
  local booked
  if G.Suffix(key) == 0 then booked = byItem[key]
  else booked = byName[select(2, G.ItemName(key)) or ""] end
  if own and own.t < time() - PAID_DAYS * 86400 then own = nil end
  if own and booked then return (own.t >= booked.t and own or booked).unit end
  return (own or booked or {}).unit
end

-- ---------------------------------------------------------------- pricing
local function copperOK()
  local f = C_AuctionHouse and C_AuctionHouse.SupportsCopperValues
  return not f or f()
end
local function round(price, up)
  if not copperOK() then price = (up and math.ceil or math.floor)(price / 100) * 100; return math.max(price, 100) end
  return math.max((up and math.ceil or math.floor)(price), 1)
end

-- What it usually sells for, and where that number comes from.
function S:Value(key)
  if G.Suffix(key) ~= 0 then
    local est = G.Names:Estimate(key, true)
    if est then return est.price, est.src == "history" and "its usual price" or "estimated from its name" end
  end
  local usual, src = G.Prices:Reference(key)
  if usual and src == "history" then return usual, "its usual price" end
  return nil
end

-- listings = { {unit=, qty=, mine=}, ... }. Returns { price, why, ahead } or nil.
-- cost = the least you can take without losing money, before the AH cut.
function S.Suggest(listings, value, valueWhy, cost, cut)
  local list, total = {}, 0
  for _, l in ipairs(listings or {}) do list[#list + 1] = l; total = total + l.qty end
  table.sort(list, function(a, b) return a.unit < b.unit end)
  local price, why
  local low = list[1]
  if low and value and low.unit < value * BARGAIN and not low.mine then
    -- a few bargains will be bought up; lots of cheap stock is simply today's price
    local cheap, nextUp = 0, nil
    for _, l in ipairs(list) do
      if l.unit < value * BARGAIN then cheap = cheap + l.qty else nextUp = l; break end
    end
    if cheap <= math.max(2, total * 0.3) then
      if nextUp and nextUp.unit <= value * TROLL then
        price, why = nextUp.mine and nextUp.unit or nextUp.unit - 1, "just under the next one, skipping the bargains"
      else price, why = value, (valueWhy or "its usual price") .. ", skipping the bargains" end
    end
  end
  if not price and low then
    if low.mine then price, why = low.unit, "same as your own listing"
    elseif value and low.unit > value * TROLL then price, why = value, (valueWhy or "its usual price") .. "; the cheapest listed is far above it"
    else price, why = low.unit - 1, "1c under the cheapest" end
  end
  if not price and value then price, why = value, "none listed: " .. (valueWhy or "its usual price") end
  if not price then return nil end
  price = round(price)
  local floor = cost and round(cost / (1 - cut), true)
  if floor and price < floor then price, why = floor, "break-even: the market is below what it cost you" end
  local ahead = 0
  for _, l in ipairs(list) do if l.unit <= price and not l.mine then ahead = ahead + l.qty end end
  return { price = price, why = why, ahead = ahead, low = low and low.unit, raised = floor ~= nil and price == floor }
end

local function scanListings(key)
  local out = {}
  for _, l in ipairs(G.Scanner:CurrentListings()[key] or {}) do out[#out + 1] = { unit = l[1], qty = l[2] } end
  return out
end

-- ---------------------------------------------------------------- bags
local function location(bag, slot)
  if ItemLocation and ItemLocation.CreateFromBagAndSlot then return ItemLocation:CreateFromBagAndSlot(bag, slot) end
end
-- Where the item is right now (bags get reshuffled, so look again before every post).
function S:Find(key)
  for _, bag in ipairs(G.Vendor.BagSlots()) do
    for slot = 1, (G.Vendor.GetNumSlots(bag) or 0) do
      local id, _, bound = G.Vendor.ItemAt(bag, slot)
      if id == key and not bound then return location(bag, slot) end
    end
  end
end

local function call(name, ...)
  local f = C_AuctionHouse and C_AuctionHouse[name]
  if not f then return nil end
  local ok, res = pcall(f, ...)
  if ok then return res end
end

-- How many of each item in your bags can be auctioned: { [key] = count }, keys in bag order.
function S:Counts()
  local counts, order = {}, {}
  for _, bag in ipairs(G.Vendor.BagSlots()) do
    for slot = 1, (G.Vendor.GetNumSlots(bag) or 0) do
      local id, n, bound = G.Vendor.ItemAt(bag, slot)
      if id and not bound then
        if not counts[id] then
          local loc = G.Scanner.ahOpen and location(bag, slot)
          -- the game knows what can't be auctioned (quest items, conjured food...)
          if not loc or call("IsSellItemValid", loc, false) ~= false then order[#order + 1] = id; counts[id] = 0 end
        end
        if counts[id] then counts[id] = counts[id] + (n or 1) end
      end
    end
  end
  return counts, order
end

-- only = just that item, which saves pricing everything else in your bags
function S:Rows(only)
  local counts, order = self:Counts()
  if only then order = { counts[only] and only or nil } end
  local byItem, byName = ledgerPrices()
  local cut, rows = G.settings.ahCut or 0.05, {}
  for _, key in ipairs(order) do
    local paid, lost, unknown = paidFor(key, byItem, byName), 0, nil
    local flip = G.Ledger:Cost(key)
    if flip and flip.t >= time() - PAID_DAYS * 86400 then paid, lost, unknown = flip.paid, flip.lost, flip.unknown end
    local cost = paid and paid + lost
    local value, valueWhy = self:Value(key)
    local listings = (self.key == key and self.live) or scanListings(key)
    local sug = S.Suggest(listings, value, valueWhy, cost, cut)
    local vendor = G.Vendor:Sell(key) or 0
    local net = sug and sug.price * (1 - cut)
    rows[#rows + 1] = { itemID = key, count = counts[key], paid = paid, lost = lost, unknown = unknown, cost = cost,
      breakEven = cost and math.ceil(cost / (1 - cut)), value = value, sug = sug, low = sug and sug.low,
      price = sug and sug.price, net = net, profit = net and cost and net - cost or nil,
      vendor = vendor, vendorBetter = vendor > 0 and (not net or net < vendor), total = net and net * counts[key] or 0 }
  end
  return rows
end

-- ---------------------------------------------------------------- picking an item
function S:Row(key)
  return self:Rows(key)[1]
end

local function sorts()
  local order = Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price or 0
  return { { sortOrder = order, reverseSort = false } }
end

function S:Clear()
  self.key, self.live, self.price, self.qty, self.edited, self.pending, self.armed = nil, nil, nil, nil, nil, nil, nil
  self.state, self.message = "idle", nil
  self.ticket = (self.ticket or 0) + 1
  changed()
end

function S:Select(key)
  local message = self.key == key and self.message or nil
  self:Clear()
  local row = self:Row(key)
  if not row then return end
  self.key, self.message = key, message
  self.commodity = self:IsCommodity(key)
  self.qty = self.commodity and row.count or 1
  self:Reprice()
  if G.Scanner.ahOpen then
    self.state = "checking"
    local ticket = self.ticket
    local function late() return S.ticket ~= ticket or S.state ~= "checking" end
    G.SendSearch(key, sorts())
    C_Timer.After(6, function()
      if late() then return end
      S.state, S.message = "ready", "Couldn't check live listings; this price is from your last scan."
      changed()
    end)
  end
  changed()
end

function S:IsCommodity(key)
  local loc = self:Find(key)
  local status = loc and call("GetItemCommodityStatus", loc)
  local kinds = Enum and Enum.ItemCommodityStatus
  return status ~= nil and status == (kinds and kinds.Commodity or 2)
end

function S:Reprice()
  local row = self.key and self:Row(self.key)
  self.row = row
  if row and not self.edited then self.price = row.price end
end

function S:SetPrice(copper) self.price, self.edited, self.armed = copper, true, nil; self:DropConfirm(); changed() end
function S:SetQty(n)
  self.qty = math.max(1, math.min(math.floor(n or 1), self.row and self.row.count or 1))
  self.armed = nil; self:DropConfirm(); changed()
end
function S:SetDuration(d) G.settings.sellDuration = d; self.armed = nil; self:DropConfirm(); changed() end
function S:DropConfirm() if self.state == "confirm" then self.state, self.pending = "ready", nil end end

-- live listings for the picked item
function S:SetLive(rows)
  self.live, self.liveAt = rows, time()
  self.state = "ready"
  self.message = nil
  self:Reprice()
  changed()
end
G:On("COMMODITY_SEARCH_RESULTS_UPDATED", function(itemID)
  if S.state == "checking" and itemID == S.key then S:SetLive(G.ItemView.ReadCommodity(itemID) or {}) end
end)
local function onItemResults(itemKey)
  if S.state ~= "checking" or not itemKey or itemKey.itemID ~= G.BaseID(S.key) then return end
  local rows = G.ItemView.ReadItems(itemKey, S.key) or {}
  -- none of this name: that may be the AH window's search for another name, or only the first
  -- page; wait for the rest before believing nothing is listed
  if G.Suffix(S.key) == 0 then -- copies with a suffix are something else
    for i = #rows, 1, -1 do if G.Suffix(rows[i].key) ~= 0 then table.remove(rows, i) end end
  end
  if #rows == 0 and (G.Suffix(S.key) ~= 0 or G.IsGear(S.key)) and ((itemKey.itemSuffix or 0) ~= 0 or (itemKey.itemLevel or 0) ~= 0 or G.MoreResults(itemKey)) then return end
  S:SetLive(rows)
end
G:On("ITEM_SEARCH_RESULTS_UPDATED", onItemResults)
G:On("ITEM_SEARCH_RESULTS_ADDED", onItemResults)

-- ---------------------------------------------------------------- posting
function S:Deposit(duration)
  if not self.key or not G.Scanner.ahOpen then return end
  if self.commodity then return call("CalculateCommodityDeposit", G.BaseID(self.key), duration, self.qty) end
  local loc = self:Find(self.key)
  return loc and call("CalculateItemDeposit", loc, duration, self.qty)
end

-- Everything the panel shows about the picked item, and why it can't be posted (if so).
function S:Info()
  local row = self.row
  if not self.key or not row then return end
  local cut, price = G.settings.ahCut or 0.05, self.price
  local i = { row = row, deposits = {}, duration = G.settings.sellDuration or 3 }
  for d = 1, 3 do i.deposits[d] = self:Deposit(d) end
  i.deposit = i.deposits[i.duration]
  if price and price > 0 then
    i.net = price * (1 - cut)
    i.profit = row.cost and i.net - row.cost
    i.loss = (row.cost and i.net < row.cost - 1) or (row.vendor > 0 and i.net < row.vendor)
    i.ahead = 0
    for _, l in ipairs(self.live or scanListings(self.key)) do
      if l.unit <= price and not l.mine then i.ahead = i.ahead + l.qty end
    end
    local sales = G.Prices:Sales(self.key)
    if i.ahead > 0 and sales and sales.perDay > 0 then i.days = i.ahead / sales.perDay end
  end
  if not G.Scanner.ahOpen then i.problem = "Open the auction house to post."
  elseif self.state == "checking" then i.problem = "Checking what's listed now..."
  elseif self.state == "posting" then i.problem = "Posting..."
  elseif self.state == "posted" then i.problem = self.message
  elseif not price or price <= 0 then i.problem = "Enter a price: Gilded doesn't know what this sells for yet."
  elseif not copperOK() and price % 100 ~= 0 then i.problem = "This auction house only takes whole silver."
  elseif i.deposit and i.deposit > GetMoney() then
    i.problem = "Not enough gold for the " .. S.DURATIONS[i.duration] .. " deposit (" .. G.Money(i.deposit) .. ")."
  end
  return i
end

function S:Fail(text) self.state, self.pending, self.armed, self.message = "ready", nil, nil, text; changed() end

-- Called from the Post button and the listing queue's button only (Blizzard requires a real click).
function S:Post()
  local i = self:Info()
  if not i or i.problem then return end
  if i.loss and not self.armed then self.armed = true; changed() return end -- second click = "yes, at a loss"
  local loc = self:Find(self.key)
  if not loc then return self:Fail("It isn't in your bags any more.") end
  local AH = C_AuctionHouse
  if AH.IsThrottledMessageSystemReady and not AH.IsThrottledMessageSystemReady() then
    self.message = "The auction house is busy. Click again in a moment."; changed() return
  end
  local confirming = self.state == "confirm"
  local args = self.pending or { loc, i.duration, self.qty }
  local ok, needsConfirm
  if self.commodity then
    ok, needsConfirm = pcall(confirming and AH.ConfirmPostCommodity or AH.PostCommodity, args[1], args[2], args[3], self.price)
  else
    ok, needsConfirm = pcall(confirming and AH.ConfirmPostItem or AH.PostItem, args[1], args[2], args[3], nil, self.price)
  end
  if not ok then return self:Fail("The game refused to post it: " .. tostring(needsConfirm)) end
  if needsConfirm and not confirming then
    self.state, self.pending = "confirm", args
    self.message = "The game asks you to confirm this price."
    changed()
    return
  end
  self.state, self.pending, self.armed = "posting", nil, nil
  self.message = nil
  self.posting = { key = self.key, qty = self.qty, price = self.price }
  local ticket = self.ticket
  C_Timer.After(6, function()
    if S.ticket == ticket and S.state == "posting" then
      S:Fail("No answer from the auction house. Check your Auctions tab before posting again.")
    end
  end)
  changed()
end

function S:ButtonText()
  if self.state == "confirm" then return "Confirm" end
  if self.armed then return "Post at a loss" end
  return "Post"
end

G:On("AUCTION_HOUSE_AUCTION_CREATED", function()
  if S.state ~= "posting" then return end
  local p = S.posting
  S.state = "posted" -- until the bags catch up; nothing can be posted twice meanwhile
  S.message = ("Posted %s x%d at %s each."):format(G.ItemName(p.key), p.qty, G.Money(p.price))
  changed()
  local ticket, message = S.ticket, S.message
  C_Timer.After(1, function()
    if S.ticket ~= ticket then return end
    if G.Lister:Posted(p) then return end
    if S:Find(p.key) then S:Select(p.key) else S:Clear() end
    S.message = message
    changed()
  end)
end)
local function refused()
  if S.state == "posting" then S:Fail("The auction house didn't accept it.") end
end
G:On("AUCTION_HOUSE_SHOW_ERROR", refused)
G:On("AUCTION_HOUSE_POST_ERROR", refused)
G:On("AUCTION_HOUSE_POST_WARNING", function()
  -- Blizzard's own pop-up only confirms posts made in its window; ours has its own button
  -- (the event can arrive before PostItem has returned, so look a moment later)
  C_Timer.After(0, function()
    if S.state == "confirm" and StaticPopup_Hide then StaticPopup_Hide("AUCTION_HOUSE_POST_WARNING") end
  end)
end)
G:Listen("AH", function(open) if not open then S:Clear() end end)
