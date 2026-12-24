#!/usr/bin/env python3
"""Copy the keyboard's typing log (App Group Library/TypingLog, see TypingRecorder) from a connected
iPhone with a developer build installed into runs/typinglog/ (git-ignored: it contains what was typed).

    python3 scripts/device_typinglog.py <device id or name> [--app build/.../Tippwerk.app] [--out runs/typinglog]

Then: swift run -c release lmtest --log-eval runs/typinglog --lm <model.gguf>
"""
from __future__ import annotations

import argparse
import glob
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("device")
    ap.add_argument("--app", help="built Tippwerk.app (for the bundle id)")
    ap.add_argument("--out", default="runs/typinglog")
    a = ap.parse_args()
    app = a.app or next(iter(sorted(glob.glob("build/*/Build/Products/Release-iphoneos/Tippwerk.app"))), None)
    if not app:
        sys.exit("no built Tippwerk.app found; pass --app")
    with open(Path(app) / "Info.plist", "rb") as f:
        group = "group." + plistlib.load(f)["CFBundleIdentifier"]
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        r = subprocess.run(["xcrun", "devicectl", "device", "copy", "from", "--device", a.device,
                            "--domain-type", "appGroupDataContainer", "--domain-identifier", group,
                            "--source", "Library/TypingLog", "--destination", tmp],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if r.returncode != 0:
            sys.exit("no typing log on the device yet (recording on? keyboard opened since the update?)")
        files = sorted(Path(tmp).rglob("*.jsonl"))
        for f in files:
            shutil.copy2(f, out / f.name)
    print(f"{len(files)} day files -> {out}/: " + ", ".join(f.name for f in files))


if __name__ == "__main__":
    main()
