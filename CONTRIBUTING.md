# Contributing to EspressU

Thanks for helping. Pull requests are welcome.

## Before you send a pull request

- Keep changes small and focused, one topic per pull request.
- Never add keys, firmware, games, certificates or passwords.
- Keep the licence headers of existing files in place.
- Put the right header on new files (see below).

## Licences of your contribution

Which licence your contribution falls under depends on the file you change.

| Where | Licence | What it means for your contribution |
| --- | --- | --- |
| Most of the repository | [MPL-2.0](LICENSE.txt) | Your contribution is under MPL-2.0 too. |
| Files written by EspressU (the header says so) | [EspressU Licence](LICENSES/EspressU-Licence.txt) | Non-commercial, fully open source, credit EspressU. Your contribution stays under that licence, with the same rights for EspressU as in the Crema Licence. |
| `src/ios/App/Crema/` (touch controls) | [Crema Licence](src/ios/App/Crema/LICENSE.txt) | Your contribution stays under the Crema Licence. By sending it you confirm that you wrote it and may give it away, and you give EspressU the right to use, change and relicense it, as described in section 7 of that licence. |

Muffin and other third-party files keep their own licences.

## New files

- **In `src/ios/App/Crema/`:** use the Crema header from the other files in that folder.
- **Other new files written by EspressU:** use the EspressU Licence header from an existing EspressU file.

## Code from other projects

- Do not copy code into the Crema folder from other projects.
- Do not copy Crema code into other projects unless you follow the Crema Licence: non-commercial, fully open source, credit EspressU.

## Texts and translations

The app's texts are in English in the code and translated into 11 languages. The translations live in
`tools/l10n/translations/<language>.json`; `src/ios/Resources/Localizable.xcstrings` is built from them, so
do not edit the catalog by hand. After adding or changing a text the user can see:

1. `python3 tools/l10n/extract_strings.py` collects the texts into `tools/l10n/strings.json`.
2. Add the translation of each new text to every file in `tools/l10n/translations/`. Keep each `%@` (a value
   such as a name or a number); use `%1$@`, `%2$@` when a language needs the values in another order.
3. `python3 tools/l10n/build_catalog.py` writes the catalog.
4. `python3 tools/l10n/check.py` must print `OK`.

In Swift, pass a fixed text straight to `Text("...")`, `Button("...")` and similar. A text held in a
`String` variable is shown as it is, so wrap it in `loc(...)`; for texts with values use `locf` and `locn`
(singular and plural) with `%@`, not string interpolation. Texts only developers read (logs, reports,
diagnostics) stay English: see `DEV_FILES` in `extract_strings.py` and `tools/l10n/exclude.txt`.
