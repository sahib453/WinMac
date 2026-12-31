#!/bin/bash
# Exercise the installer and launcher in a disposable checkout with an allowlisted PATH.
set -eu
src="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap '/bin/rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p bin target tools/macos/fsr4 "mock runtime/src" "mock runtime/build"/{fsr412_native_1080,fsr411_native_1080,fsr411_native_1080_lossy}
for model in "mock runtime/build"/*; do echo mock > "$model/weights"; done
echo mock > "mock runtime/src/fsr411_runtime.h"
mkdir "mock runtime/build/fsr412_1080_mock"
echo mock > "mock runtime/build/fsr412_1080_mock/bindings.json"
cp "$src/fsr4/"{install,validation}.sh tools/macos/fsr4/
cp "$src/repro-native.sh" tools/macos/
export WINMAC_FSR4_ROOT="$tmp/mock runtime"
export WINDOWS_CC="$tmp/bin/unused-compiler"
export HOME="$tmp/home"
unset WINE WINMAC_WINE_ARM64 WINMAC_SET WINMAC_METAL_CC WINMAC_LLVM_MINGW BASH_ENV ENV BRIDGE_DIR WINMAC_METAL_DLL WINEDLLPATH WINMAC_FSR4 WINMAC_FSR4_MODE WINMAC_FSR4_PORT WINMAC_APPLE78
for cmd in sh bash cat dirname mkdir mktemp rm mv tr grep rmdir tail stat cp lockf; do
    ln -s "$(command -v "$cmd")" "bin/$cmd"
done
export PATH="$tmp/bin"
printf '#!/bin/sh\nexit 99\n' > bin/unused-compiler
printf '#!/bin/sh\n[ "$*" = "metal --version" ]\n' > bin/xcrun
printf '#!/bin/sh\nexit 1\n' > bin/pgrep
printf '#!/bin/sh\nexit 0\n' > bin/python3
/bin/chmod +x bin/{unused-compiler,xcrun,pgrep,python3}

printf '%s\n' '[ "$1" = --check ] && [ "$2" = "$WINMAC_FSR4_ROOT" ]' > tools/macos/fsr4/build.sh

/bin/cat > tools/macos/fsr4/smoke.sh <<'SMOKE'
set -eu
[ "$WINMAC_FSR4" = 1 ]
echo "checking $WINMAC_FSR4_MODE" >&2
if [ "${WINMAC_BRIDGE_ARCH:-x86_64}" = arm64 ]; then PASS_MODES=${ARM_PASS_MODES-$PASS_MODES}; fi
case " $PASS_MODES " in *" $WINMAC_FSR4_MODE "*) exit 0 ;; *) exit 7 ;; esac
SMOKE
/bin/cat > tools/macos/metal-bridge.sh <<'BRIDGE'
set -eu
[ "$WINMAC_BUILD_FSR4" = 1 ]
[ ! -e "$1/validated-modes" ] || exit 9
echo built >> bridge.calls
[ "${FAIL_BRIDGE:-0}" = 0 ] || exit 8
prefix=x86_64
if [ "${WINMAC_BRIDGE_ARCH:-x86_64}" = arm64 ]; then prefix=aarch64; fi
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
mkdir -p target/metal/{x86_64-windows,x86_64-unix}
echo mock > target/metal/x86_64-windows/winmac_metal.dll
echo mock > target/metal/x86_64-unix/winmac_metal.so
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
if grep -q '^fsr4: ready' install.log; then fail "all failed reported ready"; fi
echo "PASS all failed"
[ "${1:-}" != all-failed ] || exit 0

install "$all" || fail "all-pass install failed"
grep -q '^fsr4: ready\.' install.log || fail "all-pass install did not report ready"
for mode in $all; do
    [ "$(launch "$mode")" = "$tmp/target/metal-fsr4" ] || fail "$mode did not select the validated bridge"
done
check_logs
echo "PASS all passed"

lock=target/.fsr4-install.lock
exec 8>>"$lock"
lockf -t 0 8
if install ""; then fail "a concurrent installer got the lock"; fi
[ -f "$lock" ] && [ -s "$validation" ] || fail "busy installer lost its lock or record"
exec 8>&-
# Interrupt after the runtime note is published, before the final rename.
cat > bin/mv-test <<'STUB'
#!/bin/sh
case "$3" in */validated-modes) kill -TERM "$PPID"; exit 1 ;; esac
exec /bin/mv "$@"
STUB
/bin/chmod +x bin/mv-test
/bin/mv bin/mv-test bin/mv
if install "$all"; then fail "interrupted publication succeeded"; fi
lockf -kt 0 "$lock" /usr/bin/true && [ ! -e "$validation" ] || fail "interruption left a lock or a record"
rm bin/mv
/bin/ln -s /bin/mv bin/mv
install "$all" || fail "retry after interruption failed"
[ "$(launch lite)" = "$tmp/target/metal-fsr4" ] || fail "retry did not publish"
echo "PASS live lock, interrupted publication and lock recovery"

