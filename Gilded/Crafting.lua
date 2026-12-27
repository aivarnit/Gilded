-- Gilded: recipes, crafting profit (AH resale and vendor resale) and the shopping list.
local _, G = ...
G = G or _G.Gilded
local C = {}
G.Crafting = C

-- ---------------------------------------------------------------- recording known recipes
local function store(prof, name, out, outQty, reagents)
  if not out or not next(reagents) then return end
  local key = prof .. ":" .. out .. ":" .. name
  local r = G.db.recipes[key]
  if not r then r = { chars = {} }; G.db.recipes[key] = r end
  r.name, r.prof, r.out, r.outQty, r.reagents = name, prof, out, outQty or 1, reagents
  r.chars[G.CharKey()] = true
end

-- A recipe from the modern API's schematic: what it makes, how many on average, and the
-- required reagents. out is nil for recipes that don't make an item (enchants).
function C.FromSchematic(s)
  local reagents = {}
  for _, slot in ipairs(s.reagentSlotSchematics or {}) do
    local basic = (not Enum or not Enum.CraftingReagentType) or slot.reagentType == Enum.CraftingReagentType.Basic
    if basic and slot.required ~= false and slot.reagents and slot.reagents[1] and slot.reagents[1].itemID then
      reagents[slot.reagents[1].itemID] = slot.quantityRequired or 1
    end
  end
  return { name = s.name, out = s.outputItemID, reagents = reagents,
    outQty = ((s.quantityMin or 1) + (s.quantityMax or s.quantityMin or 1)) / 2 }
end

-- Modern profession API (C_TradeSkillUI with schematics)
local function scanModern()
  if not (C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs and C_TradeSkillUI.GetRecipeSchematic) then return false end
  local ids = C_TradeSkillUI.GetAllRecipeIDs()
  if not ids or #ids == 0 then return false end
  local prof = "Profession"
  if C_TradeSkillUI.GetBaseProfessionInfo then
    local info = C_TradeSkillUI.GetBaseProfessionInfo()
    if info and info.professionName then prof = info.professionName end
  elseif GetTradeSkillLine then
    prof = GetTradeSkillLine() or prof
  end
  local n = 0
  for _, recipeID in ipairs(ids) do
    local info = C_TradeSkillUI.GetRecipeInfo(recipeID)
    if info and info.learned then
      local s = C_TradeSkillUI.GetRecipeSchematic(recipeID, false)
      if s and s.outputItemID then
        local r = C.FromSchematic(s)
        store(prof, info.name or s.name or ("recipe " .. recipeID), r.out, r.outQty, r.reagents)
        n = n + 1
      end
    end
  end
  return n > 0
end

-- Classic profession API (GetTradeSkill*)
local function scanClassic()
  if not GetNumTradeSkills then return false end
  local prof = (GetTradeSkillLine and GetTradeSkillLine()) or "Profession"
  local n = 0
  for i = 1, GetNumTradeSkills() do
    local name, kind = GetTradeSkillInfo(i)
    if name and kind ~= "header" and kind ~= "subheader" then
      local out = G.IDFromLink(GetTradeSkillItemLink(i))
      local minMade, maxMade = GetTradeSkillNumMade(i)
      local reagents = {}
      for j = 1, (GetTradeSkillNumReagents(i) or 0) do
        local _, _, count = GetTradeSkillReagentInfo(i, j)
        local rid = G.IDFromLink(GetTradeSkillReagentItemLink(i, j))
        if rid then reagents[rid] = count or 1 end
      end
      store(prof, name, out, ((minMade or 1) + (maxMade or minMade or 1)) / 2, reagents)
      n = n + 1
    end
  end
  return n > 0
end

