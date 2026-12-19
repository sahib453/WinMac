#!/bin/sh
# Runs a command (Wine) so that macOS treats it as a game and can turn Game Mode on for it.
#   tools/macos/gamemode.sh <command> [arguments]
# Game Mode follows an app bundle whose Info.plist says LSApplicationCategoryType public.app-category.games, and
# Wine is no bundle. So this builds a small stub app (target/WinMac Game.app), starts it through LaunchServices
# (`open`), and the stub replaces itself with the command by execv(). The process keeps the stub's pid and so the
# game bundle's identity; the Wine process (and the Windows processes it starts) run under it.
# The launch environment cannot go through `open`, so it is written to a file the stub reads.
# WINMAC_GAME_MODE=1 turns it on in winmac.sh; the stub app opens a Dock icon of its own while the game runs.
# The command's output reaches this script's stdout and stderr (through two files: `open` cannot hand over pipes).
# Check it with: lsappinfo info -only bundleid <pid>   (the pid is printed on the start-up line)
set -eu
[ "$#" -gt 0 ] || { echo "usage: $0 <command> [arguments]" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/target/WinMac Game.app"
BIN="$APP/Contents/MacOS/WinMacGame"

# The stub app's executable. LaunchServices starts it as a game-category app; it applies the launch spec and
# replaces itself with the command by execv(), so the command keeps this process (and its bundle identity).
# Spec file: NUL-separated records, first byte the kind:
#   E<KEY=VALUE>  environment   C<folder>  working folder   P<file>  where to write this pid   A<arg>  argument
stub_source() {
cat <<'STUB_C'
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

// macOS has no clearenv(): LaunchServices' own variables go, the launch environment replaces them.
static void clear_environment(void) {
    while (environ && environ[0]) {
        char *name = strdup(environ[0]);
        char *eq = name ? strchr(name, '=') : NULL;
        if (eq) *eq = 0;
        if (!name || unsetenv(name) != 0 || (environ && environ[0] && !strcmp(environ[0], name ? name : ""))) {
            free(name);
            break;
        }
        free(name);
    }
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "gamemode-stub: no spec file\n");
        return 2;
    }
    int fd = open(argv[1], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) {
        fprintf(stderr, "gamemode-stub: cannot read %s: %s\n", argv[1], strerror(errno));
        return 2;
    }
    char *data = malloc((size_t)st.st_size + 1);
    size_t have = 0;
    while (data && have < (size_t)st.st_size) {
        ssize_t n = read(fd, data + have, (size_t)st.st_size - have);
        if (n <= 0) break;
        have += (size_t)n;
    }
    close(fd);
    if (!data || have != (size_t)st.st_size) {
        fprintf(stderr, "gamemode-stub: short read of %s\n", argv[1]);
        return 2;
    }
    data[have] = 0;

    char **args = calloc(have / 2 + 2, sizeof *args);
    size_t count = 0;
    const char *folder = NULL, *pidfile = NULL;
    clear_environment();
    for (char *p = data, *next; p < data + have; p = next) {
        next = p + strlen(p) + 1;  // before an E record's "=" is cut to a NUL
        char kind = p[0];
        char *value = p + 1;
        switch (kind) {
        case 'E': {
            char *eq = strchr(value, '=');
            if (eq && eq != value) {
                *eq = 0;
                setenv(value, eq + 1, 1);
            }
            break;
        }
        case 'C': folder = value; break;
        case 'P': pidfile = value; break;
        case 'A': args[count++] = value; break;
        }
    }
    if (count == 0) {
        fprintf(stderr, "gamemode-stub: no command in %s\n", argv[1]);
        return 2;
    }
    if (folder && chdir(folder) != 0) fprintf(stderr, "gamemode-stub: chdir %s: %s\n", folder, strerror(errno));
    if (pidfile) {
        FILE *f = fopen(pidfile, "w");
        if (f) {
            fprintf(f, "%d\n", (int)getpid());
            fclose(f);
        }
    }
    args[count] = NULL;
    execvp(args[0], args);
    fprintf(stderr, "gamemode-stub: cannot run %s: %s\n", args[0], strerror(errno));
    return 127;
}
STUB_C
}

# Build the bundle again when this script (it holds the stub's source) changed; a current bundle costs nothing.
if [ ! -x "$BIN" ] || [ "$0" -nt "$BIN" ]; then
    if ! command -v clang > /dev/null 2>&1; then
        echo "gamemode: clang is missing (xcode-select --install); starting without Game Mode" >&2
        exec "$@"
    fi
    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS"
    cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WinMacGame</string>
<key>CFBundleIdentifier</key><string>com.sahib453.winmac.game</string>
<key>CFBundleName</key><string>WinMac Game</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSApplicationCategoryType</key><string>public.app-category.games</string>
<key>LSSupportsGameMode</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
    if ! stub_source | clang -O2 -arch arm64 -x c -o "$BIN" - ||
       ! codesign --force --sign - "$APP" > /dev/null 2>&1; then
        echo "gamemode: could not build the stub app; starting without Game Mode" >&2
        rm -rf "$APP"
        exec "$@"
    fi
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-gamemode.XXXXXX")"
spec="$work/spec"
pidfile="$work/pid"
out="$work/stdout"
err="$work/stderr"
tailers=
cleanup() {
    # shellcheck disable=SC2086
    [ -z "$tailers" ] || kill $tailers 2> /dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
# Quitting this script (the launcher's Stop, Ctrl-C) must quit the game: `open` leaves the app running.
stop() {
    [ ! -s "$pidfile" ] || kill "$(cat "$pidfile")" 2> /dev/null || true
    exit 143
}
trap stop INT TERM HUP

# The spec: NUL-separated records, "E" + KEY=VALUE (environment), "C" + folder, "P" + pid file, "A" + argument.
{
    env -0 | while IFS= read -r -d '' entry; do printf 'E%s\0' "$entry"; done
    printf 'C%s\0' "$(pwd -P)"
    printf 'P%s\0' "$pidfile"
    for arg in "$@"; do printf 'A%s\0' "$arg"; done
} > "$spec"
: > "$out"
: > "$err"
tail -f "$out" &
tailers=$!
tail -f "$err" >&2 &
tailers="$tailers $!"

# -n: a new instance even when one is running; -W: wait until it quits.
open -n -W -a "$APP" --stdout "$out" --stderr "$err" --args "$spec" &
opener=$!
# Say which pid carries the game bundle once the stub has started (the pid file appears just before the execv).
i=0
while [ ! -s "$pidfile" ] && [ "$i" -lt 100 ] && kill -0 "$opener" 2> /dev/null; do sleep 0.1; i=$((i + 1)); done
if [ -s "$pidfile" ]; then
    echo "gamemode: running as pid $(cat "$pidfile") in com.sahib453.winmac.game (category games)" >&2
else
    echo "gamemode: the stub app did not start (see its messages above); the game runs without Game Mode" >&2
fi
# `wait` returns early for a trapped signal, which runs stop() above.
wait "$opener" || true
sleep 1
