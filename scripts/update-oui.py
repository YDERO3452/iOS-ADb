#!/usr/bin/env python3
"""Regenerate Sources/AdbToolkit/Resources/oui.txt from silverwind/oui-data (BSD-2-Clause).

Usage: python3 scripts/update-oui.py
Output: PREFIX<TAB>VENDOR lines, sorted, MA-L (6 hex digits) only.
"""

import json
import os
import re
import urllib.request

SOURCE = "https://raw.githubusercontent.com/silverwind/oui-data/master/index.json"
OUT = os.path.join("Sources", "AdbToolkit", "Resources", "oui.txt")


def main() -> None:
    with urllib.request.urlopen(SOURCE, timeout=60) as response:
        data = json.loads(response.read())

    entries = []
    for key, value in data.items():
        if len(key) != 6 or not re.fullmatch(r"[0-9A-Fa-f]{6}", key):
            continue
        name = " ".join(value.split("\n", 1)[0].split())
        if not name or name == "IEEE Registration Authority":
            continue
        name = "".join(ch for ch in name if ch == "\t" or ord(ch) >= 32)
        if name:
            entries.append((key.upper(), name))
    entries.sort()

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as handle:
        for prefix, name in entries:
            handle.write(f"{prefix}\t{name}\n")
    print(f"wrote {len(entries)} OUI prefixes to {OUT}")


if __name__ == "__main__":
    main()
