#!/bin/bash
# Exercise the installer and launcher in a disposable checkout with an allowlisted PATH.
set -eu
src="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap '/bin/rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p bin target tools/macos/fsr4 "mock runtime/src" "mock runtime/build"
cp "$src/fsr4/install.sh" tools/macos/fsr4/
cp "$src/repro-native.sh" tools/macos/
export WINMAC_FSR4_ROOT="$tmp/mock runtime"
export WINDOWS_CC="$tmp/bin/unused-compiler"
export HOME="$tmp/home"
unset WINE WINMAC_WINE_ARM64 WINMAC_SET WINMAC_METAL_CC WINMAC_LLVM_MINGW BASH_ENV ENV BRIDGE_DIR WINMAC_METAL_DLL WINEDLLPATH WINMAC_FSR4 WINMAC_FSR4_MODE WINMAC_FSR4_PORT WINMAC_APPLE78
for cmd in sh bash cat dirname mkdir mktemp rm mv tr grep rmdir; do
    ln -s "$(command -v "$cmd")" "bin/$cmd"
done
export PATH="$tmp/bin"
printf '#!/bin/sh\nexit 99\n' > bin/unused-compiler
printf '#!/bin/sh\n[ "$*" = "-f metal" ]\n' > bin/xcrun
printf '#!/bin/sh\nexit 1\n' > bin/pgrep
printf '#!/bin/sh\nexit 0\n' > bin/python3
/bin/chmod +x bin/{unused-compiler,xcrun,pgrep,python3}

printf '%s\n' '[ "$1" = --check ] && [ "$2" = "$WINMAC_FSR4_ROOT" ]' > tools/macos/fsr4/build.sh

/bin/cat > tools/macos/fsr4/smoke.sh <<'SMOKE'
set -eu
[ "$WINMAC_FSR4" = 1 ]
echo "checking $WINMAC_FSR4_MODE" >&2
if [ "$WINMAC_BRIDGE_ARCH" = arm64 ]; then PASS_MODES=${ARM_PASS_MODES-$PASS_MODES}; fi
case " $PASS_MODES " in *" $WINMAC_FSR4_MODE "*) exit 0 ;; *) exit 7 ;; esac
SMOKE
/bin/cat > tools/macos/metal-bridge.sh <<'BRIDGE'
set -eu
[ "$WINMAC_BUILD_FSR4" = 1 ]
echo built >> bridge.calls
[ "${FAIL_BRIDGE:-0}" = 0 ] || exit 8
prefix=x86_64
if [ "$WINMAC_BRIDGE_ARCH" = arm64 ]; then prefix=aarch64; fi
mkdir -p "$1/$prefix-windows" "$1/$prefix-unix"
echo mock > "$1/$prefix-windows/winmac_metal.dll"
echo mock > "$1/$prefix-unix/winmac_metal.so"
BRIDGE
/bin/cat > tools/macos/play-main-mac.sh <<'PLAY'
case "$WINMAC_FSR4" in
    1) [ "${WINEDLLPATH%%:*}" != "$PWD/target/metal" ] || exit 1 ;;
    0) [ "${WINEDLLPATH%%:*}" != "$PWD/target/metal-fsr4" ] || exit 1 ;;
    *) exit 1 ;;
esac
printf '%s\n' "${WINEDLLPATH%%:*}"
PLAY

all="lite lite-pixfix full full-exact full-lossy"
validation=target/metal-fsr4/validated-modes
install() { PASS_MODES="$1" FAIL_BRIDGE="${2:-0}" sh tools/macos/fsr4/install.sh > install.log 2>&1; }
launch() { WINMAC_FSR4=1 WINMAC_FSR4_MODE="$1" bash tools/macos/repro-native.sh fake.exe 2> launch.log; }
fail() { printf '%s\n' "$*" >&2; /bin/cat install.log >&2; exit 1; }
check_logs() {
    for mode in $all; do
        grep -qx "checking $mode" "target/fsr4-smoke-x86_64-$mode.log" || fail "missing log for $mode"
    done
}
if install ""; then fail "all smoke checks failed but the installer returned 0"; fi
[ ! -e "$validation" ] && [ ! -e bridge.calls ] || fail "all-failed install published readiness or built the bridge"
check_logs
echo "PASS all failed"
[ "${1:-}" != all-failed ] || exit 0

install "$all" || fail "all-pass install failed"
grep -q '^fsr4: ready\.' install.log || fail "all-pass install did not report ready"
for mode in $all; do
    [ "$(launch "$mode")" = "$tmp/target/metal-fsr4" ] || fail "$mode did not select the validated bridge"
done
check_logs
echo "PASS all passed"

mkdir -p "$tmp/other runtime/build"
[ "$(WINMAC_FSR4_ROOT="$tmp/other runtime" launch "")" = "$tmp/target/metal" ] ||
    fail "validation for a different runtime was accepted"
/usr/bin/touch -t 200001010000 "$validation"
[ "$(launch "")" = "$tmp/target/metal" ] || fail "validation older than the bridge was accepted"
[ "$(BRIDGE_DIR=custom launch "")" = "$tmp/target/custom" ] || fail "explicit bridge override was ignored"
echo "PASS runtime binding, stale validation and explicit bridge override"

