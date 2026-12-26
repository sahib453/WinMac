#!/bin/bash
# mac: records where the Mac's memory goes while the game runs, every 10 s, so
# a session that ends in swap shows which part grew. Measures only, changes nothing.
#   tools/macos/memwatch.sh [log file]      (default: memwatch-<time>.csv in the checkout's bench-logs folder; Ctrl-C stops)
# Columns, in GiB: the game process's resident memory (winmac.exe, Wine's own
# processes together), Metal's compiler services, the GPU driver's in-use
# memory, wired, compressed, free, swap used; then the kernel's pressure level
# (1 normal, 2 warning, 4 critical).
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
out="${1:-$REPO/bench-logs/memwatch-$(date +%H%M%S).csv}"
mkdir -p "$(dirname "$out")"
# Empty fields mean unavailable. Discard even plausible output on command failure.
export LC_ALL=C
set -o pipefail
mem_of() {
    local pids
    pids=$(pgrep -d, -f "$1" 2>/dev/null) || {
        if [[ $? == 1 ]]; then echo 0.00; fi  # no matching processes
        return
    }
    [[ $pids =~ ^[0-9]+(,[0-9]+)*$ ]] || return
    ps -o rss= -p "$pids" | awk -v ids="$pids" '
        NF != 1 || $1 !~ /^[0-9]+$/ { bad=1 }
        { sum += $1 }
        END { if (!bad && NR == split(ids,a,",")) printf "%.2f", sum/1048576 }'
}
vm_fields() {
    local page
    page=$(sysctl -n hw.pagesize) || return 1
    [[ $page =~ ^[1-9][0-9]*$ ]] || return 1
    vm_stat | awk -F: -v page="$page" '
        function gib(n) { return sprintf("%.2f", n*page/1073741824) }
        NF == 2 && $2 ~ /^[[:space:]]*[0-9]+[.]?[[:space:]]*$/ { pages[$1]=$2+0 }
        END {
            if ("Pages wired down" in pages) printf "%s", gib(pages["Pages wired down"])
            printf ","
            if ("Pages occupied by compressor" in pages) printf "%s", gib(pages["Pages occupied by compressor"])
            printf ","
            if ("Pages free" in pages && "Pages speculative" in pages)
                printf "%s", gib(pages["Pages free"]+pages["Pages speculative"])
        }'
}
swap_used() {
    sysctl -n vm.swapusage | awk '{
        for (i=1; i<=NF; i++) if ($i=="used" && $(i+1)=="=") {
            v=$(i+2)
            # Binary units, relative to GiB (G is position 4).
            if (v ~ /^[0-9]+([.][0-9]+)?[BKMGT]$/)
                printf "%.2f", (v+0)*1024^(index("BKMGT",substr(v,length(v)))-4)
            exit
        }
    }'
}
gpu_used() {
    ioreg -r -d 1 -c AGXAccelerator -w0 | awk '
        !found && match($0, /"In use system memory"=[0-9]+([,}]|$)/) {
            split(substr($0,RSTART,RLENGTH),a,"=")
            printf "%.2f", a[2]/1073741824
            found=1
        }'
}
echo "time,winmac_gib,wine_gib,mtlcompiler_gib,gpu_in_use_gib,wired_gib,compressed_gib,free_gib,swap_used_gib,pressure" | tee "$out"
while :; do
    vm=$(vm_fields) || vm=',,'
    swap=$(swap_used) || swap=''
    gpu=$(gpu_used) || gpu=''
    game=$(mem_of 'winmac\.exe') || game=''
    wine=$(mem_of 'wineserver|winedevice|services\.exe|explorer\.exe|plugplay|rpcss') || wine=''
    compiler=$(mem_of MTLCompilerService) || compiler=''
    pressure=$(sysctl -n kern.memorystatus_vm_pressure_level) || pressure=''
    [[ $pressure =~ ^[124]$ ]] || pressure=''
    echo "$(date +%H:%M:%S),$game,$wine,$compiler,$gpu,$vm,$swap,$pressure" | tee -a "$out"
    sleep 10
done
