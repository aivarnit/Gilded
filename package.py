"""Build dist/Gilded-<version>.zip (addon + sync app + README)."""
import pathlib, re, zipfile

root = pathlib.Path(__file__).resolve().parent
version = re.search(r"## Version: (\S+)", (root / "Gilded" / "Gilded.toc").read_text()).group(1)
out = root / "dist" / f"Gilded-{version}.zip"
out.parent.mkdir(exist_ok=True)
skip = {"config.json", "cache", "__pycache__"}
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for folder in ("Gilded", "GildedSync"):
        for p in sorted((root / folder).rglob("*")):
            if p.is_file() and not (skip & set(p.relative_to(root).parts)):
                z.write(p, p.relative_to(root))
    z.write(root / "README.md", "README.md")
print(out)
