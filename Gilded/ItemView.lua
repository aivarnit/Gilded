-- Gilded: item window. Price header, a daily candlestick chart of the lowest price, and the
-- individual listings (live from the AH when it's open, otherwise from your last scan).
-- Opens from AH Flips, Ctrl+click in Gilded's lists, and when you pick an item in the AH.
local _, G = ...
G = G or _G.Gilded
local IV = { range = 14 }
G.ItemView = IV

local GREEN, RED, GRAY, GOLD = "|cff33ff99", "|cffff5555", "|cff9d9d9d", "|cffe6b422"
local W, H = 600, 650
local CHART_H = 230

-- ---------------------------------------------------------------- helpers
local function dayLabel(day)
  return date("%b %d", day * 86400 + 43200)
end

local function pct(a, b)
  if not a or not b or b == 0 then return nil end
  return (a - b) / b * 100
end

local function pctText(p)
  if not p then return "" end
  local color = p >= 0 and GREEN or RED
  return color .. (p >= 0 and "+" or "") .. ("%.1f"):format(p) .. "%|r"
end

local function timeLeftText(r)
  if r.seconds then
    local s = r.seconds
    if s < 3600 then return math.max(1, math.floor(s / 60)) .. "m" end
    if s < 48 * 3600 then return math.floor(s / 3600) .. "h" end
    return math.floor(s / 86400) .. "d"
  end
  local bands = { [0] = "Short", [1] = "Medium", [2] = "Long", [3] = "Very Long" }
  return r.band and bands[r.band] or GRAY .. "-|r"
end

-- simple object pools so redraws don't leak textures
local function pool(make)
  local p = { items = {}, used = 0 }
  function p:Get()
    self.used = self.used + 1
    local o = self.items[self.used]
    if not o then o = make(); self.items[self.used] = o end
    o:Show()
    return o
  end
  function p:Reset()
    for i = 1, #self.items do self.items[i]:Hide() end
    self.used = 0
  end
  return p
end

-- ---------------------------------------------------------------- frame
function IV:Build()
  if self.frame then return end
  local UI = G.UI
  local tmpl = UI.pickTemplate({ "PortraitFrameTemplate", "ButtonFrameTemplate", "BasicFrameTemplateWithInset" })
  local f = CreateFrame("Frame", "GildedItemFrame", UIParent, tmpl)
  f:SetSize(W, H)
  f:SetPoint("CENTER")
  f:SetFrameStrata("HIGH")
  f:SetToplevel(true)
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(fr) fr:StopMovingOrSizing(); IV.moved = true end)
  f:SetClampedToScreen(true)
  f:Hide()
  tinsert(UISpecialFrames, "GildedItemFrame")
  if f.Inset then f.Inset:Hide() end
  if f.CloseButton then f.CloseButton:SetScript("OnClick", function() f:Hide() end) end
  self.frame = f
  self.hasPortrait = f.SetPortraitToAsset ~= nil or f.PortraitContainer ~= nil

  local left = self.hasPortrait and 70 or 14

  -- header: price, change, item name/quality
  local price = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightHuge")
  price:SetPoint("TOPLEFT", left, -32)
  self.priceText = price
  local change = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  change:SetPoint("LEFT", price, "RIGHT", 10, 0)
  self.changeText = change
  local sub = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  sub:SetPoint("TOPLEFT", price, "BOTTOMLEFT", 0, -2)
  self.subText = sub

  -- stats row
  self.stats = {}
  local names = { "Usual price", "Market", "Sold/day", "Listed", "30D high", "Vendor" }
  for i, n in ipairs(names) do
    local x = 14 + (i - 1) * 96
    local label = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    label:SetPoint("TOPLEFT", x, -84)
    label:SetText(n)
    local value = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    value:SetPoint("TOPLEFT", label, "BOTTOMLEFT", 0, -3)
    value:SetWidth(92)
    value:SetJustifyH("LEFT")
    value:SetWordWrap(false)
    self.stats[i] = value
  end

  -- chart title + range buttons
  local ct = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  ct:SetPoint("TOPLEFT", 14, -122)
  ct:SetText("Lowest price per day")
  self.chartTitle = ct
  self.rangeButtons = {}
  local prev
  for _, d in ipairs({ 30, 14, 7 }) do
    local b = UI.Button(f, d .. "D", 44, function() IV.range = d; IV:Refresh() end)
    b:SetHeight(20)
    if prev then b:SetPoint("RIGHT", prev, "LEFT", -2, 0) else b:SetPoint("TOPRIGHT", -12, -118) end
    prev = b
    self.rangeButtons[d] = b
  end

  -- chart
  local chart = CreateFrame("Frame", nil, f)
  chart:SetPoint("TOPLEFT", 12, -142)
  chart:SetPoint("TOPRIGHT", -10, -142)
  chart:SetHeight(CHART_H)
  local bg = chart:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0.05, 0.045, 0.04, 0.9)
  self.chart = chart
  self.texPool = pool(function() return chart:CreateTexture(nil, "ARTWORK") end)
  self.linePool = pool(function()
    local l = chart.CreateLine and chart:CreateLine(nil, "OVERLAY")
    return l or chart:CreateTexture(nil, "OVERLAY")
  end)
  self.textPool = pool(function()
    local t = chart:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    t:SetJustifyH("LEFT")
    return t
  end)
  local empty = chart:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  empty:SetPoint("CENTER")
  empty:SetWidth(420)
  self.emptyText = empty
  local cross = chart:CreateTexture(nil, "OVERLAY")
  cross:SetColorTexture(1, 1, 1, 0.25)
  cross:SetWidth(1)
  cross:Hide()
  self.cross = cross
  chart:EnableMouse(true)
  chart:SetScript("OnEnter", function() chart:SetScript("OnUpdate", function() IV:Hover() end) end)
  chart:SetScript("OnLeave", function() chart:SetScript("OnUpdate", nil); cross:Hide(); GameTooltip:Hide() end)

  -- listings
  local lt = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  lt:SetPoint("TOPLEFT", chart, "BOTTOMLEFT", 2, -10)
  lt:SetText("Listings")
  local ls = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  ls:SetPoint("LEFT", lt, "RIGHT", 8, 0)
  self.listSource = ls

  local list = UI.List(f, {
    { title = "Price each", width = 112, align = "RIGHT", text = function(r)
        local deal = IV.ctx and IV.ctx.dealMax and r.unit <= IV.ctx.dealMax
        return (deal and GREEN or "") .. G.Money(r.unit) .. (deal and "|r" or "") end, sort = function(r) return r.unit end },
    { title = "Qty", width = 50, align = "RIGHT", text = function(r) return r.qty end, sort = function(r) return r.qty end },
    { title = "Total", width = 112, align = "RIGHT", text = function(r) return G.Money(r.unit * r.qty) end, sort = function(r) return r.unit * r.qty end },
    { title = "vs usual", width = 66, align = "RIGHT", text = function(r) return pctText(pct(r.unit, IV.usual)) end, sort = function(r) return r.unit end },
    { title = "Time left", width = 70, align = "RIGHT", text = function(r) return timeLeftText(r) end },
    { title = "Seller", width = 60, text = function(r) return r.mine and (GOLD .. "You|r") or (GRAY .. "-|r") end },
    { title = "", width = 44, text = function(r) return (IV.ctx and IV.ctx.dealMax and r.unit <= IV.ctx.dealMax) and (GREEN .. "deal|r") or "" end },
  }, function(r) IV:BuyRow(r) end, function(r, tt)
    tt:AddLine(G.ItemName(IV.itemID))
    tt:AddDoubleLine("Price each", G.Money(r.unit), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Quantity", tostring(r.qty), 1, 1, 1, 1, 1, 1)
    if r.mine then tt:AddLine(GOLD .. "This is your auction.|r") end
    if G.Scanner.ahOpen then
      tt:AddLine(GRAY .. (r.commodity and "Click to buy everything up to this price." or "Click to buy this auction.") .. "|r", 1, 1, 1, true)
    end
  end)
  list:SetPoint("TOPLEFT", lt, "BOTTOMLEFT", -2, -4)
  list:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -8, 34)
  list.sortCol, list.sortDesc = 1, false
  list.allowItemView = false -- rows here are listings, not items
  self.list = list

  -- buy bar
  local bar = CreateFrame("Frame", nil, f)
  bar:SetPoint("BOTTOMLEFT", 12, 4)
  bar:SetPoint("BOTTOMRIGHT", -8, 4)
  bar:SetHeight(24)
  local text = bar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  text:SetPoint("LEFT", 2, 0)
  text:SetPoint("RIGHT", bar, "RIGHT", -290, 0)
  text:SetJustifyH("LEFT")
  self.buyText = text
  self.dealsButton = UI.Button(bar, "Buy deals", 96, function()
    if IV.ctx and IV.ctx.dealMax then G.Buyer:Start(IV.itemID, { maxUnit = math.floor(IV.ctx.dealMax) + 1, reason = "ahflip" }) end
  end)
  self.dealsButton:SetPoint("RIGHT", -192, 0)
  self.actionButton = UI.Button(bar, "Buy", 90, function() G.Buyer:Action() end)
  self.actionButton:SetPoint("RIGHT", -96, 0)
  self.cancelButton = UI.Button(bar, "Cancel", 90, function() G.Buyer:Cancel() end)
  self.cancelButton:SetPoint("RIGHT", 0, 0)