-- Classic enchanting uses the Craft API
local function scanCraft()
  if not GetNumCrafts then return false end
  local prof = (GetCraftDisplaySkillLine and GetCraftDisplaySkillLine()) or "Enchanting"
  for i = 1, GetNumCrafts() do
    local name, _, kind = GetCraftInfo(i)
    if name and kind ~= "header" then
      local out = G.IDFromLink(GetCraftItemLink and GetCraftItemLink(i))
      local reagents = {}
      for j = 1, (GetCraftNumReagents(i) or 0) do
        local _, _, count = GetCraftReagentInfo(i, j)
        local rid = G.IDFromLink(GetCraftReagentItemLink(i, j))
        if rid then reagents[rid] = count or 1 end
      end
      if out then store(prof, name, out, 1, reagents) end
    end
  end
  return true
end

-- What happened on the last capture attempt (shown by /gilded diag).
C.diag = { attempts = 0 }

local function countRecipes()
  local n = 0
  for _ in pairs(G.db.recipes) do n = n + 1 end
  return n
end

-- Try every API this client might have. Each one is protected, so a client that has
-- part of an API (Forever mixes modern and Classic pieces) falls through to the next.
local function capture(kind)
  local d = C.diag
  d.attempts = d.attempts + 1
  d.t = time()
  d.kind = kind
  d.modern = (C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs) and "yes" or "no"
  d.classic = GetNumTradeSkills and "yes" or "no"
  d.craft = GetNumCrafts and "yes" or "no"
  local before = countRecipes()
  local tries = (kind == "craft") and { { "craft", scanCraft } } or { { "modern", scanModern }, { "classic", scanClassic } }
  d.result = "nothing found"
  for _, t in ipairs(tries) do
    local ok, res = pcall(t[2])
    if not ok then
      d.result = t[1] .. " API error: " .. tostring(res)
      G:Error("recipe capture (" .. t[1] .. ")", res)
    elseif res then
      d.result = t[1] .. " API ok"
      break
    end
  end
  d.total = countRecipes()
  d.added = d.total - before
  if d.total > before then G:Fire("RECIPES_UPDATED") end
  return d.total > before
end

-- The recipe list often isn't ready the moment the window opens: try a few times.
local pendingKind
local function scheduleScan(kind)
  if pendingKind then return end
  pendingKind = kind
  local delays = { 0.3, 1.5, 4 }
  local i = 0
  local function attempt()
    i = i + 1
    local got = capture(pendingKind)
    if not got and i < #delays then
      C_Timer.After(delays[i + 1] - delays[i], attempt)
    else
      pendingKind = nil
    end
  end
  C_Timer.After(delays[1], attempt)
end
C.Capture = capture

G:On("TRADE_SKILL_SHOW", function() scheduleScan("trade") end)
G:On("TRADE_SKILL_LIST_UPDATE", function() scheduleScan("trade") end)
G:On("TRADE_SKILL_UPDATE", function() scheduleScan("trade") end)
G:On("TRADE_SKILL_DATA_SOURCE_CHANGED", function() scheduleScan("trade") end)
G:On("NEW_RECIPE_LEARNED", function() scheduleScan("trade") end)
G:On("CRAFT_SHOW", function() scheduleScan("craft") end)
G:On("CRAFT_UPDATE", function() scheduleScan("craft") end)

