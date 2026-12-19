#!/bin/sh
# Compare the Metal recorder's packing helper with the previous two-step packing
# under Rosetta. No title files, Wine or GPU required.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../.."
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
mkdir -p target/metal
{
    sed -n '/^fn append_constants(/,/^}/p' crates/winmac-gpu/src/list/metal.rs
    cat "$here/argument-test.rs"
} | rustc --edition 2024 -O --target x86_64-apple-darwin -o target/metal/argument-test -
target/metal/argument-test