end

-- ---------------------------------------------------------------- open / position
-- ctx = { dealMax = copper, resale = copper, source = "ahflip"|"ah"|"list", noSearch = bool }
function IV:Open(itemID, ctx)
  if not itemID then return end
  self:Build()
  self.itemID = itemID
  self.ctx = ctx or {}
  self.live = nil
  self.loadingLive = false
  self:Position()
  self.frame:Show()
  self.frame:Raise()
  self:Refresh()
  if G.Scanner.ahOpen and not self.ctx.noSearch then self:RequestLive() end
  if G.Scanner.ahOpen then self:ReadLiveNow() end
end

function IV:Position()
  if self.moved then return end
  local f = self.frame
  f:ClearAllPoints()
  local ah = _G.AuctionHouseFrame
  local gf = _G.GildedFrame
  local screenW = (UIParent and UIParent:GetWidth()) or 1920
  local function beside(anchor)
    local right = anchor:GetRight()
    if right and right + W + 8 > screenW then
      f:SetPoint("TOPRIGHT", anchor, "TOPLEFT", -6, 0)
    else
      f:SetPoint("TOPLEFT", anchor, "TOPRIGHT", 6, 0)
    end
  end
  if G.Scanner.ahOpen and ah and ah:IsShown() then beside(ah)
  elseif gf and gf:IsShown() then beside(gf)
  else f:SetPoint("CENTER", UIParent, "CENTER", 0, 0) end
