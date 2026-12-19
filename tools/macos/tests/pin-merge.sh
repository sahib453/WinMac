#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-pins.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    cat <<'RUST'
type Handle = u64;
mod frame {
    pub fn current() -> u64 { 42 }
}
RUST
    printf '#[path = "%s/crates/winmac-gpu/src/switch.rs"] mod switch;\n' "$PWD"
    cat <<'RUST'
mod memory {
    use std::collections::{HashSet, VecDeque};
    use std::sync::Mutex;
    enum Gone { Object(u64) }
    static GRAVE: Mutex<VecDeque<(u64, Gone)>> = Mutex::new(VecDeque::new());
    #[derive(Default)]
RUST
    sed -n '/^struct PinState {/,/^impl Drop for Pins {/p
        /^impl Drop for Pins {/,/^}/ { /^impl Drop for Pins {/!p; }' crates/winmac-gpu/src/metal/memory.rs
    cat <<'RUST'
    fn acquire(mask: u64, missed: bool) -> Pins {
        let mut pins = Pins::default();
        pins.had_miss = missed;
        let mut state = PIN_STATE.lock().unwrap();
        let state = state.get_or_insert_with(PinState::default);
        for handle in 1..=6 {
            if mask & (1 << (handle - 1)) != 0 {
                pins.handles.insert(handle);
                *state.counts.entry(handle).or_default() += 1;
                state.buried.insert(handle);
            }
        }
        pins
    }

    pub fn check() {
        for left in 0..64 {
            for right in 0..64 {
                for misses in 0..4 {
                    let mut pins = acquire(left, misses & 1 != 0);
                    let other = acquire(right, misses & 2 != 0);
                    let expected: HashSet<_> = pins.handles.union(&other.handles).copied().collect();
                    pins.extend_from(other);
                    assert_eq!(pins.handles, expected);
                    assert_eq!(pins.had_miss, misses != 0);
                    assert!(GRAVE.lock().unwrap().is_empty());
                    {
                        let state = PIN_STATE.lock().unwrap();
                        let counts = &state.as_ref().unwrap().counts;
                        assert_eq!(counts.len(), expected.len());
                        assert!(expected.iter().all(|handle| counts.get(handle) == Some(&1)));
                    }
                    drop(pins);
                    let state = PIN_STATE.lock().unwrap();
                    assert!(state.as_ref().unwrap().counts.is_empty());
                    assert!(state.as_ref().unwrap().buried.is_empty());
                    let mut grave = GRAVE.lock().unwrap();
                    assert_eq!(grave.len(), expected.len());
                    let released: HashSet<_> = grave.drain(..).map(|(_, Gone::Object(handle))| handle).collect();
                    assert_eq!(released, expected);
                }
            }
        }
    }
}
fn main() { memory::check(); }
RUST
} | rustc --edition=2024 --target x86_64-apple-darwin -O -D warnings - -o "$work/check"
WINMAC_METAL_REUSE_PINS=0 "$work/check"
WINMAC_METAL_REUSE_PINS=1 "$work/check"
echo 'Pin merge checks passed'
