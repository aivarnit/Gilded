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
-- Mails have no unique id. Each booked mail leaves a mark: a fingerprint and the time it was sent.
-- Every look at the inbox pairs mails with marks one to one, so a mail is never booked twice,
-- but two identical sales are two mails and need two marks.
local SAME = 300         -- the same mail's sent time, worked out twice, lands this close together
local SAME_OPEN = 3600   -- a mail still in the open inbox can drift more: the game may not refresh its days left

local function fingerprint(kind, itemName, player, amount, count)
  return table.concat({ kind, itemName or "", player or "", amount or 0, count or 0 }, "|")
end

-- AH mail stays 30 days; daysLeft counts down from that.
local function sentTime(daysLeft)
  if not daysLeft then return time() end
  return math.floor(time() - (30 - daysLeft) * 86400)
end

local function readInvoice(index)
  local invoiceType, itemName, player, bid, buyout, deposit, consignment, _, _, count = GetInboxInvoiceInfo(index)
  if invoiceType ~= "seller" and invoiceType ~= "buyer" then return end
  local _, _, _, _, _, _, daysLeft = GetInboxHeaderInfo(index)
  local price = (bid and bid > 0) and bid or buyout or 0
  local m = { name = itemName, sent = sentTime(daysLeft), count = (count and count > 0) and count or 1 }
  if invoiceType == "seller" then
    m.kind, m.amount = "ahsale", price - (consignment or 0) -- what you actually earned (deposit is just returned)
  else
    m.kind, m.amount = "ahbuy", price
    if GetInboxItem then
      local _, id, _, n = GetInboxItem(index, 1)
      m.item = id
      if n and n > 0 then m.count = n end
    end
  end
  m.item = m.item or G.IDFromName(itemName) or itemName
  m.fp = fingerprint(m.kind, itemName, player, m.amount, m.count)
  return m
end

-- present[fp][i] = true: the mail behind mark i was in the inbox at the last look. Once a mail is
-- gone (looted), its mark only covers SAME seconds, so the next identical sale counts.
local present = {}

-- Pair the mails of one fingerprint with its marks; the ones left over are new.
local function pair(mails, marks, was)
  table.sort(mails, function(a, b) return a.sent < b.sent end)
  local used = {}
  local function pass(window, openOnly)
    for _, m in ipairs(mails) do
      if not m.mark then
        for i, t in ipairs(marks) do
          if not used[i] and (not openOnly or was[i]) and math.abs(t - m.sent) <= window then
            m.mark, used[i] = i, true
            break
          end
        end
      end
    end
  end
  pass(SAME)
  pass(SAME_OPEN, true)
  return used
end

function L:ScanInbox()
  if not GetInboxNumItems or not GetInboxInvoiceInfo then return end
  local shown, total = GetInboxNumItems()
  local all, byPrint = {}, {}
  for i = 1, shown or 0 do
    local ok, m = pcall(readInvoice, i)
    if ok and m then
      all[#all + 1] = m
      byPrint[m.fp] = byPrint[m.fp] or {}
      table.insert(byPrint[m.fp], m)
    end
  end
  G.db.ledgerSeen = G.db.ledgerSeen or {}
  local seen, now = G.db.ledgerSeen, {}
  for fp, mails in pairs(byPrint) do
    seen[fp] = seen[fp] or {}
    now[fp] = pair(mails, seen[fp], present[fp] or {})
    for _, m in ipairs(mails) do
      if not m.mark then
        table.insert(seen[fp], m.sent)
        now[fp][#seen[fp]] = true
      end
    end
  end
  -- a full mailbox shows only part of the mail: what isn't shown may still be there
  if total and total > (shown or 0) then
    for fp, was in pairs(present) do
      now[fp] = now[fp] or {}
      for i in pairs(was) do now[fp][i] = true end
    end
  end
  present = now
  for _, m in ipairs(all) do
    if not m.mark then self:Add(m.kind, m.item, m.count, m.amount, "mail", m.sent, m.name) end
  end
end

G:On("MAIL_INBOX_UPDATE", function() L:ScanInbox() end)

-- Book the mail right before another addon (or you) takes or deletes it.
local function prehook(fname)
  local orig = _G[fname]
  if type(orig) ~= "function" then return end
  _G[fname] = function(...)
    pcall(L.ScanInbox, L)
    return orig(...)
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
