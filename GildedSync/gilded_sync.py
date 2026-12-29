#!/usr/bin/env python3
"""
Gilded Sync: pulls WoW: Forever auction house data from Blizzard's official
Game Data API and writes it into the Gilded addon (Data/SyncData.lua).

- Uses only the Python standard library. No installers, no background service.
- Talks only to oauth.battle.net and {region}.api.blizzard.com.
- You use your OWN free API key from https://develop.battle.net (see README).

Usage:
  python gilded_sync.py              run once
  python gilded_sync.py --loop       keep running, refresh every interval_minutes
  python gilded_sync.py --houses     list the auction houses for your ruleset and exit
  python gilded_sync.py --refresh-static   re-download vendor prices and recipes
"""
import argparse
from collections import Counter
from email.utils import parsedate_to_datetime
import math
import base64
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(HERE, "config.json")
CACHE_DIR = os.path.join(HERE, "cache")
DEFAULT_CONFIG = {
    "client_id": "PASTE_YOUR_CLIENT_ID_HERE",
    "client_secret": "PASTE_YOUR_CLIENT_SECRET_HERE",
    "region": "us",
    "locale": "en_US",
    "ruleset_id": 2,
    "houses": "all",
    "addon_folder": r"C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\Gilded",
    "interval_minutes": 60,
    "fetch_vendor_prices": True,
    "fetch_recipes": True,
}


def log(msg):
    print(time.strftime("[%H:%M:%S] ") + msg, flush=True)


# --------------------------------------------------------------------------- HTTP
class RateLimiter:
    """Blizzard allows 100 requests/second; stay well under it."""

    def __init__(self, per_second=40):
        self.interval = 1.0 / per_second
        self.lock = threading.Lock()
        self.next = 0.0

    def wait(self):
        with self.lock:
            now = time.monotonic()
            if now < self.next:
                time.sleep(self.next - now)
            self.next = max(now, self.next) + self.interval


