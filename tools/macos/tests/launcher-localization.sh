#!/bin/bash
# Run after Build Launcher.command, including against the unpacked release.
set -euo pipefail
cd "$(dirname "$0")/../../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for code in en zh-Hans; do
    table="$code.lproj/Localizable.strings"
    cmp "tools/macos/launcher/$table" "WinMac.app/Contents/Resources/$table"
    cp -R "WinMac.app/Contents/Resources/$code.lproj" "$work/"
done
for data in switches.json chips.json; do
    cmp "tools/macos/launcher/data/$data" "WinMac.app/Contents/Resources/$data"
    cp "WinMac.app/Contents/Resources/$data" "$work/"
done
swiftc tools/macos/launcher/{Localization,Launch,Update,CommunityModel,Catalogue,ConfigFacts,Engine,BenchmarkModel}.swift \
    tools/macos/tests/LocalizationTests.swift -o "$work/test"
"$work/test" -AppleLanguages '(en)' en > "$work/english"
"$work/test" -AppleLanguages '(zh-Hans)' zh-Hans > "$work/chinese"
"$work/test" -AppleLanguages '(fr)' en > "$work/fallback"
"$work/test" -AppleLanguages '(en)' -launcherLanguage zh-Hans zh-Hans > "$work/manual"
"$work/test" -AppleLanguages '(zh-Hans)' -launcherLanguage en en > "$work/override"
for output in chinese fallback manual override; do
    cmp "$work/english" "$work/$output"
done
cat "$work/english"
