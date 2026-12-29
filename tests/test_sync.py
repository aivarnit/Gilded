import sys, os, json, tempfile, shutil, importlib.util, pathlib
REPO = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("gs", REPO / "GildedSync" / "gilded_sync.py")
gs = importlib.util.module_from_spec(spec); spec.loader.exec_module(gs)

# Tests should never download production history or depend on the current seed.
os.environ.pop("GITHUB_REPOSITORY", None)
tmp = tempfile.mkdtemp()
gs.SEED_PATH = os.path.join(tmp, "no-seed.json.gz")
gs.CACHE_DIR = os.path.join(tmp, "cache")
addon = os.path.join(tmp, "Gilded"); shutil.copytree(REPO / "Gilded", addon)
calls = []
class FakeAPI:
    region = "us"
    def get(self, path, ns, params=None, if_modified_since=None):
        calls.append(path)
        if path == "/data/wow/ruleset/2/auctions/":
            return {"auctions": [{"id": 110, "name": "Alliance \"Main\""}, {"id": 111, "name": "Horde"}, {"id": 125, "name": "Empty"}]}, "lm", 200
        if path == "/data/wow/ruleset/2": return {"name": "Normal"}, None, 200
        if path.endswith("/110"):
            return {"auctions": [{"item": {"id": 9999}, "buyout": 300, "quantity": 1},
                                 {"item": {"id": 9999}, "bid": 100, "quantity": 1},
                                 {"item": {"id": 2570}, "buyout": 800, "quantity": 2}]}, "lm1", 200
        if path.endswith("/110/commodities"):
            return {"auctions": [{"item": {"id": 2589}, "unit_price": 8, "quantity": 20},
                                 {"item": {"id": 2589}, "unit_price": 15, "quantity": 100}]}, "lm2", 200
        if path.endswith("/111/commodities"):
            if if_modified_since: return None, if_modified_since, 304
            return {"auctions": [{"item": {"id": 2589}, "unit_price": 20, "quantity": 5}]}, "lm3", 200
        if "/auctions/" in path: return {"auctions": []}, "x", 200
        if path.startswith("/data/wow/item/"):
            iid = int(path.rsplit("/", 1)[1])
            return {"sell_price": {9999: 500, 2589: 13, 2570: 50, 2996: 25}.get(iid, 0)}, None, 200
        if path == "/data/wow/profession/index": return {"professions": [{"id": 197, "name": "Tailoring"}, {"id": 999, "name": "Blizzard Test"}]}, None, 200
        if path == "/data/wow/profession/197": return {"skill_tiers": [{"id": 1}]}, None, 200
        if path == "/data/wow/profession/197/skill-tier/1": return {"categories": [{"recipes": [{"id": 1, "name": "Linen Shirt"}, {"id": 2, "name": "Enchant"}]}]}, None, 200
        if path == "/data/wow/recipe/1": return {"name": "Linen Shirt", "crafted_item": {"id": 2570}, "crafted_quantity": {"value": 1.0},
                                                 "reagents": [{"reagent": {"id": 2996}, "quantity": 1}, {"reagent": {"id": 2320}, "quantity": 1}]}, None, 200
        if path == "/data/wow/recipe/2": return {"name": "Enchant"}, None, 200
        return None, None, 404

