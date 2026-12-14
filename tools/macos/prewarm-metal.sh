#!/bin/bash
# Called with the final game environment and the Wine path of the shader pack.
set -eu -o pipefail
wine=$1
exe=$2
pack=$3
jobs=$4
log=$(mktemp "$PWD/target/prewarm.XXXXXXXX")
trap 'printf "\nWINMAC_END %s\n" "$?" >> "$log"' EXIT
echo "Shader preparation log: $log" >&2
show_progress() {
    local window="$PWD/target/prewarm-window" source_file=tools/macos/prewarm-window.swift
    if [ ! -x "$window" ] || [ "$source_file" -nt "$window" ]; then
        if ! swiftc -swift-version 5 "$source_file" -o "$window.$$" || ! mv -f "$window.$$" "$window"; then
            echo "Progress window unavailable. Continuing in the terminal." >&2
            return 0
        fi
    fi
    "$window" "$log" "$$" </dev/null >/dev/null 2>&1 &
}

# A Wine startup delay doesn't mean there's any translation work. Wait for
# actual progress with new translations before opening a window.
progress() {
    local line shown=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line" >&2
        if [[ $shown == 0 && ${WINMAC_PREWARM_WINDOW:-1} != 0 &&
              $line == *" containers ("* && $line != *" containers (100%)"* &&
              $line =~ "cached, "[1-9][0-9]*" translated" ]]; then
            shown=1
            show_progress
        fi
    done
}

# Let the Windows binary resolve winmac.toml, Wine's directories, runtime
# switches and completion stamp. An auto hit exits without building anything.
native_pass() {
    local reply plan target
    case "$exe" in
        */x86_64-pc-windows-gnullvm/release/winmac.exe) target=${exe%/x86_64-pc-windows-gnullvm/release/winmac.exe} ;;
        *) return 1 ;;
    esac
    # Wine services may outlive the client. A pipe for the query would wait
    # for the last inherited descriptor to close even on an auto hit.
    WINMAC_PREWARM_QUERY=1 "$wine" "$exe" translate --cache --jobs "$jobs" "$pack" >"$log" 2>&1 || return 1
    reply=$(grep -E '^(WINMAC_WARMUP |Shader pack scan skipped )' "$log") || return 1
    reply=${reply%$'\r'}
    case "$reply" in
      'Shader pack scan skipped (previously processed).'*)
          printf '%s\n' "$reply"
          return 0 ;;
      'WINMAC_WARMUP '*) plan=${reply#WINMAC_WARMUP } ;;
      *) return 1 ;;
    esac
    set -- --quiet --release -p winmac --target-dir "$target"
    if [[ ${WINMAC_DIAGNOSTICS:-0} == 1 ]]; then set -- "$@" --features diagnostics; fi
    cargo build "$@" 2>>"$log" || return 1
    WINMAC_PREWARM_PLAN="$plan" "$target/release/winmac" translate --cache --jobs "$jobs" "$pack"
}
prepare() {
    export WINMAC_PREWARM="${WINMAC_PREWARM:-auto}"
    if [[ ${WINMAC_PREWARM_NATIVE:-0} == 1 && ${WINMAC_GPU:-} == metal &&
          -z ${WINMAC_SHADER_REPLACE_DIR:-} && -z ${WINMAC_HALVES_REPORT:-} ]]; then
        if native_pass; then return 0; fi
        echo "Native prewarm unavailable. Retrying under Wine." >&2
    fi
    "$wine" "$exe" translate --cache --jobs "$jobs" "$pack"
}
prepare 2>&1 | tee -a "$log" | progress

grep -Fq 'Shader pack scan skipped (previously processed).' "$log" && exit 0
grep -Eq '^containers +[1-9][0-9]* in .*: ([1-9][0-9]* already cached|[0-9]+ already cached, [1-9][0-9]* translated)' "$log" ||
    { echo "No usable shader entries reported for $pack" >&2; exit 1; }
