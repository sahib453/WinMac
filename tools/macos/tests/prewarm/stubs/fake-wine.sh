#!/bin/bash
set -eu
[[ $WINMAC_PREWARM == auto && $# == 6 && $* == 'app translate --cache --jobs 4 Test Pack' ]]
case "$RESULT" in
    cold|cached)
        n=0
        if [[ $RESULT == cold ]]; then n=2; fi
        for done in 2 4; do
            echo "test: $done of 10 containers (20%), 2 s; all files so far: 2 cached, $n translated, 0 refused"
        done
        echo 'containers   10 in 2.3 s: 8 already cached, 2 translated, 0 refused' ;;
    fresh) echo 'containers   10 in 1.3 s: 0 already cached, 9 translated, 1 refused' ;;
    ready) echo 'Shader pack scan skipped (previously processed). Metal pipelines are built during play.' ;;
    empty) echo 'containers   10 in 1.3 s: 0 already cached, 0 translated, 10 refused' ;;
esac
exit "$STATUS"
