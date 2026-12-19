ditto() { cp -R "$FIXTURE/release" "$4/WinMac"; }
plutil() {
    case "$2" in
        CFBundleShortVersionString) echo 0.1.6 ;;
        CFBundleIdentifier) echo com.sahib453.winmac.launcher ;;
        *) return 1 ;;
    esac
}
codesign() { test -f "$3/new"; }
mv() {
    if [[ $UPDATE_CASE == *rollback && $1 == */WinMac/target/metal-fsr4/x86_64-windows/winmac_metal.dll ]]; then
        echo "Mock DLL install failure" >&2
        return 1
    fi
    command mv "$@"
}
