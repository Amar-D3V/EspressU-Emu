#!/usr/bin/env python3
# Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
# Anything that contains or is derived from this file must be fully open source, keep this file
# under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
# Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

"""Check that the string catalog is complete and matches the translation tables.

Usage: python3 tools/l10n/check.py
Run after extract_strings.py and build_catalog.py. Exits with 1 when something needs fixing:
  - a text in strings.json has no translation for some language,
  - the catalog differs from what build_catalog.py would write (it was edited by hand or by Xcode,
    so the next build_catalog.py run would drop those changes),
  - a translation lost or gained a %@ placeholder, which would crash or garble String(format:).
"""
import glob, json, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
CATALOG = os.path.join(HERE, "..", "..", "src", "ios", "Resources", "Localizable.xcstrings")


def placeholders(text):
    # %@ and positional %1$@; %% is a literal percent sign
    return sorted(re.findall(r"%(?:\d+\$)?@", text.replace("%%", "")))


def main():
    strings = json.load(open(os.path.join(HERE, "strings.json"), encoding="utf-8"))
    tables = {}
    for path in sorted(glob.glob(os.path.join(HERE, "translations", "*.json"))):
        tables[os.path.splitext(os.path.basename(path))[0]] = json.load(open(path, encoding="utf-8"))
    catalog = json.load(open(CATALOG, encoding="utf-8"))["strings"]
    problems = 0

    for lang, table in tables.items():
        missing = [k for k in strings if not table.get(k)]
        if missing:
            problems += len(missing)
            print(f"{lang}: {len(missing)} untranslated, e.g. {missing[:3]}")
        for key in strings:
            value = table.get(key)
            if not value:
                continue
            want = placeholders(key)
            have = [p.replace(p[1:-1], "") if "$" in p else p for p in placeholders(value)]
            if len(want) != len(have):
                problems += 1
                print(f"{lang}: placeholder count differs in {key!r} -> {value!r}")

    extra = [k for k in catalog if k not in strings]
    if extra:
        problems += len(extra)
        print(f"catalog has {len(extra)} texts that strings.json does not, e.g. {extra[:3]}")
    for key in strings:
        locs = catalog.get(key, {}).get("localizations", {})
        for lang, table in tables.items():
            expected = table.get(key)
            actual = locs.get(lang, {}).get("stringUnit", {}).get("value")
            if expected and actual != expected:
                problems += 1
                print(f"catalog out of date for {lang}: {key!r}")
                break

    if problems:
        print(f"{problems} problem(s). Fix the tables, then run build_catalog.py.")
        sys.exit(1)
    print(f"OK: {len(strings)} texts, {len(tables)} languages, catalog matches the tables")


if __name__ == "__main__":
    main()
