#!/bin/sh
# The bridge's build script is tools/macos/metal-bridge/metal-bridge.sh. This forwards to it for the updater of
# a launcher installed before the move, which builds a new release's bridge by this path.
exec sh "$(dirname "$0")/metal-bridge/metal-bridge.sh" "$@"
