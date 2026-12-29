-- Gilded: main window (Flips, Crafting, Shopping, Ledger, Bags, Settings).
local _, G = ...
G = G or _G.Gilded
local UI = { pages = {}, order = {} }
G.UI = UI

local ROW_H = 18
local GREEN, RED, GRAY, GOLD = "|cff33ff99", "|cffff5555", "|cff9d9d9d", "|cffe6b422"

local function colorMoney(v)
  if v == nil then return GRAY .. "?|r" end
  return (v >= 0 and GREEN or RED) .. G.Money(math.abs(v), true) .. "|r"
end
local function colorMoneyShort(v)
  if v == nil then return GRAY .. "?|r" end
  return (v >= 0 and GREEN or RED) .. G.MoneyShort(math.abs(v)) .. "|r"
end

local function itemCell(itemID, fallbackName)
  if not itemID then return fallbackName or "?" end
  local name = G.ItemName(itemID)
  if name:find("^item:") and fallbackName then name = fallbackName end
  return "|T" .. G.ItemIcon(itemID) .. ":14:14:0:0|t " .. name
end
UI.itemCell = itemCell

-- Ledger rows know the full name ("Cap of the Bear") even when only the plain item's id is known.
local function ledgerCell(itemID, name)
  local cell = itemCell(itemID, name)
  local plain = itemID and name and select(2, G.ItemName(itemID))
  if plain and #name > #plain and name:sub(1, #plain) == plain then
    local a, b = cell:find(plain, 1, true)
    if a then return cell:sub(1, a - 1) .. name .. cell:sub(b + 1) end
  end
  return cell
end

-- The plain item name behind a list row, as you'd type it into the auction house search.
function UI.RowName(d)
  local id = d.itemID or d.key or d.out or d.item or (type(d[1]) == "number" and d[1]) or nil
  local plain = id and select(2, G.ItemName(id))
  -- in BoE rows, name is only the "of the Bear" part
  local full = not d.key and d.name or nil
  if plain and full and #full > #plain and full:sub(1, #plain) == plain then return full end
  return plain or full
end

-- Short form of a price to sell at, rounded up: rounding down would mean a loss.
local function atLeast(copper)
  local step = copper >= 1000000 and 10000 or copper >= 10000 and 100 or 1
  return G.MoneyShort(math.ceil(copper / step) * step)
end

-- ---------------------------------------------------------------- Blizzard look
-- Forever runs the modern client, so use the same templates and art as the auction house.
-- Every one is checked first; anything missing falls back to a plain version.
local function templateExists(t)
  if not t then return false end
  if C_XMLUtil and C_XMLUtil.GetTemplateInfo then return C_XMLUtil.GetTemplateInfo(t) ~= nil end
  return true
end
local function pickTemplate(list)
  for _, t in ipairs(list) do if templateExists(t) then return t end end
end
local function hasAtlas(a)
  return C_Texture and C_Texture.GetAtlasInfo and C_Texture.GetAtlasInfo(a) ~= nil
end
local function atlasOr(tex, atlas, r, g, b, a)
  if hasAtlas(atlas) then tex:SetAtlas(atlas) else tex:SetColorTexture(r, g, b, a) end
end
UI.pickTemplate, UI.atlasOr = pickTemplate, atlasOr

-- ---------------------------------------------------------------- generic widgets
local function Button(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(width or 100, 22)
  b:SetText(text)
  b:SetScript("OnClick", onClick)
  return b
end
UI.Button = Button

-- A flat text button (chart range toggles etc.): gold when selected, subtle hover.
local function FlatButton(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(width or 40, 20)
  local fs = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  fs:SetAllPoints()
  fs:SetText(text)
  b.label = fs
  local hl = b:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.06)
  local line = b:CreateTexture(nil, "ARTWORK")
  line:SetPoint("BOTTOMLEFT", 4, 0); line:SetPoint("BOTTOMRIGHT", -4, 0); line:SetHeight(2)
  line:SetColorTexture(0.9, 0.7, 0.13, 0.9); line:Hide()
  b.line = line
  function b:SetSelected(on)
    self.line:SetShown(on)
    self.label:SetText((on and "|cffffd100" or "|cff9d9d9d") .. text .. "|r")
  end
  b:SetScript("OnClick", onClick)
  b:SetSelected(false)
  return b
end
UI.FlatButton = FlatButton

local function Label(parent, text, size)
  local fs = parent:CreateFontString(nil, "OVERLAY", size == "small" and "GameFontHighlightSmall" or "GameFontHighlight")
  fs:SetText(text or "")
  fs:SetJustifyH("LEFT")
  return fs
end

-- a button that cycles through options: opts = { {value, label}, ... }
local function Cycle(parent, width, opts, get, set)
  local b = Button(parent, "", width)
  local function refresh()
    local cur = get()
    for _, o in ipairs(opts()) do if o[1] == cur then b:SetText(o[2]) return end end
    b:SetText(tostring(cur))
  end
  b:SetScript("OnClick", function(_, mouse)
    local list, cur = opts(), get()
    local idx = 1
    for i, o in ipairs(list) do if o[1] == cur then idx = i end end
    idx = mouse == "RightButton" and (idx - 2) % #list + 1 or idx % #list + 1
    set(list[idx][1])
    refresh()
  end)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b.Refresh = refresh
  refresh()
  return b
end

UI.Cycle = Cycle

local function Check(parent, text, get, set)
  local c = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
  c:SetSize(24, 24)
  local l = Label(c, text)
  l:SetPoint("LEFT", c, "RIGHT", 2, 0)
  c:SetChecked(get())
  c:SetScript("OnClick", function(self) set(self:GetChecked() and true or false) end)
  return c
end

-- Scrolling, sortable list. columns = { {title, width, text=function(row), sort=function(row), align, click} }
-- click(row) = a plain left click on that cell; return true if it did something, else the row gets it.
local function List(parent, columns, onClick, onEnter)
  local f = CreateFrame("Frame", nil, parent)
  f.columns, f.rows, f.data, f.offset = columns, {}, {}, 0
  -- set f.plain when the rows aren't items: no item tooltip, no Shift+click search

  -- header strip like the AH's column headers
  local headerBg = f:CreateTexture(nil, "BACKGROUND")
  headerBg:SetPoint("TOPLEFT", 0, 0)
  headerBg:SetPoint("RIGHT", f, "RIGHT", 0, 0)
  headerBg:SetHeight(ROW_H + 2)
  atlasOr(headerBg, "auctionhouse-ui-header", 0.12, 0.10, 0.07, 0.95)
  local headerLine = f:CreateTexture(nil, "BORDER")
  headerLine:SetPoint("TOPLEFT", headerBg, "BOTTOMLEFT", 0, 0)
  headerLine:SetPoint("TOPRIGHT", headerBg, "BOTTOMRIGHT", 0, 0)
  headerLine:SetHeight(1)
  headerLine:SetColorTexture(0.55, 0.43, 0.18, 0.6)

  local x = 4
  for i, col in ipairs(columns) do
    local h = CreateFrame("Button", nil, f)
    h:SetPoint("TOPLEFT", x, 0)
    h:SetSize(col.width, ROW_H + 2)
    local hl = h:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints(); hl:SetColorTexture(1, 0.82, 0, 0.08)
    local t = h:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    t:SetAllPoints()
    t:SetJustifyH(col.align or "LEFT")
    t:SetText(col.title)
    col.headerText = t
    h:SetScript("OnClick", function()
      if not col.sort then return end
      if f.sortCol == i then f.sortDesc = not f.sortDesc else f.sortCol, f.sortDesc = i, true end
      f:Sort(); f:Draw(); f:MarkSort()
    end)
    x = x + col.width + 6
  end

  local pager = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  pager:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -24, 0)
  f.pager = pager

  -- sort arrow on the active column, like Blizzard's tables
  function f:MarkSort()
    for i, col in ipairs(self.columns) do
      if col.headerText then
        local arrow = ""
        if self.sortCol == i then arrow = self.sortDesc and " |TInterface\\Buttons\\Arrow-Down-Up:10:10|t" or " |TInterface\\Buttons\\Arrow-Up-Up:10:10|t" end
        col.headerText:SetText(col.title .. arrow)
      end
    end
  end

  -- scrollbar (falls back to mouse wheel only)
  local sbTemplate = pickTemplate({ "UIPanelScrollBarTemplate" })
  if sbTemplate then
    local ok, sb = pcall(CreateFrame, "Slider", nil, f, sbTemplate)
    if ok and sb then
      sb:SetPoint("TOPRIGHT", f, "TOPRIGHT", -2, -(ROW_H + 18))
      sb:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -2, 30)
      sb:SetWidth(16)
      sb:SetValueStep(1)
      if sb.SetObeyStepOnDrag then sb:SetObeyStepOnDrag(true) end
      sb.scrollStep = 3
      sb:SetScript("OnValueChanged", function(bar, value)
        if f.settingScroll then return end
        f.offset = math.floor(value + 0.5)
        f:Draw()
      end)
      f.scrollBar = sb
    end
  end

  function f:Layout()
    local n = math.max(1, math.floor((self:GetHeight() - ROW_H - 22) / ROW_H))
    for i = #self.rows + 1, n do
      local r = CreateFrame("Button", nil, self)
      r:SetHeight(ROW_H)
      r:SetPoint("TOPLEFT", 0, -ROW_H * i - 3)
      r:SetPoint("RIGHT", self, "RIGHT", self.scrollBar and -22 or 0, 0)
      r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
      local hl = r:CreateTexture(nil, "HIGHLIGHT")
      hl:SetAllPoints(); atlasOr(hl, "auctionhouse-ui-row-highlight", 1, 0.82, 0, 0.12)
      local sel = r:CreateTexture(nil, "BACKGROUND", nil, 1)
      sel:SetAllPoints(); atlasOr(sel, "auctionhouse-ui-row-select", 1, 0.82, 0, 0.22); sel:Hide()
      local tint = r:CreateTexture(nil, "BACKGROUND", nil, 2)
      tint:SetAllPoints(); tint:Hide()
      r.tint = tint
      r.sel = sel
      if i % 2 == 0 then
        local bg = r:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints(); bg:SetColorTexture(1, 1, 1, 0.03)
      end
      r.cells = {}
      local cx = 4
      for c, col in ipairs(self.columns) do
        local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("LEFT", cx, 0)
        fs:SetWidth(col.width)
        fs:SetJustifyH(col.align or "LEFT")
        fs:SetWordWrap(false)
        r.cells[c] = fs
        if col.click then
          local b = CreateFrame("Button", nil, r)
          b:SetPoint("LEFT", cx, 0)
          b:SetSize(col.width, ROW_H)
          b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
          b:SetScript("OnClick", function(_, mouse)
            local plain = mouse == "LeftButton" and not IsShiftKeyDown() and not (IsControlKeyDown and IsControlKeyDown())
            if plain and r.data and col.click(r.data) then return end
            r:GetScript("OnClick")(r, mouse)
          end)
          b:SetScript("OnEnter", function() r:LockHighlight(); r:GetScript("OnEnter")(r) end)
          b:SetScript("OnLeave", function() r:UnlockHighlight(); r:GetScript("OnLeave")(r) end)
          r.buttons = r.buttons or {}
          r.buttons[c] = b
        end
        cx = cx + col.width + 6
      end
      r:SetScript("OnClick", function(btn, mouse)
        if btn.data then
          -- Shift+click any row: put the item's name in the auction house search
          if mouse == "LeftButton" and IsShiftKeyDown() and not self.plain then
            G.AHTab:Search((self.rowName or UI.RowName)(btn.data))
            return
          end
          self.selected = btn.data
          self:Draw()
          -- Ctrl+click any item row: open its price chart and listings
          local d = btn.data
          local id = d.itemID or d.out or d.item or (type(d[1]) == "number" and d[1]) or nil
          if IsControlKeyDown and IsControlKeyDown() and id and G.ItemView and self.allowItemView ~= false then
            G.ItemView:Open(id, { source = "list" })
            return
          end
          if onClick then onClick(btn.data, mouse) end
        end
      end)
      r:SetScript("OnEnter", function(btn)
        if not btn.data or self.plain then return end
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        if onEnter then onEnter(btn.data, GameTooltip)
        elseif btn.data.itemID then G.SetTooltipItem(GameTooltip, btn.data.itemID) end
        if G.Scanner.ahOpen then GameTooltip:AddLine(GRAY .. "Shift+click to put its name in the auction house search.|r", 1, 1, 1, true) end
        GameTooltip:Show()
      end)
      r:SetScript("OnLeave", function() GameTooltip:Hide() end)
      self.rows[i] = r
    end
    for i = n + 1, #self.rows do self.rows[i]:Hide() end
    self.visible = n
  end

  function f:Sort()
    local col = self.columns[self.sortCol or 0]
    if not col or not col.sort then return end
    local desc = self.sortDesc
    table.sort(self.data, function(a, b)
      local va, vb = col.sort(a), col.sort(b)
      if va == nil then return false end
      if vb == nil then return true end
      if desc then return va > vb else return va < vb end
    end)
  end

  function f:SetData(data)
    self.data = data or {}
    self:Sort()
    local maxOff = math.max(0, #self.data - (self.visible or 1))
    if self.offset > maxOff then self.offset = maxOff end
    self:Draw()
  end

  function f:Draw()
    if not self.visible then self:Layout() end
    for i = 1, self.visible do
      local r, d = self.rows[i], self.data[i + self.offset]
      r.data = d
      if d then
        for c, col in ipairs(self.columns) do r.cells[c]:SetText(col.text(d) or "") end
        r.sel:SetShown(self.selected == d)
        local tr, tg, tb, ta
        if self.rowTint then tr, tg, tb, ta = self.rowTint(d) end
        if tr then r.tint:SetColorTexture(tr, tg, tb, ta or 0.12); r.tint:Show() else r.tint:Hide() end
        r:Show()
      else
        r:Hide()
      end
    end
    local total = #self.data
    if total == 0 then self.pager:SetText("nothing to show")
    else self.pager:SetText(("%d-%d of %d"):format(self.offset + 1, math.min(total, self.offset + self.visible), total)) end
    local sb = self.scrollBar
    if sb then
      local maxOff = math.max(0, total - self.visible)
      self.settingScroll = true
      sb:SetMinMaxValues(0, maxOff)
      sb:SetValue(self.offset)
      self.settingScroll = false
      sb:SetShown(maxOff > 0)
    end
    if not self.marked then self.marked = true; self:MarkSort() end
  end

  f:EnableMouseWheel(true)
  f:SetScript("OnMouseWheel", function(self, delta)
    local step = IsShiftKeyDown() and self.visible or 3
    self.offset = math.max(0, math.min(#self.data - self.visible, self.offset - delta * step))
    self:Draw()
  end)
  f:SetScript("OnSizeChanged", function(self) self:Layout(); self:Draw() end)
  return f
end
UI.List = List

-- ---------------------------------------------------------------- main frame
local ICON = "Interface\\Icons\\INV_Misc_Coin_02"
local TABS = { { "flips", "Vendor Flips" }, { "ahflips", "AH Flips" }, { "names", "BoE" }, { "craft", "Crafting" }, { "shop", "Shopping" }, { "sell", "Sell" },
               { "ledger", "Ledger" }, { "bags", "Bags" }, { "settings", "Settings" } }

function UI:Build()
  if self.frame then return end
  local frameTemplate = pickTemplate({ "PortraitFrameTemplate", "ButtonFrameTemplate", "BasicFrameTemplateWithInset" })
  local f = CreateFrame("Frame", "GildedFrame", UIParent, frameTemplate)
  self.frameTemplate = frameTemplate
  f:SetSize(800, 560)
  f:SetPoint("CENTER")
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(fr) if fr:IsMovable() then fr:StartMoving() end end)
  f:SetScript("OnDragStop", function(fr) fr:StopMovingOrSizing(); fr.userMoved = true end)
  f:SetFrameStrata("HIGH")
  f:SetClampedToScreen(true)
  f:Hide()
  tinsert(UISpecialFrames, "GildedFrame") -- Escape closes it

  -- title and the round portrait (a gold coin), like every Blizzard window
  if f.SetTitle then f:SetTitle("Gilded")
  else
    local title = f.TitleText or f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetText("Gilded")
    if not f.TitleText then title:SetPoint("TOP", 0, -5) end
  end
  local hasPortrait = false
  if f.SetPortraitToAsset then f:SetPortraitToAsset(ICON); hasPortrait = true
  elseif f.PortraitContainer and f.PortraitContainer.portrait then
    if SetPortraitToTexture then SetPortraitToTexture(f.PortraitContainer.portrait, ICON) else f.PortraitContainer.portrait:SetTexture(ICON) end
    hasPortrait = true
  elseif f.portrait then
    if SetPortraitToTexture then SetPortraitToTexture(f.portrait, ICON) else f.portrait:SetTexture(ICON) end
    hasPortrait = true
  end
  if f.Inset then f.Inset:Hide() end -- we place our own inset below the tabs

  -- the close button closes the whole auction house when Gilded is shown inside it
  if f.CloseButton then
    f.CloseButton:SetScript("OnClick", function()
      if G.AHTab and G.AHTab.docked and AuctionHouseFrame then
        if HideUIPanel then HideUIPanel(AuctionHouseFrame) else AuctionHouseFrame:Hide() end
      else
        f:Hide()
      end
    end)
  end
  self.frame = f

  -- tabs along the top (the AH keeps its own tabs along the bottom)
  local tabTemplate = pickTemplate({ "PanelTopTabButtonTemplate", "TabButtonTemplate" })
  self.tabButtons = {}
  local prev
  for i, t in ipairs(TABS) do
    local b
    if tabTemplate then
      b = CreateFrame("Button", "GildedFrameTab" .. i, f, tabTemplate)
      b:SetText(t[2])
      if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, b, 0) end
      b:SetScript("OnClick", function()
        if PlaySound and SOUNDKIT and SOUNDKIT.IG_CHARACTER_INFO_TAB then PlaySound(SOUNDKIT.IG_CHARACTER_INFO_TAB) end
        UI:Show(t[1])
      end)
    else
      b = Button(f, t[2], 116, function() UI:Show(t[1]) end)
    end
    if prev then b:SetPoint("LEFT", prev, "RIGHT", tabTemplate and 0 or 4, 0)
    else b:SetPoint("TOPLEFT", f, "TOPLEFT", hasPortrait and 64 or 10, -26) end
    prev = b
    self.tabButtons[t[1]] = b
  end
  self.tabTemplate = tabTemplate

  -- stone inset behind the content, like the AH's results panel
  local insetTemplate = pickTemplate({ "InsetFrameTemplate" })
  local inset = CreateFrame("Frame", nil, f, insetTemplate)
  inset:SetPoint("TOPLEFT", f, "TOPLEFT", 8, hasPortrait and -62 or -58)
  inset:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, 27)
  -- the auction house's smooth brown results background instead of the marble inset
  if inset.Bg then inset.Bg:Hide() end
  local bg = inset:CreateTexture(nil, "BACKGROUND", nil, 1)
  bg:SetPoint("TOPLEFT", 3, -3)
  bg:SetPoint("BOTTOMRIGHT", -3, 3)
  self.bgTex = bg
  self.inset = inset
  self:ApplyBackground()
  C_Timer.After(0, function() UI:MatchAHBorders() end)

  local content = CreateFrame("Frame", nil, inset)
  content:SetPoint("TOPLEFT", 8, -8)
  content:SetPoint("BOTTOMRIGHT", -6, 6)
  self.content = content

  -- buy bar along the bottom edge
  local bar = CreateFrame("Frame", nil, f)
  bar:SetPoint("BOTTOMLEFT", 12, 3)
  bar:SetPoint("BOTTOMRIGHT", -8, 3)
  bar:SetHeight(22)
  local text = Label(bar, "")
  text:SetPoint("LEFT", 2, 0)
  text:SetPoint("RIGHT", bar, "RIGHT", -200, 0)
  local action = Button(bar, "Buy", 90, function() G.Buyer:Action() end)
  action:SetPoint("RIGHT", -96, 0)
  local cancel = Button(bar, "Cancel", 90, function() G.Buyer:Cancel() end)
  cancel:SetPoint("RIGHT", 0, 0)
  self.buyText, self.buyAction, self.buyCancel = text, action, cancel
  self:RefreshBuyBar()

  for _, t in ipairs(TABS) do
    local builder = self.builders[t[1]]
    local page = CreateFrame("Frame", nil, content)
    page:SetAllPoints()
    page:Hide()
    -- one broken page must never blank the others
    local ok, err = pcall(builder, page)
    if not ok then UI:PageError(page, t[1], err) end
    self.pages[t[1]] = page
  end
  -- search: a box at the top right, results on their own page
  local sbTemplate = pickTemplate({ "SearchBoxTemplate", "InputBoxTemplate" })
  local sb = CreateFrame("EditBox", "GildedSearchBox", f, sbTemplate)
  sb:SetSize(84, 20)
  -- as wide as the tabs leave room for (their width depends on the font and language)
  local lastTab = prev
  local function fitSearch()
    local a, b = lastTab:GetRight(), f:GetRight()
    if a and b then sb:SetWidth(math.max(60, math.min(160, b - a - 30))) end
  end
  f:HookScript("OnShow", function() C_Timer.After(0, fitSearch) end)
  sb:SetPoint("TOPRIGHT", f, "TOPRIGHT", -14, hasPortrait and -34 or -30)
  sb:SetAutoFocus(false)
  local hint = type(sb.Instructions) == "table" and sb.Instructions or nil
  if hint then hint:SetText("Search items") end
  -- hook (not replace) so the template's clear button and hint keep working
  local hook = sb.HookScript and "HookScript" or "SetScript"
  sb[hook](sb, "OnTextChanged", function(box, userInput)
    if UI.settingSearchText then return end
    -- clearing the box leaves the results; searching waits for Enter
    if (box:GetText() or "") == "" and UI.current == "search" then UI:Show(UI.searchReturn or "flips") end
  end)
  sb:SetScript("OnEnterPressed", function(box)
    box:ClearFocus()
    local text = box:GetText() or ""
    if text:gsub("%s", "") ~= "" then UI:ShowSearch(text) end
  end)
  sb[hook](sb, "OnEscapePressed", function(box)
    box:ClearFocus()
    if box:GetText() ~= "" then box:SetText("") end
    if UI.current == "search" then UI:Show(UI.searchReturn or "flips") end
  end)
  self.searchBox = sb
  local sp = CreateFrame("Frame", nil, content)
  sp:SetAllPoints()
  sp:Hide()
  local okS, errS = pcall(UI.BuildSearchPage, UI, sp)
  if not okS then UI:PageError(sp, "search", errS) end
  self.pages.search = sp

  -- the item page (chart + listings) lives in the same window, reached from any list
  local ip = CreateFrame("Frame", nil, content)
  ip:SetAllPoints()
  ip:Hide()
  local ok, err = pcall(G.ItemView.BuildPage, G.ItemView, ip)
  if not ok then UI:PageError(ip, "item", err) end
  self.pages.item = ip
