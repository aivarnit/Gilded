-- Gilded: a "Gilded" tab on the auction house window (next to Buy/Sell/Auctions and any
-- Auctionator tabs). Clicking it docks the Gilded window inside the auction house;
-- clicking any other tab, or closing the AH, puts it back.
local _, G = ...
G = G or _G.Gilded
local A = {}
G.AHTab = A

local TEMPLATES = { "AuctionHouseFrameTabTemplate", "AuctionHouseFrameDisplayModeTabTemplate",
                    "PanelTabButtonTemplate", "CharacterFrameTabButtonTemplate", "UIPanelButtonTemplate" }

local function ahFrame() return _G.AuctionHouseFrame end

-- Tabs hang below the bottom edge of the AH window. Find them all, Blizzard's and other
-- addons' (Auctionator puts its tabs inside its own container frame, so look a few levels
-- deep), so we can sit to the right of the last one and know when one is clicked.
local function isTabLike(btn, bottom)
  if btn == A.tab or not (btn.IsObjectType and btn:IsObjectType("Button")) or not btn:IsShown() then return false end
  local top, b = btn:GetTop(), btn:GetBottom()
  if not (bottom and top and b) then return false end
  -- top edge near the AH's bottom edge, and roughly tab-sized
  return top <= bottom + 8 and top >= bottom - 12 and (top - b) >= 16 and (top - b) <= 45
end

