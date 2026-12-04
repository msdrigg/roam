#!/usr/bin/env python3
"""Drop strings the widget extension never looks up from its compiled tables.

The widget shares Shared/Localizable.xcstrings with the app, so every language
ships the app's full table. Run as a build phase after Copy Bundle Resources:
the keys the compiler extracted from the widget's own sources
(SWIFT_EMIT_LOC_STRINGS, one .stringsdata per Swift file) are kept, everything
else is removed. A lookup through a non-literal key is invisible to the
extractor and would fall back to the raw key, so widget code must use literals.
"""

import glob
import json
import os
import plistlib
import sys

TABLES = ("Localizable",)


def used_keys(objects_dir: str) -> dict[str, set[str]]:
    keys: dict[str, set[str]] = {table: set() for table in TABLES}
    for path in glob.glob(os.path.join(objects_dir, "*", "*.stringsdata")):
        with open(path, encoding="utf-8") as f:
            tables = json.load(f).get("tables", {})
        for table in TABLES:
            keys[table].update(item["key"] for item in tables.get(table, []))
    return keys


def prune(path: str, keep: set[str]) -> tuple[int, int]:
    with open(path, "rb") as f:
        raw = f.read()
    fmt = plistlib.FMT_BINARY if raw.startswith(b"bplist") else plistlib.FMT_XML
    table = plistlib.loads(raw)
    pruned = {k: v for k, v in table.items() if k in keep}
    with open(path, "wb") as f:
        plistlib.dump(pruned, f, fmt=fmt)
    return len(table), len(pruned)


def main() -> int:
    objects_dir = os.environ["OBJECT_FILE_DIR_normal"]
    resources = os.path.join(
        os.environ["TARGET_BUILD_DIR"], os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    )
    keys = used_keys(objects_dir)
    for table in TABLES:
        if not keys[table]:
            print(f"warning: no extracted {table} keys under {objects_dir}, leaving tables whole")
            continue
        for ext in ("strings", "stringsdict"):
            for path in sorted(glob.glob(os.path.join(resources, "*.lproj", f"{table}.{ext}"))):
                before, after = prune(path, keys[table])
                lproj = os.path.basename(os.path.dirname(path))
                print(f"{lproj}/{table}.{ext}: {before} -> {after} keys")
    return 0


if __name__ == "__main__":
    sys.exit(main())
