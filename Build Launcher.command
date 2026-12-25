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
swiftc -target arm64-apple-macosx15.0 -O "$src"/{Localization,Launch,Bindings,Controls,Update,Session,Style,SetupGuide,DualSense,App,CommunityModel,Community}.swift -o "$work/WinMac"
swift "$src/Icon.swift" "$work/WinMac.iconset"
iconutil -c icns "$work/WinMac.iconset" -o "$bundle/Resources/WinMac.icns"
# Reflect changes to documented switches and script defaults on each build.
LC_ALL=C grep -Eoh 'WINMAC_[A-Z0-9_]+|WINEMSYNC' \
    tools/macos/{repro-native,play-main-mac,rays,rays-compute,winmac}.sh \
    tools/macos/launcher/CommunityModel.swift \
    tools/macos/sets/16gb.txt docs/{tuning,macos,macos-arm64}.md winmac.example.toml |
    LC_ALL=C sort -u > "$bundle/Resources/switches.txt"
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
