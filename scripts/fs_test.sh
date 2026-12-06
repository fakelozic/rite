#!/bin/bash
# What a rite program can't check about `fs.write` by itself: every sync failure is reported.
#   1. `fsync` made to fail (ENOSPC, through seccomp) on each fd number in turn: on the new
#      file's fd the write fails before the rename (old content kept, no temporary file left);
#      on the folder's fd it fails after it (new content in place, and the message says the
#      rename may not survive a crash). Both must happen for some fd number.
#   1b. `fsync` giving EINVAL (a file system without folder sync): fine on the folder's fd.
#   2. a folder that can be written but not read: refused before anything is written, since the
#      folder can't be opened to sync it.
set -u
cd "$(dirname "$0")/.."
rite=$PWD/zig-out/bin/rite
d=.zig-cache/fs-test
chmod -R u+rwx "$d" 2>/dev/null; rm -rf "$d" && mkdir -p "$d"
pass=0; fail=0
ok() { pass=$((pass+1)); }
bad() { echo "FAIL fs: $1"; fail=$((fail+1)); }

cat > "$d/write.rite" <<EOF
use fs
fn main() {
    match fs.write("$d/target.txt", "new") {
        ok(_) => print("ok")
        err(e) => print("{e.kind} | {e.message}")
    }
}
EOF
before=0 after=0
for fd in $(seq 3 12); do
  printf old > "$d/target.txt"
  got=$(/usr/bin/python3 -I scripts/seccomp_fail.py fsync ENOSPC "$fd" -- "$rite" "$d/write.rite" 2>&1)
  content=$(cat "$d/target.txt")
  leftover=$(find "$d" -name '*rite-tmp*' | head -1)
  [[ -n $leftover ]] && bad "fd $fd: temporary file left: $leftover"
  case $got in
    ok) [[ $content == new ]] || bad "fd $fd: ok but the file has [$content]" ;;
    *"the new file is in place, but the folder couldn't be synced"*)
      after=$((after+1))
      [[ $got == ErrorKind.no_space* && $content == new ]] || bad "fd $fd: after the rename: [$got] [$content]" ;;
    ErrorKind.no_space*)
      before=$((before+1))
      [[ $content == old ]] || bad "fd $fd: failed before the rename but the file has [$content]" ;;
    *) bad "fd $fd: unexpected [$got]" ;;
  esac
done
((before == 1)) && ok || bad "a failing file fsync was seen $before times, want 1"
((after == 1)) && ok || bad "a failing folder fsync was seen $after times, want 1"

# 1b. `fsync` giving EINVAL ("this file system can't sync that"): on the new file's fd the write
#     still fails before the rename; on the folder's fd it succeeds (some file systems have no
#     folder sync, and nothing failed). No fd may report the folder sync as failed.
before=0 oks=0
for fd in $(seq 3 12); do
  printf old > "$d/target.txt"
  got=$(/usr/bin/python3 -I scripts/seccomp_fail.py fsync EINVAL "$fd" -- "$rite" "$d/write.rite" 2>&1)
  content=$(cat "$d/target.txt")
  leftover=$(find "$d" -name '*rite-tmp*' | head -1)
  [[ -n $leftover ]] && bad "EINVAL fd $fd: temporary file left: $leftover"
  case $got in
    ok) oks=$((oks+1)); [[ $content == new ]] || bad "EINVAL fd $fd: ok but the file has [$content]" ;;
    *"folder couldn't be synced"*) bad "EINVAL fd $fd: a folder without sync is an error: [$got]" ;;
    ErrorKind.invalid*)
      before=$((before+1))
      [[ $content == old ]] || bad "EINVAL fd $fd: failed before the rename but the file has [$content]" ;;
    *) bad "EINVAL fd $fd: unexpected [$got]" ;;
  esac
done
((before == 1 && oks == 9)) && ok || bad "EINVAL: $before failed before the rename (want 1), $oks ok (want 9)"

# 2. write-only folder (not for root: it can open anything)
if [[ $(id -u) != 0 ]]; then
  mkdir -p "$d/wo" && chmod 333 "$d/wo"
  cat > "$d/wo.rite" <<EOF
use fs
fn main() {
    match fs.write("$d/wo/f.txt", "x") {
        ok(_) => print("ok")
        err(e) => print("{e.kind} | {e.message}")
    }
}
EOF
  got=$("$rite" "$d/wo.rite" 2>&1)
  chmod 755 "$d/wo"
  [[ $got == "ErrorKind.permission | "*"can't be opened for reading"* ]] && ok || bad "write-only folder: [$got]"
  [[ -z $(ls -A "$d/wo") ]] && ok || bad "write-only folder: something was written: $(ls -A "$d/wo")"
fi

echo "fs: $pass passed, $fail failed"
((fail == 0))
