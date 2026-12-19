#!/bin/zsh
# Verifies confirmed, non-destructive Rosetta -> ARM64 save/data seeding in setup-arm64.sh.
set -eu

REPO="${0:A:h:h:h:h}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { print -u2 "FAIL: $*"; exit 1; }

WINMAC_SETUP_ARM64_SOURCE_ONLY=1 source "$REPO/tools/macos/setup-arm64.sh"

rosetta="$TMP/wineprefix-play"
arm64="$TMP/wineprefix-arm64-play-crossarch"
rosetta_data="$rosetta/drive_c/users/crossover/AppData/Local/winmac/data"
arm64_data="$arm64/drive_c/users/${USER}/AppData/Local/winmac/data"

mkdir -p "$rosetta_data/title-1" "$arm64/drive_c/users/${USER}"
print -r -- "rosetta-save-1" > "$rosetta_data/title-1/save.dat"
print -r -- "rosetta-settings" > "$rosetta_data/title-1/settings.ini"
print -r -- "rosetta-controls" > "$rosetta_data/controls.ini"

# 1. Opt-out via WINMAC_ARM64_SEED_SAVES=0 skips copying silently.
seeded_rosetta_saves=0
WINMAC_ARM64_SEED_SAVES=0 seed_saves_from_rosetta "$arm64" "$rosetta"
[[ ! -e "$arm64_data" ]] || fail "WINMAC_ARM64_SEED_SAVES=0 should not copy saves"
(( seeded_rosetta_saves == 0 )) || fail "seeded_rosetta_saves should remain 0 when disabled"

# 2. Default (ask) on non-interactive stdin must NOT copy silently without confirmation.
seeded_rosetta_saves=0
seed_saves_from_rosetta "$arm64" "$rosetta" < /dev/null > /dev/null 2>&1
[[ ! -e "$arm64_data" ]] || fail "non-interactive default must not copy saves without confirmation"
(( seeded_rosetta_saves == 0 )) || fail "seeded_rosetta_saves should remain 0 in non-interactive mode"

# 3. Interactive prompt rejection ('n' and empty Enter) skips copying.
seeded_rosetta_saves=0
print -r -- "n" | WINMAC_ARM64_SEED_SAVES_FORCE_PROMPT=1 seed_saves_from_rosetta "$arm64" "$rosetta" > /dev/null 2>&1
[[ ! -e "$arm64_data" ]] || fail "declining prompt with 'n' should not copy saves"
(( seeded_rosetta_saves == 0 )) || fail "seeded_rosetta_saves should remain 0 after 'n'"

seeded_rosetta_saves=0
print -r -- "" | WINMAC_ARM64_SEED_SAVES_FORCE_PROMPT=1 seed_saves_from_rosetta "$arm64" "$rosetta" > /dev/null 2>&1
[[ ! -e "$arm64_data" ]] || fail "pressing Enter (default N) should not copy saves"
(( seeded_rosetta_saves == 0 )) || fail "seeded_rosetta_saves should remain 0 after empty Enter"

# 4. Interactive prompt acceptance ('y') copies Rosetta crossover data into empty ARM64 prefix.
seeded_rosetta_saves=0
print -r -- "y" | WINMAC_ARM64_SEED_SAVES_FORCE_PROMPT=1 seed_saves_from_rosetta "$arm64" "$rosetta" > /dev/null 2>&1
(( seeded_rosetta_saves == 1 )) || fail "expected seeded_rosetta_saves=1 after 'y'"
[[ "$(cat "$arm64_data/title-1/save.dat")" == "rosetta-save-1" ]] || fail "save.dat not copied"
[[ "$(cat "$arm64_data/title-1/settings.ini")" == "rosetta-settings" ]] || fail "settings.ini not copied"
[[ "$(cat "$arm64_data/controls.ini")" == "rosetta-controls" ]] || fail "controls.ini not copied"
[[ "$(cat "$rosetta_data/title-1/save.dat")" == "rosetta-save-1" ]] || fail "Rosetta source save mutated"

# 5. Guardrail: populated ARM64 data/ is NEVER overwritten or mixed, even with =1 or 'y'.
print -r -- "arm64-newer-save" > "$arm64_data/title-1/save.dat"
print -r -- "rosetta-extra" > "$rosetta_data/title-1/extra.dat"
seeded_rosetta_saves=0
WINMAC_ARM64_SEED_SAVES=1 seed_saves_from_rosetta "$arm64" "$rosetta" > /dev/null 2>&1
(( seeded_rosetta_saves == 0 )) || fail "must not seed when ARM64 data/ is already non-empty (=1)"
[[ "$(cat "$arm64_data/title-1/save.dat")" == "arm64-newer-save" ]] || fail "existing ARM64 save was overwritten"
[[ ! -e "$arm64_data/title-1/extra.dat" ]] || fail "mixed Rosetta file into populated ARM64 data/"

seeded_rosetta_saves=0
print -r -- "y" | WINMAC_ARM64_SEED_SAVES_FORCE_PROMPT=1 seed_saves_from_rosetta "$arm64" "$rosetta" > /dev/null 2>&1
(( seeded_rosetta_saves == 0 )) || fail "must not seed when ARM64 data/ is already non-empty (prompt)"
[[ "$(cat "$arm64_data/title-1/save.dat")" == "arm64-newer-save" ]] || fail "existing ARM64 save was overwritten on prompt"

# 6. Explicit WINMAC_ARM64_SEED_SAVES=1 falls back to $USER when crossover/data is empty.
rosetta2="$TMP/rosetta-user-fallback"
arm64_2="$TMP/arm64-user-fallback"
mkdir -p "$rosetta2/drive_c/users/crossover/AppData/Local/winmac/data"
mkdir -p "$rosetta2/drive_c/users/${USER}/AppData/Local/winmac/data/title-2"
mkdir -p "$arm64_2/drive_c/users/${USER}"
print -r -- "user-save-2" > "$rosetta2/drive_c/users/${USER}/AppData/Local/winmac/data/title-2/save.dat"
seeded_rosetta_saves=0
WINMAC_ARM64_SEED_SAVES=1 seed_saves_from_rosetta "$arm64_2" "$rosetta2" > /dev/null 2>&1
(( seeded_rosetta_saves == 1 )) || fail "expected fallback copy from users/$USER"
[[ "$(cat "$arm64_2/drive_c/users/${USER}/AppData/Local/winmac/data/title-2/save.dat")" == "user-save-2" ]] \
  || fail "fallback save.dat not copied"

# 7. Guardrail: symlink destination is left untouched.
arm64_link="$TMP/arm64-symlink"
link_target="$TMP/external-saves"
mkdir -p "$arm64_link/drive_c/users/${USER}/AppData/Local/winmac" "$link_target"
ln -s "$link_target" "$arm64_link/drive_c/users/${USER}/AppData/Local/winmac/data"
seeded_rosetta_saves=0
WINMAC_ARM64_SEED_SAVES=1 seed_saves_from_rosetta "$arm64_link" "$rosetta" > /dev/null 2>&1
(( seeded_rosetta_saves == 0 )) || fail "must not copy into symlinked data/"
[[ ! -e "$link_target/controls.ini" ]] || fail "wrote through symlinked data/"

print "arm64-save-seed.sh: ok"
