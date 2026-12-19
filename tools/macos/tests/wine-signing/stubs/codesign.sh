#!/bin/sh
case "$1" in
    --verify) test -f "$2.signed" ;;
    -f) touch "$4.signed"; printf '%s\n' "$4" >> "$SIGNING_LOG" ;;
    *) exit 1 ;;
esac
