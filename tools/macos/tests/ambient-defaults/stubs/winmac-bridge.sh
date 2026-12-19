#!/bin/sh
bridge=${WINEDLLPATH%%:*}
echo "${bridge##*/}/$WINMAC_FIDELITYFX_METALFX"