cfg = dict(gs.DEFAULT_CONFIG, addon_folder=addon)
api = FakeAPI()
gs.sync_once(api, cfg)
lua = open(os.path.join(addon, "Data", "SyncData.lua")).read()
assert "[2589]={8,15,120,20,100,0,0,0," in lua, "flip calc / stats"
assert "[2996]=25" in lua, "recipe reagent vendor price"
assert "[9999]={300,300,1,1,200,0,0,0," in lua
assert "[2570]={400,400,2,0,0,0,0,0," in lua
assert "[125]" not in lua, "empty house dropped"
assert 'name = "US PvP Alliance"' in lua                       # our name, not Blizzard's
assert gs.lua_str('Alliance "Main"') == '"Alliance \\"Main\\""'
assert 'p="Tailoring"' in lua and "Enchant" not in lua
# second run: unchanged commodities for 111 use cache (304) -> data still present
calls.clear()
gs.sync_once(api, cfg)
lua2 = open(os.path.join(addon, "Data", "SyncData.lua")).read()
assert "[111]" in lua2 and "{20,20,5" in lua2 and "salesSince" in lua2
assert not any(p.startswith("/data/wow/item/") for p in calls), "vendor prices cached"
# feed mode
import gzip
feed_path = os.path.join(tmp, "feed-us.json.gz")
gs.build_feed(api, cfg, feed_path)
feed = json.load(gzip.open(feed_path, "rt"))
assert feed["format"] == 1 and set(feed["houses"]) == {"110", "111"}, feed["houses"].keys()
assert feed["houses"]["110"]["items"]["2589"][:5] == [8, 15, 120, 20, 100]
assert feed["vendorSell"]["2996"] == 25 and feed["recipes"]["1"]["o"] == 2570
json.dump(feed, open(os.path.join(tmp, "feed.json"), "w"))
# ---------------------------------------------------------------- sales tracking
gs.CACHE_DIR = os.path.join(tmp, "cache_sales")
clock = [1_800_000_000]
gs.time.time = lambda: clock[0]
snapshots = {
    0: [{"id": 1, "item": {"id": 2589}, "unit_price": 8, "quantity": 20, "time_left": "LONG"},
        {"id": 2, "item": {"id": 2589}, "unit_price": 9, "quantity": 100, "time_left": "VERY_LONG"},
        {"id": 3, "item": {"id": 9999}, "unit_price": 300, "quantity": 1, "time_left": "SHORT"}],
    1: [{"id": 2, "item": {"id": 2589}, "unit_price": 9, "quantity": 70, "time_left": "VERY_LONG"},   # 30 bought
        {"id": 4, "item": {"id": 2589}, "unit_price": 12, "quantity": 50, "time_left": "VERY_LONG"}], # new post
    2: [{"id": 4, "item": {"id": 2589}, "unit_price": 12, "quantity": 40, "time_left": "VERY_LONG"}],  # 70 + 10 bought
}
step = [0]
class SalesAPI(FakeAPI):
    def get(self, path, ns, params=None, if_modified_since=None):
        if path == "/data/wow/ruleset/2/auctions/":
            return {"auctions": [{"id": 110, "name": "Alliance"}]}, "lm", 200
        if path.endswith("/110/commodities"):
            return {"auctions": snapshots[step[0]]}, None, 200
        if path.endswith("/110"):
            return {"auctions": []}, None, 200
        return FakeAPI.get(self, path, ns, params, if_modified_since)
sapi = SalesAPI()
fp = os.path.join(tmp, "feed-sales.json.gz")
gs.build_feed(sapi, cfg, fp)
f0 = json.load(gzip.open(fp, "rt"))
assert f0["houses"]["110"]["items"]["2589"][5:7] == [0, 0], f0["houses"]["110"]["items"]["2589"]
clock[0] += 3600; step[0] = 1
gs.build_feed(sapi, cfg, fp)
f1 = json.load(gzip.open(fp, "rt"))
row = f1["houses"]["110"]["items"]["2589"]
assert row[5] == 50 and row[6] == 50, row             # 20 sold out + 30 from the shrinking stack
assert "9999" not in f1["houses"]["110"]["items"] or f1["houses"]["110"]["items"]["9999"][6] == 0  # SHORT one expired, not sold
assert f1["salesSince"] == 1_800_000_000
clock[0] += 1800; step[0] = 2                           # half an hour later
gs.build_feed(sapi, cfg, fp)
row = json.load(gzip.open(fp, "rt"))["houses"]["110"]["items"]["2589"]
assert row[5] == 160 and row[6] == 130, row           # 80 in 30 min -> 160/hour; 130 in the last 24h
clock[0] += 25 * 3600; step[0] = 2                    # 25h later: gap > 24h restarts counting
gs.build_feed(sapi, cfg, fp)
f3 = json.load(gzip.open(fp, "rt"))
assert f3["salesSince"] == clock[0], "very long gap restarts tracking"
# an 8-hour gap (what GitHub's scheduler produced) keeps tracking, but only VERY_LONG
# auctions that vanished count as sold (a LONG one may simply have expired)
snapshots[3] = [{"id": 20, "item": {"id": 2589}, "unit_price": 9, "quantity": 7, "time_left": "VERY_LONG"},
                {"id": 21, "item": {"id": 2589}, "unit_price": 9, "quantity": 5, "time_left": "LONG"},
                {"id": 22, "item": {"id": 2589}, "unit_price": 9, "quantity": 1, "time_left": "VERY_LONG"}]
