-- Gilded: minimap button (drag it around the minimap edge) and addon-compartment entry.
local _, G = ...
G = G or _G.Gilded
local M = {}
G.Minimap = M

local ICON = "Interface\\Icons\\INV_Misc_Coin_02"
local RADIUS_PAD = 10

local function place(btn, angle)
  local r = (Minimap:GetWidth() / 2) + RADIUS_PAD
  local rad = math.rad(angle)
  btn:ClearAllPoints()
  btn:SetPoint("CENTER", Minimap, "CENTER", math.cos(rad) * r, math.sin(rad) * r)
end

local function tooltip(owner)
  GameTooltip:SetOwner(owner, "ANCHOR_LEFT")
  GameTooltip:AddLine("|cffe6b422Gilded|r")
  local ok, _, ah, vendor, best = pcall(G.Tooltip.BagValue, G.Tooltip)
  if ok then
    GameTooltip:AddDoubleLine("Bags on AH", G.Money(ah), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Bags to vendor", G.Money(vendor), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Best of both", G.Money(best), 1, 1, 1, 1, 1, 1)
  end
  local inc, spent, net = G.Ledger:Totals(time() - (time() % 86400))
  GameTooltip:AddDoubleLine("Profit today", (net >= 0 and "|cff33ff99" or "|cffff5555") .. G.Money(math.abs(net), true) .. "|r", 1, 1, 1, 1, 1, 1)
  GameTooltip:AddLine(" ")
  GameTooltip:AddLine("|cff9d9d9dLeft-click: open   Right-click: settings   Drag: move|r")
  GameTooltip:Show()
end

function M:Create()
  if self.button or not Minimap then return end
  local b = CreateFrame("Button", "GildedMinimapButton", Minimap)
  b:SetSize(31, 31)
  b:SetFrameStrata("MEDIUM")
  b:SetFrameLevel(8)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b:RegisterForDrag("LeftButton")
  b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")

  local overlay = b:CreateTexture(nil, "OVERLAY")
  overlay:SetSize(53, 53)
  overlay:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  overlay:SetPoint("TOPLEFT")
  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetSize(20, 20)
  bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
  bg:SetPoint("TOPLEFT", 7, -5)
  local icon = b:CreateTexture(nil, "ARTWORK")
  icon:SetSize(17, 17)
  icon:SetTexture(ICON)
  icon:SetTexCoord(0.05, 0.95, 0.05, 0.95)
  icon:SetPoint("TOPLEFT", 7, -6)

  b:SetScript("OnClick", function(_, mouse)
    if mouse == "RightButton" then G.UI:Show("settings") else G.UI:Toggle() end
  end)
  b:SetScript("OnEnter", tooltip)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  b:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
      local mx, my = Minimap:GetCenter()
      local scale = Minimap:GetEffectiveScale()
      local cx, cy = GetCursorPosition()
      cx, cy = cx / scale, cy / scale
      local angle = math.deg(math.atan2(cy - my, cx - mx)) % 360
      G.db.minimap.angle = angle
      place(self, angle)
    end)
  end)
  b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)

  self.button = b
  place(b, G.db.minimap.angle or 200)
  b:SetShown(not G.db.minimap.hide)
end

function M:ToggleHidden()
  G.db.minimap.hide = not G.db.minimap.hide
  self:Create()
  if self.button then self.button:SetShown(not G.db.minimap.hide) end
  G:Print("minimap button " .. (G.db.minimap.hide and "hidden. /gilded minimap brings it back." or "shown."))
end

G:On("PLAYER_LOGIN", function() M:Create() end)

-- Addon compartment (the addons button by the minimap on modern clients)
function Gilded_OnAddonCompartmentClick(_, button)
  if button == "RightButton" then G.UI:Show("settings") else G.UI:Toggle() end
end
function Gilded_OnAddonCompartmentEnter(_, frame) tooltip(frame) end
function Gilded_OnAddonCompartmentLeave() GameTooltip:Hide() end