end

-- Open the item page, remembering where we came from for Back.
function UI:ShowItem()
  if self.current ~= "item" then self.returnTo = self.current end
  self:Build()
  if not self.frame:IsShown() then self:PlaceForAH() end
  self:Show("item")
end

-- ---------------------------------------------------------------- search
-- Every item Gilded has a price for (your scans and the live feed), found by name, item ID
-- or a pasted item link.
-- The index is built once, then only grows: a new scan or feed adds its new items, and names
-- that arrive from the game fill in the gaps. Nothing is rebuilt while you type.
local searchIndex, searchKnown, searchMissing = {}, {}, {}
local searchPending, searchKeysDirty = 0, true
G:Listen("PRICES_UPDATED", function() searchKeysDirty = true end)

local function nameFor(key, byID)
  local name = G.CachedName(key)
  if not name then
    local n = G.ItemInfo(key)
    if n then name = n; G.ItemName(key) end -- also remembers it
  end
  if not name and byID then name = byID[key] end
  return name
end

local function addKeys()
  searchKeysDirty = false
  local byID
  local function add(key)
    if searchKnown[key] or searchMissing[key] then return end
    if not byID then
      byID = {}
      for name, id in pairs(G.db.nameToID or {}) do byID[id] = name end
    end
    local name = nameFor(key, byID)
    if name then
      searchKnown[key] = true
      searchIndex[#searchIndex + 1] = { key, name:lower() }
    else
      searchMissing[key] = true
      searchPending = searchPending + 1
    end
  end
  for key in pairs(G.db.prices or {}) do add(key) end
  local s, house = _G.GildedSyncData, G.Prices:ActiveHouse()
  local items = s and house and s.houses and s.houses[house] and s.houses[house].items
  for key in pairs(items or {}) do add(key) end
  -- unknown names load quietly in the background, a few at a time
  if searchPending > 0 then
    local ids = {}
    for key in pairs(searchMissing) do ids[#ids + 1] = G.BaseID(key) end
    G.QueueItemLoads(ids, true)
  end
end

-- names that arrived: move them from missing to the index (cheap: only the missing ones)
local lastNameRefresh = 0
G:Listen("ITEMS_LOADED", function()
  if searchPending == 0 then return end
  local added = 0
  for key in pairs(searchMissing) do
    local name = nameFor(key)
    if name then
      searchMissing[key] = nil
      searchPending = searchPending - 1
      searchKnown[key] = true
      searchIndex[#searchIndex + 1] = { key, name:lower() }
      added = added + 1
    end
  end
  if added > 0 and UI.current == "search" and GetTime() - lastNameRefresh > 2 then
    lastNameRefresh = GetTime()
    UI.pages.search:Refresh()
  end
end)

function UI.SearchItems(query, limit)
  query = (query or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if query == "" then return {} end
  if searchKeysDirty then addKeys() end
  -- an item ID or a pasted link goes straight to that item
  local direct = tonumber(query) or (query:find("item:") and G.KeyFromLink(query))
  local out = {}
  if direct then out[1] = { key = direct, rank = 0 } end
  if #query < 2 and not direct then return out end
  local words = {}
  for w in query:gmatch("%S+") do words[#words + 1] = w end
  for _, e in ipairs(searchIndex) do
    if e[1] ~= direct then
      local name, ok = e[2], true
      for _, w in ipairs(words) do
        if not name:find(w, 1, true) then ok = false; break end
      end
      if ok then
        local rank = (name == query) and 1 or ((name:sub(1, #query) == query) and 2 or 3)
        out[#out + 1] = { key = e[1], rank = rank, name = name }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    return (a.name or "") < (b.name or "")
  end)
  local n = #out
  if limit and n > limit then for i = n, limit + 1, -1 do out[i] = nil end end
  return out, n
end

function UI:BuildSearchPage(page)
  local head = Label(page, "")
  head:SetPoint("TOPLEFT", 0, 0)
  head:SetPoint("RIGHT", page, "RIGHT", -100, 0)
  head:SetJustifyH("LEFT")
  head:SetWordWrap(false)
  local back = Button(page, "Back", 80, function()
    UI.searchBox:ClearFocus()
    UI:Show(UI.searchReturn or "flips") -- also clears the box
  end)
  back:SetPoint("TOPRIGHT", 0, 4)
  local function ago(r) return r.t and G.Ago(r.t) or "" end
  local list = List(page, {
    { title = "Item", width = 250, text = function(r) return itemCell(r.itemID, r.name) end, sort = function(r) return r.name or "" end },
    { title = "Lowest", width = 90, align = "RIGHT", text = function(r) return r.min and G.MoneyShort(r.min) or GRAY .. "-|r" end, sort = function(r) return r.min end },
    { title = "Market", width = 90, align = "RIGHT", text = function(r) return r.market and G.MoneyShort(r.market) or GRAY .. "-|r" end, sort = function(r) return r.market end },
    { title = "Listed", width = 55, align = "RIGHT", text = function(r) return r.qty and G.Commas(r.qty) or GRAY .. "-|r" end, sort = function(r) return r.qty end },
    { title = "Est/day", width = 65, align = "RIGHT", text = function(r) return r.perDay and G.Prices.FmtCount(r.perDay) or GRAY .. "-|r" end, sort = function(r) return r.perDay end },
    { title = "Vendor", width = 80, align = "RIGHT", text = function(r) return (r.vendor and r.vendor > 0) and G.MoneyShort(r.vendor) or GRAY .. "-|r" end, sort = function(r) return r.vendor end },
    { title = "Updated", width = 70, align = "RIGHT", text = function(r) return GRAY .. ago(r) .. "|r" end, sort = function(r) return r.t end },
  }, function(r) G.ItemView:Open(r.itemID, { source = "search" }) end, function(r, tt)
    G.SetTooltipItem(tt, r.itemID)
    if r.t then tt:AddLine(GRAY .. "Price from " .. (r.src == "sync" and "the live feed" or "your scan") .. ", " .. G.Ago(r.t) .. "|r") end
    tt:AddLine(GRAY .. "Click for the price chart and listings.|r")
  end)
  list:SetPoint("TOPLEFT", 0, -24)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  list.sortCol = nil
  self.searchList = list

  function page:Refresh()
    local q = UI.searchQuery or ""
    local found, total = UI.SearchItems(q, 300)
    local rows = {}
    for _, f in ipairs(found) do
      local p = G.Prices:Get(f.key)
      local sales = G.Prices:Sales(f.key)
      rows[#rows + 1] = { itemID = f.key, name = G.CachedName(f.key) or f.name, min = p and p.min, market = p and p.market, qty = p and p.qty,
        t = p and p.t, src = p and p.src, perDay = sales and sales.perDay, vendor = G.Vendor:Sell(f.key, true) }
    end
    local text
    if q:gsub("%s", "") == "" then
      text = GRAY .. "Type an item name, item ID or paste an item link.|r"
    elseif #rows == 0 then
      text = "No items match \"" .. q .. "\"" .. GRAY .. (#q < 2 and "  (type at least 2 letters)" or "  (only items seen in a scan or the live feed)") .. "|r"
    else
      text = ("%d item%s match \"%s\""):format(total or #rows, (total or #rows) == 1 and "" or "s", q)
        .. ((total or 0) > #rows and (GRAY .. ", showing the first " .. #rows .. "|r") or "")
    end
    if searchPending > 0 then text = text .. GRAY .. ("   (loading %d item names...)"):format(searchPending) .. "|r" end
    head:SetText(text)
    list:SetData(rows)
  end
end

function UI:ShowSearch(query)
  self:Build()
  self.searchQuery = query or ""
  if self.current ~= "search" and self.current ~= "item" then self.searchReturn = self.current end
  if self.current ~= "search" then self:Show("search") else self.pages.search:Refresh() end
end

function UI:Back()
  self:Show(self.returnTo or "flips")
end

-- When Gilded opens because of something in the AH, sit beside the AH (unless you've
-- moved the window yourself, or it's shown inside the AH).
function UI:PlaceForAH()
  local f, ah = self.frame, _G.AuctionHouseFrame
  if not f or f.userMoved or (G.AHTab and G.AHTab.docked) then return end
  if not (G.Scanner.ahOpen and ah and ah:IsShown()) then return end
  f:ClearAllPoints()
  local right = ah:GetRight()
  local screenW = (UIParent and UIParent:GetWidth()) or 1920
  if right and right + (f:GetWidth() or 800) + 8 > screenW then
    f:SetPoint("TOPRIGHT", ah, "TOPLEFT", -6, 0)
  else
    f:SetPoint("TOPLEFT", ah, "TOPRIGHT", 6, 0)
  end
end

-- Use exactly what the AH's results list uses when the AH has been loaded; otherwise the
-- AH's background atlases by name; otherwise a matching warm-brown gradient.
local BG_ATLASES = { "auctionhouse-background-index", "auctionhouse-background-summarylist",
                     "auctionhouse-background-buy-noncommodities-market" }
function UI:ApplyBackground()
  local tex = self.bgTex
  if not tex then return end
  local ah = _G.AuctionHouseFrame
  local list = ah and ah.BrowseResultsFrame and ah.BrowseResultsFrame.ItemList
  local src = list and (list.Background or list.Bg)
  if src and src.GetAtlas then
    local atlas = src:GetAtlas()
    if atlas then tex:SetAtlas(atlas); self.bgSource = "ah:" .. atlas; return end
  end
  if src and src.GetTexture and src:GetTexture() then
    tex:SetTexture(src:GetTexture())
    if src.GetTexCoord then tex:SetTexCoord(src:GetTexCoord()) end
    self.bgSource = "ah:texture"
    return
  end
  for _, atlas in ipairs(BG_ATLASES) do
    if hasAtlas(atlas) then tex:SetAtlas(atlas); self.bgSource = atlas; return end
  end
  tex:SetColorTexture(1, 1, 1, 1)
  local ok = CreateColor and pcall(tex.SetGradient, tex, "HORIZONTAL", CreateColor(0.13, 0.11, 0.09, 1), CreateColor(0.07, 0.06, 0.05, 1))
  if not ok then tex:SetColorTexture(0.11, 0.095, 0.08, 1) end
  self.bgSource = "gradient"
end
-- Borders: copy the AH window's frame layout and its results panel's inset layout, so the
-- edge thickness matches exactly when Gilded sits on top of the AH.
function UI:MatchAHBorders()
  local f, ah = self.frame, _G.AuctionHouseFrame
  if not (f and ah and NineSliceUtil and NineSliceUtil.ApplyLayoutByName) then return end
  local frameLayout = ah.NineSlice and ah.NineSlice.layoutType
  if frameLayout and f.NineSlice then
    local ok = pcall(NineSliceUtil.ApplyLayoutByName, f.NineSlice, frameLayout)
    if ok then self.borderSource = frameLayout end
  end
  local list = ah.BrowseResultsFrame and ah.BrowseResultsFrame.ItemList
  local insetLayout = list and list.NineSlice and list.NineSlice.layoutType
  if insetLayout and self.inset and self.inset.NineSlice then
    pcall(NineSliceUtil.ApplyLayoutByName, self.inset.NineSlice, insetLayout)
    self.insetSource = insetLayout
  end
end

G:On("AUCTION_HOUSE_SHOW", function()
  C_Timer.After(0.1, function() UI:ApplyBackground(); UI:MatchAHBorders() end)
end)

function UI:RefreshBuyBar()
  if not self.frame then return end
  local B = G.Buyer
  if B.text then
    self.buyText:SetText(B.text)
    self.buyAction:SetShown(B.actionLabel ~= nil)
    if B.actionLabel then self.buyAction:SetText(B.actionLabel) end
    self.buyCancel:Show()
  else
    local buyable = self.current == "flips" or self.current == "ahflips" or self.current == "names" or self.current == "shop" or self.current == "item"
    if not buyable then self.buyText:SetText("")
    else self.buyText:SetText(G.Scanner.ahOpen and (GRAY .. "Click a row to buy it.|r") or (GRAY .. "Open the auction house to buy from these lists.|r")) end
    self.buyAction:Hide()
    self.buyCancel:Hide()
  end
end

function UI:Show(name)
  self:Build()
  self.frame:Show()
  for n, p in pairs(self.pages) do p:SetShown(n == name) end
  local tabName = (name == "item") and (self.returnTo or "flips") or name
  if tabName == "search" then tabName = nil end
  if name ~= "search" and name ~= "item" and self.searchBox and self.searchBox:GetText() ~= "" then
    self.settingSearchText = true
    self.searchBox:SetText("")
    self.settingSearchText = false
  end
  for n, b in pairs(self.tabButtons) do
    if self.tabTemplate and PanelTemplates_SelectTab then
      if n == tabName then pcall(PanelTemplates_SelectTab, b) else pcall(PanelTemplates_DeselectTab, b) end
    elseif n == tabName then b:LockHighlight() else b:UnlockHighlight() end
  end
  self.current = name
  self:Refresh()
end

function UI:Toggle()
  self:Build()
  if self.frame:IsShown() then self.frame:Hide() else self:Show(self.current or "flips") end
end

function UI:PageError(page, name, err)
  G:Error("page " .. name, err)
  if not page.errText then
    page.errText = page:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    page.errText:SetPoint("CENTER")
    page.errText:SetWidth(600)
  end
  page.errText:SetText(RED .. "This tab hit an error:|r\n" .. tostring(err) .. "\n\n" .. GRAY .. "Please send this text (or /gilded diag) to get it fixed.|r")
  page.errText:Show()
end

function UI:Refresh()
  if not self.frame or not self.frame:IsShown() then return end
  local p = self.pages[self.current]
  if p and p.Refresh then
    local ok, err = pcall(p.Refresh, p)
    if not ok then self:PageError(p, self.current, err)
    elseif p.errText then p.errText:Hide() end
  end
  self:RefreshBuyBar()
end

-- For pages that go through everything listed: work() runs as a job so the game doesn't freeze, then
-- show(...) gets its results. Asked again meanwhile, it starts over once it's done.
local function Worker(page, name, work, show)
  local busy, again
  local function start()
    if busy then again = true return end
    busy = true
    G.Spread("page " .. name, function() return { work() } end, function(ok, r)
      busy = false
      if ok and page:IsShown() then
        local fine, err = pcall(show, unpack(r, 1, 4))
        if not fine then UI:PageError(page, name, err) end
      end
      if again then again = nil; if page:IsShown() then start() end end
    end)
  end
  page.slow = true -- not redone for messages that can't change it
  return start
end

local refreshQueued
local function queueRefresh()
  if refreshQueued then return end
  refreshQueued = true
  C_Timer.After(0.3, function() refreshQueued = nil; UI:Refresh() end)
end
-- While a scan runs only the status line changes; the lists follow when it's done.
G:Listen("SCAN_STATUS", function()
  local p = UI.pages[UI.current]
  if G.Scanner.scanning and p then
    if p.Status and UI.frame and UI.frame:IsShown() then p:Status() end
  else queueRefresh() end
end)
for _, m in ipairs({ "PRICES_UPDATED", "ITEMS_LOADED", "RECIPES_UPDATED" }) do G:Listen(m, queueRefresh) end
for _, m in ipairs({ "SHOPPING_UPDATED", "LEDGER_UPDATED", "AH", "MERCHANT" }) do
  G:Listen(m, function()
    local p = UI.pages[UI.current]
    if p and p.slow then UI:RefreshBuyBar() else queueRefresh() end
  end)
end
G:Listen("BUYER", function() UI:RefreshBuyBar() end)
G:Listen("SELLER", function() if UI.current == "sell" then UI:Refresh() end end)

-- ---------------------------------------------------------------- pages
UI.builders = {}

UI.builders.flips = function(page)
  local scan = Button(page, "Scan now", 100, function() G.Scanner:Start(true) end)
  scan:SetPoint("TOPLEFT", 0, 0)
  local status = Label(page, "", "small")
  status:SetPoint("LEFT", scan, "RIGHT", 10, 0)
  status:SetPoint("RIGHT", page, "RIGHT", 0, 0)
  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, -28)

  -- r = { itemID, qty, cheapestAH, vendor, profit, src, cost }
  local function each(r) return r[5] / math.max(r[2], 1) end
  local function roi(r) return (r[7] and r[7] > 0) and (r[5] / r[7]) or nil end
  local list = List(page, {
    { title = "Item", width = 150, text = function(r) return itemCell(r[1]) end, sort = function(r) return select(2, G.ItemName(r[1])) or "" end },
    { title = "Qty", width = 42, align = "RIGHT", text = function(r) return r[2] end, sort = function(r) return r[2] end },
    { title = "AH from", width = 84, align = "RIGHT", text = function(r) return G.MoneyShort(r[3]) end, sort = function(r) return r[3] end },
    { title = "Vendor pays", width = 84, align = "RIGHT", text = function(r) return G.MoneyShort(r[4]) end, sort = function(r) return r[4] end },
    { title = "Profit each", width = 80, align = "RIGHT", text = function(r) return GREEN .. G.MoneyShort(each(r)) .. "|r" end, sort = each },
    { title = "Gold needed", width = 92, align = "RIGHT", text = function(r) return G.MoneyShort(r[7]) end, sort = function(r) return r[7] end },
    { title = "Total profit", width = 86, align = "RIGHT", text = function(r) return GREEN .. G.MoneyShort(r[5]) .. "|r" end, sort = function(r) return r[5] end },
    { title = "Return", width = 46, align = "RIGHT", text = function(r)
        local x = roi(r)
        if not x then return GRAY .. "-|r" end
        local pct = math.floor(x * 100 + 0.5)
        return (pct >= 20 and GREEN or (pct >= 5 and "|cffffd100" or GRAY)) .. pct .. "%|r" end, sort = roi },
    { title = "Est/day", width = 52, align = "RIGHT", text = function(r) local p = G.Prices:Get(r[1]); return (G.Prices:SalesCell(r[1], p and p.qty)) end,
      sort = function(r) return select(2, G.Prices:SalesCell(r[1], 0)) end },
  }, function(r, mouse)
    if mouse == "RightButton" then
      G.Scanner:HideFlip(r[1], true)
      G:Print(G.ItemName(r[1]) .. " hidden from Vendor Flips. Settings > \"Show hidden vendor flips\" brings it back.")
      return
    end
    G.Buyer:Start(r[1], { maxUnit = r[4], reason = "flip" })
  end, function(r, tt)
    G.SetTooltipItem(tt, r[1])
    tt:AddLine(" ")
    tt:AddDoubleLine("Buy " .. r[2] .. " (all listed under vendor price)", G.Money(r[7]), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Vendor them for", G.Money(r[4] * r[2]), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Profit", GREEN .. G.Money(r[5]) .. "|r  (" .. G.Money(each(r)) .. " each)", 1, 1, 1, 1, 1, 1)
    if roi(r) then tt:AddDoubleLine("Return on gold spent", math.floor(roi(r) * 100 + 0.5) .. "%", 1, 1, 1, 1, 1, 1) end
    G.Prices:SalesLines(r[1], nil, function(a, b) tt:AddDoubleLine(a, b, 1, 1, 1, 1, 1, 1) end)
    tt:AddLine(GRAY .. "You vendor flips, so slow sales don't strand you; fast sales mean others grab them first.|r", 1, 1, 1, true)
    tt:AddLine(GRAY .. "Right-click to hide this item (e.g. a vendor won't actually buy it).|r", 1, 1, 1, true)
    tt:AddLine(GRAY .. "Click to buy. Prices from " .. (r[6] == "sync" and "the live feed" or "your scan") .. ".|r")
  end)
  list:SetPoint("TOPLEFT", 0, -50)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  list.sortCol, list.sortDesc = 5, true

  function page:Status()
    local S = G.Scanner
    local parts = {}
    if S.scanning then parts[#parts + 1] = S.status or "Scanning..."
    else
      local r = G.db.lastScanResult
      if r and r.t >= (G.db.lastScan or 0) then
        parts[#parts + 1] = ("Last scan: %s (%d auctions%s)"):format(G.Ago(r.t), r.auctions or 0, r.note and (", " .. r.note) or "")
      elseif (G.db.lastScan or 0) > 0 then
        parts[#parts + 1] = "Last scan started " .. G.Ago(G.db.lastScan) .. " but no data came back"
      else
        parts[#parts + 1] = "No scan yet"
      end
      if not S:CanScan() then parts[#parts + 1] = ("next in %dm"):format(math.ceil(S:SecondsUntilScan() / 60)) end
    end
    local s = _G.GildedSyncData
    if s and s.time then
      local h = G.Prices:ActiveHouse()
      parts[#parts + 1] = "Published: " .. G.Ago(s.time) .. (h and (", " .. G.Prices:HouseName(h)) or (RED .. " (" .. (G.Prices:HouseProblem() or "?") .. ")|r" .. GRAY))
    end
    status:SetText(GRAY .. table.concat(parts, "   ") .. "|r")
  end
  local work = Worker(page, "flips", function() return G.Scanner:Flips() end, function(flips, outdated)
    local S = G.Scanner
    local total, need = 0, 0
    for _, r in ipairs(flips) do total = total + r[5]; need = need + (r[7] or 0) end
    local note = ""
    local left = G.LoadingItems()
    if left > 0 then note = GRAY .. ("  (checking vendor prices: %d items left, list grows as they load)"):format(left) .. "|r" end
    if left == 0 and not next(S.listings) and not (G.db.cheap and next(G.db.cheap)) and not (_G.GildedSyncData and G.Prices:ActiveHouse()) then
      note = GRAY .. "  (flips need a scan this session, or Gilded Sync data)|r"
    end
    if (outdated or 0) > 0 then
      note = note .. GRAY .. ("  (%d left out: downloaded vendor price is out of date)"):format(outdated) .. "|r"
    end
    summary:SetText(("%d items below vendor price: spend %s, vendor them for %s profit.%s")
      :format(#flips, G.Money(need, true), GREEN .. G.Money(total, true) .. "|r", note))
    list:SetData(flips)
  end)
  function page:Refresh()
    self:Status()
    work()
  end
end

UI.builders.ahflips = function(page)
  local F = G.settings.ahf
  local scan = Button(page, "Scan now", 100, function() G.Scanner:Start(true) end)
  scan:SetPoint("TOPLEFT", 0, 0)
  local status = Label(page, "", "small")
  status:SetPoint("LEFT", scan, "RIGHT", 10, 0)
  status:SetPoint("RIGHT", page, "RIGHT", 0, 0)

  -- filter bar
  local function changed() G:Fire("PRICES_UPDATED") end
  local filters = {
    { 132, function() return { { 0.2, "Deal: 20% under" }, { 0.3, "Deal: 30% under" }, { 0.4, "Deal: 40% under" }, { 0.5, "Deal: 50% under" } } end,
      function() return F.disc end, function(v) F.disc = v; changed() end },
    { 118, function() return { { 0, "Price: any" }, { 10000, "Price: <= 1g" }, { 100000, "Price: <= 10g" }, { 500000, "Price: <= 50g" }, { 1000000, "Price: <= 100g" } } end,
      function() return F.maxPrice end, function(v) F.maxPrice = v; changed() end },
    { 118, function() return { { 0, "Sells: any" }, { 1, "Sells: 1+/day" }, { 5, "Sells: 5+/day" }, { 20, "Sells: 20+/day" } } end,
      function() return F.minSales end, function(v) F.minSales = v; changed() end },
    { 132, function() return { { 0, "Resell: any time" }, { 1, "Resell: 1 day" }, { 3, "Resell: 3 days" }, { 7, "Resell: 7 days" } } end,
      function() return F.maxDays end, function(v) F.maxDays = v; changed() end },
    { 132, function() return { { 0, "History: any" }, { 3, "History: 3+ days" }, { 7, "History: 7+ days" } } end,
      function() return F.minDays end, function(v) F.minDays = v; changed() end },
    { 112, function() return { { 0, "Profit: any" }, { 10000, "Profit: 1g+" }, { 50000, "Profit: 5g+" }, { 100000, "Profit: 10g+" }, { 500000, "Profit: 50g+" } } end,
      function() return F.minTotal end, function(v) F.minTotal = v; changed() end },
  }
  local prev
  for _, f in ipairs(filters) do
    local c = Cycle(page, f[1], f[2], f[3], f[4])
    if prev then c:SetPoint("LEFT", prev, "RIGHT", 4, 0) else c:SetPoint("TOPLEFT", 0, -28) end
    prev = c
  end
  local steady = Check(page, "Steady", function() return F.steady end, function(v) F.steady = v; changed() end)
  steady:SetPoint("LEFT", prev, "RIGHT", 6, 0)

  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, -56)
  summary:SetPoint("RIGHT", page, "RIGHT", 0, 0) -- stay inside the window
  summary:SetJustifyH("LEFT")
  summary:SetWordWrap(false)

  -- r = { itemID, qty, cheapest, resale, profit, src, cost, maxBuy, refSrc, resaleNet, usual, nextListing, daysToSell, perDay, histDays, swing }
  local function each(r) return r[5] / math.max(r[2], 1) end
  local function roi(r) return (r[7] and r[7] > 0) and (r[5] / r[7]) or nil end
  local list = List(page, {
    { title = "Item", width = 150, text = function(r) return itemCell(r[1]) end, sort = function(r) return select(2, G.ItemName(r[1])) or "" end },
    { title = "Qty", width = 42, align = "RIGHT", text = function(r) return r[2] end, sort = function(r) return r[2] end },
    { title = "Buy from", width = 84, align = "RIGHT", text = function(r) return G.MoneyShort(r[3]) end, sort = function(r) return r[3] end },
    { title = "Resell at", width = 84, align = "RIGHT", text = function(r)
        return G.MoneyShort(r[4]) .. ((r[12] and r[4] < r[11]) and (GRAY .. "^|r") or "") end, sort = function(r) return r[4] end },
    { title = "Profit each", width = 80, align = "RIGHT", text = function(r) return GREEN .. G.MoneyShort(each(r)) .. "|r" end, sort = each },
    { title = "Gold needed", width = 92, align = "RIGHT", text = function(r) return G.MoneyShort(r[7]) end, sort = function(r) return r[7] end },
    { title = "Total profit", width = 86, align = "RIGHT", text = function(r) return GREEN .. G.MoneyShort(r[5]) .. "|r" end, sort = function(r) return r[5] end },
    { title = "Return", width = 46, align = "RIGHT", text = function(r)
        local x = roi(r)
        if not x then return GRAY .. "-|r" end
        local pct = math.floor(x * 100 + 0.5)
        return (pct >= 30 and GREEN or (pct >= 10 and "|cffffd100" or GRAY)) .. pct .. "%|r" end, sort = roi },
    { title = "Resell in", width = 52, align = "RIGHT", text = function(r)
        local d = r[13]
        if not d then return GRAY .. "?|r" end
        local color = d <= 1 and GREEN or (d <= 3 and "|cffffd100" or RED)
        if d < 1 then return color .. math.max(1, math.floor(d * 24 + 0.5)) .. "h|r" end
        return color .. (math.floor(d * 10 + 0.5) / 10) .. "d|r" end, sort = function(r) return r[13] end },
  }, function(r)
    if IsAltKeyDown() then
      G.Buyer:Start(r[1], { maxUnit = math.floor(r[8]) + 1, qty = r[2], reason = "ahflip" })
    else
      G.ItemView:Open(r[1], { dealMax = r[8], resale = r[4], source = "ahflip" })
    end
  end, function(r, tt)
    G.SetTooltipItem(tt, r[1])
    tt:AddLine(" ")
    tt:AddDoubleLine("Usual price (" .. (r[15] or 0) .. " days)", G.Money(r[11]), 1, 1, 1, 1, 1, 1)
    if r[12] then tt:AddDoubleLine("Next listing that isn't a deal", G.Money(r[12]), 1, 1, 1, 1, 1, 1) end
    tt:AddDoubleLine("Resell at" .. ((r[12] and r[4] < r[11]) and " (just under the next listing)" or ""), G.Money(r[4]), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Buy " .. r[2] .. " at or under " .. G.Money(r[8]), G.Money(r[7]), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Profit after AH cut", GREEN .. G.Money(r[5]) .. "|r  (" .. G.Money(each(r)) .. " each)", 1, 1, 1, 1, 1, 1)
    if r[14] then tt:AddDoubleLine("Sells", G.Prices.FmtCount(r[14]) .. " a day", 1, 1, 1, 1, 1, 1) end
    tt:AddLine(GRAY .. "Click for the price chart and listings. Alt+click to buy the deals now.|r", 1, 1, 1, true)
    tt:AddLine(GRAY .. "Not counted: the relisting deposit.|r", 1, 1, 1, true)
  end)
  list:SetPoint("TOPLEFT", 0, -74)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  list.sortCol, list.sortDesc = 7, true

  function page:Status()
    local S = G.Scanner
    local r0 = G.db.lastScanResult
    status:SetText(GRAY .. (S.scanning and (S.status or "Scanning...") or ("Last scan: " .. (r0 and G.Ago(r0.t) or "none")))
      .. "   ^ = capped just under today's next listing|r")
  end
  local work = Worker(page, "ahflips", function() return G.Scanner:AHFlips() end, function(flips, hidden)
    local S = G.Scanner
    local total, need = 0, 0
    for _, r in ipairs(flips) do total = total + r[5]; need = need + (r[7] or 0) end
    local text = ("%d deals: spend %s, relist for about %s profit after the AH cut.")
      :format(#flips, G.Money(need), GREEN .. G.Money(total) .. "|r")
    -- say what the filters are hiding, biggest first
    local labels = { nosales = "no sales data", slowsales = "slow sellers", resell = "slow to resell",
                     history = "short history", steady = "unsteady", dropping = "price falling", price = "over price limit", small = "under min profit" }
    local parts, sum = {}, 0
    for k, n in pairs(hidden or {}) do
      if n > 0 and labels[k] then parts[#parts + 1] = { n, labels[k] }; sum = sum + n end
    end
    table.sort(parts, function(x, y) return x[1] > y[1] end)
    if sum > 0 then
      local bits = {}
      for i = 1, math.min(3, #parts) do bits[#bits + 1] = parts[i][1] .. " " .. parts[i][2] end
      text = text .. GRAY .. ("   Hidden %d: %s|r"):format(sum, table.concat(bits, ", "))
    end
    summary:SetText(text)
    list:SetData(flips)
    if #flips == 0 then
      local tip
      local sd = _G.GildedSyncData
      local feedAge = sd and sd.time and (time() - sd.time)
      if (hidden.nosales or 0) > 0 and (not sd or feedAge > 3 * 3600) then
        tip = (sd and ("Your live feed was last updated " .. G.Ago(sd.time) .. ", so sales speed is unknown. ")
                  or "No live feed yet, so sales speed is unknown. ")
          .. "Make sure the Gilded app is running (tray icon), then /reload. Or set Sells to \"any\" and Resell to \"any time\" (riskier)."
      elseif (hidden.nosales or 0) > 0 then
        tip = "Sales speed isn't known yet for most items. It comes from the live feed, or from two of your scans at least 15 minutes apart. Set Sells to \"any\" and Resell to \"any time\" to see these deals now (riskier)."
      elseif (hidden.history or 0) > 0 then
        tip = "Most items don't have enough days of price history yet. It builds up daily from your scans and the live feed. Set History to \"any\" to see them now (riskier)."
      elseif not next(S:CurrentListings()) then
        tip = "No scan data yet. Open the auction house and let a scan finish."
      else
        tip = "Nothing is listed far enough under its usual price right now. Try a smaller Deal %, or scan again later."
      end
      list.pager:SetText("")
      page.emptyTip = page.emptyTip or page:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
      page.emptyTip:SetPoint("CENTER", list, "CENTER", 0, 0)
      page.emptyTip:SetWidth(520)
      page.emptyTip:SetText(GRAY .. tip .. "|r")
      page.emptyTip:Show()
    elseif page.emptyTip then
      page.emptyTip:Hide()
    end
  end)
  function page:Refresh()
    self:Status()
    work()
  end
end

-- The suffix filter: a button that opens a list where you tick any number of suffixes.
-- picked = { ["of the Tiger"] = true }, changed in place; empty means all of them.
local function SuffixPicker(page, width, picked, onChange)
  local button = Button(page, "", width)
  local box = CreateFrame("Frame", nil, page, pickTemplate({ "InsetFrameTemplate" }))
  box:SetSize(250, 330)
  box:SetPoint("TOPLEFT", button, "BOTTOMLEFT", 0, -2)
  box:SetFrameStrata("DIALOG") -- over the list behind it
  box:EnableMouse(true)
  box:Hide()
  local bg = box:CreateTexture(nil, "BACKGROUND", nil, 2)
  bg:SetPoint("TOPLEFT", 3, -3)
  bg:SetPoint("BOTTOMRIGHT", -3, 3)
  bg:SetColorTexture(0.07, 0.06, 0.05, 1)

  local find = CreateFrame("EditBox", nil, box, pickTemplate({ "SearchBoxTemplate", "InputBoxTemplate" }))
  find:SetSize(222, 20)
  find:SetPoint("TOPLEFT", 16, -8)
  find:SetAutoFocus(false)
  local hint = type(find.Instructions) == "table" and find.Instructions or nil
  if hint then hint:SetText("Find a suffix") end

  local function label()
    local first = next(picked)
    if not first then button:SetText("Suffix: any")
    elseif not next(picked, first) and #first <= 20 then button:SetText(first)
    else
      local n = 0
      for _ in pairs(picked) do n = n + 1 end
      button:SetText(("Suffix: %d picked"):format(n))
    end
  end

  local list
  local function changed()
    label()
    list.selected = nil -- the tick shows what's picked
    list:Draw()
    onChange()
  end
  list = List(box, {
    { title = "Suffix", width = 158, text = function(r)
        return (picked[r.name] and "|TInterface\\Buttons\\UI-CheckBox-Check:16:16|t " or "|TInterface\\Buttons\\UI-CheckBox-Up:16:16|t ") .. r.name end, sort = function(r) return r.name end },
    { title = "Listed", width = 42, align = "RIGHT", text = function(r) return r.listed > 0 and r.listed or (GRAY .. "0|r") end, sort = function(r) return r.listed end },
  }, function(r)
    picked[r.name] = not picked[r.name] or nil
    changed()
  end)
  list.plain = true
  list:SetPoint("TOPLEFT", 8, -34)
  list:SetPoint("BOTTOMRIGHT", -6, 34)

  local clear = Button(box, "Show all", 90, function() wipe(picked); changed() end)
  clear:SetPoint("BOTTOMLEFT", 8, 8)
  local done = Button(box, "Done", 90, function() box:Hide() end)
  done:SetPoint("BOTTOMRIGHT", -8, 8)

  function button:Refresh()
    label()
    if not box:IsShown() then return end
    local want, rows = (find:GetText() or ""):lower(), {}
    for _, r in ipairs(G.Names:Suffixes()) do
      if r.name:lower():find(want, 1, true) then rows[#rows + 1] = r end
    end
    list:SetData(rows)
    if #rows == 0 then list.pager:SetText(want == "" and "scan the auction house first" or "no match") end
  end
  -- hook (not replace) so the template's clear button and hint keep working
  local hook = find.HookScript and "HookScript" or "SetScript"
  find[hook](find, "OnTextChanged", function() button:Refresh() end)
  find:SetScript("OnEnterPressed", find.ClearFocus)
  find:SetScript("OnEscapePressed", function(self) self:ClearFocus(); box:Hide() end)
  box:SetScript("OnHide", function(self) self:Hide() end) -- leaving the tab closes it for good
  button:SetScript("OnClick", function()
    box:SetShown(not box:IsShown())
    button:Refresh()
  end)
  button.box, button.find, button.list, button.clear = box, find, list, clear
  label()
  return button
end

UI.builders.names = function(page)
  local F = G.settings.names
  local scan = Button(page, "Scan now", 100, function() G.Scanner:Start(true) end)
  scan:SetPoint("TOPLEFT", 0, 0)
  local status = Label(page, "", "small")
  status:SetPoint("LEFT", scan, "RIGHT", 10, 0)
  status:SetPoint("RIGHT", page, "RIGHT", 0, 0)

  local function changed() page:Refresh() end
  local filters = {
    { 110, function() return { { 0, "Price: any" }, { 5000, "Price: <= 50s" }, { 10000, "Price: <= 1g" }, { 50000, "Price: <= 5g" }, { 200000, "Price: <= 20g" }, { 400000, "Price: <= 40g" }, { 1000000, "Price: <= 100g" } } end,
      function() return F.maxPrice end, function(v) F.maxPrice = v; changed() end },
    { 110, function() return { { 0.3, "Profit: 30%+" }, { 0.6, "Profit: 60%+" }, { 1, "Profit: 100%+" }, { 2, "Profit: 200%+" } } end,
      function() return F.minProfit end, function(v) F.minProfit = v; changed() end },
    { 145, function() return { { 1, "Price data: any" }, { 2, "Price data: medium+" }, { 3, "Price data: high only" } } end,
      function() return F.minConf end, function(v) F.minConf = v; changed() end },
    { 110, function() return { { 0, "Sold/day: any" }, { 0.5, "Sold/day: 0.5+" }, { 1, "Sold/day: 1+" }, { 3, "Sold/day: 3+" } } end,
      function() return F.minSales end, function(v) F.minSales = v; changed() end },
  }
  local prev
  for _, f in ipairs(filters) do
    local c = Cycle(page, f[1], f[2], f[3], f[4])
    if prev then c:SetPoint("LEFT", prev, "RIGHT", 4, 0) else c:SetPoint("TOPLEFT", 0, -28) end
    prev = c
  end
  page.suffix = SuffixPicker(page, 155, F.suffixes, changed)
  page.suffix:SetPoint("LEFT", prev, "RIGHT", 4, 0)
  local near = Check(page, "Near misses", function() return F.near end, function(v) F.near = v; changed() end)
  near:SetPoint("LEFT", page.suffix, "RIGHT", 6, 0)

  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, -56)
  summary:SetPoint("RIGHT", page, "RIGHT", 0, 0)
  summary:SetJustifyH("LEFT")
  summary:SetWordWrap(false)

  local function pct(x) return math.floor(x * 100 + 0.5) .. "%" end
  local list = List(page, {
    { title = "Item", width = 214, text = function(r) return itemCell(r.key) end, sort = function(r) return select(2, G.ItemName(r.key)) or "" end },
    { title = "Buy now", width = 80, align = "RIGHT", text = function(r) return (r.miss.price and RED or "") .. G.MoneyShort(r.cheapest) .. (r.miss.price and "|r" or "") end, sort = function(r) return r.cheapest end },
    { title = "Sells at", width = 84, align = "RIGHT", text = function(r) return "~" .. G.MoneyShort(r.resale) end, sort = function(r) return r.resale end },
    { title = "Deposit", width = 70, align = "RIGHT", text = function(r)
        if not r.deposit then return GRAY .. "?|r" end
        -- red: after buying it you couldn't afford to list it
        return r.cheapest + r.deposit > GetMoney() and (RED .. G.MoneyShort(r.deposit) .. "|r") or G.MoneyShort(r.deposit) end, sort = function(r) return r.deposit end },
    { title = "Profit", width = 84, align = "RIGHT", text = function(r) return GREEN .. G.MoneyShort(r.profit) .. "|r" end, sort = function(r) return r.profit end },
    { title = "Return", width = 56, align = "RIGHT", text = function(r) return (r.miss.profit and RED or GREEN) .. pct(r.ret) .. "|r" end, sort = function(r) return r.ret end },
    { title = "Price data", width = 72, align = "RIGHT", text = function(r)
        return (r.miss.conf and RED or (r.conf == 3 and GREEN or (r.conf == 2 and "|cffffd100" or GRAY))) .. G.Names.CONF_LABEL[r.conf] .. "|r" end, sort = function(r) return r.conf end },
    { title = "Est/day", width = 56, align = "RIGHT", text = function(r)
        if not r.sold then return (r.miss.nosales and RED or GRAY) .. "?|r" end
        return (G.Prices:SalesCell(r.key, r.listed)) end, sort = function(r) return r.sold end },
  }, function(r)
    if IsAltKeyDown() then
      G.Buyer:Start(r.key, { maxUnit = math.floor(math.max(r.maxBuy, r.cheapest)) + 1, qty = 1, reason = "names", deal = r.deal })
    else
      G.ItemView:Open(r.key, { dealMax = math.max(r.maxBuy, r.cheapest), resale = r.resale, source = "names", deal = r.deal })
    end
  end, function(r, tt)
    local e = r.est
    G.SetTooltipItem(tt, r.key)
    tt:AddLine(" ")
    if e.mult then
      tt:AddDoubleLine("\"" .. r.name .. "\" is worth", ("x%.1f"):format(e.mult), 1, 1, 1, 1, 1, 1)
      tt:AddLine(GRAY .. ("Learned from %d other pieces%s, and this piece under %d other names.|r"):format(e.pieces, e.mixed and " (other kinds of gear)" or "", e.others), 1, 1, 1, true)
    end
    if e.own then tt:AddDoubleLine(("This exact item, %d days (%d agree)"):format(e.days, e.agree), G.Money(e.own), 1, 1, 1, 1, 1, 1) end
    tt:AddDoubleLine("Estimated value", G.Money(e.price), 1, 1, 1, 1, 1, 1)
    if r.nextListing and r.resale < e.price then tt:AddDoubleLine("Next one listed", G.Money(r.nextListing), 1, 1, 1, 1, 1, 1) end
    tt:AddDoubleLine("Copies listed", r.listed, 1, 1, 1, 1, 1, 1)
    local _, hours = G.Names.SoldPerDay(r.key)
    if r.sold then
      G.Prices:SalesLines(r.key, r.listed, function(a, b) tt:AddDoubleLine(a, b, 1, 1, 1, 1, 1, 1) end)
    else
      tt:AddLine(GRAY .. ("Sales speed not known: this piece isn't in the download. Your own scans need to cover 2 hours without a /reload, so far %d min.|r"):format(math.floor(hours * 60)), 1, 1, 1, true)
    end
    tt:AddDoubleLine("You'd get, after the AH cut", G.Money(r.net), 1, 1, 1, 1, 1, 1)
    local gold = GetMoney()
    if gold > 0 then
      local share = r.cheapest / gold
      tt:AddDoubleLine("Uses", (share > 0.25 and RED or "") .. pct(share) .. " of your gold" .. (share > 0.25 and "|r" or ""), 1, 1, 1, 1, 1, 1)
    end
    if r.deposit then
      local need = r.cheapest + r.deposit
      tt:AddDoubleLine("Deposit for 24h", G.Money(r.deposit), 1, 1, 1, 1, 1, 1)
      tt:AddDoubleLine("Gold to buy and list it", (need > gold and RED or "") .. G.Money(need) .. (need > gold and "|r" or ""), 1, 1, 1, 1, 1, 1)
      tt:AddLine(GRAY .. "You get the deposit back if it sells and lose it if it doesn't.|r", 1, 1, 1, true)
    end
    if not r.deposit then tt:AddLine(GRAY .. "Deposit unknown: open the auction house with a piece of unbound gear in your bags.|r", 1, 1, 1, true) end
    tt:AddLine(GRAY .. "Price data says how well the price is known, not whether it will sell. High needs 3 or more past days of this exact item at about the same price.|r", 1, 1, 1, true)
    tt:AddLine(GRAY .. "An estimate from asking prices, not a promise. Click for the chart and listings. Alt+click to buy one.|r", 1, 1, 1, true)
  end)
  list:SetPoint("TOPLEFT", 0, -74)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  local tip = page:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  tip:SetPoint("CENTER", list, "CENTER", 0, 0)
  tip:SetWidth(520)
  page.list, page.tip = list, tip

  local M
  function page:Status()
    local S, last = G.Scanner, G.db.lastScanResult
    if not M then return end
    local _, from, when = G.Names.Listings()
    status:SetText(GRAY .. (S.scanning and (S.status or "Scanning...") or from == "sync" and ("Listings downloaded " .. G.Ago(when) .. "; scan for the latest")
      or ("Last scan: " .. (last and G.Ago(last.t) or "none")))
      .. ("   Learned %d names from %d pieces of gear"):format(M.names, M.pieces)
      .. ((from == "scan" and last and (last.noLink or 0) > 0) and (". %d pieces of gear couldn't be read; the next scan reads more"):format(last.noLink) or "") .. "|r")
  end
  local work = Worker(page, "names", function()
    local model = G.Names:Build()
    local rows, hidden = G.Names:Deals()
    return rows, hidden, model
  end, function(rows, hidden, model)
    M = model
    page:Status()
    page.suffix:Refresh()
    local shown = 0
    for _, r in ipairs(rows) do if not r.near then shown = shown + 1 end end
    local parts = {}
    for _, h in ipairs({ { hidden.unknown, "not enough data" }, { hidden.conf, "too little price data" }, { hidden.rival, "undercut by another copy" }, { hidden.nosales, "no sales data" }, { hidden.slowsales, "slow sellers" }, { hidden.profit, "under min profit" }, { hidden.price, "over price limit" } }) do
      if h[1] > 0 then parts[#parts + 1] = h[1] .. " " .. h[2] end
    end
    summary:SetText(("%d underpriced names."):format(shown) .. (#parts > 0 and (GRAY .. "   Missed: " .. table.concat(parts, ", ") .. "|r") or ""))
    list:SetData(rows)
    if #rows > 0 then tip:Hide() return end
    list.pager:SetText("")
    local text
    if M.names == 0 then text = "Gilded hasn't seen enough gear with suffixes (\"of the Bear\") yet. Run the Gilded app and type /reload, or open the auction house and let a scan finish."
    elseif hidden.unknown > 0 and hidden.conf == 0 and hidden.profit == 0 then text = "Still learning what these names are worth. Scan again on other days."
    elseif F.minConf == 3 and hidden.conf > 0 then text = "High price data needs 3 or more past days of the same item at about the same price. Keep scanning daily, or set Price data to \"medium+\" (riskier)."
    elseif hidden.nosales > 0 then text = "Sales speed isn't known for this gear. It comes from the download: run the Gilded app and type /reload, or set Sold/day to \"any\" (riskier)."
    elseif hidden.slowsales > 0 then text = "The underpriced gear here sells slower than you asked for. One suffix on one piece rarely sells every day: try Sold/day \"0.5+\" or \"any\"."
    elseif next(F.suffixes) then text = "Nothing with the suffixes you picked is listed far enough under its value right now. Pick more suffixes, or tick \"Near misses\"."
    else text = "No gear with a suffix is listed far enough under its value right now. Tick \"Near misses\", or set Price data to \"any\" (riskier)." end
    tip:SetText(GRAY .. text .. "|r")
    tip:Show()
  end)
  function page:Refresh()
    self:Status()
    if not M then status:SetText(GRAY .. "Working out what each suffix is worth...|r") end
    work()
  end
end

UI.builders.craft = function(page)
  local state = { prof = nil, knownOnly = true, crafts = 5 }
  local profBtn = Cycle(page, 170, function()
    local o = {}
    for _, p in ipairs(G.Crafting:Professions()) do o[#o + 1] = { p, p } end
    if #o == 0 then o[1] = { "none", "Open a profession" } end
    return o
  end, function() return state.prof or "none" end, function(v) state.prof = v; page:Refresh() end)
  profBtn:SetPoint("TOPLEFT", 0, 0)

  local known = Check(page, "Known recipes only", function() return state.knownOnly end, function(v) state.knownOnly = v; page:Refresh() end)
  known:SetPoint("LEFT", profBtn, "RIGHT", 10, 0)

  local craftsLabel = Label(page, "Crafts:")
  craftsLabel:SetPoint("LEFT", known, "RIGHT", 140, 0)
  local box = CreateFrame("EditBox", nil, page, "InputBoxTemplate")
  box:SetSize(40, 20); box:SetAutoFocus(false); box:SetNumeric(true); box:SetText("5")
  box:SetPoint("LEFT", craftsLabel, "RIGHT", 8, 0)
  box:SetScript("OnTextChanged", function(self) state.crafts = tonumber(self:GetText()) or 1 end)
  box:SetScript("OnEnterPressed", box.ClearFocus)

  local add = Button(page, "Add mats to shopping list", 180, function()
    if not page.list.selected then G:Print("click a recipe first.") return end
    G.Crafting:AddToShopping(page.list.selected, state.crafts)
  end)
  add:SetPoint("LEFT", box, "RIGHT", 10, 0)

  local hint = Label(page, GRAY .. "Profit = sale price (AH after cut, or vendor) minus cheapest mats. Sold/day: |r|cff33ff99green|r" .. GRAY .. " sells through in a day, |r|cffffd100yellow|r" .. GRAY .. " 1-3 days, |r|cffff5555red|r" .. GRAY .. " slower. Hover for details.|r", "small")
  hint:SetPoint("TOPLEFT", 0, -28)

  local list = List(page, {
    { title = "Recipe", width = 186, text = function(r) return itemCell(r.out, r.name) .. (r.known and "" or (GRAY .. " (not learned)|r")) end, sort = function(r) return r.name or "" end },
    { title = "Mat cost", width = 90, align = "RIGHT", text = function(r) return r.missing and (RED .. "missing price|r") or G.MoneyShort(r.cost) end, sort = function(r) return r.cost end },
    { title = "AH (after cut)", width = 95, align = "RIGHT", text = function(r) return r.ahNet and G.MoneyShort(r.ahNet) or GRAY .. "-|r" end, sort = function(r) return r.ahNet end },
    { title = "Vendor", width = 80, align = "RIGHT", text = function(r) return r.vendorValue and G.MoneyShort(r.vendorValue) or GRAY .. "-|r" end, sort = function(r) return r.vendorValue end },
    { title = "Best profit", width = 95, align = "RIGHT", text = function(r) return r.missing and (GRAY .. "?|r") or colorMoneyShort(r.best) end, sort = function(r) return (not r.missing) and r.best or nil end },
    { title = "Sell to", width = 50, text = function(r) return r.via or "" end },
    { title = "Listed", width = 44, align = "RIGHT", text = function(r) local p = G.Prices:Get(r.out); return p and p.qty or GRAY .. "-|r" end,
      sort = function(r) local p = G.Prices:Get(r.out); return p and p.qty end },
    { title = "Est/day", width = 54, align = "RIGHT", text = function(r) local p = G.Prices:Get(r.out); return (G.Prices:SalesCell(r.out, p and p.qty)) end,
      sort = function(r) return select(2, G.Prices:SalesCell(r.out, 0)) end },
  }, nil, function(r, tt)
    tt:AddLine(r.name or "?", 1, 0.82, 0)
    if r.outQty and r.outQty ~= 1 then tt:AddLine(("Makes about %.1f"):format(r.outQty), 1, 1, 1) end
    for itemID, qty in pairs(r.reagents) do
      local unit, src = G.Crafting:ReagentCost(itemID, qty)
      tt:AddDoubleLine(qty .. "x " .. G.ItemName(itemID), unit and (G.Money(unit) .. GRAY .. " (" .. src .. ")|r") or (RED .. "no price|r"), 1, 1, 1, 1, 1, 1)
    end
    if r.ahProfit then tt:AddDoubleLine("Profit selling on AH", colorMoney(r.ahProfit), 1, 1, 1, 1, 1, 1) end
    if r.vendorProfit then tt:AddDoubleLine("Profit selling to vendor", colorMoney(r.vendorProfit), 1, 1, 1, 1, 1, 1) end
    tt:AddLine(" ")
    local p = G.Prices:Get(r.out)
    G.Prices:SalesLines(r.out, p and p.qty, function(a, b) tt:AddDoubleLine(a, b, 1, 1, 1, 1, 1, 1) end)
  end)
  list:SetPoint("TOPLEFT", 0, -46)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  list.sortCol, list.sortDesc = 5, true
  page.list = list

  local empty = page:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  empty:SetPoint("CENTER", 0, 20)
  empty:SetWidth(520)
  empty:SetText("|cffe6b422No recipes yet.|r\n\nOpen each of your professions once (from your spellbook or the professions button) and Gilded learns your recipes.\n\n" .. GRAY .. "Still empty after opening one? Type /gilded diag and send the output.|r")
  empty:Hide()

  function page:Refresh()
    empty:SetShown(#G.Crafting:Professions() == 0)
    if not state.prof or state.prof == "none" then
      local profs = G.Crafting:Professions()
      state.prof = profs[1]
    end
    profBtn.Refresh()
    if not state.prof then list:SetData({}) return end
    local data = G.Crafting:Ranked(state.prof, state.knownOnly)
    list:SetData(data)
  end
end

UI.builders.shop = function(page)
  local clear = Button(page, "Clear list", 100, function() G.Crafting:ClearShopping() end)
  clear:SetPoint("TOPLEFT", 0, 0)
  local done = Button(page, "Remove finished", 130, function()
    for id, want in pairs(G.db.shopping) do if G.CountOwned(id) >= want then G.db.shopping[id] = nil end end
    G:Fire("SHOPPING_UPDATED")
  end)
  done:SetPoint("LEFT", clear, "RIGHT", 6, 0)
  local vend = Button(page, "Buy vendor mats here", 160, function() G.Vendor:BuyShoppingList() end)
  vend:SetPoint("LEFT", done, "RIGHT", 6, 0)
  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, -28)

  local list = List(page, {
    { title = "Item", width = 240, text = function(r) return itemCell(r.itemID) end, sort = function(r) return select(2, G.ItemName(r.itemID)) or "" end },
    { title = "Need", width = 50, align = "RIGHT", text = function(r) return r.need == 0 and (GREEN .. "done|r") or r.need end, sort = function(r) return r.need end },
    { title = "Have", width = 50, align = "RIGHT", text = function(r) return r.have end, sort = function(r) return r.have end },
    { title = "Each", width = 90, align = "RIGHT", text = function(r) return G.MoneyShort(r.unit) end, sort = function(r) return r.unit end },
    { title = "Total", width = 100, align = "RIGHT", text = function(r) return G.MoneyShort(r.total) end, sort = function(r) return r.total end },
    { title = "Buy from", width = 70, text = function(r) return r.src == "vendor" and GOLD .. "Vendor|r" or (r.src == "ah" and "AH" or r.src == "mixed" and "Both" or GRAY .. "?|r") end },
  }, function(r, mouse)
    if mouse == "RightButton" then G.db.shopping[r.itemID] = nil; G:Fire("SHOPPING_UPDATED") return end
    if r.need <= 0 then return end
    if r.src == "vendor" then G:Print("cheapest at a vendor: open one and click \"Buy vendor mats here\".") return end
    if not r.maxUnit then G:Print("Insufficient price data. Scan the auction house before buying.") return end
    local factor = 1 + (G.settings.buyTolerance or 0.1)
    G.Buyer:Start(r.itemID, { maxUnit = math.floor(r.maxUnit * factor) + 1, qty = r.ahQty,
      maxTotal = math.floor(r.ahCost * factor), reason = "shop" })
  end)
  list:SetPoint("TOPLEFT", 0, -50)
  list:SetPoint("BOTTOMRIGHT", 0, 0)

  function page:Refresh()
    vend:SetEnabled(G.Vendor:IsMerchantOpen())
    local rows = G.Crafting:ShoppingRows()
    local total, missing = 0, 0
    for _, r in ipairs(rows) do
      if r.total then total = total + r.total else missing = missing + 1 end
    end
    summary:SetText(("%d items, about %s still to buy.  %sLeft-click: buy on AH. Right-click: remove.|r")
      :format(#rows, G.Money(total) .. (missing > 0 and (" + %d unpriced"):format(missing) or ""), GRAY))
    list:SetData(rows)
  end
end

UI.builders.sell = function(page)
  local S = G.Seller
  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, -4)
  summary:SetPoint("RIGHT", page, "RIGHT", -160, 0)
  summary:SetWordWrap(false)
  local queue = Button(page, "List my flips", 150, function() G.Lister:Start(true) end)
  queue:SetPoint("TOPRIGHT", 0, 0)

  local DASH = GRAY .. "-|r"
  local list = List(page, {
    { title = "Item", width = 226, text = function(r) return itemCell(r.itemID) end, sort = function(r) return select(2, G.ItemName(r.itemID)) or "" end },
    { title = "Count", width = 44, align = "RIGHT", text = function(r) return r.count end, sort = function(r) return r.count end },
    { title = "You paid", width = 84, align = "RIGHT", text = function(r) return r.paid and G.MoneyShort(r.paid) or DASH end, sort = function(r) return r.paid end },
    { title = "Cheapest", width = 84, align = "RIGHT", text = function(r) return r.low and G.MoneyShort(r.low) or DASH end, sort = function(r) return r.low end },
    { title = "Sell at", width = 84, align = "RIGHT", text = function(r)
        if r.vendorBetter then return GOLD .. "Vendor|r" end
        return r.price and G.MoneyShort(r.price) or GRAY .. "?|r" end, sort = function(r) return r.price end },
    { title = "Profit each", width = 84, align = "RIGHT", text = function(r) return r.profit and colorMoneyShort(r.profit) or DASH end, sort = function(r) return r.profit end },
    { title = "Est/day", width = 56, align = "RIGHT", text = function(r) return (G.Prices:SalesCell(r.itemID, r.count)) end, sort = function(r) return select(2, G.Prices:SalesCell(r.itemID, 0)) end },
  }, function(r, mouse)
    if mouse == "RightButton" then G.Lister:Never(r.itemID, not G.db.neverList[r.itemID]) return end
    S:Select(r.itemID)
  end, function(r, tt)
    G.SetTooltipItem(tt, r.itemID)
    tt:AddLine(" ")
    if r.sug then tt:AddDoubleLine("Sell at " .. G.Money(r.price), r.sug.why, 1, 1, 1, 1, 1, 1) end
    if r.value then tt:AddDoubleLine("Usually worth", G.Money(r.value), 1, 1, 1, 1, 1, 1) end
    if r.vendorBetter then tt:AddDoubleLine("A vendor pays", G.Money(r.vendor), 1, 1, 1, 1, 1, 1) end
    if r.paid then tt:AddDoubleLine("You paid", G.Money(r.paid) .. " each", 1, 1, 1, 1, 1, 1) end
    if r.lost >= 0.5 then tt:AddDoubleLine("Deposits lost on it", G.Money(r.lost) .. " each", 1, 1, 1, 1, 1, 1) end
    if r.breakEven then tt:AddDoubleLine("Breaks even at", G.Money(r.breakEven) .. " each", 1, 1, 1, 1, 1, 1) end
    tt:AddLine(GRAY .. (G.db.neverList[r.itemID] and "Never lined up for listing. Right-click to allow it." or "Right-click: never line this up for listing.") .. "|r")
  end)
  list:SetPoint("TOPLEFT", 0, -26)
  list:SetPoint("BOTTOMRIGHT", 0, 96)
  list.sortCol, list.sortDesc = 5, true
  page.list = list

  -- the item being sold
  local panel = CreateFrame("Frame", nil, page)
  panel:SetPoint("BOTTOMLEFT", 0, 0)
  panel:SetPoint("BOTTOMRIGHT", 0, 0)
  panel:SetHeight(90)
  local line = panel:CreateTexture(nil, "ARTWORK")
  line:SetPoint("TOPLEFT", 0, 0); line:SetPoint("TOPRIGHT", 0, 0); line:SetHeight(1)
  line:SetColorTexture(1, 0.82, 0, 0.25)
  local title = Label(panel, "")
  title:SetPoint("TOPLEFT", 4, -6); title:SetPoint("RIGHT", panel, "RIGHT", 0, 0); title:SetWordWrap(false)
  local controls = CreateFrame("Frame", nil, panel)
  controls:SetPoint("TOPLEFT", 0, -24); controls:SetPoint("RIGHT", panel, "RIGHT", 0, 0); controls:SetHeight(24)
  local details = Label(panel, "", "small")
  details:SetPoint("TOPLEFT", 4, -52); details:SetPoint("RIGHT", panel, "RIGHT", 0, 0); details:SetWordWrap(false)
  local note = Label(panel, "", "small")
  note:SetPoint("TOPLEFT", 4, -70); note:SetPoint("RIGHT", panel, "RIGHT", 0, 0); note:SetWordWrap(false)

  local prev = Label(controls, "Price each:")
  prev:SetPoint("LEFT", 4, 0)
  local function box(width, digits, gap)
    local b = CreateFrame("EditBox", nil, controls, "InputBoxTemplate")
    b:SetSize(width, 20); b:SetAutoFocus(false); b:SetNumeric(true); b:SetMaxLetters(digits)
    b:SetPoint("LEFT", prev, "RIGHT", gap or 10, 0)
    b:SetScript("OnEnterPressed", b.ClearFocus)
    b:SetScript("OnEscapePressed", b.ClearFocus)
    prev = b
    return b
  end
  local function after(text, gap)
    local l = Label(controls, text)
    l:SetPoint("LEFT", prev, "RIGHT", gap or 2, 0)
    prev = l
  end
  local gold = box(48, 6); after("g")
  local silver = box(26, 2); after("s")
  local copper = box(26, 2); after("c")
  after("Amount:", 14)
  local qty = box(40, 5)
  local function num(b) return tonumber(b:GetText()) or 0 end
  local function priceTyped(_, user)
    if user then S:SetPrice(num(gold) * 10000 + num(silver) * 100 + num(copper)) end
  end
  for _, b in ipairs({ gold, silver, copper }) do b:SetScript("OnTextChanged", priceTyped) end
  qty:SetScript("OnTextChanged", function(_, user) if user and num(qty) > 0 then S:SetQty(num(qty)) end end)
  local dur = Cycle(controls, 70, function() return { { 1, "2h" }, { 2, "8h" }, { 3, "24h" } } end,
    function() return G.settings.sellDuration end, function(v) S:SetDuration(v) end)
  dur:SetPoint("LEFT", qty, "RIGHT", 12, 0)
  local post = Button(controls, "Post", 120, function() S:Post() end)
  post:SetPoint("RIGHT", controls, "RIGHT", 0, 0)
  page.post, page.details, page.note, page.title, page.boxes = post, details, note, title, { gold, silver, copper, qty }

  -- never overwrite a box you're typing in
  local function fill(b, v)
    if b.HasFocus and b:HasFocus() then return end
    v = tostring(v)
    if b:GetText() ~= v then b:SetText(v) end
  end

  function page:Refresh()
    if S.key then
      S:Reprice()
      if not S.row and S.state ~= "posting" and S.state ~= "posted" then S:Clear() return end
    end
    local rows, total = S:Rows(), 0
    list.selected = nil
    for _, r in ipairs(rows) do
      if not r.vendorBetter then total = total + r.total end
      if r.itemID == S.key then list.selected = r end
    end
    summary:SetText(#rows == 0 and (GRAY .. "Nothing in your bags can be auctioned.|r")
      or ("%d items to sell, about %s after the AH cut.  %sClick one to price and post it.|r"):format(#rows, G.Money(total), GRAY))
    list:SetData(rows)

    local i = S:Info()
    controls:SetShown(i ~= nil)
    if not i then
      title:SetText(""); details:SetText("")
      note:SetText(S.message or "")
      return
    end
    local sug = i.row.sug
    title:SetText(itemCell(S.key) .. "  " .. GRAY .. (S.edited and "your price" or (sug and sug.why or "no price known")) .. (S.live and "" or " (from your last scan)") .. "|r")
    local p = S.price or 0
    fill(gold, math.floor(p / 10000)); fill(silver, math.floor(p / 100) % 100); fill(copper, p % 100); fill(qty, S.qty or 1)
    dur.Refresh()
    local parts = {}
    if i.net then
      parts[#parts + 1] = "You'd get " .. G.Money(i.net * S.qty) .. (i.profit and (" (" .. (i.profit >= 0 and "profit " or "loss ") .. colorMoneyShort(i.profit * S.qty) .. ")") or "")
    end
    if i.deposit then
      local d = {}
      for n = 1, 3 do
        local v = i.deposits[n]
        if v then d[#d + 1] = (n == i.duration and "" or GRAY) .. S.DURATIONS[n] .. " " .. (v > GetMoney() and RED or "") .. G.MoneyShort(v) .. "|r" end
      end
      parts[#parts + 1] = "Deposit: " .. table.concat(d, ", ")
    end
    if i.ahead and i.ahead > 0 then
      parts[#parts + 1] = (i.days and i.days > 3 and RED or "") .. G.Commas(i.ahead) .. " cheaper ahead of you"
        .. (i.days and (", about " .. (i.days < 1 and "under a day" or (G.Prices.FmtCount(i.days) .. " days")) .. " to sell") or "") .. "|r"
    end
    details:SetText(table.concat(parts, "    "))
    local text = i.problem or S.message
    if not i.problem and S.armed then text = RED .. "That's less than " .. ((i.profit and i.profit < 0) and "your break-even price" or "a vendor pays") .. ". Click again to post anyway.|r"
    elseif not i.problem and not text and i.loss then text = RED .. ((i.profit and i.profit < 0) and ("Below your break-even price of " .. G.Money(i.row.breakEven) .. ".") or "A vendor pays more than this.") .. "|r" end
    if not text then
      local r = i.row
      text = GRAY .. "The deposit comes back if it sells.|r"
      if r.breakEven then
        text = "Breaks even at " .. G.Money(r.breakEven) .. " each" .. GRAY .. (r.lost >= 0.5 and (", including " .. G.MoneyShort(r.lost) .. " in lost deposits") or "")
          .. (r.unknown and ", plus some deposits Gilded doesn't know" or "") .. ".|r  " .. text
      end
    end
    note:SetText(text)
    post:SetText(S:ButtonText())
    post:SetEnabled(i.problem == nil and S.state ~= "posted")
  end
end

UI.builders.ledger = function(page)
  local state = { filter = "all", flips = "all", view = "tx", mine = false }
  local filter = Cycle(page, 110, function()
      if state.view == "flips" then return { { "all", "All flips" }, { "open", "Not sold yet" }, { "sold", "Sold" }, { "kept", "Kept" } } end
      local options = { { "all", "All sources" }, { "ah", "Auction house" }, { "vendor", "Vendor" }, { "trade", "Player trades" } }
      if state.view == "tx" then
        options[5], options[6], options[7] = { "raw", "Raw gold" }, { "loot", "Loot" }, { "quest", "Quests" }
      end
      return options
    end,
    function() return state.view == "flips" and state.flips or state.filter end,
    function(v) state[state.view == "flips" and "flips" or "filter"] = v; page:Refresh() end)
  filter:SetPoint("TOPLEFT", 0, 0)
  local view = Cycle(page, 120, function() return { { "tx", "Transactions" }, { "flips", "Flips" }, { "item", "Profit by item" } } end,
    function() return state.view end, function(v)
      state.view = v
      if v == "item" and (state.filter == "raw" or state.filter == "loot" or state.filter == "quest") then state.filter = "all" end
      filter.Refresh(); page:Refresh()
    end)
  view:SetPoint("LEFT", filter, "RIGHT", 6, 0)
  local mine = Check(page, "This character only", function() return state.mine end, function(v) state.mine = v; page:Refresh() end)
  mine:SetPoint("LEFT", view, "RIGHT", 8, 0)
  local export = Button(page, "Export CSV", 100, function() UI:ShowExport(state.view == "flips" and G.Ledger:FlipsCSV(state.mine) or G.Ledger:CSV(state.filter, state.mine, state.view == "item")) end)
  export:SetPoint("TOPRIGHT", 0, 0)

  local sums = {}
  local periods = { { "Today", function() return time() - (time() % 86400) end }, { "7 days", function() return time() - 7 * 86400 end },
                    { "30 days", function() return time() - 30 * 86400 end }, { "All time", function() return nil end } }
  for i, p in ipairs(periods) do
    local l = Label(page, "", "small")
    l:SetPoint("TOPLEFT", (i - 1) * 190, -28)
    l:SetWidth(186)
    sums[i] = l
  end

  local function lostCell(r)
    if r.lost < 0.5 then return GRAY .. (r.unknown and "?" or "-") .. "|r" end
    return RED .. G.MoneyShort(r.lost) .. (r.unknown and " +?" or "") .. "|r"
  end
  local txCols = {
    { title = "When", width = 100, text = function(e) return date("%b %d %H:%M", e.t) end, sort = function(e) return e.t end },
    { title = "Type", width = 80, text = function(e) return G.Ledger.KIND_LABEL[e.kind] or e.kind end, sort = function(e) return e.kind end },
    { title = "Item / source", width = 240, text = function(e) return ledgerCell(e.item, e.name) end, sort = function(e) return e.name or "" end },
    { title = "Qty", width = 40, align = "RIGHT", text = function(e) return e.qty end, sort = function(e) return e.qty end },
    { title = "Amount", width = 100, align = "RIGHT", text = function(e) if e.unknown then return GRAY .. "?|r" end return (not G.Ledger.INCOME[e.kind] and e.amount > 0 and RED .. "-|r" or "") .. colorMoneyShort(G.Ledger.INCOME[e.kind] and e.amount or -e.amount) end, sort = function(e) return G.Ledger.INCOME[e.kind] and e.amount or -e.amount end },
    { title = "Character", width = 110, text = function(e) return GRAY .. (e.char or ""):gsub("%-.*", "") .. "|r" end, sort = function(e) return e.char or "" end },
  }
  local itemCols = {
    { title = "Item", width = 240, text = function(r) return ledgerCell(r.item, r.name) end, sort = function(r) return r.name or "" end },
    { title = "Sold", width = 110, align = "RIGHT", text = function(r) return G.MoneyShort(r.sold) .. GRAY .. " (" .. r.soldQty .. ")|r" end, sort = function(r) return r.sold end },
    { title = "Bought", width = 110, align = "RIGHT", text = function(r) return G.MoneyShort(r.bought) .. GRAY .. " (" .. r.boughtQty .. ")|r" end, sort = function(r) return r.bought end },
    { title = "Lost deposits", width = 100, align = "RIGHT", text = function(r) return lostCell(r) end, sort = function(r) return r.lost end },
    { title = "Profit", width = 110, align = "RIGHT", text = function(r) return colorMoneyShort(r.profit) end, sort = function(r) return r.profit end },
  }
  local txList = List(page, txCols, function(e, mouse)
    if mouse == "RightButton" and IsShiftKeyDown() then G.Ledger:Remove(e); page:Refresh() end
  end, function(e, tt)
    tt:AddLine(ledgerCell(e.item, e.name))
    if e.questID then tt:AddLine("Quest #" .. e.questID) end
    local t = e.trade
    if t then
      tt:AddDoubleLine("Trade partner", t.partner)
      tt:AddDoubleLine("Received", G.Money(t.received))
      for _, x in ipairs(t.taken) do tt:AddLine("+ " .. x.qty .. "x " .. x.name, 0.3, 1, 0.5) end
      tt:AddDoubleLine("Gave", G.Money(t.paid))
      for _, x in ipairs(t.given) do tt:AddLine("- " .. x.qty .. "x " .. x.name, 1, 0.5, 0.5) end
    end
    tt:AddLine(GRAY .. "Shift+right-click to remove this entry from the ledger.|r", 1, 1, 1, true)
  end)
  txList:SetPoint("TOPLEFT", 0, -64); txList:SetPoint("BOTTOMRIGHT", 0, 0)
  txList.sortCol, txList.sortDesc = 1, true
  local itemList = List(page, itemCols)
  itemList:SetPoint("TOPLEFT", 0, -64); itemList:SetPoint("BOTTOMRIGHT", 0, 0)
  itemList.sortCol, itemList.sortDesc = 5, true

  -- one row per purchase: what it cost in all and what came back
  local dash = GRAY .. "-|r"
  local function touched(r) return r.left < r.qty or r.lost > 0 end
  local restoring -- the purchase whose status was clicked once
  local flipList = List(page, {
    { title = "Bought", width = 46, text = function(r) return date("%b %d", r.t) end, sort = function(r) return r.t end },
    { title = "Item", width = 168, text = function(r) return ledgerCell(r.item, r.name) end, sort = function(r) return r.name or "" end },
    { title = "Qty", width = 30, align = "RIGHT", text = function(r) return r.qty end, sort = function(r) return r.qty end },
    { title = "Paid", width = 74, align = "RIGHT", text = function(r) return G.MoneyShort(r.paid) end, sort = function(r) return r.paid end },
    { title = "Lost deposits", width = 80, align = "RIGHT", text = lostCell, sort = function(r) return r.lost end },
    { title = "Break even", width = 74, align = "RIGHT", text = function(r)
        if r.kept or r.left == 0 then return dash end
        local each = G.Ledger.BreakEven(r)
        if each == 0 then return GREEN .. "covered|r" end -- what already sold paid for the rest
        return GOLD .. atLeast(each) .. "|r" .. (r.unknown and GRAY .. " +?|r" or "") end,
      sort = function(r) return not r.kept and G.Ledger.BreakEven(r) or nil end },
    { title = "Received", width = 74, align = "RIGHT", text = function(r) return r.got > 0 and G.MoneyShort(r.got) or dash end, sort = function(r) return r.got end },
    { title = "Profit", width = 74, align = "RIGHT", text = function(r) return touched(r) and not r.kept and colorMoneyShort(r.profit) or dash end,
      sort = function(r) return touched(r) and not r.kept and r.profit or nil end },
    { title = "Status", width = 88, click = function(r)
        -- sold to a vendor, but you got it back: the first click asks, the second does it
        if not r.vendorSales then return end
        if restoring == r.buy then
          restoring = nil
          G.Ledger:Restore(r)
        else
          local buy = r.buy
          restoring = buy
          C_Timer.After(5, function() if restoring == buy then restoring = nil; if state.view == "flips" then page:Refresh() end end end)
        end
        page:Refresh()
        return true
      end, text = function(r)
        if restoring == r.buy then return GOLD .. "Restore?|r" end
        local s = G.Ledger.FlipStatus(r)
        if r.left == 0 then return (r.profit > 0 and GREEN or RED) .. s .. "|r" end
        return (s == "Check mail" and GOLD or s == "Didn't sell" and RED or GRAY) .. s .. "|r" end, sort = G.Ledger.FlipStatus },
  }, function(r, mouse)
    if mouse == "RightButton" and (r.left > 0 or r.kept) then
      r.buy.kept = not r.buy.kept or nil
      G:Fire("LEDGER_UPDATED")
      page:Refresh()
    end
  end, function(r, tt)
    tt:AddLine(ledgerCell(r.item, r.name))
    local function line(a, b) tt:AddDoubleLine(a, b, 1, 1, 1, 1, 1, 1) end
    line("Paid", G.Money(r.paid))
    if r.kept then tt:AddLine(GRAY .. "You kept this one, so it isn't counted as a flip. Right-click to count it again.|r", 1, 1, 1, true) return end
    if r.tries > 0 then line(("Deposits lost, %d unsold listing%s"):format(r.tries, r.tries == 1 and "" or "s"), r.unknown and r.lost == 0 and "?" or G.Money(r.lost)) end
    if r.unknown then tt:AddLine(GRAY .. "Some deposits are unknown: those listings were made before Gilded kept track, or without it.|r", 1, 1, 1, true) end
    if r.left < r.qty then
      line(("Received for %d of %d, after the AH cut"):format(r.qty - r.left, r.qty), G.Money(r.got))
      if r.cut > 0 then line("The AH's cut", G.Money(r.cut)) end
      line("Profit", colorMoney(r.profit))
    end
    if r.vendorSales then tt:AddLine("Got it back from the vendor? Click its status, then click again to restore it.", 1, 0.82, 0, true) end
    if r.left > 0 then
      if r.listed > 0 then line(("Listed now: %d, deposit"):format(r.listed), G.Money(r.risk)) end
      line("Breaks even at, each", G.Money(G.Ledger.BreakEven(r)))
      tt:AddLine(GRAY .. "That covers what you paid, lost deposits and the AH cut.|r", 1, 1, 1, true)
      tt:AddLine(GRAY .. "Kept or used it? Right-click to take it off your flips.|r", 1, 1, 1, true)
    end
  end)
  flipList:SetPoint("TOPLEFT", 0, -64); flipList:SetPoint("BOTTOMRIGHT", 0, 0)
  flipList.sortCol, flipList.sortDesc = 1, true

  local function showFlips()
    local flips, rows = G.Ledger:Flips(state.mine), {}
    local open, tied, lost = 0, 0, 0
    for _, r in ipairs(flips) do
      local isOpen = not r.kept and r.left > 0
      if isOpen then open, tied, lost = open + 1, tied + r.paid * r.left / r.qty, lost + r.lost end
      if state.flips == "all" and not r.kept or state.flips == "open" and isOpen or state.flips == "sold" and r.left == 0
        or state.flips == "kept" and r.kept then rows[#rows + 1] = r end
    end
    sums[1]:SetText(GOLD .. "Not sold yet|r\n" .. open .. ", paid " .. G.MoneyShort(tied) .. "\nLost deposits " .. RED .. G.MoneyShort(lost) .. "|r")
    for i = 2, #periods do
      local since, n, won, profit, dep = periods[i][2](), 0, 0, 0, 0
      for _, r in ipairs(flips) do
        if r.done and (not since or r.done >= since) then
          n, profit, dep = n + 1, profit + r.profit, dep + r.lost
          if r.profit > 0 then won = won + 1 end
        end
      end
      sums[i]:SetText(GOLD .. "Sold, " .. periods[i][1]:lower() .. "|r\n" .. won .. " of " .. n .. " made money\n= " .. colorMoneyShort(profit)
        .. (dep > 0 and GRAY .. " (deposits -" .. G.MoneyShort(dep) .. ")|r" or ""))
    end
    flipList:SetData(rows)
  end

  function page:Refresh()
    txList:SetShown(state.view == "tx")
    itemList:SetShown(state.view == "item")
    flipList:SetShown(state.view == "flips")
    if state.view == "flips" then return showFlips() end
    for i, p in ipairs(periods) do
      local inc, spent, net = G.Ledger:Totals(p[2](), state.filter, state.mine, state.view == "item")
      sums[i]:SetText(GOLD .. p[1] .. "|r\n" .. GREEN .. "+" .. G.MoneyShort(inc) .. "|r  " .. RED .. "-" .. G.MoneyShort(spent) .. "|r\n= " .. (net < 0 and RED .. "-|r" or "") .. colorMoneyShort(net))
    end
    if state.view == "tx" then
      txList:SetData(G.Ledger:Entries(state.filter, nil, state.mine))
    else
      local rows = G.Ledger:ByItem(nil, state.filter, state.mine)
      itemList:SetData(rows)
    end
  end
end

UI.builders.bags = function(page)
  local summary = Label(page, "")
  summary:SetPoint("TOPLEFT", 0, 0)
  local list = List(page, {
    { title = "Item", width = 250, text = function(r) return itemCell(r.itemID) .. (r.bound and GRAY .. " (soulbound)|r" or "") end, sort = function(r) return select(2, G.ItemName(r.itemID)) or "" end },
    { title = "Count", width = 50, align = "RIGHT", text = function(r) return r.count end, sort = function(r) return r.count end },
    { title = "AH each", width = 90, align = "RIGHT", text = function(r) return r.ahUnit and G.Money(r.ahUnit, true) or GRAY .. "-|r" end, sort = function(r) return r.ahUnit end },
    { title = "AH total", width = 100, align = "RIGHT", text = function(r) return r.ahTotal and G.Money(r.ahTotal, true) or GRAY .. "-|r" end, sort = function(r) return r.ahTotal end },
    { title = "Vendor total", width = 100, align = "RIGHT", text = function(r) return G.Money(r.vendorTotal, true) end, sort = function(r) return r.vendorTotal end },
    { title = "Sell to", width = 60, text = function(r)
        local ahNet = r.ahTotal and r.ahTotal * (1 - (G.settings.ahCut or 0.05)) or 0
        if ahNet == 0 and r.vendorTotal == 0 then return GRAY .. "-|r" end
        return ahNet > r.vendorTotal and "AH" or GOLD .. "Vendor|r" end },
  })
  list:SetPoint("TOPLEFT", 0, -40)
  list:SetPoint("BOTTOMRIGHT", 0, 0)
  list.sortCol, list.sortDesc = 4, true

  function page:Refresh()
    local rows, ah, vendor, best = G.Tooltip:BagValue()
    summary:SetText(("Bags worth %s on the AH, %s to a vendor.\nSelling each item where it pays most (after AH cut): %s")
      :format(G.Money(ah), G.Money(vendor), GREEN .. G.Money(best, true) .. "|r"))
    list:SetData(rows)
  end
end
G:On("BAG_UPDATE_DELAYED", function() if UI.current == "bags" or UI.current == "sell" then queueRefresh() end end)

UI.builders.settings = function(page)
  local S = G.settings
  local y = 0
  local function row(label, widget)
    local l = Label(page, label)
    l:SetPoint("TOPLEFT", 0, y - 4)
    widget:SetPoint("TOPLEFT", 220, y)
    y = y - 30
    return widget
  end

  local house = row("Auction house for sync data", Cycle(page, 300, function()
    local auto = G.cdb.matchedHouse or G.Prices:DetectHouse() or S.matchedHouse
    local o = { { "auto", "Auto: " .. (auto and G.Prices:HouseName(auto) or "scan once to match") } }
    for _, id in ipairs(G.Prices:HouseIDs()) do o[#o + 1] = { id, G.Prices:HouseName(id) } end
    return o
  end, function() return G.cdb.house or "auto" end, function(v) G.cdb.house = v; G.Prices:FollowHouse(); G:Fire("PRICES_UPDATED") end))

  row("Prefer prices from", Cycle(page, 300, function()
    return { { "auto", "Whichever is newer" }, { "scan", "My in-game scans" }, { "sync", "Gilded Sync (live)" } }
  end, function() return S.source end, function(v) S.source = v; G:Fire("PRICES_UPDATED") end))

  row("Value items by", Cycle(page, 300, function()
    return { { "min", "Lowest current buyout" }, { "market", "Market value (weighted median)" } }
  end, function() return S.valueBy end, function(v) S.valueBy = v; G:Fire("PRICES_UPDATED") end))

  row("AH cut", Cycle(page, 300, function()
    return { { 0.05, "5% (Alliance / Horde AH)" }, { 0.15, "15% (neutral / Blackwater AH)" } }
  end, function() return S.ahCut end, function(v) S.ahCut = v; G:Fire("PRICES_UPDATED") end))

  row("Shopping list: pay up to", Cycle(page, 300, function()
    return { { 0, "Current price only" }, { 0.05, "+5% over current price" }, { 0.10, "+10% over current price" }, { 0.25, "+25% over current price" } }
  end, function() return S.buyTolerance end, function(v) S.buyTolerance = v end))

  row("Hide flips worth less than", Cycle(page, 300, function()
    return { { 1, "Show all" }, { 100, "1 silver" }, { 1000, "10 silver" }, { 5000, "50 silver" }, { 10000, "1 gold" } }
  end, function() return S.minFlipProfit end, function(v) S.minFlipProfit = v; G:Fire("PRICES_UPDATED") end))

  local unhide = Button(page, "Show hidden vendor flips", 190, function()
    G.Scanner:UnhideAllFlips()
    G:Print("hidden vendor flips are shown again.")
  end)
  unhide:SetPoint("TOPRIGHT", page, "TOPRIGHT", 0, y)
  local iv = Check(page, "Open Gilded's price chart when I pick an item in the auction house", function() return S.itemView end, function(v) S.itemView = v end)
  iv:SetPoint("TOPLEFT", 0, y); y = y - 28
  local auto = Check(page, "Full scan automatically when I open the auction house (max once per 15 min)", function() return S.autoScan end, function(v) S.autoScan = v end)
  auto:SetPoint("TOPLEFT", 0, y); y = y - 28
  local lister = Check(page, "Line up what I bought to resell, and what didn't sell, when I open the auction house", function() return S.autoList end, function(v) S.autoList = v end)
  lister:SetPoint("TOPLEFT", 0, y); y = y - 28
  local tips = Check(page, "Show prices on item tooltips and bag value on the backpack", function() return S.tooltip end, function(v) S.tooltip = v end)
  tips:SetPoint("TOPLEFT", 0, y); y = y - 28
  if G.Tooltip.canHideSellPrice then
    local hideSell = Check(page, "Hide Blizzard's \"Sell Price\" line (Gilded's Vendor line shows it)", function() return S.hideBlizzSellPrice ~= false end, function(v) S.hideBlizzSellPrice = v end)
    hideSell:SetPoint("TOPLEFT", 0, y); y = y - 28
  end
  y = y - 12

  local info = Label(page, "", "small")
  info:SetPoint("TOPLEFT", 0, y)
  info:SetPoint("RIGHT", page, "RIGHT", 0, 0)
  info:SetJustifyV("TOP")

  function page:Refresh()
    house.Refresh()
    local s = _G.GildedSyncData
    local lines = {}
    if s and s.time then
      local h = G.Prices:ActiveHouse()
      lines[#lines + 1] = GOLD .. "Feed published:|r " .. G.Ago(s.time) .. ", " .. (h and ("using " .. G.Prices:HouseName(h) .. ".") or (RED .. (G.Prices:HouseProblem() or "?") .. "|r."))
      lines[#lines + 1] = "The Gilded app keeps them fresh; type /reload to load newer prices."
    else
      lines[#lines + 1] = GOLD .. "Live prices:|r not set up. Prices come from your in-game scans. Run the Gilded app (Gilded.exe) for hourly prices without scanning."
    end
    local n = 0
    for _ in pairs(G.db.prices) do n = n + 1 end
    lines[#lines + 1] = ("In-game scan data: %d items, last scan %s."):format(n, G.Ago(G.db.lastScan))
    local r = 0
    for _ in pairs(G.db.recipes) do r = r + 1 end
    lines[#lines + 1] = ("Recipes learned from your profession windows: %d. Ledger entries: %d."):format(r, #G.db.ledger)
    info:SetText(table.concat(lines, "\n"))
  end
end

-- ---------------------------------------------------------------- CSV export popup
function UI:ShowExport(text)
  if not self.export then
    local f = CreateFrame("Frame", "GildedExport", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(600, 400); f:SetPoint("CENTER"); f:SetFrameStrata("DIALOG")
    tinsert(UISpecialFrames, "GildedExport")
    local sf = CreateFrame("ScrollFrame", nil, f, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 12, -30); sf:SetPoint("BOTTOMRIGHT", -30, 12)
    local eb = CreateFrame("EditBox", nil, sf)
    eb:SetMultiLine(true); eb:SetFontObject(ChatFontNormal); eb:SetWidth(540); eb:SetAutoFocus(true)
    eb:SetScript("OnEscapePressed", function() f:Hide() end)
    sf:SetScrollChild(eb)
    local t = f.TitleText or f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    t:SetText("Ledger CSV: Ctrl+A, Ctrl+C, paste into a spreadsheet")
    if not f.TitleText then t:SetPoint("TOP", 0, -5) end
    f.eb = eb
    self.export = f
  end
  self.export.eb:SetText(text)
  self.export.eb:HighlightText()
  self.export:Show()
end
