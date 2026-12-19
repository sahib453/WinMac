#!/bin/sh
# Exercise the actual bridge shaders on synthetic data, comparing arithmetic, shading groups or gather loop unrolling.
# Time gather and shading separately. Check the points and the packed light image separately.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../.."
case "${1:-gather}" in
    gather|shade|both|groups|unroll|ao|ao-cached|occlusion) export AMBIENT_TEST="${1:-gather}" ;;
    *) echo "usage: $0 [gather|shade|both|groups|unroll|ao|ao-cached|occlusion]" >&2; exit 1 ;;
esac
mkdir -p target/metal
{
    echo '#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>'
    cat tools/metal/bridge/ambient-source.h
    cat "$here/ambient-test.m"
} | /usr/bin/clang -O2 -fobjc-arc -x objective-c - -framework Metal -framework Foundation -o target/metal/ambient-test
target/metal/ambient-test
