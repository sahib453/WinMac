#!/bin/zsh
# Exercise only the download loop, with synthetic mirrors and a real tarball.
set -eu
script=${0:A:h:h}/build-deps.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
echo fixture > payload
tar -czf archive payload
digest=$(shasum -a 256 archive)
export SRC=$tmp/src WORK=$tmp/work
mkdir "$SRC" "$WORK"
file=$SRC/test.tar.gz

cat > run <<'MOCK'
set -eu
DEPS=("test.tar.gz $1 $2")
curl() {
  local url=${argv[-1]} out=${argv[-2]} offset=0
  [[ " $* " == *" -C - "* && -s $out ]] && offset=$(stat -f %z "$out")
  echo "${url%/*}:$offset" >> calls
  case ${url%/*} in
    poison) printf junk > "$out"; return 18 ;;
    cut) head -c 16 archive > "$out"; return 18 ;;
    down) return 7 ;;
    reject) if (( offset )); then return 33; fi ;;
    stale) if (( offset )); then [[ "$*" == *"%{http_code}"* ]] && echo 416; return 22; fi ;;
    bad) echo wrong > "$out"; return 0 ;;
  esac
  if (( offset )); then
    tail -c +$((offset+1)) archive >> "$out"
  else
    cp archive "$out"
  fi
}
MOCK
sed -n '/^# Each tarball/,/^done$/p' "$script" >> run
failures=0
check() {
  local mirrors=$1 expected=$2 result=$3 actual=fail
  : > calls
  rm -f "$WORK/payload"
  if zsh -f run "${digest%% *}" "$mirrors" > log 2>&1; then actual=ok; fi
  if [[ $actual == $result && $(paste -sd, calls) == "$expected" ]] &&
     { [[ $actual == ok ]] && cmp -s archive "$file" && cmp -s payload "$WORK/payload" ||
       [[ $actual == fail && ! -e $file && ! -e $WORK/payload ]]; }; then
    echo "PASS $mirrors ($expected)"
  else
    echo "FAIL $mirrors ($actual, got $(paste -sd, calls), expected $expected)"
    failures=$((failures+1))
  fi
}
check 'cut down' cut:0,down:16 fail
check good good:16 ok
check down '' ok
rm -f "$file"
check 'cut good' cut:0,good:16 ok
for mirror in reject stale good; do
  rm -f "$file"
  printf junk > "$file.part"
  check "$mirror" "$mirror:4,$mirror:0" ok
done
rm -f "$file"
check 'poison good' poison:0,good:4,good:0 ok
mv "$file" previous
check 'poison bad' poison:0,bad:4,bad:0 fail
check bad bad:0 fail
check 'bad good' bad:0,good:0 ok
mv "$file" "$file.part"
check down "" ok
exit "$failures"
