#!/usr/bin/env python3
# Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
# Anything that contains or is derived from this file must be fully open source, keep this file
# under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
# Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

"""Build src/ios/Resources/Localizable.xcstrings from tools/l10n/strings.json and
tools/l10n/translations/<lang>.json (English text -> translation).

It also builds src/ios/Resources/AppShortcuts.xcstrings, the Siri phrases, from tools/l10n/app_shortcuts.json
(English phrase -> language -> phrase; each phrase keeps ${applicationName} and its parameters).

Usage: python3 tools/l10n/build_catalog.py
Run extract_strings.py first when UI texts changed. Missing translations show English.
The file is written the way Xcode writes it ("key" : value) and keeps the order of the texts already in
it, new ones slotted in alphabetically, so a run only changes the lines that really changed.
"""
import glob, json, os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "..", "src", "ios", "Resources", "Localizable.xcstrings")
SHORTCUTS_OUT = os.path.join(HERE, "..", "..", "src", "ios", "Resources", "AppShortcuts.xcstrings")


def build_app_shortcuts():
    phrases = json.load(open(os.path.join(HERE, "app_shortcuts.json"), encoding="utf-8"))
    catalog = {"sourceLanguage": "en", "strings": {}, "version": "1.0"}
    for key in sorted(phrases, key=str.casefold):
        catalog["strings"][key] = {"extractionState": "manual", "localizations": {
            lang: {"stringUnit": {"state": "translated", "value": value}} for lang, value in sorted(phrases[key].items())}}
    with open(SHORTCUTS_OUT, "w", encoding="utf-8") as f:
        json.dump(catalog, f, ensure_ascii=False, indent=2, separators=(",", " : "))
        f.write("\n")

def ordered_keys(strings):
    """The texts in the order the current catalog has them (Xcode's own order), new texts inserted before
    the first existing text that sorts after them."""
    try:
        existing = [k for k in json.load(open(OUT, encoding="utf-8"))["strings"] if k in strings]
    except (OSError, ValueError, KeyError):
        existing = []
    known = set(existing)
    order = list(existing)
    for key in sorted(k for k in strings if k not in known):
        folded = key.casefold()
        at = next((i for i, k in enumerate(order) if k.casefold() > folded), len(order))
        order.insert(at, key)
    return order


def main():
    strings = json.load(open(os.path.join(HERE, "strings.json"), encoding="utf-8"))
    langs = {}
    for path in sorted(glob.glob(os.path.join(HERE, "translations", "*.json"))):
        langs[os.path.splitext(os.path.basename(path))[0]] = json.load(open(path, encoding="utf-8"))
    catalog = {"sourceLanguage": "en", "strings": {}, "version": "1.0"}
    for key in ordered_keys(strings):
        entry = {"extractionState": "manual", "localizations": {}}
        for lang, table in langs.items():
            value = table.get(key)
            if value:
                entry["localizations"][lang] = {"stringUnit": {"state": "translated", "value": value}}
        if not entry["localizations"]:
            del entry["localizations"]
        catalog["strings"][key] = entry
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(catalog, f, ensure_ascii=False, indent=2, separators=(",", " : "))
        f.write("\n")
    for lang, table in langs.items():
        done = sum(1 for k in strings if table.get(k))
        print(f"{lang}: {done}/{len(strings)}")
    build_app_shortcuts()

if __name__ == "__main__":
    main()
