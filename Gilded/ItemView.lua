-- Gilded: item window. Price header, a daily candlestick chart of the lowest price, and the
-- individual listings (live from the AH when it's open, otherwise from your last scan).
-- Opens from AH Flips, Ctrl+click in Gilded's lists, and when you pick an item in the AH.
local _, G = ...
G = G or _G.Gilded
local IV = { range = 14 }
G.ItemView = IV

local GREEN, RED, GRAY, GOLD = "|cff33ff99", "|cffff5555", "|cff9d9d9d", "|cffe6b422"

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
    self.last = o
    return o
  end
  function p:Reset()
    for i = 1, #self.items do self.items[i]:Hide() end
    self.used = 0
  end
  return p
end

-- ---------------------------------------------------------------- page
-- Built into the main Gilded window (G.UI.pages.item); Back returns to where you came from.
local ICON_SIZE = 38

function IV:IsShown()
  return G.UI.frame and G.UI.frame:IsShown() and G.UI.current == "item"
end

local function hline(parent, layer, a)
  local t = parent:CreateTexture(nil, layer or "BORDER")
  t:SetColorTexture(0.75, 0.6, 0.3, a or 0.22)
  t:SetHeight(1)
  return t
end

function IV:BuildPage(page)
  local UI = G.UI
  self.page = page

  -- header: icon, name, source; price + change; Back
  local icon = page:CreateTexture(nil, "ARTWORK")
  icon:SetSize(ICON_SIZE, ICON_SIZE)
  icon:SetPoint("TOPLEFT", 0, 0)
  icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  self.icon = icon
  local iconBorder = page:CreateTexture(nil, "OVERLAY")
  iconBorder:SetPoint("TOPLEFT", icon, -1, 1); iconBorder:SetPoint("BOTTOMRIGHT", icon, 1, -1)
  iconBorder:SetColorTexture(0, 0, 0, 0)
  local name = page:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  name:SetPoint("TOPLEFT", icon, "TOPRIGHT", 10, -1)
  name:SetJustifyH("LEFT")
  self.nameText = name
  local sub = page:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  sub:SetPoint("TOPLEFT", name, "BOTTOMLEFT", 0, -4)
  sub:SetJustifyH("LEFT")
  self.subText = sub

  local back = UI.Button(page, "Back", 80, function() UI:Back() end)
  back:SetPoint("TOPRIGHT", 0, 0)
  self.backButton = back
  local price = page:CreateFontString(nil, "OVERLAY", "GameFontHighlightHuge")
  price:SetPoint("TOPRIGHT", back, "TOPLEFT", -14, 2)
  price:SetJustifyH("RIGHT")
  self.priceText = price
  local change = page:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  change:SetPoint("TOPRIGHT", price, "BOTTOMRIGHT", 0, -3)
  change:SetJustifyH("RIGHT")
  self.changeText = change
  -- long names stop before the price instead of running into it
  name:SetPoint("RIGHT", price, "LEFT", -16, 0)
  name:SetWordWrap(false)
  sub:SetPoint("RIGHT", price, "LEFT", -16, 0)
  sub:SetWordWrap(false)
  local function itemName() return UI.RowName({ itemID = IV.itemID }) end
  local head = CreateFrame("Button", nil, page)
  head:SetPoint("TOPLEFT", icon)
  head:SetSize(400, ICON_SIZE)
  head:SetScript("OnClick", function() if IsShiftKeyDown() then G.AHTab:Search(itemName()) end end)
  head:SetScript("OnEnter", function(btn)
    if not IV.itemID then return end
    GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
    G.SetTooltipItem(GameTooltip, IV.itemID)
    if G.Scanner.ahOpen then GameTooltip:AddLine(GRAY .. "Shift+click to put its name in the auction house search.|r", 1, 1, 1, true) end
    GameTooltip:Show()
  end)
  head:SetScript("OnLeave", function() GameTooltip:Hide() end)
  self.head = head

  -- stat strip
  local strip = CreateFrame("Frame", nil, page)
  strip:SetPoint("TOPLEFT", 0, -48)
  strip:SetPoint("TOPRIGHT", 0, -48)
  strip:SetHeight(40)
  local sbg = strip:CreateTexture(nil, "BACKGROUND")
  sbg:SetAllPoints(); sbg:SetColorTexture(1, 1, 1, 0.025)
  local top = hline(strip); top:SetPoint("TOPLEFT"); top:SetPoint("TOPRIGHT")
  local bot = hline(strip); bot:SetPoint("BOTTOMLEFT"); bot:SetPoint("BOTTOMRIGHT")
  self.stats, self.statLabels = {}, {}
  local names = { "Usual price", "Lowest listing", "Sold / day", "Listed", "30-day high", "Vendor" }
  self.strip = strip
  strip:EnableMouse(true)
  strip:SetScript("OnEnter", function()
    if not self.itemID then return end
    GameTooltip:SetOwner(strip, "ANCHOR_RIGHT")
    GameTooltip:AddLine("Gilded price diagnostics (stored snapshots)", 1, 0.82, 0)
    G.Prices:Diagnostics(self.itemID, function(k, v)
      GameTooltip:AddDoubleLine(k, v, 1, 1, 1, 1, 1, 1)
    end)
    GameTooltip:Show()
  end)
  strip:SetScript("OnLeave", function() GameTooltip:Hide() end)
  for i, n in ipairs(names) do
    local cell = CreateFrame("Frame", nil, strip)
    cell:SetPoint("TOP"); cell:SetPoint("BOTTOM")
    local label = cell:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    label:SetPoint("TOPLEFT", 10, -6)
    label:SetText(n)
    local value = cell:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    value:SetPoint("TOPLEFT", label, "BOTTOMLEFT", 0, -3)
    value:SetJustifyH("LEFT")
    value:SetWordWrap(false)
    if i > 1 then
      local sep = cell:CreateTexture(nil, "BORDER")
      sep:SetColorTexture(1, 1, 1, 0.07)
      sep:SetWidth(1)
      sep:SetPoint("TOPLEFT", 0, -6); sep:SetPoint("BOTTOMLEFT", 0, 6)
    end
    cell.value = value
    self.stats[i] = value
    self.statLabels[i] = cell
  end
  strip:SetScript("OnSizeChanged", function(fr, w)
    local cw = (w or fr:GetWidth() or 750) / #names
    for i, cell in ipairs(IV.statLabels) do
      cell:ClearAllPoints()
      cell:SetPoint("TOPLEFT", fr, "TOPLEFT", (i - 1) * cw, 0)
      cell:SetSize(cw, 40)
      cell.value:SetWidth(cw - 14)
    end
  end)

  -- chart heading + range toggles
  local ct = page:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  ct:SetPoint("TOPLEFT", strip, "BOTTOMLEFT", 2, -10)
  self.chartTitle = ct
  self.rangeButtons = {}
  local prev
  for _, d in ipairs({ 30, 14, 7 }) do
    local b = UI.FlatButton(page, d .. "D", 36, function() IV.range = d; IV:Refresh() end)
    if prev then b:SetPoint("RIGHT", prev, "LEFT", -2, 0) else b:SetPoint("TOPRIGHT", strip, "BOTTOMRIGHT", 0, -6) end
    prev = b
    self.rangeButtons[d] = b
  end

  self.modeButtons = {}
  local mprev = prev
  for _, m in ipairs({ { "candles", "Candles", 64 }, { "line", "Line", 44 } }) do
    local b = UI.FlatButton(page, m[2], m[3], function() G.settings.chartMode = m[1]; IV:Refresh() end)
    b:SetPoint("RIGHT", mprev, "LEFT", mprev == prev and -16 or -2, 0)
    mprev = b
    self.modeButtons[m[1]] = b
  end

  -- chart
  local chart = CreateFrame("Frame", nil, page)
  chart:SetPoint("TOPLEFT", strip, "BOTTOMLEFT", 0, -30)
  chart:SetPoint("TOPRIGHT", strip, "BOTTOMRIGHT", 0, -30)
  chart:SetHeight(176)
  local bg = chart:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints(); bg:SetColorTexture(0, 0, 0, 0.28)
  local ctop = hline(chart, "BORDER", 0.15); ctop:SetPoint("TOPLEFT"); ctop:SetPoint("TOPRIGHT")
  local cbot = hline(chart, "BORDER", 0.15); cbot:SetPoint("BOTTOMLEFT"); cbot:SetPoint("BOTTOMRIGHT")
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
  empty:SetWidth(460)
  self.emptyText = empty
  local cross = chart:CreateTexture(nil, "OVERLAY")
  cross:SetColorTexture(1, 1, 1, 0.18)
  cross:SetWidth(1)
  cross:Hide()
  self.cross = cross
  chart:EnableMouse(true)
  chart:SetScript("OnEnter", function() chart:SetScript("OnUpdate", function() IV:Hover() end) end)
  chart:SetScript("OnLeave", function() chart:SetScript("OnUpdate", nil); cross:Hide(); GameTooltip:Hide() end)
  chart:SetScript("OnSizeChanged", function() if IV:IsShown() then IV:Refresh() end end)

  -- listings
  local lt = page:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  lt:SetPoint("TOPLEFT", chart, "BOTTOMLEFT", 2, -10)
  lt:SetText("Listings")
  local ls = page:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  ls:SetPoint("LEFT", lt, "RIGHT", 8, 0)
  self.listSource = ls
  self.dealsButton = UI.Button(page, "Buy deals", 100, function()
    if IV.ctx and IV.ctx.dealMax then G.Buyer:Start(IV.itemID, { maxUnit = math.floor(IV.ctx.dealMax) + 1, reason = "ahflip", deal = IV.ctx.deal }) end
  end)
  self.dealsButton:SetPoint("TOPRIGHT", chart, "BOTTOMRIGHT", 0, -6)

  local list = UI.List(page, {
    { title = "Price each", width = 130, align = "RIGHT", text = function(r) return G.MoneyShort(r.unit) end, sort = function(r) return r.unit end },
    { title = "Qty", width = 56, align = "RIGHT", text = function(r) return r.qty end, sort = function(r) return r.qty end },
    { title = "Total", width = 130, align = "RIGHT", text = function(r) return G.MoneyShort(r.unit * r.qty) end, sort = function(r) return r.unit * r.qty end },
    { title = "vs usual", width = 90, align = "RIGHT", text = function(r) return pctText(pct(r.unit, IV.usual)) end, sort = function(r) return r.unit end },
    { title = "Time left", width = 100, align = "RIGHT", text = function(r) return timeLeftText(r) end },
    { title = "", width = 70, align = "RIGHT", text = function(r)
        if r.mine then return GOLD .. "yours|r" end
        if IV.ctx and IV.ctx.dealMax and r.unit <= IV.ctx.dealMax then return GREEN .. "deal|r" end
        return "" end },
  }, function(r) IV:BuyRow(r) end, function(r, tt)
    tt:AddLine(G.ItemName(IV.itemID))
    tt:AddDoubleLine("Price each", G.Money(r.unit), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Quantity", tostring(r.qty), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Total", G.Money(r.unit * r.qty), 1, 1, 1, 1, 1, 1)
    if r.mine then tt:AddLine(GOLD .. "This is your auction.|r") end
    if G.Scanner.ahOpen then
      tt:AddLine(GRAY .. (r.commodity and "Click to buy everything up to this price." or "Click to buy this auction.") .. "|r", 1, 1, 1, true)
    end
  end)
  list:SetPoint("TOPLEFT", lt, "BOTTOMLEFT", -2, -6)
  list:SetPoint("BOTTOMRIGHT", page, "BOTTOMRIGHT", 0, 0)
  list.sortCol, list.sortDesc = 1, false
  list.allowItemView = false -- rows here are listings, not items
  list.rowName = itemName
  list.rowTint = function(r)
    if r.mine then return 0.9, 0.7, 0.13, 0.08 end
    if IV.ctx and IV.ctx.dealMax and r.unit <= IV.ctx.dealMax then return 0.2, 0.9, 0.5, 0.09 end
  end
  self.list = list
end

-- ---------------------------------------------------------------- open
-- ctx = { dealMax = copper, resale = copper, source = "ahflip"|"names"|"ah"|"list", noSearch = bool,
--         deal = a BoE row's deal, rechecked before buying }
function IV:Open(itemID, ctx)
  if not itemID then return end
  self.itemID = itemID
  self.ctx = ctx or {}
  self.live = nil
  self.loadingLive = false
  self.unnamed = nil
  G.UI:ShowItem()
  if G.Scanner.ahOpen and not self.ctx.noSearch then self:RequestLive() end
  if G.Scanner.ahOpen then self:ReadLiveNow() end
  self:Refresh()
end

-- ---------------------------------------------------------------- data
function IV:Refresh()
  if not self.page or not self.itemID or not self:IsShown() then return end
  local id = self.itemID
  local name = G.ItemName(id)
  self.icon:SetTexture(G.ItemIcon(id))
  self.nameText:SetText(name)

  local p = G.Prices:Get(id, true)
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
  local market = p and p.market
  -- Compute the same weighted median as the feed.
  local function marketOf(rows, uf, qf)
    local copy = {}
    for _, r in ipairs(rows or {}) do copy[#copy + 1] = { r[uf], r[qf] or 1 } end
    local _, m = G.Prices.Stats(copy)
    return m
  end
  local listed = p and p.qty
  if self.live and self.live.rows then
    cur, curSrc, curT = cheapest(self.live.rows, "unit"), "live", self.live.t
    market = marketOf(self.live.rows, "unit", "qty")
    listed = 0
    for _, r in ipairs(self.live.rows) do listed = listed + (r.qty or 1) end
  end
  self.market, self.lowest = market, cur
  local usual, refSrc, histDays = G.Prices:Reference(id)
  usual = usual or market
  self.usual = usual
  local candles = G.Prices:Candles(id, 30)
  local high30
  for _, c in ipairs(candles) do high30 = math.max(high30 or 0, c[6]) end
  local today = G.Day()
  local prevMarket
  for i = #candles, 1, -1 do
    if candles[i][1] < today then prevMarket = candles[i][3]; break end
  end

  local shown = market or cur
  self.priceText:SetText(shown and G.MoneyShort(shown) or (GRAY .. "not listed|r"))
  local ch = shown and prevMarket and pct(shown, prevMarket)
  self.changeText:SetText(ch and (pctText(ch) .. GRAY .. "  vs yesterday|r") or "")
  local srcName = curSrc == "live" and "live" or (curSrc == "sync" and "live feed" or "your scan")
  self.subText:SetText(curSrc and ("Market price from " .. srcName .. ", " .. G.Ago(curT)
    .. (cur and (GRAY .. "   lowest listing " .. G.MoneyShort(cur) .. "|r") or "")) or "No current listings known")

  local sales = G.Prices:Sales(id)
  local vendor = G.Vendor:Sell(id)
  local vals = {
    usual and (G.MoneyShort(usual) .. (refSrc == "history" and "" or GRAY .. " *|r")) or (GRAY .. "-|r"),
    cur and G.MoneyShort(cur) or (GRAY .. "-|r"),
    sales and ("~" .. G.Prices.FmtCount(sales.perDay)) or (GRAY .. "not known|r"),
    listed and G.Commas(listed) or (GRAY .. "-|r"),
    high30 and G.MoneyShort(high30) or (GRAY .. "-|r"),
    (vendor and vendor > 0) and G.MoneyShort(vendor) or (GRAY .. "-|r"),
  }
  for i, v in ipairs(vals) do self.stats[i]:SetText(v) end

  for d, b in pairs(self.rangeButtons) do b:SetSelected(d == self.range) end
  self.mode = G.settings.chartMode == "candles" and "candles" or "line"
  for m, b in pairs(self.modeButtons) do b:SetSelected(m == self.mode) end
  self.chartTitle:SetText((self.mode == "candles" and "Lowest listing per day" or "Market price per day") .. GRAY .. "   " .. (histDays or 0) .. " past days recorded|r")
  self.dealsButton:SetShown(self.ctx and self.ctx.dealMax ~= nil and G.Scanner.ahOpen)
  self:DrawChart(G.Prices:Candles(id, self.range), cur, usual, market)
  self:RefreshListings()
end

-- ---------------------------------------------------------------- chart
local UP = { 0.16, 0.78, 0.45 }
local DOWN = { 0.88, 0.3, 0.3 }

function IV:DrawChart(candles, cur, usual, market)
  local chart = self.chart
  self.texPool:Reset(); self.linePool:Reset(); self.textPool:Reset()
  self.drawn = nil
  local w, h = chart:GetWidth(), chart:GetHeight()
  if not w or w <= 50 then w = 740 end
  if not h or h <= 50 then h = 176 end
  if #candles == 0 then
    self.emptyText:SetText("No price history yet.\nIt builds up from your scans and the live feed, one point per day.")
    self.emptyText:Show()
    return
  end
  self.emptyText:Hide()
  local candleMode = self.mode == "candles"

  local AXIS_W, LEFT, TOP, BOTTOM, VOL_H = 66, 12, 22, 24, 18
  local plotW = w - AXIS_W - LEFT - 8
  local plotH = h - TOP - BOTTOM
  local today = G.Day()

  -- line: each day's market price (daily mean of snapshot medians), ending at today's market price.
  -- candles: each day's lowest listing, ending at the current lowest listing.
  if not candleMode then cur = market or cur end
  local pts = {}
  for _, c in ipairs(candles) do pts[#pts + 1] = { c[1], candleMode and c[5] or c[3], c } end
  if cur then
    if pts[#pts] and pts[#pts][1] == today then pts[#pts][2] = cur else pts[#pts + 1] = { today, cur } end
  end

  -- price scale fitted to what's drawn; a single wild spike is cut off, not allowed to squash the rest
  local vals = {}
  for _, p in ipairs(pts) do vals[#vals + 1] = p[2] end
  if candleMode then for _, c in ipairs(candles) do vals[#vals + 1] = c[2]; vals[#vals + 1] = c[6] end end
  table.sort(vals)
  local med = vals[math.floor((#vals + 1) / 2)]
  local lo, hi = vals[1], vals[#vals]
  local clipped = false
  if med and hi > med * 2.5 then hi = med * 2.5; clipped = true end
  if hi <= lo then hi = lo * 1.1 + 1; lo = lo * 0.9 end
  local pad = (hi - lo) * 0.15
  lo, hi = math.max(0, lo - pad), hi + pad
  local function Y(v) return BOTTOM + (math.max(lo, math.min(v, hi)) - lo) / (hi - lo) * plotH end

  local firstDay = math.max(today - self.range + 1, pts[1][1])
  local span = math.max(1, today - firstDay)
  local X, dayAt
  if candleMode then
    local slot = plotW / (span + 1)
    X = function(day) return LEFT + (day - firstDay + 0.5) * slot end
    dayAt = function(x) return firstDay + math.floor((x - LEFT) / slot) end
  else
    X = function(day) return LEFT + (day - firstDay) / span * plotW end
    dayAt = function(x) return firstDay + math.floor((x - LEFT) / plotW * span + 0.5) end
  end
  self.drawn = { candles = candles, pts = pts, dayAt = dayAt, X = X, Y = Y, h = h }

  local function tex(r, g, b, a)
    local t = self.texPool:Get()
    if t.SetVertexColor then t:SetVertexColor(1, 1, 1, 1) end -- clear any gradient from reuse
    t:SetColorTexture(r, g, b, a)
    t:ClearAllPoints()
    return t
  end
  local function label(text, point, x, y, justify)
    local t = self.textPool:Get()
    t:ClearAllPoints()
    t:SetJustifyH(justify or "LEFT")
    t:SetPoint(point, chart, "BOTTOMLEFT", x, y)
    t:SetText(text)
    return t
  end
  local function line(x1, y1, x2, y2, r, g, b, a, thick)
    local l = self.linePool:Get()
    if not l.SetStartPoint then l:Hide(); return end
    l:SetColorTexture(r, g, b, a)
    l:SetThickness(thick or 1)
    l:SetStartPoint("BOTTOMLEFT", chart, x1, y1)
    l:SetEndPoint("BOTTOMLEFT", chart, x2, y2)
  end

  -- grid with prices on the right
  for i = 0, 3 do
    local v = lo + (hi - lo) * (i + 0.5) / 4
    local y = Y(v)
    tex(1, 1, 1, 0.045):SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", LEFT, y)
    self.texPool.last:SetSize(plotW, 1)
    label(GRAY .. G.MoneyShort(v) .. "|r", "LEFT", LEFT + plotW + 8, y)
  end

  -- listings per day, quiet bars along the bottom
  local maxVol = 0
  for _, c in ipairs(candles) do maxVol = math.max(maxVol, c[7] or 0) end
  local barW = math.max(3, math.min(14, plotW / (span + 1) * 0.55))
  for _, c in ipairs(candles) do
    if maxVol > 0 and (c[7] or 0) > 0 and c[1] >= firstDay then
      local b = tex(1, 1, 1, 0.07)
      b:SetPoint("BOTTOM", chart, "BOTTOMLEFT", X(c[1]), BOTTOM)
      b:SetSize(barW, math.max(1, (c[7] / maxVol) * VOL_H))
    end
  end

  -- deal line (only when opened from AH Flips)
  local dealMax = self.ctx and self.ctx.dealMax
  if dealMax and dealMax > lo and dealMax < hi then
    local y = Y(dealMax)
    for x = LEFT, LEFT + plotW - 4, 9 do
      tex(0.2, 0.9, 0.55, 0.4):SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", x, y)
      self.texPool.last:SetSize(5, 1)
    end
    label("|cff33ff99deals below " .. G.MoneyShort(dealMax) .. "|r", "BOTTOMLEFT", LEFT + 4, y + 3)
  end

  local first, last = pts[1][2], pts[#pts][2]
  local col = last >= first and UP or DOWN

  if candleMode then
    for _, c in ipairs(candles) do
      if c[1] >= firstDay then
        local x = X(c[1])
        local open, close = c[4], c[5]
        if c[1] == today and cur then close = cur end
        local cc = close >= open and UP or DOWN
        local low, high = math.min(c[2], open, close), math.max(c[6], open, close)
        if high > low then
          tex(cc[1], cc[2], cc[3], 0.9):SetPoint("BOTTOM", chart, "BOTTOMLEFT", x, Y(low))
          self.texPool.last:SetSize(1, math.max(1, Y(high) - Y(low)))
        end
        tex(cc[1], cc[2], cc[3], 1):SetPoint("BOTTOM", chart, "BOTTOMLEFT", x, Y(math.min(open, close)))
        self.texPool.last:SetSize(barW, math.max(2, math.abs(Y(open) - Y(close))))
      end
    end
  else
    -- shaded area under the line (thin strips, fading toward the bottom)
    local function yAt(x)
      for i = 1, #pts - 1 do
        local x1, x2 = X(pts[i][1]), X(pts[i + 1][1])
        if x >= x1 and x <= x2 then
          local f = (x2 > x1) and (x - x1) / (x2 - x1) or 0
          return Y(pts[i][2]) + (Y(pts[i + 1][2]) - Y(pts[i][2])) * f
        end
      end
    end
    if #pts > 1 then
      local x0, x1 = X(math.max(pts[1][1], firstDay)), X(pts[#pts][1])
      for x = x0, x1 - 1, 3 do
        local y = yAt(x + 1.5)
        if y then
          local strip = tex(col[1], col[2], col[3], 0.11)
          strip:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", x, BOTTOM)
          strip:SetSize(3, math.max(1, y - BOTTOM))
          if strip.SetGradient and CreateColor then
            strip:SetColorTexture(1, 1, 1, 1)
            if not pcall(strip.SetGradient, strip, "VERTICAL", CreateColor(col[1], col[2], col[3], 0.0), CreateColor(col[1], col[2], col[3], 0.22)) then
              strip:SetColorTexture(col[1], col[2], col[3], 0.11)
            end
          end
        end
      end
    end
    -- the price line, then a dot for each day that has data
    for i = 1, #pts - 1 do
      line(X(pts[i][1]), Y(pts[i][2]), X(pts[i + 1][1]), Y(pts[i + 1][2]), col[1], col[2], col[3], 1, 2)
    end
    for i, p in ipairs(pts) do
      if p[1] >= firstDay then
        local size = (i == #pts) and 7 or 5
        tex(col[1], col[2], col[3], 1):SetPoint("CENTER", chart, "BOTTOMLEFT", X(p[1]), Y(p[2]))
        self.texPool.last:SetSize(size, size)
      end
    end
  end

  -- current price tag on the axis, with a faint guide
  if cur and cur >= lo and cur <= hi then
    local y = Y(cur)
    for x = LEFT, LEFT + plotW - 2, 4 do
      tex(col[1], col[2], col[3], 0.35):SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", x, y)
      self.texPool.last:SetSize(2, 1)
    end
    tex(col[1] * 0.55, col[2] * 0.55, col[3] * 0.55, 1):SetPoint("LEFT", chart, "BOTTOMLEFT", LEFT + plotW + 4, y)
    self.texPool.last:SetSize(AXIS_W, 16)
    label(G.MoneyShort(cur), "LEFT", LEFT + plotW + 8, y)
  end

  -- dates: up to five, evenly spaced, never overlapping
  local n = math.min(4, span)
  for i = 0, n do
    local d = firstDay + math.floor(span * i / n + 0.5)
    local text = (d == today) and "Today" or dayLabel(d)
    local just = (i == 0) and "LEFT" or ((i == n) and "RIGHT" or "CENTER")
    local point = (i == 0) and "BOTTOMLEFT" or ((i == n) and "BOTTOMRIGHT" or "BOTTOM")
    local x = X(d)
    if i == 0 then x = math.max(LEFT, x - (candleMode and 0 or 0)) end
    label(GRAY .. text .. "|r", point, x, 4, just)
  end
  if clipped then label(GRAY .. "a spike was cut off, hover for exact prices|r", "TOPLEFT", LEFT, h - 5) end
  local ch = (first > 0) and (last - first) / first * 100 or 0
  label(GRAY .. (span + 0) .. "-day change  |r" .. pctText(ch), "TOPRIGHT", LEFT + plotW, h - 5, "RIGHT")
end

function IV:Hover()
  local d = self.drawn
  if not d then return end
  local chart = self.chart
  local scale = (chart.GetEffectiveScale and chart:GetEffectiveScale()) or 1
  local cx = GetCursorPosition()
  local left = chart:GetLeft()
  if not cx or not left then return end
  local day = d.dayAt(cx / scale - left)
  local found, price
  for _, p in ipairs(d.pts) do if p[1] == day then found, price = p[3], p[2] end end
  if not price then self.cross:Hide(); GameTooltip:Hide(); return end
  local x = d.X(day)
  self.cross:ClearAllPoints()
  self.cross:SetPoint("TOP", chart, "TOPLEFT", x, 0)
  self.cross:SetPoint("BOTTOM", chart, "BOTTOMLEFT", x, 0)
  self.cross:Show()
  GameTooltip:SetOwner(chart, "ANCHOR_CURSOR")
  GameTooltip:ClearLines()
  GameTooltip:AddLine(day == G.Day() and "Today" or date("%A, %b %d", day * 86400 + 43200))
  if self.mode ~= "candles" then
    GameTooltip:AddDoubleLine("Market price", G.Money(price), 1, 1, 1, 1, 1, 1)
    if found then
      GameTooltip:AddDoubleLine("Lowest listing", G.Money(found[2]), 0.7, 0.7, 0.7, 0.7, 0.7, 0.7)
      if found[7] then GameTooltip:AddDoubleLine("Listed", G.Commas(found[7]), 0.7, 0.7, 0.7, 0.7, 0.7, 0.7) end
    end
    GameTooltip:Show()
    return
  end
  GameTooltip:AddDoubleLine(day == G.Day() and "Now" or "Close", G.Money(price), 1, 1, 1, 1, 1, 1)
  if found then
    GameTooltip:AddDoubleLine("Day before", G.Money(found[4]) .. "  " .. pctText(found[4] > 0 and (price - found[4]) / found[4] * 100 or 0), 1, 1, 1, 1, 1, 1)
    if found[6] > found[2] then
      GameTooltip:AddDoubleLine("Day's range", G.MoneyShort(found[2]) .. "  -  " .. G.MoneyShort(found[6]), 1, 1, 1, 1, 1, 1)
    end
    if found[7] then GameTooltip:AddDoubleLine("Listed", G.Commas(found[7]), 1, 1, 1, 1, 1, 1) end
  end
  GameTooltip:Show()
end

-- ---------------------------------------------------------------- listings
local function sorts()
  local order = Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price or 0
  return { { sortOrder = order, reverseSort = false } }
end

function IV:RequestLive()
  if not (C_AuctionHouse and C_AuctionHouse.SendSearchQuery) then return end
  local id = self.itemID
  G.SendSearch(id, sorts())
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

local function readItems(itemKey, want)
  local n = C_AuctionHouse.GetNumItemSearchResults and C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  if n == 0 then return nil end
  local rows = {}
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    G.LearnItemKey(r)
    if r and r.buyoutAmount and G.ResultMatches(r, want) then
      local q = G.AuctionUnits(want or itemKey.itemID, r.quantity)
      rows[#rows + 1] = { unit = r.buyoutAmount / q, qty = q, band = r.timeLeft, mine = r.containsOwnerItem,
        auctionID = r.auctionID, key = r.itemLink and G.KeyFromLink(r.itemLink) }
    end
  end
  return rows
end

IV.ReadCommodity, IV.ReadItems = readCommodity, readItems -- also used by the Sell tab

function IV:SetLive(rows)
  self.live = { rows = rows, t = time() }
  self.loadingLive = false
  self:Refresh()
end

-- results may already be there (Blizzard searched it when you clicked the item)
function IV:ReadLiveNow()
  if not C_AuctionHouse then return end
  local ok, rows
  if G.Suffix(self.itemID) == 0 then
    ok, rows = pcall(readCommodity, self.itemID)
    if ok and rows then self:SetLive(rows) return end
  end
  if C_AuctionHouse.MakeItemKey then
    ok, rows = pcall(readItems, G.SearchKey(self.itemID), self.itemID)
    if ok and rows and #rows > 0 then self:SetLive(rows) end
  end
end

G:On("COMMODITY_SEARCH_RESULTS_UPDATED", function(itemID)
  if IV:IsShown() and itemID == IV.itemID then
    local ok, rows = pcall(readCommodity, itemID)
    if ok then IV:SetLive(rows or {}) end
  end
end)
local function onItemResults(itemKey)
  if IV:IsShown() and itemKey and itemKey.itemID == G.BaseID(IV.itemID) then
    local ok, rows = pcall(readItems, itemKey, IV.itemID)
    -- picked in the AH before we knew which name it was: the rows have now told us
    if ok and IV.unnamed and IV.unnamed == itemKey.itemSuffix then
      local key, unknown = G.KeyFromItemKey(itemKey)
      if not unknown and key ~= IV.itemID then
        IV:Open(key, IV.ctx)
        ok, rows = pcall(readItems, itemKey, key)
      end
    end
    if not ok then return end
    if not rows then
      if C_AuctionHouse.HasFullItemSearchResults and C_AuctionHouse.HasFullItemSearchResults(itemKey) then IV:SetLive({}) end
      return
    end
    if #rows > 0 or G.Suffix(IV.itemID) == 0 then IV:SetLive(rows)
    elseif (itemKey.itemSuffix or 0) == 0 then G.MoreResults(itemKey) end
  end
end
G:On("ITEM_SEARCH_RESULTS_UPDATED", onItemResults)
G:On("ITEM_SEARCH_RESULTS_ADDED", onItemResults)

function IV:RefreshListings()
  local rows, src
  if self.live and self.live.rows then
    rows, src = self.live.rows, GREEN .. "live from the auction house|r"
  else
    rows = {}
    local price = G.Prices:Get(self.itemID, true)
    local listings = price and G.Prices:Depth(self.itemID, price)
    for _, l in ipairs(listings or {}) do rows[#rows + 1] = { unit = l[1], qty = l[2] } end
    local full = next(G.Scanner.listings) ~= nil
    local t = price and price.t
    src = GRAY .. (#rows > 0 and (price.src == "sync" and ("downloaded snapshot " .. G.Ago(t) .. ", limited depth") or ("from your scan " .. G.Ago(t) .. (full and "" or ", cheapest 8 only")))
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
    G.Buyer:Start(self.itemID, { auctionID = r.auctionID, maxUnit = math.floor(r.unit) + 1, reason = "itemview",
      deal = self.ctx and self.ctx.deal })
  end
end

G:Listen("PRICES_UPDATED", function() if IV:IsShown() then IV:Refresh() end end)
G:Listen("ITEMS_LOADED", function() if IV:IsShown() then IV:Refresh() end end)
G:Listen("AH", function() if IV:IsShown() then IV:Refresh() end end)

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
  local ok, link = pcall(function() return C_Item.GetItemLink(loc) end)
  if ok and link then return G.KeyFromLink(link) end
  local ok2, id = pcall(function() return C_Item.GetItemID(loc) end)
  return ok2 and id or nil
end
local function hookAH()
  local ah = _G.AuctionHouseFrame
  if not ah or hooked == ah then return end
  hooked = ah
  if ah.SelectBrowseResult then
    hooksecurefunc(ah, "SelectBrowseResult", function(_, browseResult)
      local key = browseResult and browseResult.itemKey
      local id, unknown = G.KeyFromItemKey(key)
      fromBlizzard(id)
      IV.unnamed = unknown and key.itemSuffix or nil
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
  -- opened by picking something in the AH: close with it
  if IV:IsShown() and IV.ctx and IV.ctx.source == "ah" and G.UI.frame then G.UI.frame:Hide() end
end)
