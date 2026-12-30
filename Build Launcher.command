#!/bin/bash
# Finder can run this independently on an existing WinMac installation.
set -euo pipefail
cd "$(dirname "$0")"
src=tools/macos/launcher
version=$(awk -F'"' '/^version = "/ {print $2; exit}' Cargo.toml)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid Cargo workspace version" >&2; exit 1; }
bundle=WinMac.app/Contents
work=target/launcher
mkdir -p "$bundle/MacOS" "$bundle/Resources" "$work/WinMac.iconset"
export CLANG_MODULE_CACHE_PATH="$PWD/target/launcher-cache"
sources=("$src"/{Localization,Launch,Bindings,Controls,Update,Session,Style,SetupGuide,DualSense,App,CommunityModel,Community,Catalogue,ConfigFacts,Engine,SetupSteps,BenchmarkModel,BenchmarksPage,OpenApps,PlayPage,SettingsPage,SwitchesPage}.swift)
# The Command Line Tools' macOS 27 SDK declares SwiftUI's @State as a macro whose plugin only Xcode has; then the
# newest SDK they hold that builds the app is used.
if ! swiftc -target arm64-apple-macosx15.0 -O "${sources[@]}" -o "$work/WinMac" 2> "$work/swiftc.log"; then
  built=
  for sdk in $(ls -d "$(xcode-select -p)"/SDKs/MacOSX[0-9]*.sdk 2> /dev/null | sort -rV); do
    swiftc -sdk "$sdk" -target arm64-apple-macosx15.0 -O "${sources[@]}" -o "$work/WinMac" 2> /dev/null && { built=$sdk; break; }
  done
  [[ -n $built ]] || { cat "$work/swiftc.log" >&2; exit 1; }
  echo "The default SDK does not build the launcher; built with ${built##*/}"
fi
swift "$src/Icon.swift" "$work/WinMac.iconset"
iconutil -c icns "$work/WinMac.iconset" -o "$bundle/Resources/WinMac.icns"
# The switch descriptions and the chip table. `cargo test -p xtask` keeps the first complete.
cp "$src"/data/{switches,chips}.json "$bundle/Resources/"
rm -f "$bundle/Resources/switches.txt"
for table in "$src"/*.lproj/Localizable.strings; do
    plutil -lint "$table"
    lang=$(basename "$(dirname "$table")")
    mkdir -p "$bundle/Resources/$lang"
    cp "$table" "$bundle/Resources/$lang/"
done
cp "$src"/{update.sh,mirror-update.sh,mirrors.txt,release-signers.txt} "$bundle/Resources/"
cp "$src/Info.plist" "$bundle/"
plutil -replace CFBundleShortVersionString -string "$version" "$bundle/Info.plist"
mv -f "$work/WinMac" "$bundle/MacOS/"
codesign --force --sign - WinMac.app
echo "Open WinMac.app next to setup.sh to play."
