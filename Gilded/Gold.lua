-- Book money at its source. PLAYER_MONEY also fires for mail, auctions,
-- deposits, repairs and bank moves, so a positive balance change is not loot.
local _, G = ...
local L = G.Ledger
local started = time()
local labels = { loot = "Loot", split = "Loot share", quest = "Quest",
  tradein = "Trade in", tradeout = "Trade out", barter = "Exchange" }
for kind, label in pairs(labels) do L.KIND_LABEL[kind] = label end
L.INCOME.loot, L.INCOME.split, L.INCOME.quest, L.INCOME.tradein = true, true, true, true

local function escape(s)
  return (s:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

-- Match the client's localized personal-loot template. Capture only the
-- player's share, never a guild deposit or the other player's loot.
local function personal(message, fmt)
  if not fmt then return end
  local a, b = fmt:find("%%1?%$?s")
  if not a then return end
  local tail = fmt:sub(b + 1):match("^([^%%]*)")
  local pattern = "^" .. escape(fmt:sub(1, a - 1)) .. (tail == "" and "(.+)" or "(.-)" .. escape(tail))
  return message:match(pattern)
end

local function coins(s, format, icon)
  local texture = s:match("(%d+)%s*|T[^|]-" .. icon .. "Icon")
  if texture then return tonumber(texture) end
  local suffix = format:match("%%[%d%$]*d(.*)")
  if not suffix or suffix == "" then return 0 end
  return tonumber(s:match("(%d+)" .. escape(suffix))) or 0
end

local seenLines = {}
G:On("CHAT_MSG_MONEY", function(message, ...)
  if not G.db or not message then return end
  local line = select(10, ...) -- chat line ID is the 11th event argument
  if type(line) == "number" and line > 0 and seenLines[line % 128] == line then return end
  local part = personal(message, LOOT_MONEY_SPLIT_GUILD) or personal(message, LOOT_MONEY_SPLIT or "Your share of the loot is %s.")
  local split = part ~= nil
  part = part or personal(message, YOU_LOOT_MONEY_GUILD) or personal(message, YOU_LOOT_MONEY or "You loot %s")
  if not part then return end
  part = part:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("(%d),(%d%d%d)", "%1%2")
  local amount = coins(part, GOLD_AMOUNT or "%d Gold", "Gold") * 10000
               + coins(part, SILVER_AMOUNT or "%d Silver", "Silver") * 100
               + coins(part, COPPER_AMOUNT or "%d Copper", "Copper")
  if amount <= 0 then return end
  if type(line) == "number" and line > 0 then seenLines[line % 128] = line end
  L:Add(split and "split" or "loot", nil, 1, amount, "raw", nil, split and "Group loot share" or "Looted coins")
end)

G:On("QUEST_TURNED_IN", function(id, _, money)
  if not G.db or not money or money <= 0 then return end
  local title = C_QuestLog and C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID(id)
  L:Add("quest", nil, 1, money, "raw", nil, title or ("Quest #" .. id), { questID = id })
end)

-- Snapshot the exchange while the window is populated. Slot 7 is the
-- enchantment slot and never transfers ownership.
local function items(info, link)
  local list = {}
  if not info then return list end
  for slot = 1, 6 do
    local name, _, count = info(slot)
    local value = link and link(slot)
    if name or value then
      list[#list+1] = { item = value and G.KeyFromLink(value), qty = math.max(1, count or 1),
        name = (value and value:match("|h%[(.-)%]|h")) or name or "Item" }
    end
  end
  return list
end

local trade
G:On("TRADE_SHOW", function()
  trade = { partner = (GetUnitName and GetUnitName("NPC", true)) or UnitName("NPC") or "Unknown player" }
end)
G:On("TRADE_ACCEPT_UPDATE", function(player, target)
  if not trade or trade.closed then return end
  if player == 0 and target == 0 then trade.offer = nil; return end
  trade.offer = {
    partner = (GetUnitName and GetUnitName("NPC", true)) or trade.partner,
    paid = GetPlayerTradeMoney() or 0, received = GetTargetTradeMoney() or 0,
    given = items(GetTradePlayerItemInfo, GetTradePlayerItemLink),
    taken = items(GetTradeTargetItemInfo, GetTradeTargetItemLink),
  }
end)
G:On("TRADE_REQUEST_CANCEL", function() trade = nil end)
G:On("TRADE_CLOSED", function()
  local closing = trade
  if not closing or closing.closed then return end
  closing.closed = true
  -- The success message can arrive after the window closes.
  C_Timer.After(3, function() if trade == closing then trade = nil end end)
end)

local function result(code, message)
  local msg = message or code
  if not trade then return end
  if ERR_TRADE_CANCELLED and msg == ERR_TRADE_CANCELLED then trade = nil; return end
  if not ERR_TRADE_COMPLETE or msg ~= ERR_TRADE_COMPLETE then return end
  local t = trade.offer
  trade = nil
  if not t or not G.db then return end
  local net = t.received - t.paid
  if t.received == 0 and t.paid == 0 and #t.given + #t.taken == 0 then return end
  local kind = net > 0 and "tradein" or (net < 0 and "tradeout" or "barter")
  -- Attribute gold only when a single item stack was exchanged for cash.
  -- Never assign a guessed price to one item out of a bundle.
  local single
  if net > 0 and #t.given == 1 and #t.taken == 0 then single = t.given[1] end
  if net < 0 and #t.taken == 1 and #t.given == 0 then single = t.taken[1] end
  L:Add(kind, single and single.item, single and single.qty or 1, math.abs(net), "trade", nil,
    single and single.name or t.partner, { trade = t, pricedItem = single ~= nil })
end
G:On("UI_INFO_MESSAGE", result)
G:On("UI_ERROR_MESSAGE", result)

function L:TradeItems(list)
  local parts = {}
  for _, item in ipairs(list) do parts[#parts + 1] = item.qty .. "x " .. item.name end
  return table.concat(parts, ", ")
end

function L:GoldSession()
  local loot, quests = 0, 0
  local me = G.CharKey()
  for _, e in ipairs(G.db.ledger) do
    if e.src == "raw" and e.char == me and e.t >= started then
      if e.kind == "quest" then quests = quests + e.amount else loot = loot + e.amount end
    end
  end
  local elapsed = time() - started
  local rate = elapsed >= 60 and G.Money((loot + quests) * 3600 / elapsed) or "wait one minute"
  G:Print("Since login or reload: loot " .. G.Money(loot) .. ", quests " .. G.Money(quests)
    .. ", raw gold " .. G.Money(loot + quests) .. ", per hour " .. rate)
end
