-- Gilded: ledger of everything bought and sold (auction house mail invoices + merchant).
-- kinds: ahsale, ahbuy, vsale, vbuy
local _, G = ...
G = G or _G.Gilded
local L = {}
G.Ledger = L

L.KIND_LABEL = { ahsale = "AH sale", ahbuy = "AH buy", vsale = "Vendor sale", vbuy = "Vendor buy" }
L.INCOME = { ahsale = true, vsale = true }

function L:Add(kind, item, qty, amount, src, when, name)
  local itemID = type(item) == "number" and item or nil
  local e = {
    t = when or time(), kind = kind, item = itemID,
    name = name or (itemID and select(2, G.ItemName(itemID))) or (type(item) == "string" and item) or nil,
    qty = qty or 1, amount = math.floor((amount or 0) + 0.5), char = G.CharKey(), src = src,
  }
  table.insert(G.db.ledger, e)
  G:Fire("LEDGER_UPDATED")
  return e
end

-- ---------------------------------------------------------------- mail invoices
-- Mails have no unique id, so we fingerprint them and skip ones we have already booked.
local function fingerprint(kind, itemName, player, amount, count)
  return table.concat({ kind, itemName or "", player or "", amount or 0, count or 0 }, "|")
end

local function alreadyBooked(fp, sentAt)
  local list = G.db.ledgerSeen and G.db.ledgerSeen[fp]
  if not list then return false end
  for _, t in ipairs(list) do
    if math.abs(t - sentAt) <= 3600 then return true end
  end
  return false
end

local function markBooked(fp, sentAt)
  G.db.ledgerSeen = G.db.ledgerSeen or {}
  local list = G.db.ledgerSeen[fp]
  if not list then list = {}; G.db.ledgerSeen[fp] = list end
  list[#list + 1] = sentAt
end

-- AH mail stays 30 days; daysLeft counts down from that.
local function sentTime(daysLeft)
  if not daysLeft then return time() end
  return math.floor(time() - (30 - daysLeft) * 86400)
end

function L:ProcessMail(index)
  if not index or not GetInboxInvoiceInfo then return end
  local invoiceType, itemName, player, bid, buyout, deposit, consignment, _, _, count = GetInboxInvoiceInfo(index)
  if not invoiceType or (invoiceType ~= "seller" and invoiceType ~= "buyer") then return end
  local _, _, _, _, _, _, daysLeft = GetInboxHeaderInfo(index)
  local sent = sentTime(daysLeft)
  local price = (bid and bid > 0) and bid or buyout or 0
  count = (count and count > 0) and count or 1

  if invoiceType == "seller" then
    local net = price - (consignment or 0) -- what you actually earned (deposit is just returned)
    local fp = fingerprint("ahsale", itemName, player, net, count)
    if alreadyBooked(fp, sent) then return end
    markBooked(fp, sent)
    self:Add("ahsale", G.IDFromName(itemName) or itemName, count, net, "mail", sent, itemName)
  else
    local itemID
    if GetInboxItem then
      local _, id, _, n = GetInboxItem(index, 1)
      itemID = id
      if n and n > 0 then count = n end
    end
    itemID = itemID or G.IDFromName(itemName)
    local fp = fingerprint("ahbuy", itemName, player, price, count)
    if alreadyBooked(fp, sent) then return end
    markBooked(fp, sent)
    self:Add("ahbuy", itemID or itemName, count, price, "mail", sent, itemName)
  end
end

function L:ScanInbox()
  if not GetInboxNumItems then return end
  for i = 1, GetInboxNumItems() do pcall(self.ProcessMail, self, i) end
end

G:On("MAIL_INBOX_UPDATE", function() L:ScanInbox() end)

-- Book a mail right before another addon (or you) takes or deletes it.
local function prehook(fname)
  local orig = _G[fname]
  if type(orig) ~= "function" then return end
  _G[fname] = function(index, ...)
    pcall(L.ProcessMail, L, index)
    return orig(index, ...)
  end
end
for _, f in ipairs({ "TakeInboxMoney", "TakeInboxItem", "AutoLootMailItem", "DeleteInboxItem" }) do prehook(f) end

-- Drop dedupe marks older than 31 days (mail can't be older than 30).
G:Listen("DB_READY", function()
  local cutoff = time() - 31 * 86400
  for fp, list in pairs(G.db.ledgerSeen or {}) do
    for i = #list, 1, -1 do if list[i] < cutoff then table.remove(list, i) end end
    if #list == 0 then G.db.ledgerSeen[fp] = nil end
  end
end)

-- ---------------------------------------------------------------- reports
-- filter: "all" | "ah" | "vendor"; since: unix time or nil
function L:Entries(filter, since, charOnly)
  local out, me = {}, G.CharKey()
  for _, e in ipairs(G.db.ledger) do
    local ok = (not since or e.t >= since) and (not charOnly or e.char == me)
    if ok and filter == "ah" then ok = e.kind == "ahsale" or e.kind == "ahbuy" end
    if ok and filter == "vendor" then ok = e.kind == "vsale" or e.kind == "vbuy" end
    if ok then out[#out + 1] = e end
  end
  table.sort(out, function(a, b) return a.t > b.t end)
  return out
end

function L:Totals(since, filter, charOnly)
  local income, spent = 0, 0
  for _, e in ipairs(self:Entries(filter or "all", since, charOnly)) do
    if L.INCOME[e.kind] then income = income + e.amount else spent = spent + e.amount end
  end
  return income, spent, income - spent
end

-- Per-item profit: what you sold an item for vs what you paid for it.
function L:ByItem(since)
  local by = {}
  for _, e in ipairs(self:Entries("all", since)) do
    local key = e.item or e.name or "?"
    local row = by[key]
    if not row then row = { item = e.item, name = e.name, sold = 0, soldQty = 0, bought = 0, boughtQty = 0 }; by[key] = row end
    if L.INCOME[e.kind] then row.sold = row.sold + e.amount; row.soldQty = row.soldQty + e.qty
    else row.bought = row.bought + e.amount; row.boughtQty = row.boughtQty + e.qty end
  end
  local list = {}
  for _, row in pairs(by) do row.profit = row.sold - row.bought; list[#list + 1] = row end
  table.sort(list, function(a, b) return a.profit > b.profit end)
  return list
end

-- CSV export text (for a spreadsheet)
function L:CSV()
  local lines = { "date,character,type,item,quantity,amount_copper" }
  for _, e in ipairs(self:Entries("all")) do
    local name = (e.name or tostring(e.item or "")):gsub('"', "'")
    local sign = L.INCOME[e.kind] and 1 or -1
    lines[#lines + 1] = ('%s,%s,%s,"%s",%d,%d'):format(date("%Y-%m-%d %H:%M", e.t), e.char or "", L.KIND_LABEL[e.kind] or e.kind, name, e.qty or 1, sign * (e.amount or 0))
  end
  return table.concat(lines, "\n")
end
