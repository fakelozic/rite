# proc + fs: what real languages do (research, 2026-12-06)

Sources are shallow sparse clones of each project's public repo (`<name>/`). Citations are
`path:line` relative to that folder. Issue links were checked through the public GitHub API.

## Part 1: running processes

### 1. Finding the program (PATH, "not found" vs "not executable")
- **Go** searches PATH in the parent, before fork; a name with `/` skips PATH
  (`go/src/os/exec/lp_unix.go:52`). Dir gives EISDIR, no exec bit gives `ErrPermission`
  (`lp_unix.go:22-42`). Empty PATH entry means "." (`lp_unix.go:61-64`); a "."-relative hit is
  refused with `ErrDot` (`lp_unix.go:66-72`). Miss: `executable file not found in $PATH` (`lp_unix.go:20,77`).
- **CPython** tries `execve` on each PATH entry in the child and keeps the first non-ENOENT/ENOTDIR
  error (`cpython/Modules/_posixsubprocess.c:826-841`).
- **Nushell** runs `which` first (`nushell/crates/nu-command/src/system/run_external.rs:166`). If spawn
  then says ENOENT for a file that exists, it blames a missing `#!` interpreter or loader
  (`run_external.rs:334-345`, `612-640`). Best error text of the six.
- **Deno** re-runs a no-`#!` file through `/bin/sh` on ENOEXEC (`deno/ext/process/lib.rs:719-735`).
- **zx** maps exit 127/126 to "not found"/"cannot execute" (`zx/src/error.ts:15-19`); shell-only.

### 2. Reporting exec failure from the child
- All of Go, CPython and Rust use a CLOEXEC pipe. The child writes errno if `execve` fails. The
  parent reads: EOF means exec worked; bytes mean failure. Go: `go/src/syscall/exec_unix.go:208-238`.
  Rust adds a 4-byte footer `NOEX` to check the message (`rust/library/std/src/sys/process/unix/unix.rs:60-161`).
  CPython writes `OSError:<hex errno>:<tag>` (`_posixsubprocess.c:843-860`).
- **cwd trap:** a missing `cwd` makes `chdir` fail in the child with ENOENT. That looks exactly like
  "program not found". CPython tags it `noexec:chdir` and blames the cwd
  (`_posixsubprocess.c:752`, `cpython/Lib/subprocess.py:2197-2201`). Deno checks the cwd in the
  parent first: "No such cwd" / "cwd is not a directory" (`deno/ext/process/lib.rs:1110-1145`).

### 3. stdin, env, cwd inheritance
- **stdin:** Go: nil stdin is `/dev/null` (`go/src/os/exec/exec.go:195`, `544`). Rust `output()`:
  stdin is null (`rust/library/std/src/process.rs:1116-1119`), but `spawn`/`status` inherit it
  (`process.rs:1077`). Deno `output()`: stdin `"null"` (`deno/ext/process/40_process.js:197`).
  Python inherits stdin by default. An inherited stdin makes a child like `git commit` or
  `ssh` hang forever waiting for a human.
- **env:** inherited by default everywhere. Go: duplicate keys, last one wins (`exec.go:168-172`).
- **cwd:** Go sets `PWD` to `Dir` (`exec.go:178-191`).
- **Signals:** Rust resets SIGPIPE to default in the child (`unix.rs:360-373`). CPython resets
  signal handlers and the mask (`_posixsubprocess.c:760-770`). If rite ignores SIGPIPE, children
  like `yes | head` would loop on EPIPE instead of dying.
- **fds:** CPython closes every fd >= 3 with `close_range` (`_posixsubprocess.c:581-590`).

### 4. Capturing stdout and stderr without deadlock
- The trap: read stdout to EOF, then stderr. If the child fills the 64 KiB stderr pipe first,
  both block forever.
- **Rust** sets both pipes non-blocking and `poll`s them together
  (`rust/library/std/src/sys/process/unix/common.rs:640-666`). Closes stdin first
  (`rust/library/std/src/sys/process/mod.rs:57`).
- **CPython** POSIX uses a selector loop, writing input in `PIPE_BUF` chunks
  (`cpython/Lib/subprocess.py:240-330`).
- **Go** uses one goroutine per pipe (`exec.go:563`, `612`, `755-782`).
- **Size limits:** Node `execFile` kills the child when output passes `maxBuffer`, default 1 MiB,
  error `ERR_CHILD_PROCESS_STDIO_MAXBUFFER` (`node/lib/child_process.js:101`, `477-522`).
  Go keeps only the first and last 32 KiB of stderr for errors (`exec.go:1037`, `1138-1150`).
  Others buffer without limit.

