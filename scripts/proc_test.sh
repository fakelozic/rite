#!/bin/bash
# What a rite program can't check about `proc` by itself:
#   1. a timeout stops the whole process group (a grandchild too), not just the child
#   2. a child dies with rite (PR_SET_PDEATHSIG) when rite is killed with SIGKILL
#   3. rite started with fd 0, 1 or 2 closed still wires the child's stdin/stdout/stderr right
#   4. SIGTERM / SIGINT sent to rite reach the child's whole group, and rite ends from that signal
#   5. with clone3 refused by seccomp (as in Docker), rite falls back to clone and still runs programs
#   6. the compiled child code (spawn_child.zig `childMain`, which runs in rite's memory until
#      execve) only makes system calls: no call to any function, no thread-local access
#   7. rite started with SIGCHLD ignored (that survives execve): exit codes are still right, and
#      a failing program never reads as success
# Processes are only ever signalled by the PIDs this script recorded.
set -u
cd "$(dirname "$0")/.."
rite=$PWD/zig-out/bin/rite
d=.zig-cache/proc-test
rm -rf "$d" && mkdir -p "$d"
pass=0; fail=0
ok() { pass=$((pass+1)); }
bad() { echo "FAIL proc: $1"; fail=$((fail+1)); }
# running (a zombie waiting to be reaped by its new parent counts as gone)
alive() { [[ -e /proc/$1 ]] && ! grep -q '^State:.*Z' "/proc/$1/status" 2>/dev/null; }
wait_file() { for _ in $(seq 50); do [[ -s $1 ]] && return 0; sleep 0.1; done; return 1; }
# wait for background job PID to end, at most 10 s (then kill it); sets `st` to its exit status
finish() {
  for _ in $(seq 100); do alive "$1" || break; sleep 0.1; done
  if alive "$1"; then kill -9 "$1"; wait "$1" 2>/dev/null; st=hung; return; fi
  wait "$1" 2>/dev/null; st=$?
}
# a process that should be gone: give it up to 2 s
gone() { for _ in $(seq 20); do alive "$1" || return 0; sleep 0.1; done; return 1; }
# start a program with SIGINT and SIGQUIT back to their defaults (a background job of a script
# has them ignored; a terminal's foreground job doesn't)
dfl() { exec /usr/bin/python3 -I -c 'import os, signal, sys
for s in (signal.SIGINT, signal.SIGQUIT): signal.signal(s, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])' "$@"; }

# 1. timeout: the grandchild (a background sleep) is stopped with its parent
cat > "$d/group.rite" <<EOF
use proc
fn main() {
    match proc.cmd(["sh", "-c", "sleep 301 & echo \$! > $d/grandchild; sleep 301"]).timeout_ms(300).run() {
        ok(_) => print("ran?")
        err(e) => print(e.kind)
    }
}
EOF
out=$($rite "$d/group.rite")
gc=$(cat "$d/grandchild" 2>/dev/null)
[[ $out == "ErrorKind.timeout" ]] && ok || bad "timeout result: $out"
if [[ -n $gc ]]; then
  if ! gone "$gc"; then bad "the grandchild $gc outlived the timeout"; kill -9 "$gc"; else ok; fi
else bad "no grandchild pid written"; fi

# 2. rite killed: its child goes too
cat > "$d/orphan.rite" <<EOF
use proc
fn main()! {
    proc.run(["sh", "-c", "echo \$\$ > $d/child; exec sleep 302"])?
}
EOF
$rite "$d/orphan.rite" & rpid=$!
if wait_file "$d/child"; then
  cpid=$(cat "$d/child")
  kill -9 "$rpid"; finish "$rpid"
  if ! gone "$cpid"; then bad "the child $cpid outlived rite"; kill -9 "$cpid"; else ok; fi
else bad "the child never started"; kill -9 "$rpid" 2>/dev/null; fi

# 3. closed standard fds: the pipes may get numbers 0-2, and must still reach the right place
cat > "$d/closed.rite" <<EOF
use proc
use fs
fn main()! {
    let r = proc.exec(["sh", "-c", "cat; echo out; echo err >&2"])?
    fs.write("$d/closed.txt", "[{r.out}] [{r.err}] {r.code}")?
}
EOF
for redir in "<&-" ">&-" "2>&-" "<&- >&- 2>&-"; do
  rm -f "$d/closed.txt"
  eval "\$rite \$d/closed.rite $redir"
  got=$(cat "$d/closed.txt" 2>/dev/null)
  want=$'[out\n] [err\n] 0'
  [[ $got == "$want" ]] && ok || bad "with $redir: got [$got]"
done

