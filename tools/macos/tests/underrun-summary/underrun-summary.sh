#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../analysis"
result=$(python3 underrun-summary.py < "$here/sample-log.txt")
test "$result" = "Reported underruns 6 across 3 reports (2 stream IDs)
Most underruns in one 5 s report 3"
if python3 underrun-summary.py </dev/null; then exit 1; fi
