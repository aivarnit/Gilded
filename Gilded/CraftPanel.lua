-- Gilded: "To craft" and "Profit" under the reagents in the game's own profession window.
local _, G = ...
G = G or _G.Gilded
local CP = {}
G.CraftPanel = CP

local GOLD, WHITE, GRAY, GREEN, RED = "|cffffd100", "|cffffffff", "|cff9d9d9d", "|cff33ff99", "|cffff5555"

local function signed(copper) return (copper >= 0 and GREEN or RED) .. G.Coins(copper) .. "|r" end

local function onEnter(self)
  local r = CP.recipe
  if not r then return end
  GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
  GameTooltip:AddLine("Gilded: one craft", 1, 0.82, 0)
  for itemID, qty in pairs(r.reagents) do
    local unit, src = G.Crafting:ReagentCost(itemID, qty)
    GameTooltip:AddDoubleLine(qty .. "x " .. G.ItemName(itemID),
      unit and (G.Coins(unit) .. GRAY .. (src == "ah" and " (AH)|r" or " (" .. src .. ")|r")) or (RED .. "no price|r"), 1, 1, 1, 1, 1, 1)
  end
  if r.ahNet then
    local makes = r.outQty ~= 1 and (" x%g"):format(r.outQty) or ""
    GameTooltip:AddDoubleLine("Sells on the AH" .. makes .. ", after the cut", G.Coins(r.ahNet), 1, 1, 1, 1, 1, 1)
  end
  GameTooltip:Show()
end

local function create(form)
  local f = CreateFrame("Frame", nil, form)
  f:SetSize(300, 34)
  f:EnableMouse(true)
  f:SetScript("OnEnter", onEnter)
  f:SetScript("OnLeave", function() GameTooltip:Hide() end)
  CP.cost = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  CP.cost:SetPoint("TOPLEFT")
  CP.profit = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  CP.profit:SetPoint("TOPLEFT", 0, -18)
  f:Hide()
  CP.frame = f
end

-- Under the reagents, or under the optional ones if there are any. Enchants already fill that
-- column with the slot for the item to enchant, so there it goes to the right of the slot.
local function place(form)
  local f, optional = CP.frame, form.OptionalReagents
  local hasOptional = optional and optional:IsShown()
  f:ClearAllPoints()
  if hasOptional and form.enchantSlot and form.enchantSlot:IsShown() then
    f:SetWidth(145)
    f:SetPoint("TOPLEFT", optional, "TOPLEFT", 185, -37)
  else
    f:SetWidth(300)
    f:SetPoint("TOPLEFT", hasOptional and optional or form.Reagents, "BOTTOMLEFT", 0, -8)
  end
end

function CP:Update()
  local form = self.form
  if not form then return end
  self.recipe = nil
  local info, s = form:GetRecipeInfo(), form.recipeSchematic
  -- recrafting changes an item you already have, so there's nothing to price
  local r = G.db and info and s and not form.isRecraft and G.Crafting.FromSchematic(s)
  if not r or not next(r.reagents) then self.frame:Hide() return end
  G.Crafting:Evaluate(r)
  self.recipe = r

  local cost = WHITE .. G.Coins(r.cost) .. "|r"
  if r.missing then cost = GRAY .. "missing price|r" end -- hover says which
  self.cost:SetText(GOLD .. "To craft:|r " .. cost)

  local profit
  if not r.ahNet then profit = GRAY .. "no auction price|r"
  elseif r.missing then profit = GRAY .. "?|r"
  else profit = signed(r.ahProfit) end
  self.profit:SetText(GOLD .. "Profit:|r " .. profit)
  self.profit:SetShown(r.out ~= nil)

  place(form)
  self.frame:Show()
end

local function update()
  local ok, err = pcall(CP.Update, CP)
  if not ok then G:Error("craft cost", err) end
end

-- Blizzard's window loads the first time you open a profession. It calls Init for every
-- recipe you pick, and again when the window opens or changes size.
local function hook()
  local page = _G.ProfessionsFrame and _G.ProfessionsFrame.CraftingPage
  local form = page and page.SchematicForm
  if CP.form or not (form and form.Init and form.GetRecipeInfo and form.Reagents) then return end
  CP.form = form
  create(form)
  hooksecurefunc(form, "Init", update)
  update()
end
G:On("ADDON_LOADED", function(name) if name == "Blizzard_Professions" then hook() end end)
G:On("PLAYER_LOGIN", hook)
G:On("TRADE_SKILL_SHOW", hook)

G:Listen("PRICES_UPDATED", update)
G:Listen("ITEMS_LOADED", update)
