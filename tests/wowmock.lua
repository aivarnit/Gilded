-- Minimal WoW API mock for running Gilded outside the game (Lua 5.1).
MOCK = { invalidEvents = { CRAFT_SHOW = true, CRAFT_UPDATE = true, TRADE_SKILL_UPDATE = true }, now = 1764600000, money = 1000000, events = {}, timers = {}, items = {}, bags = {}, inbox = {},
         replicate = {}, merchant = {}, commodity = {}, itemResults = {}, calls = {} }

function time() return MOCK.now end
date = os.date
wipe = function(t) for k in pairs(t) do t[k] = nil end return t end
tinsert = table.insert
hooksecurefunc = function(a, b, c)
  if type(a) == "table" then local orig = a[b]; a[b] = function(...) local r = { orig(...) }; c(...); return unpack(r) end
  else local orig = _G[a]; _G[a] = function(...) local r = { orig(...) }; b(...); return unpack(r) end end
end
MOCK.shift = false
MOCK.ctrl = false
IsControlKeyDown = function() return MOCK.ctrl end
MOCK.alt = false
IsAltKeyDown = function() return MOCK.alt end
IsShiftKeyDown = function() return MOCK.shift end
UISpecialFrames = {}
DEFAULT_CHAT_FRAME = { AddMessage = function(_, m) MOCK.chat = MOCK.chat or {}; table.insert(MOCK.chat, m) end }
ITEM_QUALITY_COLORS = { [1] = { hex = "|cffffffff" }, [2] = { hex = "|cff1eff00" } }
SlashCmdList = {}
Enum = { TooltipDataLineType = { SellPrice = 11 }, BagIndex = { ReagentBag = 5 }, AuctionHouseSortOrder = { Price = 0, Buyout = 4 }, TooltipDataType = { Item = 0 }, CraftingReagentType = { Basic = 1 } }
function UnitName() return "Tester" end
function GetRealmName() return "Forever" end
function GetMoney() return MOCK.money end

-- timers run when MOCK.flush() is called
C_Timer = {
  After = function(d, fn) table.insert(MOCK.timers, { d, fn }) end,
  NewTimer = function(d, fn) local t = { cancelled = false }; table.insert(MOCK.timers, { d, function() if not t.cancelled then fn() end end }); function t:Cancel() self.cancelled = true end; return t end,
}
-- runs timers with delay <= maxDelay (default 5s); long timeouts stay queued unless asked
function MOCK.flush(maxDelay)
  maxDelay = maxDelay or 5
  local guard = 0
  local progressed = true
  while progressed and guard < 100000 do
    progressed = false
    for i = 1, #MOCK.timers do
      local t = MOCK.timers[i]
      if t[1] <= maxDelay then table.remove(MOCK.timers, i); t[2](); guard = guard + 1; progressed = true; break end
    end
  end
end