class Blizzard:
    def __init__(self, cfg):
        self.cfg = cfg
        self.region = cfg["region"].lower()
        self.base = f"https://{self.region}.api.blizzard.com"
        self.token = None
        self.token_expires = 0
        self.limiter = RateLimiter()

    def _auth(self):
        if self.token and time.time() < self.token_expires - 300:
            return self.token
        creds = f'{self.cfg["client_id"]}:{self.cfg["client_secret"]}'.encode()
        req = urllib.request.Request(
            "https://oauth.battle.net/token",
            data=b"grant_type=client_credentials",
            headers={
                "Authorization": "Basic " + base64.b64encode(creds).decode(),
                "Content-Type": "application/x-www-form-urlencoded",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                data = json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (400, 401):
                sys.exit("Blizzard rejected your client_id / client_secret. Check config.json.")
            raise
        self.token = data["access_token"]
        self.token_expires = time.time() + data.get("expires_in", 86400)
        return self.token

    def get(self, path, namespace, params=None, if_modified_since=None):
        """Returns (json_or_None, last_modified, status). 304 -> (None, lm, 304)."""
        q = {"namespace": self.namespace(namespace), "locale": self.cfg["locale"]}
        if params:
            q.update(params)
        return self.fetch(self.base + path + "?" + urllib.parse.urlencode(q), if_modified_since)

    def namespace(self, kind):
        """'dynamic' -> 'dynamic-forever-us'. Without '-forever' Blizzard serves retail WoW."""
        return f"{kind}-forever-{self.region}"

    def get_href(self, href, if_modified_since=None):
        """Follow a link from a Blizzard response (it already carries the right namespace)."""
        parts = urllib.parse.urlsplit(href)
        q = dict(urllib.parse.parse_qsl(parts.query))
        q.setdefault("locale", self.cfg["locale"])
        if "namespace" not in q:
            q["namespace"] = f"dynamic-forever-{self.region}"
        base = f"{parts.scheme or 'https'}://{parts.netloc or self.base.split('://')[1]}"
        return self.fetch(base + parts.path + "?" + urllib.parse.urlencode(q), if_modified_since)

    def fetch(self, url, if_modified_since=None):
        self.last_url = url
        for attempt in range(5):
            self.limiter.wait()
            headers = {"Authorization": "Bearer " + self._auth(), "Accept-Encoding": "identity"}
            if if_modified_since:
                headers["If-Modified-Since"] = if_modified_since
            req = urllib.request.Request(url, headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=120) as r:
                    return json.load(r), r.headers.get("Last-Modified"), r.status
            except urllib.error.HTTPError as e:
                if e.code == 304:
                    return None, if_modified_since, 304
                if e.code == 401:
                    self.token = None
                    continue
                if e.code in (429, 500, 502, 503, 504):
                    time.sleep(1.5 * (attempt + 1))
                    continue
                return None, None, e.code
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                time.sleep(2 * (attempt + 1))
            except ValueError:
                return None, None, -1  # not JSON
        return None, None, 0


# --------------------------------------------------------------------------- cache
def load_json(name, default):
    path = os.path.join(CACHE_DIR, name)
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_json(name, data):
    os.makedirs(CACHE_DIR, exist_ok=True)
    path = os.path.join(CACHE_DIR, name)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)


# --------------------------------------------------------------------------- pricing
def stats(listings):
    """Model 2, mirrored in Prices.lua: lower quantity-weighted median."""
    if not listings:
        return None
    listings.sort(key=lambda x: x[0])
    total = sum(q for _, q in listings)
    remaining = (total + 1) // 2
    for unit, qty in listings:
        remaining -= qty
        if remaining <= 0:
            return max(1, int(listings[0][0])), max(1, math.floor(unit + 0.5)), total


# Random-enchantment items ("...of the Bear") share one item ID but sell for very different
# prices. When Blizzard reports the variant ("rand"), the feed keys it like the addon does:
# item ID plus suffix packed into one number. Plain item IDs are unchanged.
VKEY, VOFF = 1048576, 40000


def variant_key(item_id, suffix):
    try:
        suffix = int(suffix or 0)
    except (TypeError, ValueError):
        suffix = 0
    return item_id if not suffix else item_id + (suffix + VOFF) * VKEY


def base_id(key):
    return int(key) % VKEY


def is_named(key):
    return int(key) >= VKEY


def name_code(item):
    """Forever puts the name ("of the Bear") of a piece of gear in bonus_lists, as its only
    entry: the same code the addon reads from item links. Checked on 235,000 listings in
    December 2026: never more than one entry, and every code sits on several listings."""
    codes = item.get("bonus_lists") or []
    return codes[0] if len(codes) == 1 else None


# Every field Blizzard sends about an auctioned item, with how often it was set. Logged once per
# run: named gear needs "rand" (or whatever Blizzard calls it), and this shows if it's there.
item_fields = {}


def collect_listings(payload, into, auctions=None):
    for a in (payload or {}).get("auctions", []):
        item = a.get("item") or {}
        item_id = item.get("id")
        for field, value in item.items():
            if value:
                item_fields[field] = item_fields.get(field, 0) + 1
        if item_id:
            item_id = variant_key(item_id, item.get("rand"))
        # named gear counts twice: for the piece under any name, and for this exact name
        named = item_id if not item_id or is_named(item_id) else variant_key(item_id, name_code(item))
        qty = a.get("quantity") or 1
        if not item_id:
            continue
        if auctions is not None and a.get("id") is not None:
            auctions[str(a["id"])] = (named, qty, a.get("time_left") or "")
        if a.get("unit_price"):
            unit = a["unit_price"]
        elif a.get("buyout"):
            unit = a["buyout"] / qty
        else:
            continue  # bid-only auction
        into.setdefault(item_id, []).append((unit, qty))
        if named != item_id:
            into.setdefault(named, []).append((unit, qty))


def with_bases(sold):
    """Add sales of named gear to the piece's own total."""
    out = dict(sold)
    for key, n in sold.items():
        if is_named(key):
            out[base_id(key)] = round(out.get(base_id(key), 0) + n, 1)
    return out


def summarize_named(listings, sales):
    """Row per named piece: min, market, qty, 0, 0, soldLastHour, soldLast24h, second cheapest (0 = none).
    Same columns as summarize; vendor flips are counted on the piece itself."""
    out = {}
    for key, ls in listings.items():
        if is_named(key):
            s = stats(ls)  # also sorts
            second = int(ls[0][0] if ls[0][1] > 1 else ls[1][0] if len(ls) > 1 else 0)
            out[key] = (s[0], s[1], s[2], 0, 0, sales[0].get(key, 0), sales[1].get(key, 0), second)
    return out


def summarize(listings, vendor, sales=None):
    """Row per item: min, market, qty, flipQty, flipProfit[, soldLastHour, soldLast24h]."""
    last_hour, day = map(with_bases, sales or ({}, {}))
    out = {}
    for item_id, ls in listings.items():
        if is_named(item_id):
            continue
        s = stats(ls)
        if not s:
            continue
        flip_qty = flip_profit = 0
        sell = vendor.get(str(base_id(item_id)))
        if sell:
            for unit, qty in ls:
                if unit < sell:
                    flip_qty += qty
                    flip_profit += (sell - unit) * qty
        row = (s[0], s[1], s[2], flip_qty, int(flip_profit))
        if sales is not None:
            row += (last_hour.get(item_id, 0), day.get(item_id, 0))
        out[item_id] = row
    # items that sold out completely still have sales worth knowing about
    if sales is not None:
        for item_id, n in day.items():
            if item_id not in out and n > 0 and not is_named(item_id):
                out[item_id] = (0, 0, 0, 0, 0, last_hour.get(item_id, 0), n)
    return out


# --------------------------------------------------------------------------- sales
# Blizzard doesn't publish sales. Every auction has an id, though, so compare this hour's
# snapshot with the last one: an auction that vanished before it could have expired was
# bought (or, less often, cancelled by its seller). Commodity stacks that shrank were partly
# bought. A vanished auction only counts if it couldn't have simply expired since the last
# snapshot (its time-left band's minimum exceeds the gap), so long gaps undercount a little
# rather than counting expiries as sales.
SALES_WINDOW = 24 * 3600
# shortest time an auction in each band can still have left (Blizzard's time_left bands)
MIN_TIME_LEFT = {"SHORT": 0, "MEDIUM": 30 * 60, "LONG": 2 * 3600, "VERY_LONG": 12 * 3600}


def update_sales(key, auctions, now=None):
    """Returns (sold_last_hour_per_item, sold_last_24h_per_item, tracked_since)."""
    import gzip
    now = int(now or time.time())
    path = os.path.join(CACHE_DIR, f"sales-forever-{key}.json.gz")
    st = {}
    try:
        with gzip.open(path, "rt", encoding="utf-8") as f:
            st = json.load(f)
    except (OSError, ValueError):
        pass
    prev, prev_t = st.get("snap"), st.get("t")
    hist = st.get("hist", {})
    since = st.get("since") or now
    last_hour = {}
    if prev and prev_t and 300 <= now - prev_t <= 24 * 3600:
        dt = now - prev_t
        sold = {}
        # A replacement of the same item and stack size may be a cancel/repost.
        # Consume each replacement at most once. Partial fills remain distinct.
        replacements = Counter((a[0], a[1]) for aid, a in auctions.items() if aid not in prev)
        for aid, (item, qty, tl) in prev.items():
            cur = auctions.get(aid)
            if cur is None:
                # Only count it as sold if it couldn't simply have expired in the time since
                # we last saw it: each band's shortest possible time left must exceed the gap.
                if MIN_TIME_LEFT.get(tl, 0) <= dt:
                    continue
                if replacements[item, qty]:
                    replacements[item, qty] -= 1
                    continue
                sold[item] = sold.get(item, 0) + qty
            elif cur[1] < qty:
                sold[item] = sold.get(item, 0) + (qty - cur[1])
        for item, n in sold.items():
            hist.setdefault(str(item), []).append([now, n])
            last_hour[item] = round(n * 3600 / dt, 1)
    elif prev_t and now - prev_t > 24 * 3600:
        since = now  # gap too long: start counting again
        hist = {}
    cutoff = now - SALES_WINDOW
    hist = {k: [x for x in v if x[0] > cutoff] for k, v in hist.items()}
    hist = {k: v for k, v in hist.items() if v}
    os.makedirs(CACHE_DIR, exist_ok=True)
    tmp = path + ".tmp"
    with gzip.open(tmp, "wt", encoding="utf-8") as f:
        json.dump({"t": now, "since": since, "snap": {k: list(v) for k, v in auctions.items()}, "hist": hist},
                  f, separators=(",", ":"))
    os.replace(tmp, path)
    day = {int(k): sum(n for _, n in v) for k, v in hist.items()}
    return last_hour, day, since


def sales_for(key, auctions):
    """update_sales when we have fresh auctions; otherwise reuse what we computed last time."""
    if auctions is not None:
        res = update_sales(key, auctions)
        save_json(f"sales-last-forever-{key}.json", {"h": {str(k): v for k, v in res[0].items()},
                                              "d": {str(k): v for k, v in res[1].items()}, "since": res[2]})
        return res
    last = load_json(f"sales-last-forever-{key}.json", None)
    if last:
        return ({int(k): v for k, v in last["h"].items()}, {int(k): v for k, v in last["d"].items()}, last["since"])
    return ({}, {}, int(time.time()))


# --------------------------------------------------------------------------- static data
def fetch_vendor_prices(api, item_ids, refresh):
    cache = {} if refresh else load_json("items-forever.json", {})
    # Refresh a bounded batch each run, prioritizing items reported in PR 27.
    checked = load_json("vendor-checked.json", {})
    now = int(time.time())
    priority = {273130, 273131, 273125, 273128, 273127, 273129}
    todo = [i for i in item_ids if str(i) not in cache]
    stale = [i for i in item_ids if str(i) in cache and now - checked.get(str(i), 0) >= 7 * 86400]
    todo.extend(sorted(stale, key=lambda i: (i not in priority, checked.get(str(i), 0)))[:200])
    if not todo:
        return cache
    log(f"Looking up vendor prices for {len(todo)} new or stale items...")

    def one(item_id):
        data, _, status = api.get(f"/data/wow/item/{item_id}", "static")
        if data is None:
            return item_id, None if status == 404 else "retry"
        return item_id, data.get("sell_price", 0) or 0

    done = 0
    with ThreadPoolExecutor(max_workers=8) as pool:
        for item_id, sell in pool.map(one, todo):
            if sell != "retry":
                cache[str(item_id)] = sell
                checked[str(item_id)] = now
            done += 1
            if done % 500 == 0:
                log(f"  {done}/{len(todo)}")
                save_json("items-forever.json", cache)
    save_json("items-forever.json", cache)
    save_json("vendor-checked.json", checked)
    return cache


def fetch_recipes(api, refresh):
    cache = None if refresh else load_json("recipes-forever.json", None)
    if cache:
        return cache
    log("Downloading the recipe list (one time, cached afterwards)...")
    index, _, _ = api.get("/data/wow/profession/index", "static")
    recipes = {}
    jobs = []
    for prof in (index or {}).get("professions", []):
        name = prof.get("name")
        if not name or "test" in name.lower():
            continue
        detail, _, _ = api.get(f"/data/wow/profession/{prof['id']}", "static")
        for tier in (detail or {}).get("skill_tiers", []):
            tier_data, _, _ = api.get(f"/data/wow/profession/{prof['id']}/skill-tier/{tier['id']}", "static")
            for cat in (tier_data or {}).get("categories", []):
                for r in cat.get("recipes", []):
                    jobs.append((r["id"], r.get("name"), name))

    def one(job):
        rid, rname, prof = job
        data, _, _ = api.get(f"/data/wow/recipe/{rid}", "static")
        if not data:
            return None
        crafted = data.get("crafted_item") or data.get("alliance_crafted_item") or data.get("horde_crafted_item")
        if not crafted:
            return None  # enchants that apply to gear make no item
        q = data.get("crafted_quantity") or {}
        out_qty = q.get("value") or ((q.get("minimum", 1) + q.get("maximum", q.get("minimum", 1))) / 2)
        reagents = []
        for rg in data.get("reagents", []):
            if rg.get("reagent", {}).get("id"):
                reagents += [rg["reagent"]["id"], rg.get("quantity", 1)]
        if not reagents:
            return None
        return str(rid), {"n": data.get("name") or rname, "p": prof, "o": crafted["id"], "oq": out_qty or 1, "r": reagents}

    with ThreadPoolExecutor(max_workers=8) as pool:
        for res in pool.map(one, jobs):
            if res:
                recipes[res[0]] = res[1]
    log(f"  {len(recipes)} craftable recipes")
    save_json("recipes-forever.json", recipes)
    return recipes


# --------------------------------------------------------------------------- Lua output
def lua_str(s):
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ") + '"'


def lua_num(x):
    if isinstance(x, float) and x.is_integer():
        x = int(x)
    return str(x)


def write_lua(path, ruleset, ruleset_name, houses, vendor, recipes, used_items, sales_since=None, when=None, named_since=None):
    lines = ["-- Written by Gilded Sync. Do not edit; it is replaced on every sync.", "GildedSyncData = {"]
    lines.append(f"  version = 1, time = {int(when or time.time())}, ruleset = {ruleset}, rulesetName = {lua_str(ruleset_name)},"
                 + (f" salesSince = {int(sales_since)}," if sales_since else "")
                 + (f" namedSince = {int(named_since)}," if named_since else ""))
    lines.append("  houses = {")
    for hid, h in sorted(houses.items()):
        lines.append(f"    [{hid}] = {{ name = {lua_str(h['name'])}, items = {{")
        for item_id, row in sorted(h["items"].items(), key=lambda kv: int(kv[0])):
            lines.append(f"      [{item_id}]={{{','.join(lua_num(v) for v in row)}}},")
        lines.append("    }, named = {")
        for key, row in sorted((h.get("named") or {}).items(), key=lambda kv: int(kv[0])):
            lines.append(f"      [{key}]={{{','.join(lua_num(v) for v in row)}}},")
        lines.append("    } },")
    lines.append("  },")
    lines.append("  vendorSell = {")
    for item_id in sorted(used_items):
        sell = vendor.get(str(base_id(item_id)))
        if sell:
            lines.append(f"    [{item_id}]={sell},")
    lines.append("  },")
    lines.append("  recipes = {")
    for rid, r in sorted(recipes.items(), key=lambda kv: int(kv[0])):
        reag = ",".join(lua_num(v) for v in r["r"])
        lines.append(f"    [{rid}]={{n={lua_str(r['n'])},p={lua_str(r['p'])},o={r['o']},oq={lua_num(r['oq'])},r={{{reag}}}}},")
    lines.append("  },")
    lines.append("}")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


# --------------------------------------------------------------------------- price history
# One entry per item per day, kept for HISTORY_DAYS and published next to the feed, so a new
# player starts with weeks of prices instead of none. Each item is one compact string (the
# addon only unpacks the items it needs):
#   "day.market.low.listed;day.market.low.listed;..."   numbers in base 36, days since 1970,
#   low left empty when it equals market.
HISTORY_DAYS = 30
HISTORY_DAYS_BUNDLED = 14   # in the addon download, which carries every auction house
HISTORY_DAYS_NAMED = 7      # the same for gear by name: there are three times as many
SEED_PATH = os.path.join(HERE, "history-seed.json.gz")
_B36 = "0123456789abcdefghijklmnopqrstuvwxyz"


def b36(n):
    n = int(n)
    if n <= 0:
        return "0"
    s = ""
    while n:
        n, r = divmod(n, 36)
        s = _B36[r] + s
    return s


def unpack_days(text):
    """Day -> market, low, listed [, last observation, samples, market sum]."""
    out = {}
    for part in (text or "").split(";"):
        f = part.split(".")
        if len(f) in (4, 7):
            market = int(f[1], 36)
            out[int(f[0], 36)] = [market, int(f[2], 36) if f[2] else market, int(f[3], 36)] + [int(x, 36) for x in f[4:]]
    return out


def pack_days(days, keep=None):
    order = sorted(days)[-keep:] if keep else sorted(days)
    return ";".join(f"{b36(d)}.{b36(days[d][0])}.{'' if days[d][1] == days[d][0] else b36(days[d][1])}.{b36(days[d][2])}"
                    + "".join("." + b36(n) for n in days[d][3:]) for d in order)


def read_gz(path):
    import gzip
    with gzip.open(path, "rt", encoding="utf-8") as f:
        return json.load(f)


def write_gz(path, data):
    import gzip
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with gzip.open(path + ".tmp", "wt", encoding="utf-8") as f:
        json.dump(data, f, separators=(",", ":"))
    os.replace(path + ".tmp", path)


def published_url(name):
    """Where a file on this repo's "feed" release lives (None outside GitHub Actions)."""
    repo = os.environ.get("GITHUB_REPOSITORY")
    return f"https://github.com/{repo}/releases/download/feed/{name}" if repo else None


def download(url, dest):
    """True = saved, False = it doesn't exist yet. Any other problem raises."""
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "GildedSync"}), timeout=120) as r:
            body = r.read()
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return False
        raise
    os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
    with open(dest, "wb") as f:
        f.write(body)
    return True