end

-- ---------------------------------------------------------------- data
function IV:Refresh()
  if not self.frame or not self.frame:IsShown() or not self.itemID then return end
  local id = self.itemID
  local name, plain = G.ItemName(id)
  local f = self.frame
  if f.SetTitle then f:SetTitle(plain or name) end
  if f.SetPortraitToAsset then f:SetPortraitToAsset(G.ItemIcon(id))
  elseif f.PortraitContainer and f.PortraitContainer.portrait then f.PortraitContainer.portrait:SetTexture(G.ItemIcon(id)) end

  local p = G.Prices:Get(id)
  local cur = p and (p.min or p.market)
  local curSrc, curT = p and p.src, p and p.t
  -- the freshest lowest price: live listings, then your scan's listings, then stored prices
  local function cheapest(rows, field)
    local m
    for _, r in ipairs(rows or {}) do
      local u = field and r[field] or r[1]
      if u and (not m or u < m) then m = u end
    end
    return m
  end
  if self.live and self.live.rows and #self.live.rows > 0 then
    cur, curSrc, curT = cheapest(self.live.rows, "unit"), "live", self.live.t
  else
    local scanRows = G.Scanner:CurrentListings()[id]
    local c = cheapest(scanRows)
    if c and (not cur or (G.Scanner.listingsTime or G.db.cheapTime or 0) >= (curT or 0)) then
      cur, curSrc, curT = c, "scan", G.Scanner.listingsTime or G.db.cheapTime
    end
  end
  local listed = p and p.qty
  local market = p and p.market
  local usual, refSrc, histDays = G.Prices:Reference(id)
  self.usual = usual
  local candles = G.Prices:Candles(id, 30)
  local high30
  for _, c in ipairs(candles) do high30 = math.max(high30 or 0, c[6]) end
  -- change vs yesterday's close
  local today = G.Day()
  local prevClose
  for i = #candles, 1, -1 do
    if candles[i][1] < today then prevClose = candles[i][5]; break end
  end

  self.priceText:SetText(cur and G.Money(cur) or (GRAY .. "no listings|r"))
  self.changeText:SetText(cur and prevClose and (pctText(pct(cur, prevClose)) .. GRAY .. " vs yesterday|r") or "")
  local srcName = curSrc == "live" and "live" or (curSrc == "sync" and "live feed" or "your scan")
  self.subText:SetText(name .. GRAY .. "   " .. (curSrc and ("lowest listing, " .. srcName .. " " .. G.Ago(curT)) or "") .. "|r")

  local sales = G.Prices:Sales(id)
  local vendor = G.Vendor:Sell(id)
  local vals = {
    usual and (G.Money(usual) .. (refSrc == "history" and "" or GRAY .. "*|r")) or (GRAY .. "-|r"),
    market and G.Money(market) or (GRAY .. "-|r"),
    sales and ((sales.src == "scan" and "~" or "") .. G.Prices.FmtCount(sales.perDay)) or (GRAY .. "?|r"),
    listed and tostring(listed) or (GRAY .. "-|r"),
    high30 and G.Money(high30) or (GRAY .. "-|r"),
    (vendor and vendor > 0) and G.Money(vendor) or (GRAY .. "-|r"),
  }
  for i, v in ipairs(vals) do self.stats[i]:SetText(v) end

  for d, b in pairs(self.rangeButtons) do
    if d == self.range then b:LockHighlight() else b:UnlockHighlight() end
  end
  self.chartTitle:SetText("Lowest price per day" .. GRAY .. "  (" .. (histDays or 0) .. " past days known)|r")
  self:DrawChart(G.Prices:Candles(id, self.range), cur, usual, high30)
  self:RefreshListings()
  self:RefreshBuyBar()