-- ---------------------------------------------------------------- recipe list (known + sync)
-- Returns professions list and recipes for one profession.
function C:Professions()
  local set, list = {}, {}
  for _, r in pairs(G.db.recipes) do set[r.prof] = true end
  local s = _G.GildedSyncData
  if s and s.recipes then for _, r in pairs(s.recipes) do if r.p then set[r.p] = true end end end
  for p in pairs(set) do list[#list + 1] = p end
  table.sort(list)
  return list
end

function C:Recipes(prof, knownOnly)
  local out, seen = {}, {}
  for _, r in pairs(G.db.recipes) do
    if r.prof == prof then
      out[#out + 1] = { name = r.name, out = r.out, outQty = r.outQty, reagents = r.reagents, known = true }
      seen[r.out .. ":" .. r.name] = true
    end
  end
  local s = _G.GildedSyncData
  if not knownOnly and s and s.recipes then
    for _, r in pairs(s.recipes) do
      if r.p == prof and r.o and not seen[r.o .. ":" .. (r.n or "")] then
        local reagents = {}
        for i = 1, #(r.r or {}), 2 do reagents[r.r[i]] = r.r[i + 1] end
        out[#out + 1] = { name = r.n, out = r.o, outQty = r.oq or 1, reagents = reagents, known = false }
      end
    end
  end
  return out
end

-- ---------------------------------------------------------------- profit math
-- Cheapest way to get one reagent: AH or vendor. Returns copper, source or nil.
function C:ReagentCost(itemID)
  local ah = G.Prices:BuyCost(itemID)
  local vendor = G.Vendor:Buy(itemID)
  if ah and vendor then
    if vendor <= ah then return vendor, "vendor" end
    return ah, "ah"
  end
  if vendor then return vendor, "vendor" end
  if ah then return ah, "ah" end
end

-- Fills recipe r with cost, ahNet (after cut), vendor value, profits. missing = list of unpriced reagents.
function C:Evaluate(r)
  local cost, missing = 0, nil
  for itemID, qty in pairs(r.reagents) do
    local c = self:ReagentCost(itemID)
    if c then cost = cost + c * qty
    else missing = missing or {}; missing[#missing + 1] = itemID end
  end
  local cut = G.settings.ahCut or 0.05
  local ahUnit = G.Prices:Value(r.out)
  local vendorUnit = G.Vendor:Sell(r.out)
  r.cost = cost
  r.missing = missing
  r.ahNet = ahUnit and math.floor(ahUnit * (1 - cut) * r.outQty) or nil
  r.vendorValue = vendorUnit and math.floor(vendorUnit * r.outQty) or nil
  r.ahProfit = r.ahNet and (r.ahNet - cost) or nil
  r.vendorProfit = r.vendorValue and (r.vendorValue - cost) or nil
  local best, via = nil, nil
  if r.ahProfit then best, via = r.ahProfit, "AH" end
  if r.vendorProfit and (not best or r.vendorProfit > best) then best, via = r.vendorProfit, "Vendor" end
  r.best, r.via = best, via
  return r
end

function C:Ranked(prof, knownOnly)
  local list = self:Recipes(prof, knownOnly)
  for i = 1, #list do self:Evaluate(list[i]) end
  table.sort(list, function(a, b)
    local am, bm = a.missing and 1 or 0, b.missing and 1 or 0
    if am ~= bm then return am < bm end
    return (a.best or -math.huge) > (b.best or -math.huge)
  end)
  return list
end

-- What this recipe needs from your other professions? (cost of one reagent made by you)
-- Kept simple on purpose: reagents are always priced at what you could buy them for.

-- ---------------------------------------------------------------- shopping list
function C:AddToShopping(r, crafts)
  crafts = math.max(1, math.floor(crafts or 1))
  for itemID, qty in pairs(r.reagents) do
    G.db.shopping[itemID] = (G.db.shopping[itemID] or 0) + qty * crafts
  end
  G:Print(("added mats for %dx %s to your shopping list."):format(crafts, r.name or "?"))
  G:Fire("SHOPPING_UPDATED")
end

function C:ShoppingRows()
  local rows = {}
  for itemID, want in pairs(G.db.shopping) do
    local have = G.CountOwned(itemID)
    local need = math.max(0, want - have)
    local unit, src = self:ReagentCost(itemID)
    rows[#rows + 1] = { itemID = itemID, want = want, have = have, need = need, unit = unit, src = src,
      total = unit and unit * need or nil }
  end
  table.sort(rows, function(a, b) return (a.total or 0) > (b.total or 0) end)
  return rows
end

function C:ClearShopping()
  wipe(G.db.shopping)
  G:Fire("SHOPPING_UPDATED")
end

-- remove items you now have enough of
G:On("BAG_UPDATE_DELAYED", function()
  if not G.db or not next(G.db.shopping) then return end
  G:Fire("SHOPPING_UPDATED")
end)