echo changed > "$WINMAC_FSR4_ROOT/build/fsr412_native_1080/weights"
[ "$(launch lite)" = "$tmp/target/metal" ] || fail "changed Lite weights were accepted"
[ "$(launch full)" = "$tmp/target/metal-fsr4" ] || fail "changing Lite invalidated full"
so=target/metal-fsr4/x86_64-unix/winmac_metal.so
cp -p "$so" replacement
mv replacement "$so"
[ "$(launch full)" = "$tmp/target/metal" ] || fail "a replacement bridge reused the old result"
WINDOWS_CC="$tmp/missing" install "$all" || fail "ready-built engine install failed"
[ "$(launch lite)" = "$tmp/target/metal-fsr4" ] || fail "ready-built engine fallback lost validation"
echo "PASS model and bridge replacement, ready-built engine retry"

mv "$WINMAC_FSR4_ROOT/build/fsr412_native_1080/weights" saved-weights
if install "$all"; then fail "missing model weights published readiness"; fi
[ ! -e "$validation" ] || fail "failed record publication left a result"
mv saved-weights "$WINMAC_FSR4_ROOT/build/fsr412_native_1080/weights"
install "$all" || fail "model retry failed"
rm "$WINMAC_FSR4_ROOT/build/fsr412_1080_mock/bindings.json"
[ "$(launch lite)" = "$tmp/target/metal" ] || fail "missing graph bindings were accepted"
echo mock > "$WINMAC_FSR4_ROOT/build/fsr412_1080_mock/bindings.json"
echo changed > "$WINMAC_FSR4_ROOT/src/fsr411_runtime.h"
[ "$(launch full)" = "$tmp/target/metal" ] || fail "a different runtime header was accepted"
install "$all" || fail "runtime retry failed"
echo "PASS missing model data, changed runtime and retry"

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
for model in lite full; do echo mock > "$WINMAC_FSR4_ROOT/build/rg_heads_${model}_normal.bin"; done
all="$all lite-rg full-rg"
install "$all" || fail "reduced-grid install failed"
grep -q '^fsr4: ready\.' install.log || fail "reduced-grid install did not report ready"
check_logs
[ "$(WINMAC_FSR4_ROOT= launch full-rg)" = "$tmp/target/metal-fsr4" ] || fail "recorded runtime or reduced-grid mode was ignored"
echo "PASS reduced-grid installation and runtime note"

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
cp "$validation" target/metal-arm64-fsr4/validated-modes
[ "$(WINMAC_WINE_ARM64=1 launch lite)" = "$tmp/target/metal-arm64" ] || fail "copied x86_64 record enabled ARM64"
echo "PASS independent architecture checks"

mv target/metal/x86_64-windows/winmac_metal.dll saved-dll

export WINDOWS_CC="$tmp/missing" ARM_PASS_MODES=""
if install "$all"; then fail "all ARM64 checks failed but installation succeeded"; fi
if grep -q '^fsr4: ready' install.log; then fail "failed ARM64 install reported ready"; fi
[ "$(WINMAC_WINE_ARM64=1 launch full)" = "$tmp/target/metal-arm64" ] || fail "stale ARM64 validation"
[ "$(launch lite)" = "$tmp/target/metal-fsr4" ] || fail "ARM64-only retry invalidated x86_64"
echo "PASS ARM64-only failure and fallback"

mv saved-dll target/metal/x86_64-windows/winmac_metal.dll
export WINDOWS_CC="$tmp/bin/unused-compiler" ARM_PASS_MODES=lite
if install ""; then fail "all x86_64 checks failed but installation succeeded"; fi
[ "$(launch lite)" = "$tmp/target/metal" ] || fail "failed x86_64 validation remained active"
[ "$(WINMAC_WINE_ARM64=1 launch lite)" = "$tmp/target/metal-arm64-fsr4" ] || fail "x86_64 failure blocked ARM64 checks"
echo "PASS ARM64 validation after x86_64 failure"
