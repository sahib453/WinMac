#!/bin/sh
# Checks whether Native ARM64 Wine + CrossArchitecture.framework are ready on this Mac
# and prints the exact WINMAC_WINE_ARM64=1 launch invocation when available.
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CROSSARCH="/System/Library/PrivateFrameworks/CrossArchitecture.framework"
ARM64_PREFIX="$ROOT/target/wineprefix-arm64-play-crossarch"

echo "=== WinMac Native ARM64 Readiness Check ==="
if [ -d "$CROSSARCH" ]; then
  echo "[OK] CrossArchitecture.framework present"
else
  echo "[--] CrossArchitecture.framework not found (Rosetta 2 path active)"
fi

if [ -d "$ARM64_PREFIX" ]; then
  echo "[OK] ARM64 CrossArch Wine prefix found at $ARM64_PREFIX"
  echo "Ready to launch with: WINMAC_WINE_ARM64=1 WINMAC_SET=m5-16gb RAYS=1 tools/macos/repro-native.sh <game.exe>"
else
  echo "[--] ARM64 prefix not built yet (run tools/macos/setup-arm64.sh to enable WINMAC_WINE_ARM64=1)"
fi
EOF
chmod +x tools/macos/check-arm64-readiness.sh

echo "=== Building release workspace ==="
"$CARGO_BIN" build --release

git add crates/winmac-gpu/src/pipeline/make.rs crates/winmac-gpu/src/metal/mod.rs tools/macos/check-arm64-readiness.sh
git commit -m "perf(gpu): scale compute_wait and hitch_ms floor to WINMAC_FRAME_RATE and add ARM64 readiness check"
git format-patch main..HEAD --stdout > ~/Desktop/winmac-m5-16gb-suite.patch
echo "=== Commit #9 built and exported to ~/Desktop/winmac-m5-16gb-suite.patch! ==="
git log --oneline main..HEAD