snapshots[4] = [{"id": 22, "item": {"id": 2589}, "unit_price": 9, "quantity": 1, "time_left": "LONG"}]
since_before = f3["salesSince"]
clock[0] += 3600; step[0] = 3
gs.build_feed(sapi, cfg, fp)
clock[0] += 8 * 3600; step[0] = 4
gs.build_feed(sapi, cfg, fp)
f4 = json.load(gzip.open(fp, "rt"))
row = f4["houses"]["110"]["items"]["2589"]
assert f4["salesSince"] == since_before, "8h gap must not restart tracking"
# last 8h: 7 VERY_LONG sold (the 5 LONG may have expired, not counted) -> 0.9/hour;
# 24h total also has the 40 sold in the hour before -> 47
assert row[5] == 0.9 and row[6] == 47, row
# local sync mode writes salesSince + 7-value rows into SyncData.lua
lua_out = open(os.path.join(addon, "Data", "SyncData.lua")).read()
# ---------------------------------------------------------------- house list unavailable (HTTP 404)
class NoIndexAPI(FakeAPI):
    def get(self, path, ns, params=None, if_modified_since=None):
        if "/auctions" in path and path.rstrip("/").endswith("/auctions"):
            return None, None, 404                              # index gone, both URL forms
        if path == "/data/wow/ruleset/index":
            return {"rulesets": [{"id": 1}, {"id": 2}, {"id": 15}]}, None, 200
        if path.endswith("/111/commodities"):
            return {"auctions": [{"id": 9, "item": {"id": 2589}, "unit_price": 7, "quantity": 3, "time_left": "LONG"}]}, None, 200
        if "/auctions/" in path:
            return None, None, 404                              # other houses: no data
        return FakeAPI.get(self, path, ns, params, if_modified_since)
gs.CACHE_DIR = os.path.join(tmp, "cache_noindex")
fp2 = os.path.join(tmp, "feed-noindex.json.gz")
gs.build_feed(NoIndexAPI(), cfg, fp2)
fn = json.load(gzip.open(fp2, "rt"))
assert list(fn["houses"]) == ["111"] and fn["houses"]["111"]["name"] == "US PvE Alliance", fn["houses"].keys()
assert fn["houses"]["111"]["items"]["2589"][0] == 7
# ---------------------------------------------------------------- follow Blizzard's own links
B = "https://us.api.blizzard.com"
class LinkAPI(FakeAPI):
    """Auctions moved to brand-new URLs; only the links in responses know where."""
    base, region, cfg = B, "us", {"locale": "en_US"}
    def get(self, path, ns, params=None, if_modified_since=None):
        if path == "/data/wow/ruleset/index":
            return {"rulesets": [{"key": {"href": B + "/data/wow/ruleset/2?namespace=dynamic-forever-us"}, "id": 2}]}, None, 200
        if "/auctions" in path:
            return None, None, 404                                # old paths are gone
        return FakeAPI.get(self, path, ns, params, if_modified_since)
    def get_href(self, href, if_modified_since=None):
        path = href.split("?")[0].replace(B, "")
        if path == "/data/wow/ruleset/2":
            return {"auctions": {"href": B + "/data/wow/market/2/houses?namespace=dynamic-forever-us"}}, None, 200
        if path == "/data/wow/market/2/houses":
            return {"auctions": [{"key": {"href": B + "/data/wow/market/house/111?namespace=dynamic-forever-us"}, "id": 111, "name": "Alliance"}]}, None, 200
        if path == "/data/wow/market/house/111":
            return {"auctions": [{"id": 5, "item": {"id": 9999}, "buyout": 250, "quantity": 1, "time_left": "LONG"}],
                    "commodities": {"href": B + "/data/wow/market/house/111/goods?namespace=dynamic-forever-us"}}, None, 200
        if path == "/data/wow/market/house/111/goods":
            return {"auctions": [{"id": 6, "item": {"id": 2589}, "unit_price": 6, "quantity": 9, "time_left": "LONG"}]}, None, 200
        return None, None, 404
gs.CACHE_DIR = os.path.join(tmp, "cache_links")
fp3 = os.path.join(tmp, "feed-links.json.gz")
gs.build_feed(LinkAPI(), cfg, fp3)
fl = json.load(gzip.open(fp3, "rt"))
assert list(fl["houses"]) == ["111"], fl["houses"].keys()
assert fl["houses"]["111"]["items"]["9999"][0] == 250 and fl["houses"]["111"]["items"]["2589"][0] == 6

# ---------------------------------------------------------------- nothing answers: probe, then fail
probed = []
class DeadAPI(FakeAPI):
    base, region, cfg = B, "us", {"locale": "en_US"}
    def get(self, path, ns, params=None, if_modified_since=None):
        if path.startswith("/data/wow/ruleset") or "/auctions" in path:
            return None, None, 404
        return FakeAPI.get(self, path, ns, params, if_modified_since)
    def get_href(self, href, if_modified_since=None):
        return None, None, 404
    def fetch(self, url, if_modified_since=None):
        probed.append(url)
        return None, None, 404