### 5. Non-UTF-8 output
- Go, Rust, Deno return bytes. Python returns bytes unless `text=True`, then decodes with the
  locale (`subprocess.py:513-529`). Node joins chunks as strings if an encoding is set
  (`child_process.js:397-411`), which replaces bad bytes. Nushell uses lossy decode for display.
- No library refuses non-UTF-8 output by default. Lossy decode silently corrupts file names.

### 6. Exit code vs signal
- Go: `ExitCode()` is -1 for a signal. Text is `exit status N` or `signal: killed`, plus
  `(core dumped)` (`go/src/os/exec_posix.go:125-162`).
- Rust: `code()` is `None` for a signal; `signal()` and `core_dumped()` are separate
  (`unix.rs:1118-1130`). Display: `unix.rs:1260-1273`.
- Python: negative returncode; message "died with <Signals.SIGKILL>" (`subprocess.py:145-155`).
- Deno: code is `128 + signal` plus a `signal` name, like a shell (`deno/ext/process/lib.rs:600-622`).
- Node: `code` null and `signal` set (`node/lib/internal/child_process.js:300-306`).

### 7. Timeouts, process groups, orphans
- **Python `run(timeout)`** kills only the child, then `wait()`s (`subprocess.py:700-715`). It used
  to `communicate()` after the kill and hung when a grandchild held the pipe (cpython#81605).
  Grandchildren live on.
- **Go `CommandContext`** kills only the child (`exec.go:492-502`); `Wait` hung on pipes held by
  grandchildren (golang/go#23019, #22485). Go 1.20 added `WaitDelay`: after exit or kill, wait that
  long for EOF, then close the pipes and return `ErrWaitDelay` (`exec.go:125-128`, `289-314`,
  `811-874`; golang/go#50436). `Setpgid`/`Pdeathsig` are opt-in (`go/src/syscall/exec_linux.go:75-96`, `571-583`).
- **zx** lists the tree with `ps` and kills each pid, then `kill(-pid)` (`zx/src/core.ts:1057-1087`). Racy.
- **Node** `shell: true` + `kill()` kills only the shell (nodejs/node#46865). **Deno** kills on drop
  (`deno/ext/process/lib.rs:373-396`).
- Only a new process group plus `kill(-pgid)` reaches the tree. A child that calls `setsid` still
  escapes; only a cgroup catches that.

### 8. Zombies and waiting
- Rust never waits on drop (`process.rs:200-213`). CPython reaps leftovers on the next Popen
  (`subprocess.py:365-387`, `1336-1349`).
- Go and CPython use pidfds (`go/src/os/exec_unix.go:24`, `85`; `subprocess.py:2271`); Go via
  `clone(CLONE_PIDFD)` (`exec_linux.go:329`). A pidfd can't hit a recycled pid.

### 9. What the error says
- Go: `exec: "x": executable file not found in $PATH`; exit errors carry stderr (`exec.go:1041-1045`).
- Python: `Command ['ls', 'x'] returned non-zero exit status 2.`; stderr is not in the text.
- Node: `Command failed: <cmd>\n<all stderr>` plus `code`, `killed`, `signal`, `timedOut` (`child_process.js:419-430`).
- zx: stderr, call site, `exit code: 2 (Misuse of shell builtins)`, signal, and up to 20 error-looking
  lines (`zx/src/error.ts:179-214`). Best for agents.
- Rust: `No such file or directory (os error 2)`, with no program name.

## Part 2: files

### 10. Writing files atomically
- **Go `os.WriteFile`** is `O_TRUNC` then write (`go/src/os/file.go:939-949`). Not atomic.
- **renameio** (`renameio/tempfile.go`): temp `.<base><random>` in the target's dir so rename stays on
  one mount (`:42`, `:97-133`, `:295`). `fsync` before rename; without it a zero-length file is a valid
  result after a crash (`:183-206`). Copies mode from an existing *regular* file found by `Lstat`
  (`:269-282`), `fchmod` if needed (`:301-310`); default `0600 &^ umask` (`:252`). Removes the temp on
  failure (`:150-165`). It does not fsync the dir and does not keep owner, xattrs or ACLs. Writing to a
  symlink path replaces the link with a plain file. Not atomic on NFS (`renameio/doc.go`).

### 11. rename, EXDEV, move
- Go `Rename` refuses when the target is an existing dir, with EEXIST (`go/src/os/file_unix.go:26-51`).
- Python `shutil.move`: if `dst` is a dir, moves *into* it; falls back to copy+delete on EXDEV
  (`cpython/Lib/shutil.py:911-961`). The same call does different things depending on what
  exists. Bad for agents.
- Rust has `rename` and `rename_noreplace` (`rust/library/std/src/fs.rs:3186`, `3256`).

### 12. Listing and walking
- Go `ReadDir` sorts by name and returns partial entries plus the error (`go/src/os/dir.go:114-125`).
  Rust `read_dir` has no order (`fs.rs:3754-3757`).
- Go `WalkDir` uses `Lstat` (no link following). For an unreadable dir it calls the callback a second
  time with the error; the callback stops or returns `SkipDir` (`go/src/path/filepath/path.go:319-345`, `405-416`).
- **walkdir**: an error is one item in the stream and the walk goes on (`walkdir/src/lib.rs:940-975`);
  errors carry path and depth. With `follow_links`, loops become `Loop { ancestor, child }`
  (`lib.rs:224-235`, `1012`; `walkdir/src/error.rs:36`). Options: `sort_by` (`lib.rs:419`), `max_open`
  (`:397`), `same_file_system` (`:532`). Issue #23: "File name too long" at 4096 bytes; fd-relative
  walking avoids it.

### 13. Removing trees
- Go `RemoveAll`: ok if missing; refuses paths ending in `.`; uses `unlinkat`/`openat` relative
  to the parent fd; returns the first error but removes what it can
  (`go/src/os/path.go:73`, `go/src/os/removeall_at.go:15-100`).
- Python `rmtree` uses the fd-based walk and refuses a symlink to a dir: "Cannot call rmtree on a
  symbolic link" (`shutil.py:785-800`, GH-46010). Errors go to an `onexc` hook.
- Rust `remove_dir_all` guards against symlink races with `openat`/`unlinkat`
  (`fs.rs:3630-3650`). This was CVE-2022-21658: an attacker swapped a dir for a symlink mid-walk.

### 14. Copy
- Rust `fs::copy`: follows a symlinked source; refuses non-regular files; copies permission bits;
  truncates the target (`fs.rs:3280-3321`; `rust/library/std/src/sys/fs/unix.rs:2203`, `2326-2348`).
  Uses `copy_file_range`/`sendfile`. No timestamps, no owner.
- Python `copyfile` refuses same-file (`SameFileError`) and fifos, sockets, devices
  (`shutil.py:288-322`). `copy` = data + mode. `copy2` = also timestamps and xattrs
  (`shutil.py:425`, `491`, `509`). `copy2` into a dir adds the base name (`shutil.py:519-520`).

### 15. exists and path join
- Rust `fs::exists` returns `Result<bool>`: EACCES is an error, not `false` (`fs.rs:4015-4033`).
- `join("a", "/b")`: Python gives `/b` (`cpython/Lib/posixpath.py:84-85`); Rust `Path::join`
  also replaces. Go gives `a/b` and cleans the result (`go/src/path/filepath/path_unix.go:32-40`).
  Go's `IsLocal` checks for escapes (`path.go:73`).
- zx trims output used as a value (`zx/src/core.ts:966-967`); the others keep the newline.

## Recommendations for rite (changes to PLAN §7)

1. **PATH lookup in the parent, before fork.** Clean `not_found` / `permission` / `is_dir` errors (Go).
2. **Skip empty and relative PATH entries; if PATH is unset use `/usr/local/bin:/usr/bin:/bin`.** An empty entry means "." (Go ErrDot).
3. **Check `dir` in the parent; a bad dir fails naming the dir.** Else chdir's ENOENT reads as "command not found" (CPython, Deno).
4. **ENOENT on a file that exists: name the missing `#!` interpreter or loader.** Agents chase the wrong path otherwise (Nushell).
5. **ENOEXEC gives `invalid` "missing #! line?"; never retry via /bin/sh.** rite promises no shell (Deno does retry).
6. **stdin is /dev/null by default; add an `input: Str` option.** Inherited stdin hangs on prompts (Go, Rust `output()`, Deno).
7. **Read stdout and stderr together with `poll`.** Avoids the full-pipe deadlock (Rust, CPython).
8. **Cap capture at 16 MiB per stream; over it, kill the group and fail `io` naming stream and cap.** Bounded memory (Node: 1 MiB).
9. **Keep stderr's first/last 32 KiB; put its last ~20 lines in the `failed` message.** Useful, bounded errors (Go, zx).
10. **`proc.Result {code signal out err}`: `signal` 0 if none, else `code` = 128+signal; message names the signal.** `code` stays a plain Int; kind stays `failed` (Deno, Rust).
11. **Captured output is UTF-8 checked like `fs.read` (kind `invalid`, command, byte offset); add `exec_bytes -> proc.RawResult!` with `Bytes`.** No silent U+FFFD.
12. **`run` returns stdout exactly; add `run_line -> Str!` that drops one trailing `\n` and fails on more than one line.** `git branch --show-current` gives `"main\n"`.
13. **Every child: own process group (`setpgid(0,0)`) and `PR_SET_PDEATHSIG(SIGKILL)`.** Timeouts reach the tree; children die with rite.
14. **Timeout: `kill(-pgid, TERM)`, 2 s, `kill(-pgid, KILL)`, then at most 1 s more for pipe EOF, then close the pipes.** Grandchildren holding pipes must not hang rite (Go WaitDelay, cpython#81605).
15. **`clone3(CLONE_PIDFD)`, wait on the pidfd, always reap, also on error paths.** No pid reuse, no zombies (Go, CPython).
16. **Child resets signal handlers and mask, SIGPIPE to default, `close_range(3, ~0)`.** No inherited ignores or fds (Rust, CPython).
17. **Replace `run_in`/`run_for` with `run_with(argv, opts)` and `exec_with(argv, opts)`; opts = `dir timeout_ms input env`.** Four options would mean 16 names.
18. **`fs.write`: temp `.<name>.rite-<random>` in the same dir with `O_EXCL|O_CLOEXEC`; write; `fsync`; `fchmod` to the old mode (new file `0644 &^ umask`); `rename`; `fsync` the dir; unlink the temp on error.** Each step closes a crash or permission hole (renameio, plus the dir fsync it lacks).
19. **`fs.write` through a symlink writes the target (resolve, max 40 hops).** Else a dotfiles link becomes a plain file.
20. **As root, `fs.write` keeps owner/group (`fchown`); document that xattrs/ACLs are lost.** Honest "keeps the mode".
21. **`fs.rename` never moves into a dir; EXDEV fails `invalid` "use fs.copy + fs.remove".** One meaning per call (not shutil.move).
22. **`fs.exists(p) -> Bool!`; EACCES and ELOOP are errors.** A silent `false` misleads (Rust).
23. **`fs.walk` fails on an unreadable dir, naming it; add `walk_lenient -> fs.Walk {items errors}`.** A silent partial walk lies.
24. **`fs.walk` is fd-relative (`openat` + `O_NOFOLLOW|O_DIRECTORY`), sorted per dir, stays on one mount, depth cap 256.** No PATH_MAX, symlink races or `/proc` trips.
25. **`fs.remove` stays file-or-empty-dir; add `fs.remove_tree`: fd-based, refuses a symlink root, `/`, `.`, `..`, `$HOME`; ok if missing.** A scary name for the dangerous call (Go, Python, Rust CVE-2022-21658).
26. **`fs.copy`: regular files only, follows a symlinked source, copies mode, refuses the same file, writes atomically, `b` must not be a dir.** Same-file copy truncates to zero.
27. **`fs.join(a, b)` with absolute `b` fails `invalid`.** Python gives `/b`, Go `a/b`; agents guess wrong.
28. **`fs.Info` adds `target: Str?` for links.** `walk` doesn't follow links, so show where they point.
29. **`ErrorKind` adds `loop` (ELOOP), `busy` (EBUSY/ETXTBSY), `no_space` (ENOSPC/EDQUOT).** A full disk needs a different reaction than `io`.

## Traps rite must test

Process
- [ ] Unknown command: `not_found`, names the command.
- [ ] Mode-644 file on PATH: `permission`. Dir with the name on PATH: skipped or `is_dir`.
- [ ] `PATH=":/usr/bin"` with `./foo` in cwd: `run(["foo"])` does not run it.
- [ ] `#!/nonexistent/sh` script: message names `/nonexistent/sh`.
- [ ] Exec-bit text file, no `#!`: `invalid`, no shell runs.
- [ ] `dir: "/nope"`: error names `/nope`, not the program.
- [ ] `run(["cat"])` returns "" at once; `input: "hi"` returns "hi".
- [ ] Child writes 1 MiB to stderr, then 1 MiB to stdout: done in < 2 s.
- [ ] 100 MiB stdout: fails `io` at the cap, child killed, rite's RSS bounded.
- [ ] `printf '\xff'`: `run` fails `invalid` at offset 0; `exec_bytes` returns the byte.
- [ ] Exit 3: `run` fails `failed` with code 3; `exec` returns code 3.
- [ ] Child does `kill -9 $$`: `exec` gives signal 9, code 137; message says SIGKILL.
- [ ] 1000 stderr lines then exit 1: message holds only the last ~20.
- [ ] `sleep 10` with 100 ms timeout: `timeout` in < 3 s.
- [ ] Child starts `sleep 100 &` and exits 0: `run` returns within the grace time.
- [ ] Timeout with a forked grandchild: no process of that group is left.
- [ ] Child traps SIGTERM: timeout still ends it via SIGKILL.
- [ ] 1000 runs of `true`: zero rite children left in `/proc`.
- [ ] Child's `/proc/self/fd` holds only 0-2 (+ its own dir fd).
- [ ] Child writing to a closed pipe dies by SIGPIPE.
- [ ] SIGKILL rite mid-run: the child dies too (pdeathsig).
- [ ] Args with spaces, quotes, `$`, `*`, `""`: passed byte-for-byte.
- [ ] NUL in an arg: `invalid` before fork. 3 MB of args: `invalid` (E2BIG).
- [ ] `env` option overrides one key; the rest is inherited.
- [ ] `run_line(["echo","main"])` is "main"; two lines fail.

Files
- [ ] Kill rite mid-write of a big file: target is old or new, never partial; no temp left after a clean error.
- [ ] 755 file stays 755 after `fs.write`; a new file is 0644 &^ umask.
- [ ] `link -> real`: write changes `real`; `link` stays a link. Dangling link: decide, then test.
- [ ] File in a 555 dir: `permission`, file unchanged.
- [ ] Out of space (`prlimit --fsize` or a small tmpfs): fails, old content kept.
- [ ] Rename `/dev/shm` to home: `invalid` naming EXDEV and the fix.
- [ ] `rename("a.txt", "somedir")`: `is_dir`, no move into it.
- [ ] `exists` on a file in a 000 dir: `permission`.
- [ ] `list` of `b A a 10 9`: byte order.
- [ ] `walk` with a 000 subdir: fails naming it; `walk_lenient` returns the rest plus one error.
- [ ] `walk` with `a/loop -> ..`: finishes, `loop` has kind `link`.
- [ ] `walk` 300 levels deep (path > 4096 bytes): no ENAMETOOLONG.
- [ ] `walk` stays on one fs.
- [ ] `fs.remove` of a non-empty dir fails and names it.
- [ ] `remove_tree` refuses `/`, `.`, `..`, `$HOME`, a symlink to a dir (target kept).
- [ ] `remove_tree` while a subdir is swapped for a link to outside: outside files survive.
- [ ] `copy("a","a")` and via a hard link: fails, content kept.
- [ ] `copy` of a fifo: `invalid`, no block. 755 source gives 755 target.
- [ ] `join("a","/b")` fails; `join("a","")`, `join("","b")`, `join("a/","b")` are defined.
- [ ] `base/dir/ext` on `/`, `""`, `a/`, `.bashrc` (ext ""), `a.tar.gz` (".gz"), `..`.
- [ ] File named `\xff`: `list` reports it (escaped or `invalid`), no crash.
- [ ] `mkdir("x/y")` where `x` is a file: `not_dir`.

## Part 3: Bun (read 2026-12-06, user's suggestion; Bun is now Rust, `src/spawn/process.rs`)
- Child exit: pidfd via epoll (`process.rs:67-70`), signalfd(SIGCHLD) fallback where pidfd_open
  fails (gVisor, kernels < 5.3; `process.rs:771`, `2273-2314`).
- `bun run` puts the script in its own process group and FORWARDS SIGINT/SIGTERM it receives to
  `-pgid` (`SignalForwarding::register`, `Bun__currentSyncPID` negative = pgroup;
  `process.rs:1803-1820`). rite now does the same (spawn.zig `forward`).
- Opt-in `--no-orphans`: PR_SET_CHILD_SUBREAPER armed before spawn, `kill(-pgid, SIGKILL)` on
  every exit path, and adoptees (ppid == us, not in a pre-spawn snapshot of siblings) are killed
  before disarming (`process.rs:1697-1765`); PDEATHSIG re-armed per thread; a watchdog polls the
  parent's pidfd (`process.rs:2316-2343`). Only on the thread that armed PDEATHSIG, since
  `wait4(-1)` would steal other threads' children. rite: not adopted (a script may start a server
  on purpose); noted as a later `proc` option.
