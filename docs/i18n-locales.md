# Locale Add/Update Touch Points

This document highlights the touch points and workflow used to add or update locales (e.g., `pt-br`, `no`) in this repo.

## Quick Checklist
1. Add i18n source file under `bin/i18n/json/<locale>.json`.
2. Build/verify locale JSON into `src/rfsuite/i18n/<locale>.json`.
3. Add locale to workflow matrices so per-locale ZIPs are built.
4. Nothing to add to the Radio Updater: it lists a locale from the release ZIP name (see section 4).
5. Add sound pack sources and generated audio (if applicable).
6. (Optional) Update demo links or docs that mention locales.

## Touch Points (By Area)
### 1) i18n Source Files (authoritative inputs)
Single-file locale sources (authoritative inputs):
- `bin/i18n/json/<locale>.json`

### 2) Locale JSON (generated output)
Build or update:
- `src/rfsuite/i18n/<locale>.json`

Built by (sync/copy):
- `bin/i18n/build-single-json.py --only <locale>`

### 3) CI/Workflows (per-locale builds)
Add/remove locales in the language matrix:
- `.github/workflows/pr.yml`
- `.github/workflows/push.yml`
- `.github/workflows/release.yml`
- `.github/workflows/snapshot.yml`

These workflows:
- Build merged JSON per locale.
- Resolve `@i18n(...)@` tags for each locale.
- Package per-locale ZIPs.
- Copy per-locale sound packs into the staged tree.

### 4) Radio Updater (locale selection + asset naming)
The [Rotorflight Radio Updater](https://github.com/rotorflight/radio-updater) has no locale list to edit. It offers a
locale for each release ZIP named `rotorflight-lua-ethos-suite-lite-<version>-<locale>.zip`, the name the release workflow gives it (the name is matched in its
`src/catalog.ts`). So a new locale appears once a release ships that ZIP. The `i18n/languages.json` in that repo
lists the updater's own interface languages, not the suite's locales.

### 5) Sound Packs (optional but recommended)
If you support spoken audio:
- `bin/sound-generator/json/<locale>.json` (TTS strings)
- `bin/sound-generator/soundpack/<locale>/` (generated audio)
- `bin/sound-generator/generate-all.bat` (voice presets per locale)

Note:
- The release packaging steps copy `bin/sound-generator/soundpack/<locale>` into the locale build if present.
- Check a locale's manifest against the suite's audio tree before you generate or ship it, offline and without speech credentials:
  From `bin/sound-generator/`: `python generate-googleapi.py --json json/<locale>.json --base-dir <locale> --variant <variant> --check`
  It exits 1 for a declared file without a WAV, a WAV without a manifest entry (except `adjfunctions/`, which the suite generates), or a key
  that `en.json` declares and the locale lacks. Entries without a translation are listed but do not fail the check.

### 6) Demo/Docs (optional)
If you want demo links for the new locale:
- `demo/readme.md`

## Suggested Workflow
1. Add/update translation JSON under `bin/i18n/json/<locale>.json`.
2. Run `bin/i18n/update-max-lengths.py` to refresh per-key `max_length` in `en.json`.
3. Run `bin/i18n/build-single-json.py --only <locale>` to rebuild `src/rfsuite/i18n/<locale>.json`.
3. Add `<locale>` to all workflow matrices.
4. Nothing to add to the Radio Updater; a release ZIP named `rotorflight-lua-ethos-suite-lite-<version>-<locale>.zip` lists the locale.
5. Add or generate sound packs (if used).
6. (Optional) Update demo/docs to mention the new locale.