gs.CACHE_DIR = os.path.join(tmp, "cache_dead")
try:
    gs.build_feed(DeadAPI(), cfg, os.path.join(tmp, "feed-dead.json.gz"))
    raise AssertionError("should have failed")
except SystemExit as e:
    assert "probe" in str(e)
assert len(probed) >= 20 and any("dynamic-forever-us" in u for u in probed)
assert not os.path.exists(os.path.join(tmp, "feed-dead.json.gz")), "empty feed must not be published"
# ---------------------------------------------------------------- the real client asks for Forever, not retail
real = gs.Blizzard(dict(cfg, client_id="x", client_secret="y", region="us"))
seen = []
real.fetch = lambda url, ims=None: (seen.append(url), (None, None, 404))[1]
real.get("/data/wow/ruleset/index", "dynamic")
real.get("/data/wow/item/1", "static")
assert "namespace=dynamic-forever-us" in seen[0] and "namespace=static-forever-us" in seen[1], seen
eu = gs.Blizzard(dict(cfg, client_id="x", client_secret="y", region="eu"))
assert eu.namespace("dynamic") == "dynamic-forever-eu"
# ---------------------------------------------------------------- unchanged data is not republished
class StampAPI(FakeAPI):
    lm = "Tue, 08 Dec 2026 09:00:00 GMT"
    def get(self, path, ns, params=None, if_modified_since=None):
        if path == "/data/wow/ruleset/2/auctions/":
            return {"auctions": [{"id": 111, "name": "Alliance"}]}, None, 200
        if path.endswith("/111/commodities"):
            return {"auctions": [{"id": 1, "item": {"id": 2589}, "unit_price": 8, "quantity": 5, "time_left": "LONG"}]}, self.lm, 200
        if path.endswith("/111"):
            return {"auctions": []}, self.lm, 200
        return FakeAPI.get(self, path, ns, params, if_modified_since)
gs.CACHE_DIR = os.path.join(tmp, "cache_stamp")
sa = StampAPI()
fp4 = os.path.join(tmp, "stamp", "feed-us.json.gz")
assert gs.build_feed(sa, cfg, fp4) is True and os.path.exists(fp4)
os.remove(fp4)
assert gs.build_feed(sa, cfg, fp4) is False and not os.path.exists(fp4), "same data must not be republished"
sa.lm = "Tue, 08 Dec 2026 10:00:00 GMT"
assert gs.build_feed(sa, cfg, fp4) is True and os.path.exists(fp4), "new data must be published"
print("sync tests passed")
print(addon)


# random-enchantment variants get their own keys, packed like the addon packs them
if True:
    into = {}
    gs.collect_listings({"auctions": [
        {"id": 1, "item": {"id": 15526, "rand": -21}, "buyout": 22900, "quantity": 1},
        {"id": 2, "item": {"id": 15526, "rand": -14}, "buyout": 5767, "quantity": 1},
        {"id": 3, "item": {"id": 2589}, "unit_price": 50, "quantity": 10}]}, into)
    kb = gs.variant_key(15526, -21)
    assert kb in into and gs.variant_key(15526, -14) in into and 2589 in into and 15526 not in into
    assert gs.base_id(kb) == 15526 and gs.variant_key(15526, 0) == 15526
    # must match the addon's packing: id + (suffix + 40000) * 2^20
    assert kb == 15526 + (40000 - 21) * 1048576
    print("variant keys ok")

# Forever: the name is the only bonus code; counted for the piece and for the name
if True:
    into, auc = {}, {}
    gs.collect_listings({"auctions": [
        {"id": 1, "item": {"id": 10159, "bonus_lists": [12754]}, "buyout": 900, "quantity": 1, "time_left": "LONG"},
        {"id": 2, "item": {"id": 10159, "bonus_lists": [12754]}, "buyout": 700, "quantity": 1, "time_left": "LONG"},
        {"id": 3, "item": {"id": 10159, "bonus_lists": [12718]}, "buyout": 500, "quantity": 1, "time_left": "LONG"}]}, into, auc)
    kd, kb = gs.variant_key(10159, 12754), gs.variant_key(10159, 12718)
    assert len(into[10159]) == 3 and len(into[kd]) == 2 and auc["1"][0] == kd
    sales = ({kd: 0.5, kb: 1.0}, {kd: 2, kb: 3})
    plain, named = gs.summarize(into, {"10159": 600}, sales), gs.summarize_named(into, sales)
    assert list(plain) == [10159] and plain[10159][0] == 500 and plain[10159][3:] == (1, 100, 1.5, 5), plain
    assert named[kd] == (700, 700, 2, 0, 0, 0.5, 2, 900) and named[kb][7] == 0, named
    h = {}
    gs.add_to_history(h, {"time": 86400 * 20000, "houses": {"111": {"items": plain, "named": named}}})
    assert h["111"][kd] and h["111"][10159]
    print("named gear ok")

