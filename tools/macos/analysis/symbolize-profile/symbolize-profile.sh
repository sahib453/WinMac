#!/bin/zsh
# Names the winmac.exe addresses in a WINMAC_PROFILE report (crates/winmac-gpu/src/profile.rs).
#
#   tools/macos/analysis/symbolize-profile/symbolize-profile.sh <report> [<winmac.exe>] > <report>.named.txt
#
# The release build keeps line tables (Cargo.toml: debug = "line-tables-only"), so LLVM's
# symbolizer gives each winmac.exe+0x... its function, the function it is inlined into and the
# source line; the script appends them to every line that holds such an address. Give it the
# winmac.exe of the same build as the run (the run log's commit line names it); the default is
# this checkout's release build. Title and system addresses are left as they are: the title's
# stay RVAs. LLVM_BIN names LLVM's tools (Homebrew's llvm by default); PROFILE_MODULE another
# image of ours by its name in the report (a test executable, say).
set -eu
here="${0:A:h}"
(( $# >= 1 )) || { print -u2 "usage: tools/macos/analysis/symbolize-profile/symbolize-profile.sh <report> [<winmac.exe>]"; exit 2; }
report=$1
exe=${2:-${0:A:h:h:h:h:h}/target/x86_64-pc-windows-gnullvm/release/winmac.exe}
module=${PROFILE_MODULE:-winmac.exe}
llvm=${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}
[[ -x $llvm/llvm-symbolizer && -x $llvm/llvm-readobj ]] || { print -u2 "symbolize-profile.sh: no llvm-symbolizer in $llvm (brew install llvm, or set LLVM_BIN)"; exit 2; }
[[ -f $exe ]] || { print -u2 "symbolize-profile.sh: no $exe"; exit 2; }
[[ -f $report ]] || { print -u2 "symbolize-profile.sh: no $report"; exit 2; }

base=$("$llvm/llvm-readobj" --file-headers "$exe" | awk '/ImageBase:/ {print $2; exit}')
pattern="${module//./\\.}\\+0x[0-9a-fA-F]+"
rvas=(${(u)${(f)"$(grep -aoE "$pattern" "$report" | sed "s/^.*+//")"}})
if (( ${#rvas} == 0 )); then
  cat "$report"
  exit 0
fi
table=$(mktemp -t symbolize-profile)
trap 'rm -f "$table"' EXIT
# One block per address from the symbolizer: function and file:line:column, once per inlined
# frame from the innermost, then an empty line.
for rva in $rvas; do printf '0x%x\n' $(( base + rva )); done |
  "$llvm/llvm-symbolizer" --obj="$exe" --inlining --demangle |
  awk -v list="${(j: :)rvas}" -f "$here/name-addresses.awk" > "$table"
PATTERN=$pattern awk -F'\t' -v skip=$(( ${#module} + 1 )) -f "$here/annotate-report.awk" "$table" "$report"