def load_history(region):
    """Everything already known, newest source first: this job's cache, the published copy,
    and the starter history in the repo. None = the published copy couldn't be read and there
    is no cache, so writing now could wipe days that are safely online."""
    sources, trusted = [], False
    cache = os.path.join(CACHE_DIR, f"history-{region}.json.gz")
    if os.path.exists(cache):
        try:
            sources.append(read_gz(cache))
            trusted = True
        except Exception as e:
            log(f"Ignoring a damaged history cache: {e}")
    url = published_url(f"history-{region}.json.gz")
    if url:
        tmp = os.path.join(CACHE_DIR, "history-published.json.gz")
        try:
            if download(url, tmp):
                sources.append(read_gz(tmp))
            trusted = True
        except Exception as e:
            log(f"Couldn't read the published history: {e}")
    else:
        trusted = True
    if not trusted:
        return None
    if os.path.exists(SEED_PATH):
        seed = read_gz(SEED_PATH)
        if seed.get("region") == region:
            sources.append(seed)
    merged = {}
    for src in sources:
        for hid, h in src.get("houses", {}).items():
            items = merged.setdefault(hid, {})
            for item_id, text in h.get("items", {}).items():
                days = items.setdefault(item_id, {})
                for d, v in unpack_days(text).items():
                    days.setdefault(d, v)
    return merged


