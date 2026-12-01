"""Run the addon tests under Lua 5.1 (pip install lupa)."""
import sys, pathlib
from lupa import lua51

tests = pathlib.Path(__file__).resolve().parent
root = pathlib.Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else tests.parent / "Gilded"
L = lua51.LuaRuntime(unpack_returned_tuples=True)
L.globals().ADDON_ROOT = str(root)
L.execute((tests / "wowmock.lua").read_text())
failed = L.execute((tests / "test_addon.lua").read_text())
sys.exit(1 if failed else 0)
