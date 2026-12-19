#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
metal="$root/crates/winmac-gpu/src/metal"
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-merge.XXXXXX")
trap 'rm -f "$work"/{check,queue.rs,packets.rs,pins.rs,main.rs}; rmdir "$work"' EXIT
sed '/^#\[cfg(test)\]/,$d' "$metal/queue/packets.rs" > "$work/packets.rs"
sed -n '/^impl Pins {/,/^}/p' "$metal/memory.rs" > "$work/pins.rs"
{
    sed -n '/^const MAX_MERGED_WORDS/p; /^fn merge_window(/,/^}/p; /^fn detach_followers(/,/^}/p' "$metal/queue.rs"
    echo 'fn merge(first: SubmitJob, q: &mut VecDeque<SubmitJob>, limit: usize) -> SubmitJob {'
    sed -n '/let mut job = match first {/,/^                    job$/p' "$metal/queue.rs"
    echo '}'
} > "$work/queue.rs"
{
    printf '#[allow(dead_code)] #[path="%s/../switch.rs"] mod switch;\n' "$metal"
    cat "$root/tools/macos/tests/pipeline-merge.rs"
} > "$work/main.rs"
rustc --edition=2024 --target x86_64-apple-darwin -O -D warnings --crate-name pipeline_merge \
    -o "$work/check" "$work/main.rs"
export WINMAC_METAL_REUSE_PINS=0
for profile in empty mixed heavy; do
    for detach in 0 1 1 0; do
        printf 'profile=%s ' "$profile"
        "$work/check" "$detach" "${1:--}" "$profile"
    done
done
