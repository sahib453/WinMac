#!/bin/bash
# One foreground iteration per fixture, including on the original script.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/mock" <<'MOCK'
#!/bin/bash
key=${0##*/}
case $key in
    sysctl)
        key=$2
        case $key in
            hw.pagesize) echo 16384 ;;
            vm.swapusage) echo "total = 4096.00M  used = $swap  free = 0.00M  (encrypted)" ;;
            kern.memorystatus_vm_pressure_level) echo 1 ;;
        esac ;;
    vm_stat)
        echo "Pages wired down: 65536."
        echo "Pages occupied by compressor: 0."
        echo "Pages free: 32768."
        if [[ -n $spec ]]; then echo "Pages speculative: $spec."; fi ;;
    ioreg) echo "{\"In use system memory (driver)\"=0,\"In use system memory\"=$gpu}" ;;
    pgrep) [[ $3 != MTLCompilerService ]] || exit 1; echo 12,34 ;;
    ps) printf ' 524288\n 524288\n' ;;
    sleep) kill -TERM "$PPID" ;;
esac
[[ $key != "$fail" ]] || exit 2
MOCK
chmod +x "$tmp/mock"
for name in sysctl vm_stat ioreg pgrep ps sleep; do ln -s mock "$tmp/$name"; done
export PATH="$tmp:$PATH" swap=1024.00M gpu=2147483648 spec=32768 fail=''
check() {
    { bash memwatch.sh "$tmp/log" > "$tmp/stdout"; } 2>/dev/null || { [[ $? == 143 ]] || exit 1; }
    cmp "$tmp/log" "$tmp/stdout" || exit 1
    [[ $(head -1 "$tmp/log") == time,winmac_gib,wine_gib,mtlcompiler_gib,gpu_in_use_gib,wired_gib,compressed_gib,free_gib,swap_used_gib,pressure ]] || exit 1
    actual=$(sed '1d;s/^[^,]*,//' "$tmp/log")
    if [[ $actual != "$1" ]]; then
        echo "expected $1 got $actual ($fail $swap $gpu $spec)"
        touch "$tmp/failed"
    fi
}
normal=1.00,1.00,0.00,2.00,1.00,0.00,1.00,1.00,1
for unit in 1073741824B 1048576K 1024.00M 1G; do swap=$unit check "$normal"; done
swap=1T check "${normal%,1.00,1},1024.00,1"
swap=1X check "${normal%,1.00,1},,1"
gpu=0 swap=0.00M check '1.00,1.00,0.00,0.00,1.00,0.00,1.00,0.00,1'
gpu='' check "${normal/2.00/}"
spec='' check '1.00,1.00,0.00,2.00,1.00,0.00,,1.00,1'
spec=bad check '1.00,1.00,0.00,2.00,1.00,0.00,,1.00,1'
fail=ioreg check "${normal/2.00/}"
fail=vm_stat check '1.00,1.00,0.00,2.00,,,,1.00,1'
fail=hw.pagesize check '1.00,1.00,0.00,2.00,,,,1.00,1'
fail=vm.swapusage check "${normal%,1.00,1},,1"
fail=kern.memorystatus_vm_pressure_level check "${normal%1}"
for name in pgrep ps; do fail=$name check ",,0.00,${normal#*,*,*,}"; done
[[ ! -e $tmp/failed ]] || exit 1
echo 'memwatch tests passed'