local function findTabs(ah)
  local tabs, seen = {}, { [A.tab or false] = true }
  for _, t in ipairs(ah.Tabs or {}) do
    if not seen[t] then tabs[#tabs + 1] = t; seen[t] = true end
  end
  local bottom = ah:GetBottom()
  local function walk(frame, depth)
    for _, child in ipairs({ frame:GetChildren() }) do
      if not seen[child] then
        if isTabLike(child, bottom) then tabs[#tabs + 1] = child; seen[child] = true end
        if depth < 3 then walk(child, depth + 1) end
      end
    end
  end
  walk(ah, 1)
  return tabs
end

local function rightmost(tabs)
  local best, bestRight
  for _, t in ipairs(tabs) do
    local r = t:IsShown() and t:GetRight()
    if r and (not bestRight or r > bestRight) then best, bestRight = t, r end
  end
  return best
end

local function makeTab(ah)
  for _, tmpl in ipairs(TEMPLATES) do
    local ok, tab = pcall(CreateFrame, "Button", "GildedAHTab", ah, tmpl)
    if ok and tab then return tab, tmpl end
  end
end

function A:Dock()
  local ah = ahFrame()
  if not ah then return end
  G.UI:Build()
  local f = G.UI.frame
  if not self.docked then
    self.savedPoint = { f:GetPoint(1) }
    self.docked = true
  end
  -- Live inside the AH window and draw above everything in it (Auctionator's panels
  -- included), so the AH's own content can't cover us.
  f:SetParent(ah)
  f:ClearAllPoints()
  f:SetPoint("TOPLEFT", ah, "TOPLEFT", 0, 0)
  f:SetPoint("BOTTOMRIGHT", ah, "BOTTOMRIGHT", 0, 0)
  f:SetMovable(false)
  f:SetFrameStrata("DIALOG")
  f:SetFrameLevel((ah:GetFrameLevel() or 1) + 200)
  if f.SetToplevel then f:SetToplevel(true) end
  G.UI:Show(G.UI.current or "flips")
  f:Raise()
  if G.debug then G:Print(("docked: shown=%s strata=%s level=%s"):format(tostring(f:IsShown()), tostring(f:GetFrameStrata()), tostring(f:GetFrameLevel()))) end
  -- show our tab as selected and the others as not
  for _, t in ipairs(findTabs(ah)) do
    if PanelTemplates_DeselectTab and t ~= self.tab then pcall(PanelTemplates_DeselectTab, t) end
  end
  if PanelTemplates_SelectTab then pcall(PanelTemplates_SelectTab, self.tab) end
end

function A:Undock(hide)
  if not self.docked then return end
  self.docked = false
  local f = G.UI.frame
  if PanelTemplates_DeselectTab and self.tab then pcall(PanelTemplates_DeselectTab, self.tab) end
  if not f then return end
  f:SetParent(UIParent)
  f:ClearAllPoints()
  f:SetSize(800, 560)
  local p = self.savedPoint
  if p and p[1] then f:SetPoint(p[1], p[2] or UIParent, p[3] or p[1], p[4] or 0, p[5] or 0) else f:SetPoint("CENTER") end
  f:SetMovable(true)
  f:SetFrameStrata("HIGH")
  if hide then f:Hide() end
end

-- Put a name in the auction house's own search box, ready for Enter or its Search button.
function A:Search(name)
  local ah = ahFrame()
  if not (G.Scanner.ahOpen and ah and ah.SetSearchText) then G:Print("open the auction house to search for an item.") return end
  if not name then G:Print("that item's name is still loading. Try again in a moment.") return end
  -- docked, Gilded covers the search box: move it beside the auction house
  local wasDocked = self.docked
  if wasDocked then
    self:Undock(false)
    G.UI:PlaceForAH()
  end
  -- a category picked earlier would hide items of any other kind
  local cats = ah.GetCategoriesList and ah:GetCategoriesList()
  if cats and cats.SetSelectedCategory then cats:SetSelectedCategory(nil) end
  -- it only takes text while the Buy tab is up
  if not ah:SetSearchText(name) then
    ah:SetDisplayMode(AuctionHouseFrameDisplayMode.Buy)
    ah:SetSearchText(name)
  end
  -- docking cleared the highlight on the auction house's own tab
  if wasDocked and PanelTemplates_UpdateTabs then pcall(PanelTemplates_UpdateTabs, ah) end
  local box = ah.SearchBar and ah.SearchBar.SearchBox
  if box then box:SetFocus() end
end

function A:Create()
  local ah = ahFrame()
  if not ah or self.tab then return end
  local tab, tmpl = makeTab(ah)
  if not tab then return end
  self.tab = tab
  tab:SetText("Gilded")
  if tmpl == "UIPanelButtonTemplate" then tab:SetSize(90, 24) end
  if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, tab, 0) end
  if PanelTemplates_DeselectTab then pcall(PanelTemplates_DeselectTab, tab) end
  -- remove ourselves from the AH's own tab list if the template added us, so Blizzard's
  -- tab switching (and its "deselect all other tabs") leaves us alone
  if ah.Tabs then
    for i = #ah.Tabs, 1, -1 do if ah.Tabs[i] == tab then table.remove(ah.Tabs, i) end end
  end
  tab:SetScript("OnClick", function()
    if PlaySound and SOUNDKIT and SOUNDKIT.IG_CHARACTER_INFO_TAB then PlaySound(SOUNDKIT.IG_CHARACTER_INFO_TAB) end
    local ok, err = pcall(A.Dock, A)
    if not ok then G:Error("Gilded tab", err) end
  end)
  self:Position()
end

-- Re-anchor after the last tab and hook every other tab so clicking one undocks us.
function A:Position()
  local ah = ahFrame()
  if not ah or not self.tab then return end
  local tabs = findTabs(ah)
  local last = rightmost(tabs)
  self.tab:ClearAllPoints()
  if last then
    -- Blizzard overlaps its own tabs; Auctionator spaces them apart. Match whatever the
    -- last two tabs do so we never slide under our neighbour.
    local gap = 3
    local prev
    for _, t in ipairs(tabs) do
      if t ~= last and t:IsShown() and t:GetRight() and last:GetLeft() and t:GetRight() <= last:GetLeft() + 20 then
        if not prev or t:GetRight() > prev:GetRight() then prev = t end
      end
    end
    if prev and prev:GetRight() and last:GetLeft() then gap = math.max(-15, math.min(10, last:GetLeft() - prev:GetRight())) end
    if gap < 0 then gap = 3 end
    self.tab:SetPoint("LEFT", last, "RIGHT", gap, 0)
    self.tab:SetFrameLevel((last:GetFrameLevel() or 1) + 2)
  else
    self.tab:SetPoint("TOPLEFT", ah, "BOTTOMLEFT", 20, 2)
  end
  self.hooked = self.hooked or {}
  for _, t in ipairs(tabs) do
    if t ~= self.tab and not self.hooked[t] then
      self.hooked[t] = true
      -- some tab templates register themselves in AuctionHouseFrame.Tabs; never let
      -- our own tab close us
      t:HookScript("OnClick", function(clicked) if clicked ~= A.tab then A:Undock(true) end end)
    end
  end
end

-- The AH also changes page without a tab click: right-clicking a bag item jumps to Sell,
-- and addons like Auctionator switch views in code. Step aside whenever that happens.
local hookedModes = false
local function hookPageChanges()
  local ah = ahFrame()
  if hookedModes or not ah then return end
  hookedModes = true
  if ah.SetDisplayMode then
    hooksecurefunc(ah, "SetDisplayMode", function() if A.docked then A:Undock(true) end end)
  end
end
local function onBagItemUsed()
  if A.docked and G.Scanner.ahOpen then A:Undock(true) end
end
if C_Container and C_Container.UseContainerItem then
  hooksecurefunc(C_Container, "UseContainerItem", onBagItemUsed)
elseif type(UseContainerItem) == "function" then
  hooksecurefunc("UseContainerItem", onBagItemUsed)
end

G:On("AUCTION_HOUSE_SHOW", function()
  A:Create()
  hookPageChanges()
  if A.tab then A.tab:Show() end
  -- other addons (Auctionator) add their tabs on the same event; wait a moment
  C_Timer.After(0.2, function() A:Position() end)
  C_Timer.After(1.0, function() A:Position() end)
  C_Timer.After(3.0, function() A:Position() end)
end)
G:On("AUCTION_HOUSE_CLOSED", function() A:Undock(true) end)
