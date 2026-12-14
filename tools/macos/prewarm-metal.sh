#!/bin/bash
# Called with the final game environment and the Wine path of the shader pack.
set -eu -o pipefail
wine=$1
exe=$2
pack=$3
jobs=$4
log=$(mktemp "$PWD/target/prewarm.XXXXXXXX")
trap 'printf "\nWINMAC_END %s\n" "$?" >> "$log"' EXIT
echo "Metal prewarm log: $log" >&2
if [ "${WINMAC_PREWARM_WINDOW:-1}" != 0 ]; then
    window="$PWD/target/prewarm-window"
    source_file=tools/macos/prewarm-window.swift
    if [ ! -x "$window" ] || [ "$source_file" -nt "$window" ]; then
        if swiftc -swift-version 5 "$source_file" -o "$window.$$"; then
            mv -f "$window.$$" "$window"
        else
            echo "Progress window unavailable. Continuing in the terminal." >&2
            window=
        fi
    fi
    if [ -n "$window" ]; then
        "$window" "$log" "$$" </dev/null >/dev/null 2>&1 &
    fi
fi
WINMAC_OFFLINE_PIPELINES=1 "$wine" "$exe" translate --cache --pipelines --jobs "$jobs" "$pack" 2>&1 |
    tee -a "$log" >&2
grep -Eq '^containers +[1-9][0-9]* in .*: ([1-9][0-9]* already cached|[0-9]+ already cached, [1-9][0-9]* translated)' "$log" ||
    { echo "No usable shader entries reported for $pack" >&2; exit 1; }
grep -Eq '^Metal pipelines: [1-9][0-9]* of .*saved=1' "$log" ||
    { echo "No saved Metal pipelines reported for $pack" >&2; exit 1; }