def add_to_history(merged, feed):
    """Put a feed's prices into its day: lowest low, mean market and latest listed count."""
    today = feed["time"] // 86400
    for hid, h in feed["houses"].items():
        items = merged.setdefault(hid, {})
        for item_id, row in [*h["items"].items(), *h.get("named", {}).items()]:
            if row[0] <= 0:
                continue  # sold out: no price today
            days = items.setdefault(item_id, {})
            observed = row[8] if len(row) >= 9 else feed["time"]
            day = observed // 86400
            old = days.get(day)
            if old and len(old) == 6 and observed <= old[3]:
                continue
            low = min(row[0], old[1]) if old else row[0]
            # Preserve the exact sum so repeated rounding cannot bias the daily mean.
            # Four-field legacy points stay chartable but never enter the new mean.
            count = old[4] if old and len(old) == 6 else 0
            total = (old[5] if count else 0) + row[1]
            days[day] = [(total + (count + 1) // 2) // (count + 1), low, row[2],
                         observed, count + 1, total]
    for items in merged.values():
        for item_id in list(items):
            items[item_id] = {d: v for d, v in items[item_id].items() if today - HISTORY_DAYS < d <= today}
            if not items[item_id]:
                del items[item_id]


def update_history(feed, out_path):
    merged = load_history(feed["region"])
    if merged is None:
        log("Skipping price history this run, so the published history stays as it is.")
        return False
    add_to_history(merged, feed)
    names = {hid: h["name"] for hid, h in feed["houses"].items()}
    data = {"format": 1, "time": feed["time"], "region": feed["region"], "houses": {
        hid: {"name": names.get(hid, ""), "items": {i: pack_days(d) for i, d in items.items()}}
        for hid, items in merged.items()}}
    write_gz(os.path.join(CACHE_DIR, f"history-{feed['region']}.json.gz"), data)
    write_gz(out_path, data)
    days = {d for items in merged.values() for v in items.values() for d in v}
    log(f"Wrote history {out_path} ({os.path.getsize(out_path) / 1e6:.1f} MB, {len(days)} days)")
    return True


def write_history_lua(path, history, keep=HISTORY_DAYS):
    with open(path + ".tmp", "w", encoding="utf-8", newline="\n") as f:
        f.write("-- Daily price history from the shared feed. Do not edit; it is replaced by updates.\n")
        f.write(f"GildedHistoryData = {{ version = 1, time = {int(history['time'])}, houses = {{}} }}\n")
        for hid, h in sorted(history["houses"].items(), key=lambda kv: int(kv[0])):
            # one function per house keeps each under Lua's limit on constants
            f.write(f"GildedHistoryData.houses[{int(hid)}] = (function() return {{\n")
            for item_id, text in sorted(h["items"].items(), key=lambda kv: int(kv[0])):
                days = min(keep, HISTORY_DAYS_NAMED) if is_named(item_id) and keep < HISTORY_DAYS else keep
                f.write(f'[{int(item_id)}]="{";".join(text.split(";")[-days:])}",\n')
            f.write("} end)()\n")
    os.replace(path + ".tmp", path)


# --------------------------------------------------------------------------- main flow
# Forever's auction houses, by id (all rulesets list the same 15; there is no 122).
# Blizzard names them only "Alliance Auction House" and so on, the same for every ruleset, so
# these names replace Blizzard's. Mapping: us.forums.blizzard.com/en/blizzard/t/60822.
KNOWN_HOUSES = {
    110: "PvP Alliance", 111: "PvE Alliance", 112: "Hardcore Alliance",
    113: "PvP Horde", 114: "PvE Horde", 115: "Hardcore Horde",
    116: "PvP Blackwater", 117: "PvE Blackwater", 118: "Hardcore Blackwater",
    119: "RP Alliance", 120: "RP Horde", 121: "RP Blackwater",
    123: "RP-PvP Alliance", 124: "RP-PvP Horde", 125: "RP-PvP Blackwater",
}


def house_name(api, hid, blizzard_name=None):
    """'US PvP Alliance'"""
    if hid in KNOWN_HOUSES:
        return f"{api.region.upper()} {KNOWN_HOUSES[hid]}"
    return blizzard_name or f"House {hid}"


def _href(obj):
    if isinstance(obj, dict):
        if isinstance(obj.get("href"), str):
            return obj["href"]
        if isinstance(obj.get("key"), dict):
            return obj["key"].get("href")
    return None


def house_index(api, ruleset):
    """List of (house id, name, house url or None). Blizzard has moved Forever's auction URLs
    since launch, so: (1) follow the links in Blizzard's own responses, (2) try the known
    paths, (3) fall back to the known house ids."""
    rulesets = [ruleset]
    idx, _, st_idx = api.get("/data/wow/ruleset/index", "dynamic")
    log(f"Ruleset index: HTTP {st_idx}")
    links = {}
    for r in (idx or {}).get("rulesets", []):
        rid = r.get("id")
        if rid:
            links[rid] = _href(r)
            if rid not in rulesets:
                rulesets.append(rid)
    # (1) follow links: ruleset -> its "auctions" link -> house list -> each house's link
    for rs in rulesets:
        if not links.get(rs):
            continue
        detail, _, st = api.get_href(links[rs])
        auctions_link = _href((detail or {}).get("auctions"))
        log(f"Ruleset {rs}: HTTP {st}, auctions link: {auctions_link}")
        if not auctions_link:
            continue
        data, _, st = api.get_href(auctions_link)
        houses = [(h["id"], house_name(api, h["id"], h.get("name")), _href(h))
                  for h in (data or {}).get("auctions", []) if isinstance(h, dict) and h.get("id")]
        log(f"Auction house list via link: HTTP {st}, {len(houses)} houses")
        if houses:
            return houses
    # (2) known path forms
    for rs in rulesets:
        for path in (f"/data/wow/ruleset/{rs}/auctions/", f"/data/wow/ruleset/{rs}/auctions"):
            data, _, status = api.get(path, "dynamic")
            houses = [(h["id"], house_name(api, h["id"], h.get("name")), _href(h))
                      for h in (data or {}).get("auctions", []) if isinstance(h, dict) and h.get("id")]
            if houses:
                return houses
            log(f"Auction house list {path}: HTTP {status}")
    # (3) known ids
    log("Blizzard's auction house list is unavailable; trying the known house ids 110-125 directly.")
    return [(hid, house_name(api, hid), None) for hid in sorted(KNOWN_HOUSES)]


def probe(api, ruleset):
    """Print which Forever endpoints answer, to find where Blizzard moved the auction data."""
    log("---- API probe: no auction data found, checking which endpoints answer ----")
    region = api.region
    tries = []
    for ns in (f"dynamic-forever-{region}", f"dynamic-classic-{region}", f"dynamic-{region}"):
        for path in ("/data/wow/ruleset/index", f"/data/wow/ruleset/{ruleset}", f"/data/wow/ruleset/{ruleset}/auctions/",
                     f"/data/wow/ruleset/{ruleset}/auctions/111", f"/data/wow/ruleset/{ruleset}/auctions/111/commodities",
                     f"/data/wow/ruleset/{ruleset}/auctions/index", "/data/wow/auctions/111", "/data/wow/auctions/index",
                     "/data/wow/connected-realm/index", "/data/wow/realm/index", "/data/wow/auctions/commodities"):
            tries.append((ns, path))
    for ns, path in tries:
        url = api.base + path + "?" + urllib.parse.urlencode({"namespace": ns, "locale": api.cfg["locale"]})
        data, _, st = api.fetch(url)
        snippet = ""
        if data is not None:
            snippet = json.dumps(data)[:220]
        log(f"  {st:>4}  {ns:<24} {path}  {snippet}")
    log("---- end of probe ----")


def ruleset_name(api, ruleset):
    data, _, _ = api.get(f"/data/wow/ruleset/{ruleset}", "dynamic")
    return (data or {}).get("name") or f"Ruleset {ruleset}"


def list_houses(api, cfg):
    data, _, _ = api.get("/data/wow/ruleset/index", "dynamic")
    print("Rulesets:")
    for r in (data or {}).get("rulesets", []):
        print(f"  {r.get('id'):>3}  {r.get('name')}")
    print(f"\nAuction houses listed under ruleset {cfg['ruleset_id']}:")
    for hid, name, _link in house_index(api, cfg["ruleset_id"]):
        payload, _, _ = api.get(f"/data/wow/ruleset/{cfg['ruleset_id']}/auctions/{hid}/commodities", "dynamic")
        n = len((payload or {}).get("auctions", []))
        print(f"  {hid:>4}  {name:<30} {n} commodity listings")
    print("\nTip: leave \"houses\": \"all\". The addon matches your auction house automatically "
          "after one in-game scan; then you can put just that id in config.json to make syncs faster.")


def collect_houses(api, ruleset, wanted="all", use_state=False):
    """Download every auction house for the ruleset. Returns ({hid: (name, listings)}, changed)."""
    houses = house_index(api, ruleset)
    if wanted != "all":
        wanted_ids = {int(x) for x in wanted}
        houses = [h for h in houses if h[0] in wanted_ids]
    state = load_json("state-v2.json", {}) if use_state else {}
    changed = False
    raw = {}
    collect_houses.last_modified = {}
    collect_houses.details = {}
    for hid, name, link in houses:
        listings = {}
        auctions = {}
        details = collect_houses.details[hid] = {}
        endpoint_times = []
        fresh = True
        any_data = False
        statuses = []
        commodities_link = None
        for suffix in ("", "/commodities"):
            path = f"/data/wow/ruleset/{ruleset}/auctions/{hid}{suffix}"
            key = f"{ruleset}:{path}"
            prev = state.get(key)
            lm_prev = prev and prev.get("lm")
            if suffix == "" and link:
                payload, lm, status = api.get_href(link, lm_prev)
                commodities_link = _href((payload or {}).get("commodities"))
            elif suffix and (commodities_link or link):
                cl = commodities_link or (link.split("?")[0].rstrip("/") + "/commodities" + ("?" + link.split("?", 1)[1] if "?" in link else ""))
                payload, lm, status = api.get_href(cl, lm_prev)
            else:
                payload, lm, status = api.get(path, "dynamic", if_modified_since=lm_prev)
            statuses.append(status)
            if lm:
                collect_houses.last_modified[f"{hid}{suffix}"] = lm
            try:
                observed = min(int(time.time()), int(parsedate_to_datetime(lm).timestamp()))
            except (ValueError, TypeError, AttributeError, OverflowError):
                observed = int(time.time())
            if status == 304 and prev:
                observed = prev.get("observed", observed)
                endpoint_times.append(observed)
                cached_whole = set(prev.get("whole", []))
                for k in prev.get("listings", {}):
                    details[int(k)] = (observed, base_id(k) in cached_whole)
                for item_id, ls in prev.get("listings", {}).items():
                    listings.setdefault(int(item_id), []).extend(tuple(x) for x in ls)
                any_data = any_data or bool(prev.get("listings"))
                fresh = False
                continue
            if payload is None:
                if status not in (404, 405):
                    raise RuntimeError(f"House {hid}{suffix} incomplete (HTTP {status}), keeping previous feed")
                continue
            part = {}
            collect_listings(payload, part, auctions)
            endpoint_times.append(observed)
            whole = {a["item"]["id"] for a in payload.get("auctions", [])
                     if a.get("buyout") and not a.get("unit_price") and a.get("quantity", 1) > 1
                     and (a.get("item") or {}).get("id")}
            for k in part:
                old_time, old_whole = details.get(k, (observed, False))
                details[k] = (min(old_time, observed), old_whole or base_id(k) in whole)
            if use_state:
                state[key] = {"lm": lm, "observed": observed, "whole": sorted(whole), "listings": {str(k): v for k, v in part.items()}}
            for item_id, ls in part.items():
                listings.setdefault(item_id, []).extend(ls)
            any_data = any_data or bool(part)
            changed = True
        if any_data:
            details[None] = (min(endpoint_times), False)
            raw[hid] = (name, listings, auctions if fresh else None)
        log(f"House {hid} {name}: {sum(len(v) for k, v in listings.items() if not is_named(k))} listings, "
            f"{sum(not is_named(k) for k in listings)} items, {sum(is_named(k) for k in listings)} named pieces"
            f" (HTTP {'/'.join(str(x) for x in statuses)})")
    if item_fields:
        log("Item fields from Blizzard: " + ", ".join(f"{k} ({n})" for k, n in sorted(item_fields.items())))
    if use_state and changed:
        save_json("state-v2.json", state)
    return raw, changed


def named_since(region, sales_since):
    """When sales of named gear started being counted by name (never before sales tracking itself)."""
    path = f"named-since-{region}.json"
    since = load_json(path, None)
    if not since:
        since = int(time.time())
        save_json(path, since)
    return max(since, sales_since or 0)


def static_data(api, raw, cfg, refresh_static):
    all_items = set()
    for _, (_, listings, _a) in raw.items():
        all_items.update(listings.keys())
    recipes = fetch_recipes(api, refresh_static) if cfg.get("fetch_recipes", True) else {}
    used = {base_id(i) for i in all_items}
    for r in recipes.values():
        used.add(r["o"])
        used.update(r["r"][0::2])
    vendor = fetch_vendor_prices(api, sorted(used), refresh_static) if cfg.get("fetch_vendor_prices", True) else {}
    return recipes, vendor, used


def price_rows(hid, listings, vendor, sales):
    """Keep columns 1-8 stable for the desktop app. Column 9 identifies
    model 2 and the source snapshot. Then up to 32 price/quantity pairs.
    Negative quantities indicate indivisible lots. Never extrapolate the tail."""
    details = collect_houses.details[hid]
    items = summarize(listings, vendor, sales[:2])
    named = summarize_named(listings, sales)
    for table in (items, named):
        for key, row in table.items():
            observed, whole = details.get(key, details[None])
            values = list(row) + [0] * (8 - len(row)) + [observed]
            if row[2] > 1:
                for price, qty in listings[key]:  # sorted by stats
                    if not whole and len(values) > 9 and values[-2] == price:
                        values[-1] += qty
                    elif len(values) < 9 + 2 * 32:
                        values.extend((price, -qty if whole else qty))
                    else:
                        break
            table[key] = values
    return items, named


def build_feed(api, cfg, out_path, refresh_static=False):
    """Shared feed for the Gilded desktop app: one gzipped JSON file per region."""
    import gzip
    ruleset = cfg["ruleset_id"]
    raw, _ = collect_houses(api, ruleset)
    # The workflow runs every 15 minutes (GitHub skips many scheduled runs); Blizzard updates
    # about hourly. Publish only when the data actually changed, so sales aren't diluted by
    # repeated snapshots of the same data.
    stamps = dict(collect_houses.last_modified)
    stamp_file = f"feed-lastmod-v2-forever-{cfg['region']}.json"
    if raw and stamps and stamps == load_json(stamp_file, None) and not refresh_static:
        log("Blizzard hasn't published new auction data since the last feed; nothing to do.")
        return False
    recipes, vendor, used = static_data(api, raw, cfg, refresh_static)
    feed = {
        "format": 1,
        "time": int(time.time()),
        "region": cfg["region"],
        "ruleset": ruleset,
        "rulesetName": ruleset_name(api, ruleset),
        "houses": {},
        "vendorSell": {str(i): vendor[str(i)] for i in sorted(used) if vendor.get(str(i))},
        "recipes": recipes,
    }
    since = None
    for hid, (name, listings, auctions) in raw.items():
        sales = sales_for(f"{cfg['region']}-{hid}", auctions)
        since = min(since or sales[2], sales[2])
        items, named = price_rows(hid, listings, vendor, sales)
        feed["houses"][str(hid)] = {"name": name, "items": {str(k): v for k, v in items.items()},
                                    "named": {str(k): v for k, v in named.items()}}
    feed["salesSince"] = since
    feed["namedSince"] = named_since(cfg["region"], since)
    if not feed["houses"]:
        probe(api, ruleset)
        sys.exit("No auction data came back from Blizzard; not publishing an empty feed. See the probe above.")
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    tmp = out_path + ".tmp"
    with gzip.open(tmp, "wt", encoding="utf-8") as f:
        json.dump(feed, f, separators=(",", ":"))
    os.replace(tmp, out_path)
    save_json(stamp_file, stamps)
    try:
        update_history(feed, os.path.join(os.path.dirname(os.path.abspath(out_path)), f"history-{cfg['region']}.json.gz"))
    except Exception as e:  # history is a bonus; never lose the prices over it
        log(f"Price history failed: {e!r}")
    log(f"Wrote feed {out_path} ({os.path.getsize(out_path) / 1e6:.1f} MB, {len(feed['houses'])} houses)")
    return True


def sync_once(api, cfg, refresh_static=False):
    ruleset = cfg["ruleset_id"]
    out_dir = os.path.join(cfg["addon_folder"], "Data")
    if not os.path.isdir(out_dir):
        sys.exit(f"Can't find the Gilded addon at:\n  {cfg['addon_folder']}\n"
                 "Install the addon first, then set addon_folder in config.json.")
    raw, changed = collect_houses(api, ruleset, cfg.get("houses", "all"), use_state=True)

    if not changed and not refresh_static and os.path.exists(os.path.join(out_dir, "SyncData.lua")) \
            and "GildedSyncData = {" in open(os.path.join(out_dir, "SyncData.lua"), encoding="utf-8").read(200):
        log("No new data from Blizzard since last sync (they update about once an hour).")
        return
    recipes, vendor, used = static_data(api, raw, cfg, refresh_static)

    houses_out, since = {}, None
    for hid, (name, listings, auctions) in raw.items():
        sales = sales_for(f"{cfg['region']}-{hid}", auctions)
        since = min(since or sales[2], sales[2])
        items, named = price_rows(hid, listings, vendor, sales)
        houses_out[hid] = {"name": name, "items": items, "named": named}
    out_path = os.path.join(out_dir, "SyncData.lua")
    write_lua(out_path, ruleset, ruleset_name(api, ruleset), houses_out, vendor, recipes, used, since,
              named_since=named_since(cfg["region"], since))
    size = os.path.getsize(out_path) / 1e6
    log(f"Wrote {out_path} ({size:.1f} MB). Type /reload in game to load it.")


def load_config():
    if not os.path.exists(CONFIG_PATH):
        with open(CONFIG_PATH, "w", encoding="utf-8") as f:
            json.dump(DEFAULT_CONFIG, f, indent=2)
        sys.exit(f"Created {CONFIG_PATH}\nFill in client_id and client_secret (see README), then run again.")
    with open(CONFIG_PATH, encoding="utf-8") as f:
        cfg = {**DEFAULT_CONFIG, **json.load(f)}
    if "PASTE" in cfg["client_id"] or "PASTE" in cfg["client_secret"]:
        sys.exit("Fill in client_id and client_secret in config.json first (see README).")
    return cfg


def main():
    ap = argparse.ArgumentParser(description="Gilded Sync for WoW: Forever")
    ap.add_argument("--loop", action="store_true", help="keep running and sync every interval_minutes")
    ap.add_argument("--houses", action="store_true", help="list rulesets and auction houses, then exit")
    ap.add_argument("--refresh-static", action="store_true", help="re-download vendor prices and recipes")
    ap.add_argument("--feed", metavar="OUT.json.gz", help="write the shared feed for the desktop app (used by GitHub Actions)")
    args = ap.parse_args()
    if args.feed:
        cfg = dict(DEFAULT_CONFIG)
        if os.path.exists(CONFIG_PATH):
            with open(CONFIG_PATH, encoding="utf-8") as f:
                cfg.update(json.load(f))
        for key, env in (("client_id", "BLIZZARD_CLIENT_ID"), ("client_secret", "BLIZZARD_CLIENT_SECRET"), ("region", "BLIZZARD_REGION")):
            if os.environ.get(env):
                cfg[key] = os.environ[env]
        if "PASTE" in cfg["client_id"] or "PASTE" in cfg["client_secret"]:
            sys.exit("Set BLIZZARD_CLIENT_ID and BLIZZARD_CLIENT_SECRET.")
        build_feed(Blizzard(cfg), cfg, args.feed, args.refresh_static)
        return
    cfg = load_config()
    api = Blizzard(cfg)
    if args.houses:
        list_houses(api, cfg)
        return
    refresh = args.refresh_static
    while True:
        try:
            sync_once(api, cfg, refresh)
            refresh = False
        except SystemExit:
            raise
        except Exception as e:  # keep the loop alive through network hiccups
            log(f"Sync failed: {e}")
        if not args.loop:
            break
        mins = max(10, int(cfg.get("interval_minutes", 60)))
        log(f"Next sync in {mins} minutes. Leave this window open, or close it to stop.")
        time.sleep(mins * 60)


if __name__ == "__main__":
    main()
