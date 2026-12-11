# Ray-traced lighting on the Mac GPU's ray-tracing hardware, for replacement shaders you supply
# (shaders/replace/README.md). Not run by itself: play-main-mac.sh reads it first, on the native Metal backend
# (WINMAC_GPU=metal, as repro-native.sh and play-logged.sh start it), when replacements are present, unless RAYS=0.
# It uses play-main-mac.sh's d() and arguments. Any switch set before the launcher wins.
d WINMAC_METAL_RT only
d WINMAC_METAL_RT_FREE 1
d WINMAC_METAL_RT_REFIT 1
d WINMAC_METAL_RT_COPY 1
d WINMAC_METAL_RT_COMPACT 1
d WINMAC_METAL_RT_ORDERED 1
d WINMAC_METAL_RT_POSITIONS_MB 256
# The replacements taken: every program with a tracing replacement in shaders/replace (each <hash>.compute.views),
# or, with RAYS_PLUS=1, every replacement there. WINMAC_SHADER_REPLACE=<hash>[,<hash>...] set before the launcher
# names them yourself (needed with WINMAC_SHADER_REPLACE_DIR).
replace_dir="$(dirname "$0")/../../shaders/replace"
if [ "${RAYS_PLUS:-}" = 1 ]; then
  picked=$(ls "$replace_dir"/*.hlsl 2>/dev/null | sed 's|.*/||; s|\..*||' | sort -u | paste -sd, -)
else
  picked=$(ls "$replace_dir"/*.compute.views 2>/dev/null | sed 's|.*/||; s|\..*||' | paste -sd, -)
fi
# Eight more compute programs that do not trace are taken too where the folder holds a replacement for them.
if [ "${RAYS_PLUS:-}" != 1 ] && [ -n "$picked" ]; then
  for more in 34fb51b8a0312e82 2dc364df5d3278b8 940c2635dc1312f4 f0c91b4d2578f5bf 0908c3a85098c08c a25ed0e3d4d521ba eae3498e6553afa8 b1317a69b11072be; do
    [ -f "$replace_dir/$more.compute.hlsl" ] && picked="$picked,$more"
  done
fi
[ -n "$picked" ] && d WINMAC_SHADER_REPLACE "$picked"
# With the console's structure builder not called, tracing counts as held back, so the launcher's WINMAC_RAY_SKIP
# (default activate,shadow) would leave out the screen probes' ray choice in every frame; 0 runs it. And the two
# stand-ins for rays that never hit are off: WINMAC_AMBIENT (an even fill light) and WINMAC_ALPHA_LIGHT (clears the
# fog and glass light volume). WINMAC_AMBIENT=estimate WINMAC_ALPHA_LIGHT=0 put the launcher's back.
d WINMAC_RAY_SKIP 0
d WINMAC_AMBIENT ''
d WINMAC_ALPHA_LIGHT ''
