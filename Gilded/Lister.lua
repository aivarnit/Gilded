-- Gilded: the listing queue. Open the auction house with things you bought to resell, or that came
-- back unsold, and it lines them up: it looks up what's listed now, works out the price, and waits
-- for your click. Blizzard only accepts a listing from a real click or key press (C_AuctionHouse.PostItem
-- is restricted), so it's one click per listing, on a button that stays in the same place.
local _, G = ...
G = G or _G.Gilded
local Q = {}
G.Lister = Q

local TRIES = 2  -- price checks for an item with no known price, before it goes to the back of the line
local STALE = 60 -- look again before posting on listings read longer ago than this many seconds
local GREEN, RED, GRAY = "|cff33ff99", "|cffff5555", "|cff9d9d9d"

-- state: off | on | paused (you picked another item in the Sell tab)
--   | stuck (the auction house gave no answer for the items that are left) | done
Q.state = "off"

-- ---------------------------------------------------------------- what to list
-- Listings used to last 24h unless you changed it; now 8h. Settings saved by an older version hold
-- the old default, so move those over once.
G:Listen("DB_READY", function()
  if not G.db.sellDurationMoved then
    G.db.sellDurationMoved = true
    G.settings.sellDuration = 2
  end
  for key, r in pairs(G.db.returned) do
    if r.t < time() - G.Seller.PAID_DAYS * 86400 then G.db.returned[key] = nil end
  end
end)

-- Unsold items that came back in the mail, bought or not, until they're listed again.
function Q:NoteReturned(key, n)
  if type(key) ~= "number" then return end
  local r = G.db.returned[key]
  G.db.returned[key] = { n = (r and r.n or 0) + n, t = time() }
end
function Q:NoteListed(key, n)
  local r = G.db.returned[key]
  if not r then return end
  r.n = r.n - n
  if r.n <= 0 then G.db.returned[key] = nil end
end

function Q:Never(key, on) G.db.neverList[key] = on or nil; G:Fire("SELLER") end