# ---------------------------------------------------------------- shared price history
gs.CACHE_DIR = os.path.join(tmp, "cache_hist")
gs.SEED_PATH = os.path.join(tmp, "seed.json.gz")
D = 20800
days = {D: [100, 90, 5], D + 1: [120, 120, 7]}
assert gs.pack_days(days) == "g1s.2s.2i.5;g1t.3c..7" and gs.unpack_days(gs.pack_days(days)) == days
assert gs.pack_days(days, 1) == "g1t.3c..7"
hfeed = lambda t, lo, mk, q: {"time": t, "region": "us", "houses": {"110": {"name": "A", "items": {"2589": [lo, mk, q, 0, 0], "77": [0, 0, 0, 0, 0]}}}}
# GitHub Actions sets this, which would pull the real published history into the test
os.environ.pop("GITHUB_REPOSITORY", None)
hp = os.path.join(tmp, "hist", "history-us.json.gz")
gs.write_gz(gs.SEED_PATH, {"format": 1, "time": 1, "region": "us", "houses": {"110": {"name": "A", "items": {
    "2589": gs.pack_days({D - 3: [50, 50, 1], D - 60: [1, 1, 1]})}}}})
assert gs.update_history(hfeed(D * 86400 + 10, 90, 100, 5), hp)
assert gs.update_history(hfeed(D * 86400 + 9000, 95, 110, 6), hp)
got = gs.read_gz(hp)["houses"]["110"]["items"]
assert gs.unpack_days(got["2589"]) == {D - 3: [50, 50, 1], D: [105, 90, 6, D * 86400 + 9000, 2, 210]}, got   # seed kept, day merged, old day dropped
assert "77" not in got
# in GitHub Actions the published copy is read back when the cache is gone...
import shutil, urllib.error
shutil.rmtree(gs.CACHE_DIR)
os.environ["GITHUB_REPOSITORY"] = "x/y"
real_download, asked = gs.download, []
def fake_download(url, dest):
    asked.append(url); os.makedirs(os.path.dirname(dest), exist_ok=True); shutil.copy(hp + ".pub", dest); return True
shutil.copy(hp, hp + ".pub")
gs.download = fake_download
assert gs.update_history(hfeed((D + 1) * 86400, 200, 200, 1), hp)
assert sorted(gs.unpack_days(gs.read_gz(hp)["houses"]["110"]["items"]["2589"])) == [D - 3, D, D + 1]
assert asked == ["https://github.com/x/y/releases/download/feed/history-us.json.gz"]
# ...and if it can't be read, nothing is overwritten
shutil.rmtree(gs.CACHE_DIR); os.remove(hp)
def broken(url, dest): raise urllib.error.URLError("down")
gs.download = broken
assert gs.update_history(hfeed((D + 2) * 86400, 1, 1, 1), hp) is False and not os.path.exists(hp)
gs.download = real_download
del os.environ["GITHUB_REPOSITORY"]
print("history ok")

# Pricing v2. Check the wire format used by both the addon zip and desktop app.
assert gs.stats([(10000, 1), (100000, 4)]) == (10000, 100000, 5)
assert gs.stats([(12.5, 2)]) == (12, 13, 2)
assert feed["houses"]["110"]["items"]["2589"][9:] == [8, 20, 15, 100]
assert feed["houses"]["110"]["items"]["2570"][9:] == [400, -2]
assert gs.read_gz(fp4)["houses"]["111"]["items"]["2589"][8] == int(gs.parsedate_to_datetime(sa.lm).timestamp())
gs.CACHE_DIR = os.path.join(tmp, "pricing")
gs.update_sales("repost", {"1": (2589, 20, "VERY_LONG")}, now=10000)
assert gs.update_sales("repost", {"2": (2589, 20, "VERY_LONG")}, now=13600)[1] == {}
gs.save_json("items-forever.json", {"2589": 10000})
assert gs.fetch_vendor_prices(api, [2589], False)["2589"] == 13
sample = hfeed((D + 1) * 86400, 80, 100, 2)
sample["houses"]["110"]["items"]["2589"].extend([0, 0, 0, D * 86400 + 50])
merged = {}
gs.add_to_history(merged, sample)
gs.add_to_history(merged, sample)
assert merged["110"]["2589"] == {D: [100, 80, 2, D * 86400 + 50, 1, 100]}
print("pricing v2 ok")
