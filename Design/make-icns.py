"""Renders icon-master.svg to PNGs and packs AppIcon.icns (needs playwright + chromium)."""
import struct, io, sys, pathlib
from playwright.sync_api import sync_playwright
here = pathlib.Path(__file__).parent
svg = (here / "icon-master.svg").read_text()
sizes = {"ic11": 32, "ic12": 64, "ic07": 128, "ic13": 256, "ic08": 256, "ic14": 512, "ic09": 512, "ic10": 1024}
png = {}
with sync_playwright() as p:
    b = p.chromium.launch(); pg = b.new_page(viewport={"width": 1024, "height": 1024})
    for s in sorted(set(sizes.values())):
        pg.set_content(f'<body style="margin:0;background:transparent"><div style="width:{s}px;height:{s}px">'
                       + svg.replace("<svg ", f'<svg width="{s}" height="{s}" ', 1) + "</div></body>")
        png[s] = pg.screenshot(omit_background=True, clip={"x": 0, "y": 0, "width": s, "height": s})
    b.close()
chunks = b"".join(t.encode() + struct.pack(">I", 8 + len(png[s])) + png[s] for t, s in sizes.items())
(here.parent / "Resources" / "AppIcon.icns").write_bytes(b"icns" + struct.pack(">I", 8 + len(chunks)) + chunks)
(here / "AppIcon-1024.png").write_bytes(png[1024])
print("ok")