-- { { key, qty }, ... } in bag order: what you bought and haven't sold, and what came back. Never
-- more than that, so your own supply of the same item stays in your bags.
function Q:Plan()
  local byName, byItem, since = {}, {}, time() - G.Seller.PAID_DAYS * 86400
  for _, r in ipairs(G.Ledger:Flips()) do
    local n = r.left - r.listed
    if n > 0 and not r.kept and r.t >= since then
      if r.item and (G.Suffix(r.item) ~= 0 or not r.name) then byItem[r.item] = (byItem[r.item] or 0) + n
      elseif r.name then byName[r.name:lower()] = (byName[r.name:lower()] or 0) + n end
    end
  end
  local out = {}
  local counts, order = G.Seller:Counts()
  for _, key in ipairs(order) do
    if not G.db.neverList[key] then
      local name = select(2, G.ItemName(key))
      -- its "of the ..." name may not have loaded: the plain name would mean another item
      if G.Suffix(key) ~= 0 and name == select(2, G.ItemName(G.BaseID(key))) then name = nil end
      local bought = (name and byName[name:lower()] or 0) + (byItem[key] or 0)
      local paid = G.db.paid and G.db.paid[key]
      -- mats bought from the shopping list are for crafting
      if G.db.shopping[key] or (paid and paid.shop) then bought = 0 end
      local back = G.db.returned[key]
      local qty = math.min(counts[key], math.max(bought, back and back.n or 0))
      if qty > 0 then out[#out + 1] = { key = key, qty = qty } end
    end
  end
  return out
end

-- ---------------------------------------------------------------- the queue
function Q:Start(byHand)
  if not G.Scanner.ahOpen then
    if byHand then G:Print("open the auction house to list items.") end
    return
  end
  self.held, self.order, self.tries, self.posted, self.net, self.news = {}, {}, {}, 0, 0, nil
  local plan = self:Plan()
  if #plan == 0 then
    if byHand then G:Print("nothing to list: no items in your bags that you bought to resell or that came back unsold.") end
    return
  end
  self.state = "on"
  self:Next(plan)
end

function Q:Stop()
  local mine = self.state == "on" and G.Seller.key == self.key
  self.state, self.key = "off", nil
  self.turn = (self.turn or 0) + 1
  if mine then G.Seller:Clear() end
  self:Refresh()
end

-- Working through items, or waiting for a click that may come any moment.
function Q:Busy() return self.state == "on" and time() - (self.active or 0) < 60 end

function Q:Hold(key, why)
  if not self.held[key] then self.order[#self.order + 1] = key end
  if why ~= "skipped" and why ~= "never list" then
    self.news = "Left out " .. G.ItemName(key) .. ": " .. why .. "."
    G:Print("not listing " .. G.ItemName(key) .. ": " .. why .. ".")
  end
  self.held[key] = why
end

-- Pick the next item and look up what's listed.
function Q:Next(plan)
  local pick, late, left = nil, nil, 0
  for _, p in ipairs(plan or self:Plan()) do
    if not self.held[p.key] then
      left = left + 1
      if (self.tries[p.key] or 0) >= TRIES then late = late or p else pick = pick or p end
    end
  end
  self.turn = (self.turn or 0) + 1
  self.active = time()
  self.unchecked = nil
  if late and not pick then
    self.state, self.key, self.left = "stuck", late.key, left
    G.Seller:Clear()
    self:Refresh()
    return
  end
  if not pick then
    self.state, self.key = "done", nil
    G.Seller:Clear()
    self:Refresh()
    return
  end
  self.state, self.key, self.left = "on", pick.key, left
  self:Look(pick.qty)
end

function Q:Look(qty)
  local turn, tries = self.turn, 0
  self.waiting = true -- S.key isn't ours until the search is sent
  local function go()
    if Q.turn ~= turn or Q.state ~= "on" then return end
    local ready = C_AuctionHouse.IsThrottledMessageSystemReady
    tries = tries + 1
    if ready and not ready() and tries < 7 then C_Timer.After(0.3, go) return end
    Q.waiting = nil
    G.Seller:Select(Q.key)
    if G.Seller.commodity then G.Seller:SetQty(qty) end
  end
  -- a named piece is priced by its name, which may still have to be learned
  if G.Suffix(self.key) ~= 0 then G.Names:Prepare(go) else go() end
  self:Refresh()
end

-- Why the item that was just checked shouldn't be listed on its own, if there's a reason.
function Q:Problem()
  local S = G.Seller
  local i = S:Info()
  if not i then return "not in your bags any more" end
  if S.edited then return end -- your price, your call
  if not S.price or S.price <= 0 then return "no price known" end
  if i.row.vendorBetter then return "a vendor pays more" end
  if i.deposit and i.deposit > GetMoney() then return "not enough gold for the deposit" end
  if i.loss then return "would sell at a loss" end
end

local queued
local function follow()
  queued = nil
  local S = G.Seller
  if Q.state == "on" and not Q.waiting then
    if S.key and S.key ~= Q.key then
      Q.state, Q.key = "paused", nil
      Q.turn = Q.turn + 1
    elseif not S.key then return Q:Next()
    elseif S.state == "ready" then
      -- no answer: offer the last known price, said clearly. Without one, ask again later.
      if not S.live and not S.edited and not Q.unchecked and not Q:Problem() then Q.unchecked = Q.key end
      if not S.live and not S.edited and not Q.unchecked then
        Q.tries[Q.key] = (Q.tries[Q.key] or 0) + 1
        return Q:Next()
      end
      local why = Q:Problem()
      if why then Q:Hold(Q.key, why); return Q:Next() end
    end
  end
  Q:Refresh()
end
G:Listen("SELLER", function()
  if Q.state == "off" or queued then return end
  queued = true
  C_Timer.After(0, follow) -- the Seller may be halfway through a change
end)

-- The Seller calls this once a post went through and the bags have caught up. True = we go on from here.
function Q:Posted(p)
  if self.state ~= "on" or p.key ~= self.key then return end
  self.posted = self.posted + 1
  self.net = self.net + p.price * p.qty * (1 - (G.settings.ahCut or 0.05))
  self:Next()
  return true
end

-- Called from the button only (Blizzard requires a real click).
function Q:Click()
  local S = G.Seller
  if self.state == "done" then return self:Stop() end
  self.active = time()
  if self.state == "stuck" then self.tries = {} end
  if self.state == "paused" or self.state == "stuck" then return self:Next() end
  if self.state ~= "on" or self.waiting or S.key ~= self.key then return end
  if not self:Problem() and S:CanUseKnown() then
    self.unchecked = self.key -- before the state changes, so it isn't taken for an unanswered check
    S:UseKnown()
  end
  if S.state == "ready" and not S.edited and not self.unchecked and time() - (S.liveAt or 0) > STALE then return self:Next() end
  S:Post()
end

function Q:Skip(never)
  if (self.state ~= "on" and self.state ~= "stuck") or not self.key or G.Seller.state == "posting" or G.Seller.state == "posted" then return end
  if never then self:Never(self.key, true) end
  self:Hold(self.key, never and "never list" or "skipped")
  self:Next()
end

G:Listen("AH", function(open)
  if not open then
    Q:Stop()
  elseif G.settings.autoList then
    C_Timer.After(0.5, function() if G.Scanner.ahOpen and Q.state == "off" then Q:Start() end end)
  end
end)

-- ---------------------------------------------------------------- the small window under the auction house
function Q:Build()
  if self.frame then return end
  local UI = G.UI
  local f = CreateFrame("Frame", "GildedLister", UIParent)
  f:SetSize(600, 74)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true); f:SetMovable(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); self.moved = true end)
  local edge = f:CreateTexture(nil, "BACKGROUND", nil, -1)
  edge:SetAllPoints(); edge:SetColorTexture(0.55, 0.43, 0.18, 1)
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetPoint("TOPLEFT", 1, -1); bg:SetPoint("BOTTOMRIGHT", -1, 1); bg:SetColorTexture(0.07, 0.06, 0.05, 1)

  local function line(y, font)
    local l = f:CreateFontString(nil, "OVERLAY", font)
    l:SetPoint("TOPLEFT", 10, y); l:SetPoint("RIGHT", f, "RIGHT", -216, 0)
    l:SetJustifyH("LEFT"); l:SetWordWrap(false)
    return l
  end
  f.title, f.price, f.note = line(-9, "GameFontHighlight"), line(-30, "GameFontHighlightSmall"), line(-50, "GameFontHighlightSmall")

  f.post = UI.Button(f, "List", 110, function() Q:Click() end)
  f.post:SetHeight(34); f.post:SetPoint("RIGHT", f, "RIGHT", -96, 0)
  f.skip = UI.Button(f, "Skip", 56, function(_, mouse) Q:Skip(mouse == "RightButton") end)
  f.skip:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  f.skip:SetPoint("TOPRIGHT", f, "TOPRIGHT", -30, -12)
  f.dur = UI.Cycle(f, 56, function() return { { 1, "2h" }, { 2, "8h" }, { 3, "24h" } } end,
    function() return G.settings.sellDuration end, function(v) G.Seller:SetDuration(v) end)
  f.dur:SetPoint("TOPRIGHT", f.skip, "BOTTOMRIGHT", 0, -6)
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 0, 0)
  close:SetScript("OnClick", function() Q:Stop() end)

  f.skip:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:AddLine("Skip this item for now")
    GameTooltip:AddLine("Right-click: never line it up again. Right-click it in the Sell tab to undo.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  f.skip:SetScript("OnLeave", function() GameTooltip:Hide() end)
  f:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    if Q.state == "on" and Q.key then G.SetTooltipItem(GameTooltip, Q.key)
    elseif Q.state == "done" and #Q.order > 0 then
      GameTooltip:AddLine("Not listed")
      for _, key in ipairs(Q.order) do GameTooltip:AddDoubleLine((G.ItemName(key)), Q.held[key], 1, 1, 1, 1, 1, 1) end
    else return end
    GameTooltip:Show()
  end)
  f:SetScript("OnLeave", function() GameTooltip:Hide() end)
  f:Hide()
  self.frame = f
