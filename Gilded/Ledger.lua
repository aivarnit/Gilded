-- Gilded: ledger of everything bought and sold (auction house mail invoices + merchant).
-- kinds: ahsale, ahbuy, vsale, vbuy, ahdeposit (a deposit lost on a listing that didn't sell)
local _, G = ...
G = G or _G.Gilded
local L = {}
G.Ledger = L

L.KIND_LABEL = { ahsale = "AH sale", ahbuy = "AH buy", vsale = "Vendor sale", vbuy = "Vendor buy", ahdeposit = "Lost deposit" }
L.INCOME = { ahsale = true, vsale = true }

-- extra: more fields for the entry, e.g. { cut = the auction house's share }
function L:Add(kind, item, qty, amount, src, when, name, extra)
  local itemID = type(item) == "number" and item or nil
  local e = {
    t = when or time(), kind = kind, item = itemID,
    name = name or (itemID and select(2, G.ItemName(itemID))) or (type(item) == "string" and item) or nil,
    qty = qty or 1, amount = math.floor((amount or 0) + 0.5), char = G.CharKey(), src = src,
  }
  for k, v in pairs(extra or {}) do e[k] = v end
  table.insert(G.db.ledger, e)
  G:Fire("LEDGER_UPDATED")
  return e
end

-- ---------------------------------------------------------------- listings and their deposits
-- The game takes the deposit when you list something and only gives it back if it sells. The mail
-- for an unsold listing doesn't say what the deposit was, so every listing is noted when it's made.
-- G.db.posts = { { t, key, name, qty, left = not sold or returned yet, deposit, price = each, ends, char } }
local HOURS = { 2, 8, 24 }
local posting -- sent to the auction house, no answer yet

local function linkName(link)
  local name = link and link:match("|h%[(.-)%]|h")
  if name and name ~= "" then return name end
end

local function notePost(loc, duration, qty, price, commodity)
  local link = C_Item.GetItemLink(loc)
  local key = G.KeyFromLink(link)
  posting = nil
  if not key then return end
  local AH, ok, deposit = C_AuctionHouse, nil, nil
  if commodity then ok, deposit = pcall(AH.CalculateCommodityDeposit, G.BaseID(key), duration, qty)
  else ok, deposit = pcall(AH.CalculateItemDeposit, loc, duration, qty) end
  posting = { t = time(), key = key, name = linkName(link) or select(2, G.ItemName(key)), qty = qty, left = qty,
              deposit = ok and deposit or nil, price = price, ends = time() + (HOURS[duration] or 24) * 3600, char = G.CharKey() }
end
-- Hooks, so listings made in Blizzard's window or another addon count too.
if hooksecurefunc and C_AuctionHouse then
  for _, f in ipairs({ "PostItem", "ConfirmPostItem" }) do
    if C_AuctionHouse[f] then
      hooksecurefunc(C_AuctionHouse, f, function(loc, duration, qty, bid, buyout) pcall(notePost, loc, duration, qty, buyout or bid) end)
    end
  end
  for _, f in ipairs({ "PostCommodity", "ConfirmPostCommodity" }) do
    if C_AuctionHouse[f] then
      hooksecurefunc(C_AuctionHouse, f, function(loc, duration, qty, unit) pcall(notePost, loc, duration, qty, unit, true) end)
    end
  end
end
G:On("AUCTION_HOUSE_AUCTION_CREATED", function()
  local p = posting
  posting = nil
  if not p or time() - p.t > 10 then return end
  table.insert(G.db.posts, p)
  G.Lister:NoteListed(p.key, p.qty)
  G:Fire("LEDGER_UPDATED")
end)
local function refused() posting = nil end
G:On("AUCTION_HOUSE_SHOW_ERROR", refused)
G:On("AUCTION_HOUSE_POST_ERROR", refused)

-- Two names of the same item, where one may lack its "of the ..." part.
local function sameItem(a, b)
  a, b = a:lower(), b:lower()
  return a == b or a:sub(1, #b + 1) == b .. " " or b:sub(1, #a + 1) == a .. " "
end

-- The listing a mail is about, or nil if Gilded didn't see it being made.
local function findPost(m)
  local best, bestScore
  -- for a mail that left out the "of the ..." part: the names it could mean, and those the price fits
  local maybe, fits = {}, {}
  for _, p in ipairs(G.db.posts) do
    if p.char == G.CharKey() and p.left > 0 and p.t <= m.sent + 300 and p.name and m.name then
      local exact = p.name:lower() == m.name:lower()
      local priced = m.gross and p.price and math.abs(p.price * m.count - m.gross) < 1
      if exact or (type(m.item) == "number" and G.BaseID(p.key) == G.BaseID(m.item) and sameItem(p.name, m.name)) then
        local score = 0 -- lower is better
        if not exact then
          score = 1e9
          maybe[p.name] = true
          if priced then fits[p.name] = true end
        end
        if m.kind == "ahsale" then
          if not priced then score = score + 2e8 end
          if m.deposit and p.deposit and math.abs(p.deposit * m.count / p.qty - m.deposit) >= 1 then score = score + 1e8 end
          score = score + (p.t - m.sent) / 1e3 -- then the oldest
        else
          if p.left ~= m.count then score = score + 2e8 end
          if m.src == "expired" then score = score + math.abs(p.ends - m.sent)
          else score = score + (p.ends < m.sent and 1e8 or 0) + (p.t - m.sent) / 1e3 end
        end
        if not best or score < bestScore then best, bestScore = p, score end
      end
    end
  end
  if best and best.name:lower() ~= m.name:lower() then
    local names = next(fits) and fits or maybe
    if next(names, (next(names))) then return nil end -- several could be meant: don't guess
  end
  return best
end

-- Take what sold or came back off the noted listings. Returns the deposit that belonged to it,
-- or nil if any of it is unknown.
local function closePosts(m)
  local need, deposit = m.count, 0
  while need > 0 do
    local p = findPost(m)
    if not p then return nil end
    if m.name:lower() ~= p.name:lower() or G.Suffix(p.key) ~= 0 then m.name, m.item = p.name, p.key end
    local n = math.min(need, p.left)
    deposit = deposit and p.deposit and deposit + p.deposit * n / p.qty
    p.left, need = p.left - n, need - n
    if p.left <= 0 then
      for i, q in ipairs(G.db.posts) do if q == p then table.remove(G.db.posts, i) break end end
    end
  end
  return deposit or nil
end

-- ---------------------------------------------------------------- mail invoices
-- Mails have no unique id. Each booked mail leaves a mark: a fingerprint and the time it was sent.
-- Every look at the inbox pairs mails with marks one to one, so a mail is never booked twice,
-- but two identical sales are two mails and need two marks.
local SAME = 300         -- the same mail's sent time, worked out twice, lands this close together
local SAME_HIDDEN = 3600 -- a mail that may be waiting behind a full mailbox

-- The other player's name isn't part of the fingerprint: the game often leaves it out until it has
-- looked the name up. The marks keep it: { t = sent, p = name or "" }.
local function fingerprint(kind, itemName, amount, count)
  return table.concat({ kind, itemName or "", amount or 0, count or 0 }, "|")
end
local function playerName(name)
  if not name or name == UNKNOWNOBJECT or name == "Unknown" then return "" end
  return name
end

-- AH mail stays 30 days; daysLeft counts down from that.
local function sentTime(daysLeft)
  if not daysLeft then return time() end
  return math.floor(time() - (30 - daysLeft) * 86400)
end

-- "Auction expired: %s" in the game's language -> a pattern that finds the item's name
local function subjectPattern(text)
  if type(text) ~= "string" or not text:find("%%s") then return end
  return "^" .. text:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1"):gsub("%%s", "(.+)", 1) .. "$"
end
local UNSOLD = { expired = subjectPattern(AUCTION_EXPIRED_MAIL_SUBJECT), cancelled = subjectPattern(AUCTION_REMOVED_MAIL_SUBJECT) }

-- The attached item: key, how many, full name; wait = the game hasn't loaded its name yet.
local function attachment(index)
  if not GetInboxItem then return end
  local _, id, _, first = GetInboxItem(index, 1)
  if not id then return end
  local count = 0
  for i = 1, ATTACHMENTS_MAX_RECEIVE or 16 do
    local _, other, _, n = GetInboxItem(index, i)
    if other == id then count = count + math.max(n or 1, 1) end
  end
  local link = GetInboxItemLink and GetInboxItemLink(index, 1)
  local name = linkName(link)
  return name and G.KeyFromLink(link) or id, count, name, GetInboxItemLink ~= nil and not name, first
end

-- A listing that came back: no invoice, just the item (and the deposit, should the game return it).
local function readUnsold(index)
  local _, _, _, subject, money, _, daysLeft, _, _, _, _, canReply = GetInboxHeaderInfo(index)
  if not subject or canReply then return end -- players' mail can be answered, the auction house's can't
  for why, pattern in pairs(UNSOLD) do
    if subject:match(pattern) then
      local key, count, name, wait = attachment(index)
      if not key then return end
      return { kind = "ahdeposit", src = why, item = key, count = count, name = name or select(2, G.ItemName(key)), wait = wait,
               refund = money or 0, sent = sentTime(daysLeft), fp = fingerprint("ah" .. why, subject), player = "" }
    end
  end
end

local function readInvoice(index)
  local invoiceType, itemName, player, bid, buyout, deposit, consignment, _, _, etaMin, count = GetInboxInvoiceInfo(index)
  if not invoiceType then return readUnsold(index) end
  if invoiceType ~= "seller" and invoiceType ~= "buyer" then return end
  local _, _, _, _, _, _, daysLeft = GetInboxHeaderInfo(index)
  local price = (bid and bid > 0) and bid or buyout or 0
  local m = { name = itemName, sent = sentTime(daysLeft), count = (count and count > 0) and count or 1 }
  -- 1.12 took the minutes for the count; its marks are still in use, so fingerprints keep doing that
  local printCount = (etaMin and etaMin > 0) and etaMin or 1
  if invoiceType == "seller" then
    m.kind, m.amount = "ahsale", price - (consignment or 0) -- what you actually earned (deposit is just returned)
    m.gross, m.cut, m.deposit = price, consignment or 0, deposit
  else
    m.kind, m.amount = "ahbuy", price
    local key, n, name, wait, first = attachment(index)
    if key then
      m.item, m.count, m.name, m.wait = key, n, name or itemName, wait
      if first and first > 0 then printCount = first end
    end
  end
  m.item = m.item or G.IDFromName(itemName) or itemName
  m.fp = fingerprint(m.kind, itemName, m.amount, printCount)
  m.player = playerName(player)
  return m
end

local function book(m)
  if m.kind == "ahsale" then
    closePosts(m)
    L:Add(m.kind, m.item, m.count, m.amount, "mail", m.sent, m.name, { cut = m.cut })
  elseif m.kind == "ahdeposit" then
    local deposit = closePosts(m)
    G.Lister:NoteReturned(m.item, m.count)
    local lost = deposit and math.max(deposit - m.refund, 0)
    if m.refund > 0 and not deposit then lost = 0 end
    if lost ~= 0 then
      L:Add(m.kind, m.item, m.count, lost or 0, m.src, m.sent, m.name, { unknown = lost == nil or nil })
    end
  else
    L:Add(m.kind, m.item, m.count, m.amount, "mail", m.sent, m.name)
  end
end

-- present[fp][i]: "seen" = the mail behind mark i was in the inbox at the last look, "hidden" = it may
-- still be there behind a full mailbox. Once a mail is gone (looted), its mark only covers SAME
-- seconds, so the next identical sale counts.
local present = {}

-- Pair the mails of one fingerprint with its marks; the ones left over are new.
local function pair(mails, marks, was)
  table.sort(mails, function(a, b) return a.sent < b.sent end)
  local used = {}
  local function pass(fits)
    for _, sameName in ipairs({ true, false }) do -- first those with the same name, then those with one missing
      for _, m in ipairs(mails) do
        for i, k in ipairs(marks) do
          if not m.mark and not used[i] and (k.p == m.player or (not sameName and (k.p == "" or m.player == ""))) and fits(m, k, i) then
            m.mark, used[i] = i, "seen"
            if k.p == "" then k.p = m.player end
          end
        end
      end
    end
  end
  pass(function(m, k) return math.abs(k.t - m.sent) <= SAME end)
  -- the game may show an open inbox, or one opened again later, with its old days left: the mail
  -- then looks sent later than it was
  pass(function(m, k, i) return was[i] == "seen" and m.sent > k.t end)
  pass(function(m, k, i) return was[i] and math.abs(k.t - m.sent) <= SAME_HIDDEN end)
  return used
end

-- taking = the mail about to be emptied: book everything now, even without its full name
function L:ScanInbox(taking)
  if not GetInboxNumItems or not GetInboxInvoiceInfo then return end
  local shown, total = GetInboxNumItems()
  local all, byPrint = {}, {}
  for i = 1, shown or 0 do
    local ok, m = pcall(readInvoice, i)
    if ok and m then
      if taking then m.wait = nil end
      m.index = i
      all[#all + 1] = m
      byPrint[m.fp] = byPrint[m.fp] or {}
      table.insert(byPrint[m.fp], m)
    end
  end
  local seen, now = G.db.mailSeen, {}
  for fp, mails in pairs(byPrint) do
    seen[fp] = seen[fp] or {}
    now[fp] = pair(mails, seen[fp], present[fp] or {})
    for _, m in ipairs(mails) do
      if not m.mark and not m.wait then
        table.insert(seen[fp], { t = m.sent, p = m.player })
        m.newMark = #seen[fp]
        now[fp][m.newMark] = "seen"
      end
    end
  end
  -- a full mailbox shows only part of the mail: what isn't shown may still be there
  if total and total > (shown or 0) then
    for fp, was in pairs(present) do
      now[fp] = now[fp] or {}
      for i in pairs(was) do now[fp][i] = now[fp][i] or "hidden" end
    end
  end
  present = now
  table.sort(all, function(a, b) return a.sent < b.sent end)
  for _, m in ipairs(all) do
    if m.index == taking then present[m.fp][m.mark or m.newMark] = "hidden" end -- gone in a moment
    if not m.mark and not m.wait then book(m) end
  end
end

G:On("MAIL_INBOX_UPDATE", function() L:ScanInbox() end)

-- Book the mail right before another addon (or you) takes or deletes it.
local function prehook(fname)
  local orig = _G[fname]
  if type(orig) ~= "function" then return end
  _G[fname] = function(index, ...)
    pcall(L.ScanInbox, L, index or true)
    return orig(index, ...)
  end
end
for _, f in ipairs({ "TakeInboxMoney", "TakeInboxItem", "AutoLootMailItem", "DeleteInboxItem" }) do prehook(f) end

function L:Remove(entry)
  for i, e in ipairs(G.db.ledger) do
    if e == entry then
      table.remove(G.db.ledger, i)
      G.db.ledgerRemoved = G.db.ledgerRemoved or {} -- kept in the saved file, in case it was a mistake
      table.insert(G.db.ledgerRemoved, e)
      G:Fire("LEDGER_UPDATED")
      return true
    end
  end
end

-- Take back qty of a vendor sale: you got the item back and paid the vendor's money back, so it's
-- as if it was never sold.
function L:Unsell(entry, qty)
  if qty >= entry.qty then return self:Remove(entry) end
  local part = {}
  for k, v in pairs(entry) do part[k] = v end
  part.qty, part.amount = qty, math.floor(entry.amount * qty / entry.qty + 0.5)
  entry.qty, entry.amount = entry.qty - qty, entry.amount - part.amount
  G.db.ledgerRemoved = G.db.ledgerRemoved or {}
  table.insert(G.db.ledgerRemoved, part)
  G:Fire("LEDGER_UPDATED")
end

-- Bought back from the vendor: undo the newest matching sale(s).
function L:BoughtBack(key, qty)
  for i = #G.db.ledger, 1, -1 do
    local e = G.db.ledger[i]
    if qty <= 0 then return end
    if e.kind == "vsale" and e.item == key and e.char == G.CharKey() and e.t > time() - 86400 then
      local n = math.min(qty, e.qty)
      self:Unsell(e, n)
      qty = qty - n
    end
  end
end

-- A flip (row of L:Flips) whose vendor sales you undid, e.g. with Blizzard's item restoration.
function L:Restore(r)
  local n = 0
  for _, s in ipairs(r.vendorSales or {}) do n = n + s.n end
  if n == 0 then return end
  -- the row stays unsold: sales from before now that belong to other copies must not move here
  r.buy.restored, r.buy.soldBefore = time(), r.qty - r.left - n
  for _, s in ipairs(r.vendorSales) do self:Unsell(s.entry, s.n) end
end

-- Up to 1.12.1 (db.ledgerSeen) the player's name was part of the fingerprint, so a mail read before
-- and after the game knew the name was booked twice. Move the marks over, and take out the second
-- entry where a mark without a name and one with a name are the same mail.
function L:MoveMarks()
  local old, removed = G.db.ledgerSeen, 0
  G.db.mailSeen, G.db.ledgerSeen = G.db.mailSeen or {}, nil
  local function entry(kind, amount, t, skip)
    for _, e in ipairs(G.db.ledger) do
      if e ~= skip and e.kind == kind and e.t == t and e.amount == math.floor(amount + 0.5) then return e end
    end
  end
  local named, nameless = {}, {}
  for print, times in pairs(old or {}) do
    local kind, item, player, amount, count = print:match("^([^|]*)|(.*)|([^|]*)|([^|]*)|([^|]*)$")
    if kind then
      player = playerName(player)
      local to = player == "" and nameless or named
      for _, t in ipairs(times) do
        to[#to + 1] = { fp = fingerprint(kind, item, amount, count), kind = kind, amount = tonumber(amount) or 0, t = t, p = player }
      end
    end
  end
  for _, n in ipairs(nameless) do
    local best
    for _, k in ipairs(named) do
      if not k.twin and k.fp == n.fp and math.abs(k.t - n.t) <= SAME and (not best or math.abs(k.t - n.t) < math.abs(best.t - n.t)) then best = k end
    end
    if best then
      best.twin, n.p = true, best.p
      local first = entry(n.kind, n.amount, n.t)
      local second = first and entry(n.kind, n.amount, best.t, first)
      if second and self:Remove(second) then removed = removed + 1 end
    end
  end
  for _, list in ipairs({ nameless, named }) do
    for _, k in ipairs(list) do
      if not k.twin then
        G.db.mailSeen[k.fp] = G.db.mailSeen[k.fp] or {}
        table.insert(G.db.mailSeen[k.fp], { t = k.t, p = k.p })
      end
    end
  end
  if removed > 0 then
    G:Print(("took %d entr%s out of the ledger: the same mail had been counted twice."):format(removed, removed == 1 and "y" or "ies"))
  end
end

-- Drop dedupe marks older than 31 days (mail can't be older than 30).
G:Listen("DB_READY", function()
  L:MoveMarks()
  local cutoff = time() - 31 * 86400
  for fp, list in pairs(G.db.mailSeen) do
    for i = #list, 1, -1 do if list[i].t < cutoff then table.remove(list, i) end end
    if #list == 0 then G.db.mailSeen[fp] = nil end
  end
  for i = #G.db.posts, 1, -1 do -- its mail is gone by now too
    if G.db.posts[i].t < cutoff - 2 * 86400 then table.remove(G.db.posts, i) end
  end
end)

-- ---------------------------------------------------------------- reports
-- Keep gross trade flows even when both parties offered gold.
local function matches(e, filter, since, me, itemOnly)
  if itemOnly and (e.src == "raw" or (e.trade and not e.pricedItem)) then return false end
  if (since and e.t < since) or (me and e.char ~= me) then return false end
  if filter == "ah" then return e.kind == "ahsale" or e.kind == "ahbuy" or e.kind == "ahdeposit" end
  if filter == "vendor" then return e.kind == "vsale" or e.kind == "vbuy" end
  if filter == "loot" then return e.kind == "loot" or e.kind == "split" end
  if filter == "quest" then return e.kind == "quest" end
  if filter == "trade" or filter == "raw" then return e.src == filter end
  return true
end

function L:Entries(filter, since, charOnly, itemOnly)
  local out, me = {}, charOnly and G.CharKey()
  for _, e in ipairs(G.db.ledger) do
    if matches(e, filter, since, me, itemOnly) then out[#out + 1] = e end
  end
  table.sort(out, function(a, b) return a.t > b.t end)
  return out
end

local function flows(e)
  if e.trade then return e.trade.received, e.trade.paid end
  if L.INCOME[e.kind] then return e.amount, 0 end
  return 0, e.amount
end

function L:Totals(since, filter, charOnly, itemOnly)
  local income, spent, me = 0, 0, charOnly and G.CharKey()
  -- Summaries don't require four additional sorts of the transaction log.
  for _, e in ipairs(G.db.ledger) do
    if matches(e, filter, since, me, itemOnly) then
      local got, paid = flows(e)
      income, spent = income + got, spent + paid
    end
  end
  return income, spent, income - spent
end

-- Per-item profit: what you sold an item for vs what you paid for it and lost in deposits.
-- Grouped by name, because each "of the ..." version of a piece is its own item.
function L:ByItem(since, filter, charOnly)
  local by = {}
  for _, e in ipairs(self:Entries(filter, since, charOnly, true)) do
    local key = e.name and e.name:lower() or e.item or "?"
    local row = by[key]
    if not row then row = { item = e.item, name = e.name, sold = 0, soldQty = 0, bought = 0, boughtQty = 0, lost = 0 }; by[key] = row end
    if e.kind == "ahdeposit" then row.lost = row.lost + e.amount; row.unknown = row.unknown or e.unknown
    elseif L.INCOME[e.kind] then row.sold = row.sold + e.amount; row.soldQty = row.soldQty + e.qty
    else row.bought = row.bought + e.amount; row.boughtQty = row.boughtQty + e.qty end
  end
  local list = {}
  for _, row in pairs(by) do row.profit = row.sold - row.bought - row.lost; list[#list + 1] = row end
  table.sort(list, function(a, b) return a.profit > b.profit end)
  return list
end

-- ---------------------------------------------------------------- flips
-- One row per auction house purchase, with everything that happened to it since. Sales and lost
-- deposits go to the oldest purchase of that item that still has some left.
-- { buy = ledger entry, t, item, name, qty, left, paid, got = after the cut, cut, lost, tries = listings
--   that didn't sell, unknown = some deposit isn't known, profit = on what sold, minus lost deposits,
--   vendorSales = { { entry, n } }, done = time the last one sold, kept, listed = how many are listed now, risk = their deposit, mail }
function L:Flips(charOnly)
  local list, byName, byBase = {}, {}, {}
  local order = {}
  for i, e in ipairs(G.db.ledger) do
    if e.kind == "ahbuy" or e.kind == "ahsale" or e.kind == "vsale" or e.kind == "ahdeposit" or
       (e.kind == "tradein" and e.pricedItem) then order[#order+1] = { e, i } end
  end
  table.sort(order, function(a, b)
    if a[1].t ~= b[1].t then return a[1].t < b[1].t end
    local x, y = a[1].kind == "ahbuy", b[1].kind == "ahbuy"
    if x ~= y then return x end
    return a[2] < b[2]
  end)
  local function open(t, key)
    local out, l = {}, t[key]
    for _, r in ipairs(l or {}) do if r.left > 0 then out[#out + 1] = r end end
    if l then t[key] = out end
    return out
  end
  -- open purchases an entry can belong to
  local function matches(name, item)
    local found = name and open(byName, name:lower()) or {}
    if #found > 0 or not item then return found end
    local only
    for _, r in ipairs(open(byBase, G.BaseID(item))) do
      if not name or not r.name or sameItem(name, r.name) then
        if only and only ~= r.name then return {} end -- two versions of it: can't tell which
        only = r.name
        found[#found + 1] = r
      end
    end
    return found
  end
  local function push(t, k, v) if k then t[k] = t[k] or {}; table.insert(t[k], v) end end

  for _, o in ipairs(order) do
    local e = o[1]
    local qty = math.max(e.qty or 1, 1)
    if e.kind == "ahbuy" then
      local r = { buy = e, t = e.t, item = e.item, name = e.name, qty = qty, left = qty, paid = e.amount, got = 0, cut = 0,
                  lost = 0, tries = 0, kept = e.kept, char = e.char, listed = 0, risk = 0 }
      list[#list + 1] = r
      if not e.kept then push(byName, e.name and e.name:lower(), r); push(byBase, e.item and G.BaseID(e.item), r) end
    elseif e.kind == "ahsale" or e.kind == "vsale" or e.kind == "ahdeposit" or e.kind == "tradein" then
      local need = qty
      for _, r in ipairs(matches(e.name, e.item)) do
        if need <= 0 then break end
        local n = math.min(need, r.left)
        if e.kind ~= "ahdeposit" and r.buy.restored and e.t <= r.buy.restored then
          n = math.max(0, math.min(n, r.buy.soldBefore - (r.qty - r.left)))
        end
        if n == 0 then -- restored: not this one's sale
        elseif e.kind == "ahdeposit" then
          r.lost, r.tries, r.unknown = r.lost + e.amount * n / qty, r.tries + 1, r.unknown or e.unknown
        else
          r.got, r.cut, r.left = r.got + e.amount * n / qty, r.cut + (e.cut or 0) * n / qty, r.left - n
          if e.kind == "vsale" then
            r.vendorSales = r.vendorSales or {}
            table.insert(r.vendorSales, { entry = e, n = n })
          end
          if r.left == 0 then r.done = e.t end
        end
        need = need - n
      end
    end
  end
  for _, p in ipairs(G.db.posts) do
    local need = p.left
    for _, r in ipairs(matches(p.name, p.key)) do
      local n = math.min(need, r.left - r.listed)
      if n > 0 then
        r.listed, need = r.listed + n, need - n
        r.risk = r.risk + (p.deposit or 0) * n / p.qty
        if p.ends < time() then r.mail = true end -- sold or came back: the mail knows
      end
    end
  end
  local out, me = {}, G.CharKey()
  for _, r in ipairs(list) do
    r.profit = r.got - r.paid * (r.qty - r.left) / r.qty - r.lost
    if not charOnly or r.char == me then out[#out + 1] = r end
  end
  return out
end

-- The price each at which what's left of a flip makes back everything spent on it.
function L.BreakEven(r)
  if r.left <= 0 then return end
  return math.max(0, math.ceil((r.paid + r.lost - r.got) / r.left / (1 - (G.settings.ahCut or 0.05))))
end

-- What each piece really cost, lost deposits included: { [item key or name] = { paid, lost, unknown, t } }
-- for the purchase the next sale of that item will count for. Reading the whole ledger takes a
-- moment, so it's kept until the ledger changes.
local costs
G:Listen("LEDGER_UPDATED", function() costs = nil end)
function L:Cost(key)
  local ledger, posts = G.db.ledger, G.db.posts
  if not costs or costs.ledger ~= ledger or costs.n ~= #ledger or costs.posts ~= posts then
    local next, listed = {}, {}
    for _, r in ipairs(self:Flips()) do -- oldest first
      if r.left > 0 and not r.kept then
        local c = { paid = r.paid / r.qty, lost = r.lost / r.qty, unknown = r.unknown, t = r.t }
        local to = r.left > r.listed and next or listed
        for _, k in ipairs({ r.item or false, r.name and r.name:lower() or false }) do
          -- a plain id on a row with a longer name could be any "of the ..." version
          local plain = k and k == r.item and G.Suffix(k) == 0 and select(2, G.ItemName(k))
          if k and not to[k] and not (plain and r.name and plain:lower() ~= r.name:lower()) then to[k] = c end
        end
      end
    end
    costs = { ledger = ledger, n = #ledger, posts = posts, next = next, listed = listed }
  end
  local name = select(2, G.ItemName(key))
  name = name and name:lower() or key
  return costs.next[key] or costs.next[name] or costs.listed[key] or costs.listed[name]
end

function L.FlipStatus(r)
  if r.kept then return "Kept" end
  if r.left == 0 then return r.vendorSales and "Sold (vendor)" or "Sold" end
  if r.mail then return "Check mail" end
  if r.listed > 0 then return "Listed" end
  if r.left < r.qty then return ("%d of %d sold"):format(r.qty - r.left, r.qty) end
  return r.tries > 0 and "Didn't sell" or "Not sold yet"
end

-- ---------------------------------------------------------------- CSV export text (for a spreadsheet)
local function quoted(name, item) return '"' .. (name or tostring(item or "")):gsub('"', "'") .. '"' end
local function whole(n) return ("%d"):format(math.floor((n or 0) + 0.5)) end

function L:CSV(filter, charOnly, itemOnly)
  local lines = { "date,character,type,item,quantity,amount_copper,note,partner,received_copper,paid_copper,items_received,items_given,quest_id" }
  for _, e in ipairs(self:Entries(filter, nil, charOnly, itemOnly)) do
    local got, paid = flows(e)
    local t = e.trade
    local note = e.kind == "ahdeposit" and (e.src .. (e.unknown and ", deposit unknown" or "")) or ""
    lines[#lines + 1] = table.concat({ date("%Y-%m-%d %H:%M", e.t), e.char or "", L.KIND_LABEL[e.kind] or e.kind,
      quoted(e.name, e.item), e.qty or 1, whole(got - paid), quoted(note), quoted(t and t.partner),
      whole(got), whole(paid), quoted(t and self:TradeItems(t.taken)), quoted(t and self:TradeItems(t.given)), e.questID or "" }, ",")
  end
  return table.concat(lines, "\n")
end

function L:FlipsCSV(charOnly)
  local lines = { "bought,character,item,quantity,left,paid_copper,lost_deposits_copper,unsold_listings,ah_cut_copper,received_copper,profit_copper,status,note" }
  for _, r in ipairs(self:Flips(charOnly)) do
    lines[#lines + 1] = table.concat({ date("%Y-%m-%d %H:%M", r.t), r.char or "", quoted(r.name, r.item), r.qty, r.left, whole(r.paid),
      whole(r.lost), r.tries, whole(r.cut), whole(r.got), whole(r.profit), L.FlipStatus(r), r.unknown and "some deposits unknown" or "" }, ",")
  end
  return table.concat(lines, "\n")
end
