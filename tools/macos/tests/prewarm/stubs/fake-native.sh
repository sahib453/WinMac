#!/bin/bash
set -eu
[[ $WINMAC_PREWARM == auto && $# == 5 && $* == 'translate --cache --jobs 4 Test Pack' ]]
case "$RESULT" in
    metal_warm)
        echo "test: 4 of 10 containers (40%), 2 s; all files so far: 4 cached, 0 translated, 0 refused; metal: 2 IR, 0 compute"
        echo 'containers   10 in 0.5 s: 10 already cached, 0 translated, 0 refused' ;;
    metal_cold)
        echo "test: 4 of 10 containers (40%), 2 s; all files so far: 4 cached, 0 translated, 0 refused; metal: 2 IR, 2 compute"
        echo 'containers   10 in 2.5 s: 10 already cached, 0 translated, 0 refused' ;;
esac
