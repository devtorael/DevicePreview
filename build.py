"""Builds the installable plugin: the loader with every src file embedded, written to the Roblox Plugins folder.
Run after any change:  python build.py   (Studio reloads local plugins when the file changes)."""
import os, re
SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "src")
FILES = ["DevicePreview.lua", "Sandbox.lua", "Scenarios.lua"]
OUT = os.path.join(os.environ["LOCALAPPDATA"], "Roblox", "Plugins", "DevicePreviewLoader.lua")

def long_string(text):
    n = 0
    while ("]" + "=" * n + "]") in text:
        n += 1
    eq = "=" * n
    return "[" + eq + "[\n" + text + "]" + eq + "]"

loader = open(os.path.join(SRC, "DevicePreviewLoader.server.lua"), encoding="utf-8").read()
entries = ",\n".join('\t["%s"] = %s' % (f, long_string(open(os.path.join(SRC, f), encoding="utf-8").read())) for f in FILES)
marker = "local EMBEDDED = nil"
assert marker in loader
loader = loader.replace(marker, "local EMBEDDED = {\n" + entries + "\n}", 1)
open(OUT, "w", encoding="utf-8").write(loader)
print("plugin gravado em", OUT)
