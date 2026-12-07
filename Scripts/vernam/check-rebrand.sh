#!/usr/bin/env bash
# VERNAM: rebrand checks (STATUS gap 10). Cheap, no build. Run after every upstream merge, a
# translation pull (Scripts/translation/pull-translations) included, and before a release.
#
# 1. Signal's app icons stay out of the bundle: no Signal/AppIcons/*.icon, no
#    preview but the default, no ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES.
# 2. No non-English InfoPlist.strings has a key. Signal's translations name Signal as the app;
#    without them iOS shows the English Vernam text from Info.plist. `--fix` empties them again.
# 3. Every purpose string (NS*UsageDescription) in Info.plist and en.lproj/InfoPlist.strings
#    names Vernam.
# 4. Every VERNAM_* key literal in the Swift code (OWSLocalizedString keys) is in
#    en.lproj/Localizable.strings, and every VERNAM_* key there is used.
# 5. VERNAM_* strings exist in English only. OWSLocalizedString falls back to en.lproj for them
#    (VernamLocalization); without that hook every other locale shows the raw key.
set -euo pipefail

FORK="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$FORK"
fail=0
fix=0
[ "${1:-}" = "--fix" ] && fix=1

# 1. App icons. The Vernam icon is Signal/AppIcon.xcassets/AppIcon.appiconset (rendered from
#    ~/git/vernam/design/icon.svg). Any Icon Composer .icon (Signal artwork) under Signal/AppIcons
#    must stay deleted: an AppIcon.icon would compete with the appiconset for the AppIcon name.
extra_icons=$(if [ -d Signal/AppIcons ]; then find Signal/AppIcons -maxdepth 1 -name '*.icon' | sort; fi)
if [ -n "$extra_icons" ]; then
  echo "FAIL: Signal's Icon Composer app icons are back (delete them):"
  echo "$extra_icons"
  fail=1
fi
if [ ! -f Signal/AppIcon.xcassets/AppIcon.appiconset/AppIcon-1024.png ]; then
  echo "FAIL: the Vernam app icon (Signal/AppIcon.xcassets/AppIcon.appiconset) is missing"
  fail=1
fi
extra_previews=$(find Signal/AppIcon.xcassets/AppIconPreview -maxdepth 1 -name '*.imageset' ! -name 'default.imageset' | sort)
if [ -n "$extra_previews" ]; then
  echo "FAIL: alternate icon previews are back (delete them):"
  echo "$extra_previews"
  fail=1
fi
if grep -q 'ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES' Signal.xcodeproj/project.pbxproj; then
  echo "FAIL: ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES is back in Signal.xcodeproj/project.pbxproj (delete the lines)"
  fail=1
fi
if grep -q 'Signal-180x180' Signal/AppIcon.xcassets/AppIconPreview/default.imageset/Contents.json; then
  echo "FAIL: the default icon preview is Signal's logo again (Vernam-180x180.png)"
  fail=1
fi

# 2. Non-English InfoPlist.strings carry no key.
header='/* VERNAM: Signal'"'"'s translated purpose strings name Signal as the app. They are removed, so iOS shows the
   English Vernam text from Info.plist. Scripts/vernam/check-rebrand.sh fails if a translation merge adds keys back. */'
for f in Signal/translations/*.lproj/InfoPlist.strings; do
  case "$f" in Signal/translations/en.lproj/*) continue ;; esac
  if grep -qE '^[[:space:]]*"?[A-Za-z]+"?[[:space:]]*=' "$f"; then
    if [ "$fix" = 1 ]; then
      printf '%s\n' "$header" > "$f"
      echo "fixed: $f"
    else
      echo "FAIL: $f has keys again (a translation merge?); run $0 --fix"
      fail=1
    fi
  fi
done

# 3. Purpose strings name Vernam.
while IFS= read -r line; do
  case "$line" in *Vernam*) ;; *) echo "FAIL: en.lproj/InfoPlist.strings: $line"; fail=1 ;; esac
done < <(grep -E '^NS[A-Za-z]+UsageDescription' Signal/translations/en.lproj/InfoPlist.strings)
for key in $(grep -oE '<key>NS[A-Za-z]+UsageDescription</key>' Signal/Signal-Info.plist | sed -E 's/<\/?key>//g'); do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" Signal/Signal-Info.plist)
  case "$value" in *Vernam*) ;; *) echo "FAIL: Signal-Info.plist $key: $value"; fail=1 ;; esac
done

# 4. VERNAM_* strings in code and in Localizable.strings match.
strings=Signal/translations/en.lproj/Localizable.strings
# Any "VERNAM_*" literal in Swift counts as a use (calls may span lines).
used=$(grep -rhoE '"VERNAM_[A-Z0-9_]+"' Signal SignalServiceKit SignalUI SignalNSE SignalShareExtension --include='*.swift' \
  | tr -d '"' | sort -u || true)
defined=$(grep -oE '^"VERNAM_[A-Z0-9_]+"' "$strings" | tr -d '"' | sort -u || true)
missing=$(comm -23 <(printf '%s\n' "$used") <(printf '%s\n' "$defined") | grep -v '^$' || true)
unused=$(comm -13 <(printf '%s\n' "$used") <(printf '%s\n' "$defined") | grep -v '^$' || true)
if [ -n "$missing" ]; then
  echo "FAIL: VERNAM_* keys used in code but not in $strings:"
  echo "$missing"
  fail=1
fi
if [ -n "$unused" ]; then
  echo "FAIL: VERNAM_* keys in $strings that no code uses:"
  echo "$unused"
  fail=1
fi

# 5. The English fallback for VERNAM_* keys.
if ! grep -qF 'if result == key, key.hasPrefix("VERNAM_") { return VernamLocalization.english(key, tableName: tableName) }' SignalServiceKit/Util/OWSLocalizedString.swift; then
  echo "FAIL: OWSLocalizedString lost its VERNAM_* English fallback (other locales show raw keys)"
  fail=1
fi
other=$(grep -l '^"VERNAM_' Signal/translations/*.lproj/Localizable.strings | grep -v '/en.lproj/' || true)
if [ -n "$other" ]; then
  echo "NOTE: VERNAM_* keys in a non-English table (a translation now overrides the English fallback):"
  echo "$other"
fi

if [ "$fail" = 0 ]; then echo "rebrand: ok"; fi
exit "$fail"