end

-- ---------------------------------------------------------------- chart
function IV:DrawChart(candles, cur, usual, high30)
  local chart = self.chart
  self.texPool:Reset(); self.linePool:Reset(); self.textPool:Reset()
  self.drawn = nil
  local w, h = chart:GetWidth() or (W - 22), chart:GetHeight() or CHART_H
  if not w or w <= 0 then w = W - 22 end
  if #candles == 0 then
    self.emptyText:SetText("No price history yet.\nIt builds up from your scans and the live feed, one candle per day.")
    self.emptyText:Show()
    return
  end
  self.emptyText:Hide()

  local AXIS_W, BOTTOM, TOP, VOL_H, XLAB = 70, 40, 10, 24, 12
  local plotW = w - AXIS_W - 8
  local plotH = h - BOTTOM - TOP
  local lo, hi = math.huge, 0
  local markets = {}
  for _, c in ipairs(candles) do
    lo = math.min(lo, c[2], c[3])
    hi = math.max(hi, c[6], c[3])
    markets[#markets + 1] = c[3]
  end
  if cur then lo = math.min(lo, cur); hi = math.max(hi, cur) end
  if usual then lo = math.min(lo, usual); hi = math.max(hi, usual) end
  -- one extreme day shouldn't flatten everything else
  table.sort(markets)
  local med = markets[math.floor((#markets + 1) / 2)]
  local clipped = false
  if med and hi > med * 3 then hi = med * 3; clipped = true end
  if hi <= lo then hi = lo + math.max(1, lo * 0.1) end
  local pad = (hi - lo) * 0.08
  lo, hi = math.max(0, lo - pad), hi + pad
  local function Y(v) return BOTTOM + (math.min(v, hi) - lo) / (hi - lo) * plotH end

  local firstDay = G.Day() - self.range + 1
  local slot = plotW / self.range
  local function X(day) return 6 + (day - firstDay + 0.5) * slot end
  self.drawn = { candles = candles, firstDay = firstDay, slot = slot, left = 6 }

  -- grid + y labels
  for i = 0, 3 do
    local v = lo + (hi - lo) * i / 3
    local y = Y(v)
    local g = self.texPool:Get()
    g:SetColorTexture(1, 1, 1, 0.05)
    g:ClearAllPoints()
    g:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", 6, y)
    g:SetSize(plotW, 1)
    local t = self.textPool:Get()
    t:ClearAllPoints()
    t:SetPoint("LEFT", chart, "BOTTOMLEFT", 6 + plotW + 6, y)
    t:SetText(G.Money(v))
  end

  -- volume (listed) bars
  local maxVol = 0
  for _, c in ipairs(candles) do maxVol = math.max(maxVol, c[7] or 0) end
  for _, c in ipairs(candles) do
    if maxVol > 0 and (c[7] or 0) > 0 then
      local b = self.texPool:Get()
      b:SetColorTexture(0.55, 0.5, 0.4, 0.35)
      b:ClearAllPoints()
      b:SetPoint("BOTTOM", chart, "BOTTOMLEFT", X(c[1]), XLAB + 2)
      b:SetSize(math.max(2, slot * 0.6), math.max(1, (c[7] / maxVol) * VOL_H))
    end
  end

  -- horizontal reference lines (dashed)
  local function dashed(v, r, g, b, a, label)
    if not v or v < lo or v > hi then return end
    local y = Y(v)
    local x = 6
    while x < 6 + plotW do
      local d = self.texPool:Get()
      d:SetColorTexture(r, g, b, a)
      d:ClearAllPoints()
      d:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", x, y)
      d:SetSize(math.min(6, 6 + plotW - x), 1)
      x = x + 10
    end
    if label then
      local t = self.textPool:Get()
      t:ClearAllPoints()
      t:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", 8, y + 2)
      t:SetText(label)
    end
  end
  dashed(high30, 0.8, 0.8, 0.8, 0.5, GRAY .. "30D high " .. (high30 and G.Money(high30) or "") .. "|r")
  dashed(usual, 0.9, 0.75, 0.2, 0.6, nil)
  if self.ctx and self.ctx.dealMax then dashed(self.ctx.dealMax, 0.2, 1, 0.6, 0.5, GREEN .. "deals below " .. G.Money(self.ctx.dealMax) .. "|r") end

  -- candles
  local bodyW = math.max(3, slot * 0.6)
  for _, c in ipairs(candles) do
    local x = X(c[1])
    local open, close, low, high = c[4], c[5], c[2], c[6]
    local up = close >= open -- price rose during the day: green; fell: red
    local r, g, b = (up and 0.2 or 1), (up and 0.85 or 0.33), (up and 0.5 or 0.33)
    local wick = self.texPool:Get()
    wick:SetColorTexture(r, g, b, 0.9)
    wick:ClearAllPoints()
    wick:SetPoint("BOTTOM", chart, "BOTTOMLEFT", x, Y(low))
    wick:SetSize(1, math.max(1, Y(high) - Y(low)))
    local body = self.texPool:Get()
    body:SetColorTexture(r, g, b, 1)
    body:ClearAllPoints()
    body:SetPoint("BOTTOM", chart, "BOTTOMLEFT", x, Y(math.min(open, close)))
    body:SetSize(bodyW, math.max(2, math.abs(Y(open) - Y(close))))
  end

  -- market line
  local prevX, prevY
  for _, c in ipairs(candles) do
    local x, y = X(c[1]), Y(c[3])
    if prevX then
      local l = self.linePool:Get()
      if l.SetStartPoint then
        l:SetColorTexture(0.9, 0.7, 0.15, 0.9)
        l:SetThickness(1.5)
        l:SetStartPoint("BOTTOMLEFT", chart, prevX, prevY)
        l:SetEndPoint("BOTTOMLEFT", chart, x, y)
      else
        l:Hide()
      end
    end
    prevX, prevY = x, y
  end

  -- current price marker on the axis
  if cur and cur >= lo and cur <= hi then
    local y = Y(cur)
    local line = self.texPool:Get()
    line:SetColorTexture(0.2, 1, 0.6, 0.35)
    line:ClearAllPoints()
    line:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", 6, y)
    line:SetSize(plotW, 1)
    local box = self.texPool:Get()
    box:SetColorTexture(0.1, 0.45, 0.25, 0.95)
    box:ClearAllPoints()
    box:SetPoint("LEFT", chart, "BOTTOMLEFT", 6 + plotW + 2, y)
    box:SetSize(AXIS_W - 2, 14)
    local t = self.textPool:Get()
    t:ClearAllPoints()
    t:SetPoint("LEFT", chart, "BOTTOMLEFT", 6 + plotW + 5, y)
    t:SetText(G.Money(cur))
  end

  -- x labels
  for _, d in ipairs({ firstDay, firstDay + math.floor(self.range / 2), G.Day() }) do
    local t = self.textPool:Get()
    t:ClearAllPoints()
    t:SetPoint("BOTTOM", chart, "BOTTOMLEFT", X(d), 1)
    t:SetText(GRAY .. dayLabel(d) .. "|r")
  end
  if clipped then
    local t = self.textPool:Get()
    t:ClearAllPoints()
    t:SetPoint("TOPRIGHT", chart, "TOPRIGHT", -AXIS_W - 4, -2)
    t:SetText(GRAY .. "(a spike is cut off; hover for exact numbers)|r")
  end
end

function IV:Hover()
  local d = self.drawn
  if not d then return end
  local chart = self.chart
  local scale = (chart.GetEffectiveScale and chart:GetEffectiveScale()) or 1
  local cx = GetCursorPosition()
  local left = chart:GetLeft()
  if not cx or not left then return end
  local x = cx / scale - left - d.left
  local day = d.firstDay + math.floor(x / d.slot)
  local found
  for _, c in ipairs(d.candles) do if c[1] == day then found = c end end
  if not found then self.cross:Hide(); GameTooltip:Hide(); return end
  self.cross:ClearAllPoints()
  self.cross:SetPoint("TOP", chart, "TOPLEFT", d.left + (day - d.firstDay + 0.5) * d.slot, 0)
  self.cross:SetPoint("BOTTOM", chart, "BOTTOMLEFT", d.left + (day - d.firstDay + 0.5) * d.slot, 0)
  self.cross:Show()
  GameTooltip:SetOwner(chart, "ANCHOR_CURSOR")
  GameTooltip:ClearLines()
  GameTooltip:AddLine(date("%A, %b %d", found[1] * 86400 + 43200))
  GameTooltip:AddDoubleLine("Lowest", G.Money(found[2]), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("Highest lowest", G.Money(found[6]), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("First / last seen", G.Money(found[4]) .. " / " .. G.Money(found[5]), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("Market", G.Money(found[3]), 1, 1, 1, 1, 1, 1)
  if found[7] then GameTooltip:AddDoubleLine("Listed", tostring(found[7]), 1, 1, 1, 1, 1, 1) end
  GameTooltip:Show()
end

-- ---------------------------------------------------------------- listings
local function sorts()
  local order = Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price or 0
  return { { sortOrder = order, reverseSort = false } }
end

function IV:RequestLive()
  if not (C_AuctionHouse and C_AuctionHouse.SendSearchQuery) then return end
  local key = C_AuctionHouse.MakeItemKey(self.itemID)
  pcall(C_AuctionHouse.SendSearchQuery, key, sorts(), true)
  self.loadingLive = true
  self:RefreshListings()
end

local function readCommodity(itemID)
  local n = C_AuctionHouse.GetNumCommoditySearchResults and C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
  if n == 0 then return nil end
  local rows = {}
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
    if r then
      rows[#rows + 1] = { unit = r.unitPrice, qty = r.quantity, seconds = r.timeLeftSeconds,
        mine = (r.numOwnerItems or 0) > 0 or r.containsOwnerItem, commodity = true }
    end
  end
  return rows
end

local function readItems(itemKey)
  local n = C_AuctionHouse.GetNumItemSearchResults and C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  if n == 0 then return nil end
  local rows = {}
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    if r and r.buyoutAmount then
      local q = math.max(r.quantity or 1, 1)
      rows[#rows + 1] = { unit = r.buyoutAmount / q, qty = q, band = r.timeLeft, mine = r.containsOwnerItem,
        auctionID = r.auctionID }
    end
  end
  return rows
end

function IV:SetLive(rows)
  self.live = { rows = rows, t = time() }
  self.loadingLive = false
  self:Refresh()
end

-- results may already be there (Blizzard searched it when you clicked the item)
function IV:ReadLiveNow()
  if not C_AuctionHouse then return end
  local ok, rows = pcall(readCommodity, self.itemID)
  if ok and rows then self:SetLive(rows) return end
  if C_AuctionHouse.MakeItemKey then
    ok, rows = pcall(readItems, C_AuctionHouse.MakeItemKey(self.itemID))
    if ok and rows then self:SetLive(rows) end
  end
end

G:On("COMMODITY_SEARCH_RESULTS_UPDATED", function(itemID)
  if IV.frame and IV.frame:IsShown() and itemID == IV.itemID then
    local ok, rows = pcall(readCommodity, itemID)
    if ok and rows then IV:SetLive(rows) end
  end
end)
G:On("ITEM_SEARCH_RESULTS_UPDATED", function(itemKey)
  if IV.frame and IV.frame:IsShown() and itemKey and itemKey.itemID == IV.itemID then
    local ok, rows = pcall(readItems, itemKey)
    if ok and rows then IV:SetLive(rows) end
  end
end)

function IV:RefreshListings()
  local rows, src
  if self.live and self.live.rows then
    rows, src = self.live.rows, GREEN .. "live from the auction house|r"
  else
    rows = {}
    local listings = G.Scanner:CurrentListings()[self.itemID]
    for _, l in ipairs(listings or {}) do rows[#rows + 1] = { unit = l[1], qty = l[2] } end
    local full = next(G.Scanner.listings) ~= nil
    local t = full and G.Scanner.listingsTime or G.db.cheapTime
    src = GRAY .. (#rows > 0 and ("from your scan " .. G.Ago(t) .. (full and "" or ", cheapest 8 only"))
      or (G.Scanner.ahOpen and "" or "open the auction house to see live listings"))
      .. (self.loadingLive and "  (loading live listings...)" or "") .. "|r"
  end
  self.listSource:SetText(src)
  self.list:SetData(rows)
end

-- Click a listing: commodities buy everything up to that price; gear buys that auction.
function IV:BuyRow(r)
  if not G.Scanner.ahOpen then G:Print("open the auction house to buy.") return end
  if r.mine then G:Print("that's your own auction.") return end
  if r.commodity then
    local qty = 0
    for _, x in ipairs(self.list.data) do
      if x.unit <= r.unit and not x.mine then qty = qty + x.qty end
    end
    G.Buyer:Start(self.itemID, { maxUnit = math.floor(r.unit) + 1, qty = qty, reason = "itemview" })
  else
    G.Buyer:Start(self.itemID, { auctionID = r.auctionID, maxUnit = math.floor(r.unit) + 1, reason = "itemview" })
  end
end

function IV:RefreshBuyBar()
  if not self.frame then return end
  local B = G.Buyer
  self.dealsButton:SetShown(self.ctx and self.ctx.dealMax ~= nil and G.Scanner.ahOpen)
  if B.text and B.itemID == self.itemID then
    self.buyText:SetText(B.text)
    self.actionButton:SetShown(B.actionLabel ~= nil)
    if B.actionLabel then self.actionButton:SetText(B.actionLabel) end
    self.cancelButton:Show()
  else
    self.buyText:SetText(GRAY .. (G.Scanner.ahOpen and "Click a listing to buy." or "Open the auction house to buy.") .. "|r")
    self.actionButton:Hide()
    self.cancelButton:Hide()
  end
end
G:Listen("BUYER", function() IV:RefreshBuyBar() end)
G:Listen("PRICES_UPDATED", function() if IV.frame and IV.frame:IsShown() then IV:Refresh() end end)
G:Listen("ITEMS_LOADED", function() if IV.frame and IV.frame:IsShown() then IV:Refresh() end end)

-- ---------------------------------------------------------------- Blizzard AH hooks
-- Picking an item in the Buy tab, or putting one in the Sell tab, opens this window beside
-- the AH (Settings: "Open Gilded's price chart when I pick an item in the auction house").
local hooked -- the AH frame we've hooked
local function fromBlizzard(itemID)
  if itemID and G.settings.itemView then
    IV:Open(itemID, { source = "ah", noSearch = true })
  end
end
local function itemIDFromLocation(loc)
  if not loc then return end
  local ok, id = pcall(function() return C_Item.GetItemID(loc) end)
  return ok and id or nil
end
local function hookAH()
  local ah = _G.AuctionHouseFrame
  if not ah or hooked == ah then return end
  hooked = ah
  if ah.SelectBrowseResult then
    hooksecurefunc(ah, "SelectBrowseResult", function(_, browseResult)
      local key = browseResult and browseResult.itemKey
      fromBlizzard(key and key.itemID)
    end)
  end
  if ah.SetPostItem then
    hooksecurefunc(ah, "SetPostItem", function(_, loc) fromBlizzard(itemIDFromLocation(loc)) end)
  end
  for _, name in ipairs({ "ItemSellFrame", "CommoditiesSellFrame" }) do
    local sf = ah[name]
    if type(sf) == "table" and sf.SetItem then
      hooksecurefunc(sf, "SetItem", function(_, loc) fromBlizzard(itemIDFromLocation(loc)) end)
    end
  end
end
G:On("AUCTION_HOUSE_SHOW", function() hookAH() end)
G:On("AUCTION_HOUSE_CLOSED", function()
  IV.live = nil
  if IV.frame and IV.frame:IsShown() and not IV.moved then IV.frame:Hide() end
end)