end

function Q:Refresh()
  if self.state == "off" then
    if self.frame then self.frame:Hide() end
    return
  end
  self:Build()
  local f, S, ah = self.frame, G.Seller, _G.AuctionHouseFrame
  if not f:IsShown() then
    if not f.moved then
      f:ClearAllPoints()
      -- below the auction house and its tabs
      if ah then f:SetPoint("TOP", ah, "BOTTOM", 0, -36) else f:SetPoint("BOTTOM", UIParent, "BOTTOM", 0, 120) end
    end
    f:Show()
  end
  f.dur.Refresh()
  f.skip:SetEnabled((self.state == "on" or self.state == "stuck") and S.state ~= "posting" and S.state ~= "posted")
  if self.state == "done" then
    f.title:SetText(self.posted > 0 and ("%sListed %d|r, about %s if it all sells."):format(GREEN, self.posted, G.Money(self.net)) or "Nothing listed.")
    f.price:SetText(#self.order > 0 and (#self.order .. " not listed. Hover here to see why.") or "")
    f.note:SetText(#self.order > 0 and (GRAY .. "You can still list them in Gilded's Sell tab.|r") or "")
    f.post:SetText("Close"); f.post:SetEnabled(true)
    return
  elseif self.state == "stuck" then
    f.title:SetText(G.UI.itemCell(self.key) .. GRAY .. ("  (%d %s to go)|r"):format(self.left, self.left == 1 and "item" or "items"))
    f.price:SetText(RED .. "The auction house didn't answer, so there's no price to go by yet.|r")
    f.note:SetText(G.Scanner.scanning and "The full scan may be keeping it busy. Try again when it's done." or "Try again in a moment. If this keeps happening, type /gilded check.")
    f.post:SetText("Try again"); f.post:SetEnabled(true)
    return
  elseif self.state == "paused" then
    f.title:SetText("Listing paused")
    f.price:SetText("You picked another item in the Sell tab.")
    f.note:SetText("")
    f.post:SetText("Continue"); f.post:SetEnabled(true)
    return
  end
  local ours = not self.waiting and S.key == self.key
  local i = ours and S:Info()
  local checked = i and (S.state == "ready" or S.state == "confirm")
  -- while it's checking, show the last known price; after 2 seconds it can be used
  local known = i and S.state == "checking" and i.net and not self:Problem()
  local early = known and S:CanUseKnown()
  f.title:SetText(G.UI.itemCell(self.key) .. (ours and (S.qty or 1) > 1 and (" x" .. S.qty) or "")
    .. GRAY .. ("  (%d %s to go)|r"):format(self.left, self.left == 1 and "item" or "items"))
  if (checked or known) and i.net then
    local why, mark = S.edited and "your price" or i.row.sug and i.row.sug.why or "", ""
    if (known or self.unchecked) and not S.edited then
      local seen = S:LastSeen(self.key)
      mark = (known and GRAY .. " (checking what's listed now" or RED .. " (not checked live") .. (seen and ", prices from " .. G.Ago(seen) or "") .. ")|r"
      why = why:gsub("^none listed: ", "")
    end
    f.price:SetText(G.Money(S.price) .. " each" .. mark .. GRAY .. ", " .. why .. "|r")
    local text = "You'd get " .. G.Money(i.net * S.qty)
    if i.profit then text = text .. (i.profit >= 0 and GREEN .. " (profit " or RED .. " (loss ") .. G.MoneyShort(math.abs(i.profit * S.qty)) .. ")|r" end
    if i.deposit then text = text .. GRAY .. "   Deposit " .. G.MoneyShort(i.deposit) .. "|r" end
    f.note:SetText(S.message or not known and i.problem or text)
  else
    f.price:SetText(GRAY .. (i and i.problem or "Checking what's listed now...") .. ((self.tries[self.key] or 0) > 0 and (" (try %d of %d)"):format(self.tries[self.key] + 1, TRIES) or "") .. "|r")
    f.note:SetText(self.news and (GRAY .. self.news .. "|r") or "")
  end
  f.post:SetText(S.state == "posting" and "Posting..." or S.state == "posted" and "Listed" or early and "List now" or not checked and "Checking..."
    or S:ButtonText() == "Post" and (self.unchecked and "List anyway" or "List") or S:ButtonText())
  f.post:SetEnabled(early or checked and not i.problem or false)
end
