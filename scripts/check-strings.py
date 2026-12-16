#!/usr/bin/env python3
"""Checks that every Chinese string the compiler pulled out of the app has
an English translation in the String Catalog.

Run after an Xcode build: `scripts/check-strings.py build/DerivedData`.
Xcode writes the strings it extracts (Text("…"), String(localized: "…"),
…) into .stringsdata files next to the object files; their keys are what
the app looks up at run time, interpolations already turned into format
specifiers (%lld, %@). A key with Chinese in it and no English in the
catalog would show in Chinese on an English phone, so the check fails and
lists them. See docs/ARCHITECTURE.md, "Languages".
"""

import json
import os
import plistlib
import re
import sys

CATALOG = "App/Resources/Localizable.xcstrings"
CJK = re.compile(r"[㐀-鿿＀-￯　-〿]")


def read(path):
    with open(path, "rb") as f:
        raw = f.read()
    try:
        return json.loads(raw)
    except ValueError:
        return plistlib.loads(raw)


def extracted(derived):
    keys = {}
    for root, _, files in os.walk(derived):
        for name in files:
            if not name.endswith(".stringsdata"):
                continue
            path = os.path.join(root, name)
            try:
                data = read(path)
            except Exception as error:  # noqa: BLE001
                print(f"::warning::can't read {path}: {error}")
                continue
            source = data.get("source", path)
            for table, entries in (data.get("tables") or {}).items():
                if table != "Localizable":
                    continue
                for entry in entries:
                    key = entry.get("key")
                    if key and CJK.search(key):
                        keys.setdefault(key, set()).add(os.path.basename(source))
    return keys


def main():
    derived = sys.argv[1] if len(sys.argv) > 1 else "build/DerivedData"
    if not os.path.exists(CATALOG):
        print(f"No {CATALOG} yet, nothing to check.")
        return 0
    catalog = read(CATALOG)["strings"]
    english = {k for k, v in catalog.items() if "en" in (v.get("localizations") or {})}
    keys = extracted(derived)
    if not keys:
        print("::error::No .stringsdata found: is SWIFT_EMIT_LOC_STRINGS on?")
        return 1
    missing = sorted(k for k in keys if k not in english)
    print(f"{len(keys)} Chinese keys extracted, {len(missing)} without English.")
    if missing:
        lines = [f"- `{json.dumps(k, ensure_ascii=False)}` ({', '.join(sorted(keys[k]))})" for k in missing]
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a") as f:
                f.write("### Strings without English\n\n" + "\n".join(lines) + "\n")
        print("MISSING-JSON " + json.dumps(missing, ensure_ascii=False))
        for line in lines:
            print(f"::error::no English for {line[2:]}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
