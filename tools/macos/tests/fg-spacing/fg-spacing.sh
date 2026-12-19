#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
check=$(mktemp "${TMPDIR:-/tmp}/winmac-spacing.XXXXXX")
trap 'rm -f "$check"' EXIT
clang -std=c11 -Wall -Werror -iquote . -x c -o "$check" "$here/check.c"
"$check"
echo 'Frame spacing checks passed'
