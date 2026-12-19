#!/bin/sh
set -eu
printf '%s\n' "$@" > configure.args
mkdir -p include
if [ "${CONTROLLER_TEST_NO_SDL:-0}" = 0 ]; then
  printf '#define SONAME_LIBSDL2 "libSDL2-2.0.0.dylib"\n' > include/config.h
fi
