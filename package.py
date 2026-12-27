"""Build the addon download.

  python package.py                 dist/Gilded-<version>.zip (addon + sync script + README)
  python package.py --with-data     the same, with the latest published prices and history inside
  python package.py --ready OUT     OUT/Gilded.zip: just the addon, filled from OUT/feed-us.json.gz
                                    and OUT/history-us.json.gz (used by the price feed workflow)
"""
import os, pathlib, re, sys, tempfile, zipfile

root = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(root / "GildedSync"))
import gilded_sync as gs

REGION = "us"
skip = {"config.json", "cache", "__pycache__"}


def data_files(folder):
    """SyncData.lua and HistoryData.lua text built from a folder holding the feed files."""
    folder = pathlib.Path(folder)
    out = {}
    with tempfile.TemporaryDirectory() as tmp:
        feed_path, hist_path = folder / f"feed-{REGION}.json.gz", folder / f"history-{REGION}.json.gz"
        if feed_path.exists():
            f = gs.read_gz(feed_path)
            p = os.path.join(tmp, "s.lua")
            gs.write_lua(p, f["ruleset"], f["rulesetName"], {int(k): v for k, v in f["houses"].items()},
                         f["vendorSell"], f["recipes"], [int(i) for i in f["vendorSell"]], f.get("salesSince"), f["time"], f.get("namedSince"))
            out["Gilded/Data/SyncData.lua"] = open(p, encoding="utf-8").read()
        if hist_path.exists():
            p = os.path.join(tmp, "h.lua")
            gs.write_history_lua(p, gs.read_gz(hist_path), gs.HISTORY_DAYS_BUNDLED)
            out["Gilded/Data/HistoryData.lua"] = open(p, encoding="utf-8").read()
    return out


def build(out, folders, data=None, readme=False):
    data = data or {}
    out.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for folder in folders:
            for p in sorted((root / folder).rglob("*")):
                rel = p.relative_to(root)
                if p.is_file() and not (skip & set(rel.parts)):
                    if rel.as_posix() in data:
                        z.writestr(rel.as_posix(), data[rel.as_posix()])
                    else:
                        z.write(p, rel)
        if readme:
            z.write(root / "README.md", "README.md")
    print(out, f"{out.stat().st_size / 1e6:.1f} MB")


def main(argv):
    if argv[:1] == ["--ready"]:
        folder = pathlib.Path(argv[1])
        data = data_files(folder)
        if len(data) < 2:
            print("Feed or history missing this run; leaving the published Gilded.zip as it is.")
            return
        build(folder / "Gilded.zip", ["Gilded"], data)
        return
    data = {}
    if argv[:1] == ["--with-data"]:
        with tempfile.TemporaryDirectory() as tmp:
            for name in (f"feed-{REGION}.json.gz", f"history-{REGION}.json.gz"):
                url = gs.published_url(name)
                try:
                    if not (url and gs.download(url, os.path.join(tmp, name))):
                        print("not published yet:", name)
                except Exception as e:
                    print("couldn't download", name, e)
            data = data_files(tmp)
    version = re.search(r"## Version: (\S+)", (root / "Gilded" / "Gilded.toc").read_text()).group(1)
    build(root / "dist" / f"Gilded-{version}.zip", ["Gilded", "GildedSync"], data, readme=True)


if __name__ == "__main__":
    main(sys.argv[1:])
