#!/usr/bin/env python3
"""Pull the keyboard's performance measurements (App Group key status.perfStats, see PerfStats.swift)
from a connected iPhone with a developer build installed, and summarise them.

    python3 scripts/device_perf.py <device id or name> [--app build/.../Tippwerk.app]

Only the perfStats entry is read; the rest of the App Group preferences (settings, learned words)
stays in a temp dir that is deleted afterwards.
"""
from __future__ import annotations

import argparse
import datetime
import glob
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path


def summary(name: str, v: list[float]) -> str:
    if not v:
        return f"{name:16s} none"
    v = sorted(v)
    n = len(v)
    s = f"{name:16s} n={n:5d}  median {v[n // 2]:6.1f}  p95 {v[min(n - 1, n * 95 // 100)]:6.1f}  max {v[-1]:6.1f} ms"
    if name == "space":
        s += f"  >=16 ms: {sum(x >= 16 for x in v)}"
    return s


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("device")
    ap.add_argument("--app", help="built Tippwerk.app (for the bundle id)")
    a = ap.parse_args()
    app = a.app or next(iter(sorted(glob.glob("build/*/Build/Products/Release-iphoneos/Tippwerk.app"))), None)
    if not app:
        sys.exit("no built Tippwerk.app found; pass --app")
    with open(Path(app) / "Info.plist", "rb") as f:
        bundle = plistlib.load(f)["CFBundleIdentifier"]
    group = f"group.{bundle}"
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["xcrun", "devicectl", "device", "copy", "from", "--device", a.device,
                        "--domain-type", "appGroupDataContainer", "--domain-identifier", group,
                        "--source", "Library/Preferences", "--destination", tmp],
                       check=True, stdout=subprocess.DEVNULL)
        files = list(Path(tmp).rglob(f"{group}.plist"))
        if not files:
            sys.exit("no App Group preferences on the device")
        with open(files[0], "rb") as f:
            p = plistlib.load(f).get("status.perfStats")
    if not p:
        sys.exit("no measurements yet (type with the keyboard, then close it)")
    print(summary("typing", p.get("typing", [])))
    print(summary("space", p.get("space", [])))
    print(summary("pred", p.get("pred", [])))
    parts = p.get("parts") or {}
    if parts:
        print("while typing, per letter (mean ms; share of the total):")
        means = {k: sum(v) / len(v) for k, v in parts.items() if v}
        total = sum(means.values()) or 1
        for k, m in sorted(means.items(), key=lambda kv: -kv[1]):
            print(f"  {k:12s} mean {m:6.1f}  ({100 * m / total:4.1f}%)   " + summary("", parts[k]).strip())
    for key, label in (("typingByTag", "typing"), ("predByTag", "pred")):
        for tag, v in sorted((p.get(key) or {}).items()):
            print(summary(f"{label} {tag}", v))
    print(f"superseded {p.get('superseded')}  memory {p.get('footprint')} MB (peak {p.get('peak')}), "
          f"headroom {p.get('available')} MB  LM load {p.get('lmLoadMs')} ms  device {p.get('device')}")
    if p.get("updated"):
        print("updated", datetime.datetime.fromtimestamp(p["updated"]).strftime("%Y-%m-%d %H:%M"))


if __name__ == "__main__":
    main()