-- items: MOCK.items[id] = { name, quality, sell, icon }
C_Item = {
  GetItemInfo = function(id)
    if MOCK.linkInfo and type(id) == "string" and id:find("^item:") then return MOCK.linkInfo(id) end
    local it = MOCK.items[id]
    if not it then return nil end
    return it.name, "link", it.quality or 1, 1, 1, "Trade", "Misc", it.stack or 20, "", "icon", it.sell or 0
  end,
  GetItemInfoInstant = function(id)
    if type(id) == "string" then for k, v in pairs(MOCK.items) do if v.name == id then return k end end return nil end
    return id, "Trade", "Misc", "", "Interface\\Icons\\X"
  end,
  RequestLoadItemDataByID = function(id) MOCK.calls[#MOCK.calls + 1] = "load:" .. id end,
  GetItemCount = function(id) local n = 0; for _, b in pairs(MOCK.bags) do for _, s in pairs(b) do if s.id == id then n = n + s.count end end end return n end,
}

C_Container = {
  UseContainerItem = function(bag, slot) MOCK.used = { bag, slot } end,
  GetContainerNumSlots = function(bag) return MOCK.bags[bag] and 16 or 0 end,
  GetContainerItemInfo = function(bag, slot)
    local s = MOCK.bags[bag] and MOCK.bags[bag][slot]
    if s then return { itemID = s.id, stackCount = s.count, isBound = s.bound, hyperlink = s.link } end
  end,
}

C_AuctionHouse = {
  ReplicateItems = function() MOCK.calls[#MOCK.calls + 1] = "replicate" end,
  GetNumReplicateItems = function() return #MOCK.replicate end,
  GetReplicateItemInfo = function(i)
    local a = MOCK.replicate[i + 1]
    return a.name, "tex", a.count, 1, true, 1, 0, 0, 0, a.buyout, 0, false, nil, "x", "x", 0, a.id, true
  end,
  GetReplicateItemLink = function(i)
    local a = MOCK.replicate[i + 1]
    return a and a.link
  end,
  MakeItemKey = function(id, lvl, suffix) return { itemID = id, itemLevel = lvl or 0, itemSuffix = suffix or 0, battlePetSpeciesID = 0 } end,
  SendSearchQuery = function(key) MOCK.calls[#MOCK.calls + 1] = "search:" .. key.itemID end,
  SendSellSearchQuery = function(key)
    assert(key.itemLevel == 0 and key.itemSuffix == 0, "item level and suffix must be cleared")
    MOCK.calls[#MOCK.calls + 1] = "sellsearch:" .. key.itemID
  end,
  GetNumCommoditySearchResults = function(id) return #(MOCK.commodity[id] or {}) end,
  GetCommoditySearchResultInfo = function(id, i) return MOCK.commodity[id][i] end,
  GetNumItemSearchResults = function(key) return #(MOCK.itemResults[key.itemID] or {}) end,
  GetItemSearchResultInfo = function(key, i) return MOCK.itemResults[key.itemID][i] end,
  HasFullItemSearchResults = function() return not MOCK.nextPage end,
  RequestMoreItemSearchResults = function(key) MOCK.calls[#MOCK.calls + 1] = "more:" .. key.itemID; return false end,
  StartCommoditiesPurchase = function(id, q) MOCK.calls[#MOCK.calls + 1] = "start:" .. id .. "x" .. q end,
  ConfirmCommoditiesPurchase = function(id, q) MOCK.calls[#MOCK.calls + 1] = "confirm:" .. id .. "x" .. q end,
  CancelCommoditiesPurchase = function() MOCK.calls[#MOCK.calls + 1] = "cancel" end,
  PostItem = function() return MOCK.needsConfirm or false end,
  ConfirmPostItem = function() end,
  PostCommodity = function() return false end,
  ConfirmPostCommodity = function() end,
  PlaceBid = function(aid, amt) MOCK.calls[#MOCK.calls + 1] = "bid:" .. aid .. "@" .. amt end,
}

-- merchant: MOCK.merchant = { {id, price, stack} }
function GetMerchantNumItems() return #MOCK.merchant end
function GetMerchantItemID(i) return MOCK.merchant[i].id end
C_MerchantFrame = { GetItemInfo = function(i) local m = MOCK.merchant[i]; return { name = "n", price = m.price, stackCount = m.stack or 1, numAvailable = -1, hasExtendedCost = false } end }
function GetMerchantItemMaxStack() return 20 end
function BuyMerchantItem(i, q) MOCK.calls[#MOCK.calls + 1] = "vbuy:" .. MOCK.merchant[i].id .. "x" .. (q or 1) end

function BuybackItem(slot) MOCK.calls[#MOCK.calls + 1] = "buyback:" .. slot end
function GetBuybackItemInfo(slot) local b = MOCK.buyback[slot]; return "n", "t", b.price, b.count end
function GetBuybackItemLink(slot) return MOCK.buyback[slot].link end

-- mail: MOCK.inbox = { {invoice={...}, daysLeft=, item={id,count}} }
function GetInboxNumItems() return #MOCK.inbox end
function GetInboxInvoiceInfo(i) local m = MOCK.inbox[i]; if m and m.invoice then return unpack(m.invoice) end end
function GetInboxHeaderInfo(i) local m = MOCK.inbox[i]; return nil, nil, "Auction House", m.subject or "subj", m.money or 0, 0, m.daysLeft, 1, false, false, false, m.canReply or false end
AUCTION_EXPIRED_MAIL_SUBJECT = "Auction expired: %s"
AUCTION_REMOVED_MAIL_SUBJECT = "Auction canceled: %s"
function GetInboxItem(i, n) local m = MOCK.inbox[i]; if m.item and (n or 1) == 1 then return "n", m.item[1], "t", m.item[2] end end
function GetInboxItemLink(i, n)
  local m = MOCK.inbox[i]
  if not m.item or m.unloaded then return end
  local it = MOCK.items[m.item[1]]
  return m.link or "|cffffffff|Hitem:" .. m.item[1] .. "|h[" .. (it and it.name or "?") .. "]|h|r"
end
function TakeInboxMoney(i) table.remove(MOCK.inbox, i) end
function TakeInboxItem(i) end
function AutoLootMailItem(i) table.remove(MOCK.inbox, i) end
function DeleteInboxItem(i) table.remove(MOCK.inbox, i) end

-- trade skills (modern API)
C_TradeSkillUI = {
  GetAllRecipeIDs = function() return MOCK.recipeIDs or {} end,
  GetBaseProfessionInfo = function() return { professionName = "Tailoring" } end,
  GetRecipeInfo = function(id) return { learned = true, name = MOCK.recipeDefs[id].name } end,
  GetRecipeSchematic = function(id) return MOCK.recipeDefs[id].schematic end,
}

-- ---------------------------------------------------------------- frames
local FrameMT = {}
local function newObj(kind)
  local o = { _kind = kind, _scripts = {}, _shown = true, _text = "", _h = 400, _w = 700, _checked = false }
  return setmetatable(o, FrameMT)
end
local methods = {
  RegisterEvent = function(self, e)
    -- the real modern client throws on events it doesn't know (e.g. Classic's CRAFT_SHOW)
    if MOCK.invalidEvents[e] then error("Attempt to register unknown event \"" .. e .. "\"", 2) end
    MOCK.events[e] = MOCK.events[e] or {}; table.insert(MOCK.events[e], self)
  end,
  SetScript = function(self, k, fn) self._scripts[k] = fn end,
  GetScript = function(self, k) return self._scripts[k] end,
  HookScript = function(self, k, fn) local o = self._scripts[k]; self._scripts[k] = function(...) if o then o(...) end fn(...) end end,
  CreateFontString = function() return newObj("FontString") end,
  CreateTexture = function() return newObj("Texture") end,
  CreateLine = function() return newObj("Line") end,
  SetText = function(self, t) self._text = t end,
  GetText = function(self) return self._text end,
  Show = function(self) self._shown = true; if self._scripts.OnShow then self._scripts.OnShow(self) end end,
  Hide = function(self) self._shown = false end,
  SetShown = function(self, v) if v then self:Show() else self:Hide() end end,
  IsShown = function(self) return self._shown end,
  GetHeight = function(self) return self._h end,
  GetWidth = function(self) return self._w end,
  SetChecked = function(self, v) self._checked = v end,
  GetChecked = function(self) return self._checked end,
  GetID = function(self) return self._id or 1 end,
  GetOwner = function(self) return self._owner end,
  AddLine = function(self, t) self._lines = self._lines or {}; table.insert(self._lines, t) end,
  AddDoubleLine = function(self, a, b) self._lines = self._lines or {}; table.insert(self._lines, tostring(a) .. " = " .. tostring(b)) end,
  Click = function(self, mouse) if self._scripts.OnClick then self._scripts.OnClick(self, mouse or "LeftButton") end end,
}
-- child frames/regions that real templates may or may not create: absent unless set
local childKeys = { Inset = true, CloseButton = true, PortraitContainer = true, TitleText = true, NineSlice = true,
  TitleContainer = true, Text = true, Bg = true, BrowseResultsFrame = true, ItemList = true, Background = true, Left = true, Right = true, Middle = true, ScrollUpButton = true, ScrollDownButton = true }
FrameMT.__index = function(t, k)
  if methods[k] then return methods[k] end
  if childKeys[k] then return nil end
  if type(k) == "string" and k:match("^%u") then return function() end end
  return nil
end
function CreateFrame(kind, name, parent, template)
  local f = newObj(kind)
  if parent and type(parent) == "table" and parent._scripts then
    parent._children = parent._children or {}
    table.insert(parent._children, f)
    -- like Blizzard's AH tab template: registers itself in the parent's Tabs list
    if template == "AuctionHouseFrameTabTemplate" and parent.Tabs then table.insert(parent.Tabs, f) end
  end
  f._template = template
  if template and template:find("BasicFrameTemplate") then f.TitleText = newObj("FontString") end
  if template == "PortraitFrameTemplate" then f.CloseButton = newObj("Button") end
  if template == "UIPanelScrollBarTemplate" then
    f._min, f._max, f._value = 0, 0, 0
    f.SetMinMaxValues = function(self, a, b) self._min, self._max = a, b end
    f.SetValue = function(self, v) self._value = v; if self._scripts.OnValueChanged then self._scripts.OnValueChanged(self, v) end end
    f.GetValue = function(self) return self._value end
  end
  if name then _G[name] = f end
  return f
end
UIParent = newObj("Frame")
GameTooltip = newObj("GameTooltip")
ItemRefTooltip = newObj("GameTooltip")
MainMenuBarBackpackButton = newObj("Button")
ChatFontNormal = {}
TooltipDataProcessor = {
  AddTooltipPostCall = function(_, fn) MOCK.tooltipFn = fn end,
  AddLinePreCall = function(lineType, fn) MOCK.linePre = MOCK.linePre or {}; MOCK.linePre[lineType] = fn end,
}

function MOCK.fire(event, ...)
  for _, f in ipairs(MOCK.events[event] or {}) do f._scripts.OnEvent(f, event, ...) end
end

-- templates the modern client has (C_XMLUtil.GetTemplateInfo)
MOCK.templates = { PortraitFrameTemplate = true, PanelTopTabButtonTemplate = true, InsetFrameTemplate = true,
  UIPanelScrollBarTemplate = true, UIPanelButtonTemplate = true, UICheckButtonTemplate = true, InputBoxTemplate = true,
  BasicFrameTemplateWithInset = true, AuctionHouseFrameTabTemplate = true }
C_XMLUtil = { GetTemplateInfo = function(t) return MOCK.templates[t] and { type = "Frame" } or nil end }
C_Texture = { GetAtlasInfo = function(a) return nil end }
function PanelTemplates_TabResize() end
function GetBuildInfo() return "1.60.1", "70790", "Nov 3 2026", 16001 end
function GetCursorPosition() return 100, 100 end
Minimap = newObj("Minimap")
function PanelTemplates_SelectTab(t) t._selected = true end
function PanelTemplates_DeselectTab(t) t._selected = false end
function PanelTemplates_TabResize() end
methods.IsObjectType = function(self, k) return self._kind == k end
methods.GetPoint = function(self) return self._point and unpack(self._point) end
methods.SetPoint = function(self, ...) self._point = { ... } end
methods.ClearAllPoints = function(self) self._point = nil end
function MOCK.makeAH()
  AuctionHouseFrame = newObj("Frame")
  local buy, sell = newObj("Button"), newObj("Button")
  buy:SetScript("OnClick", function() MOCK.ahMode = "buy" end)
  AuctionHouseFrame.Tabs = { buy, sell }
  return AuctionHouseFrame
end

methods.GetChildren = function(self) return unpack(self._children or {}) end
methods.GetTop = function(self) return self._geom and self._geom.top end
methods.GetBottom = function(self) return self._geom and self._geom.bottom end
methods.GetRight = function(self) return self._geom and self._geom.right end
methods.GetLeft = function(self) return self._geom and self._geom.left end
methods.GetFrameLevel = function(self) return self._level or 5 end
methods.SetFrameLevel = function(self, l) self._level = l end
function MOCK.makeAH()
  AuctionHouseFrame = CreateFrame("Frame", nil, UIParent)
  AuctionHouseFrame.SetDisplayMode = function(self, mode) MOCK.ahMode = mode end
  AuctionHouseFrame._geom = { top = 700, bottom = 100, right = 900 }
  AuctionHouseFrame.Tabs = {}
  local function tab(parent, right, onClick)
    local t = CreateFrame("Button", nil, parent)
    t._geom = { top = 102, bottom = 70, right = right, left = right - 92 }
    t:SetScript("OnClick", onClick)
    return t
  end
  local buy = tab(AuctionHouseFrame, 120, function() MOCK.ahMode = "buy" end)
  local sell = tab(AuctionHouseFrame, 220)
  local auctions = tab(AuctionHouseFrame, 320)
  AuctionHouseFrame.Tabs = { buy, sell, auctions }
  -- Auctionator: tabs inside a container, not in .Tabs
  local container = CreateFrame("Frame", nil, AuctionHouseFrame)
  local shop = tab(container, 420, function() MOCK.ahMode = "auctionator" end)
  local last = tab(container, 720)
  MOCK.auctionatorShop, MOCK.auctionatorLast = shop, last
  -- a big content panel that is NOT a tab
  local panel = CreateFrame("Button", nil, AuctionHouseFrame); panel._geom = { top = 650, bottom = 120, right = 880 }
  return AuctionHouseFrame
end