# The runtime note alone identifies where the model files live, including on older installations.
mv "$validation" saved-validation
[ "$(WINMAC_FSR4_ROOT= launch "")" = "$tmp/target/metal" ] || fail "legacy installation selected without validation"
printf '%s\n' "$WINMAC_FSR4_ROOT" lite damaged > "$validation"
[ "$(launch "")" = "$tmp/target/metal" ] || fail "a damaged record enabled a mode"
[ "$(BRIDGE_DIR=metal-fsr4 launch "")" = "$tmp/target/metal" ] || fail "the standard FSR 4 bridge bypassed validation"
[ "$(BRIDGE_DIR=metal-speaker-trial WINMAC_DUALSENSE_SPEAKER=1 launch "")" = "$tmp/target/metal-speaker-trial" ] ||
    fail "fallback lost the wired speaker bridge"
echo "PASS legacy and damaged records, and speaker bridge fallback"

install "lite full-exact" || fail "partial install failed"
! grep -q '^fsr4: ready\.' install.log || fail "partial install reported full readiness"
[ "$(launch "")" = "$tmp/target/metal-fsr4" ] || fail "validated Lite did not remain the default"
[ "$(launch full-exact)" = "$tmp/target/metal-fsr4" ] || fail "validated full-exact was blocked"
[ "$(launch full)" = "$tmp/target/metal" ] || fail "unvalidated full was selected"
echo "PASS partial with Lite"

install "full" || fail "partial install without Lite failed"
[ "$(launch "")" = "$tmp/target/metal" ] || fail "unvalidated default Lite was selected"
[ "$(launch full)" = "$tmp/target/metal-fsr4" ] || fail "validated full was blocked"
echo "PASS partial without Lite"

if install "$all" 1; then fail "bridge failure returned 0"; else [ "$?" = 8 ] || fail "bridge exit status was lost"; fi
[ ! -e "$validation" ] || fail "bridge failure left readiness published"
[ "$(launch full)" = "$tmp/target/metal" ] || fail "old bridge was picked after build failure"
echo "PASS bridge failure"

install "$all" || fail "reinstall setup failed"
if install ""; then fail "all-failed revalidation returned 0"; fi
[ ! -e "$validation" ] || fail "revalidation left old readiness published"
[ -s target/metal-fsr4/x86_64-windows/winmac_metal.dll ] || fail "revalidation removed the old bridge"
[ "$(launch "")" = "$tmp/target/metal" ] || fail "legacy bridge without validation was picked"
check_logs
echo "PASS failed revalidation and legacy fallback"

mkdir -p "$WINMAC_FSR4_ROOT/tools/fsr412" "$WINMAC_FSR4_ROOT/src/fsr41x"
: > "$WINMAC_FSR4_ROOT/tools/fsr412/rg_heads_weights.py"
: > "$WINMAC_FSR4_ROOT/src/fsr41x/fsr41x_reduced_grid.h"
all="$all lite-rg full-rg"
install "$all" || fail "seven-mode install failed"
grep -q '^fsr4: ready\.' install.log || fail "seven-mode install did not report ready"
check_logs
[ "$(WINMAC_FSR4_ROOT= launch full-rg)" = "$tmp/target/metal-fsr4" ] || fail "recorded runtime or reduced-grid mode was ignored"
echo "PASS seven-mode installation and runtime note"

mv target/metal-fsr4 shared-bridge
/bin/ln -s "$tmp/shared-bridge" target/metal-fsr4
install "lite" || fail "revalidation of linked bridge failed"
test -L target/metal-fsr4 || fail "revalidation replaced the linked bridge directory"
[ "$(launch "")" = "$tmp/target/metal-fsr4" ] || fail "validated linked bridge was ignored"
[ "$(launch full-rg)" = "$tmp/target/metal" ] || fail "linked bridge kept a stale mode"
echo "PASS linked bridge revalidation"

# Each architecture must use the results of its own probe.
export WINMAC_METAL_CC="$WINDOWS_CC" WINMAC_MSC_LIB=mock ARM_PASS_MODES=full
mkdir -p target/metal-arm64/{aarch64-windows,aarch64-unix}
echo mock > target/metal-arm64/aarch64-windows/winmac_metal.dll
echo mock > target/metal-arm64/aarch64-unix/winmac_metal.so
install lite || fail "dual-architecture install failed"
[ "$(launch lite)" = "$tmp/target/metal-fsr4" ] || fail "lost x86_64 validation"
[ "$(WINMAC_WINE_ARM64=1 WINMAC_FSR4_ROOT= launch full)" = "$tmp/target/metal-arm64-fsr4" ] || fail "ARM64 full unavailable"
[ "$(WINMAC_WINE_ARM64=1 launch lite)" = "$tmp/target/metal-arm64" ] || fail "ARM64 reused x86_64 validation"
echo "PASS independent architecture checks"

export WINDOWS_CC="$tmp/missing" ARM_PASS_MODES=""
if install "$all"; then fail "all ARM64 checks failed but installation succeeded"; fi
if grep -q '^fsr4: ready' install.log; then fail "failed ARM64 install reported ready"; fi
[ "$(WINMAC_WINE_ARM64=1 launch full)" = "$tmp/target/metal-arm64" ] || fail "stale ARM64 validation"
[ "$(launch lite)" = "$tmp/target/metal-fsr4" ] || fail "ARM64-only retry invalidated x86_64"
echo "PASS ARM64-only failure and fallback"

export WINDOWS_CC="$tmp/bin/unused-compiler" ARM_PASS_MODES=lite
if install ""; then fail "all x86_64 checks failed but installation succeeded"; fi
[ "$(launch lite)" = "$tmp/target/metal" ] || fail "failed x86_64 validation remained active"
[ "$(WINMAC_WINE_ARM64=1 launch lite)" = "$tmp/target/metal-arm64-fsr4" ] || fail "x86_64 failure blocked ARM64 checks"
echo "PASS ARM64 validation after x86_64 failure"