# 4. signals sent to rite are passed on to the group (a background job of a non-interactive sh
#    ignores SIGINT, so only SIGTERM can show the grandchild going too)
cat > "$d/fwd.rite" <<EOF
use proc
fn main()! {
    proc.run(["sh", "-c", "sleep 304 & echo \$! > $d/fwd-gc; echo \$\$ > $d/fwd-child; wait"])?
}
EOF
for sig in TERM INT; do
  rm -f "$d/fwd-gc" "$d/fwd-child"
  dfl "$rite" "$d/fwd.rite" & rpid=$!
  if wait_file "$d/fwd-child" && wait_file "$d/fwd-gc"; then
    cpid=$(cat "$d/fwd-child"); gc=$(cat "$d/fwd-gc")
    kill -$sig "$rpid"; finish "$rpid"
    want=$((128 + $(kill -l $sig)))
    [[ $st == "$want" ]] && ok || bad "SIG$sig: rite exited $st, want $want"
    if ! gone "$cpid"; then bad "SIG$sig: the child $cpid outlived rite"; kill -9 "$cpid"; else ok; fi
    if [[ $sig == TERM ]]; then
      if ! gone "$gc"; then bad "SIGTERM: the grandchild $gc outlived rite"; kill -9 "$gc"; else ok; fi
    else
      kill -9 "$gc" 2>/dev/null
    fi
  else bad "SIG$sig: the child never started"; kill -9 "$rpid" 2>/dev/null; fi
done
# a signal rite ignores stays ignored: under `nohup`-style SIGHUP ignore, rite keeps running
cat > "$d/hup.rite" <<EOF
use proc
fn main()! {
    print(proc.run_line(["sh", "-c", "echo \$\$ > $d/hup-child; sleep 1; echo done"])?)
}
EOF
rm -f "$d/hup-child"
(trap '' HUP; exec $rite "$d/hup.rite" > "$d/hup.out") & rpid=$!
if wait_file "$d/hup-child"; then
  kill -HUP "$rpid"; finish "$rpid"
  [[ $st == 0 && $(cat "$d/hup.out") == done ]] && ok || bad "ignored SIGHUP: exit $st, out $(cat "$d/hup.out")"
else bad "SIGHUP: the child never started"; kill -9 "$rpid" 2>/dev/null; fi

# 5. clone3 answered with ENOSYS (Docker's default seccomp profile): the legacy clone path
cat > "$d/noclone3.rite" <<EOF
use proc
fn main()! {
    print(proc.run(["sh", "-c", "echo ran; grep SigBlk /proc/self/status"])?.trim())
    # execve fails in the child: reported back through the pipe
    match proc.run(["$d/no-such-program"]) {
        ok(_) => print("ran?")
        err(e) => print(e.kind)
    }
}
EOF
got=$(/usr/bin/python3 -I scripts/seccomp_fail.py clone3 ENOSYS -- "$rite" "$d/noclone3.rite" 2>&1); st=$?
want=$'ran\nSigBlk:\t0000000000000000\nErrorKind.not_found'
[[ $st == 0 && $got == "$want" ]] && ok || bad "without clone3: exit $st, got [$got]"

# 6. the child makes system calls only (objdump of the build rite was made as)
dis=$(objdump -d --no-show-raw-insn --disassemble=lib.spawn_child.childMain "$rite" 2>/dev/null | grep -P '^\s+[0-9a-f]+:\t')
if [[ -z $dis ]]; then bad "no lib.spawn_child.childMain in $rite (stripped or renamed?)"
elif ! grep -q syscall <<<"$dis"; then bad "childMain has no syscall instruction"
elif grep -P '\tcall|%[fg]s:' <<<"$dis"; then bad "childMain calls a function or reads a thread-local (above)"
elif grep -P '\tj[a-z]+\s' <<<"$dis" | grep -v '<lib.spawn_child.childMain+'; then bad "childMain jumps out of itself (above)"
else ok; fi

# 7. SIGCHLD ignored by whoever started rite: the kernel would reap the children itself
cat > "$d/sigchld.rite" <<'EOF'
use proc
fn main()! {
    let r = proc.exec(["sh", "-c", "echo hi; exit 3"])?
    print("code {r.code} signal {r.signal} out {r.out.trim()}")
    match proc.run(["false"]) {
        ok(_) => print("false succeeded")
        err(e) => print("false: {e.kind}")
    }
}
EOF
got=$(/usr/bin/python3 -I -c 'import os, signal, sys
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
os.execv(sys.argv[1], sys.argv[1:])' "$rite" "$d/sigchld.rite" 2>&1); st=$?
want=$'code 3 signal 0 out hi\nfalse: ErrorKind.failed'
[[ $st == 0 && $got == "$want" ]] && ok || bad "SIGCHLD ignored: exit $st, got [$got]"

echo "proc: $pass passed, $fail failed"
((fail == 0))
