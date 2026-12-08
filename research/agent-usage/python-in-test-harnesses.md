# What Python does in tape and lull

Notes for making rite a better Python replacement, written on 2026-12-08.

tape (github.com/fakelozic/tape) and lull (github.com/fakelozic/lull) are pure Zig: neither app runs Python,
and nothing in their `src/` or `build.zig` mentions it. Python is their test harness, run as the
system `/usr/bin/python3 -I` from the `scripts/*.sh` test scripts, plus the throwaway scripts written
while working on them.

| | App code (Zig) | Test code (Python) |
|---|---|---|
| tape | ~17.2k lines | 16 files, ~3.5k lines |
| lull | ~16.2k lines committed, plus the new timer code | 10 committed files, ~3.1k lines, plus `glass_e2e.py` and `glass_stress.py` |

## 1. Running programs and controlling them

- Starting the app and watching it, sometimes many at once (`subprocess.Popen`), with:
  - output sent to files
  - a timeout on waiting
  - signals: SIGTERM, SIGKILL, and SIGSTOP/SIGCONT to freeze and unfreeze it
  - reading its exit code
- Wrapping commands with `prlimit --core=1:1`, `bwrap` and `systemd-run`, by building argument lists.
- Pretending to be a terminal (`pty.openpty`) so the apps run their terminal mode, including setting
  the window size (`fcntl.ioctl` with `termios.TIOCSWINSZ`) and reading with a timeout (`select.select`).
- Fake versions of outside programs: `yt-dlp`, `curl`, `uv` and `busctl` for tape. Each is a small
  script that reads its arguments, logs the call and behaves like the real program.
- Threads that sample memory every 100 ms while a test runs, plus a `queue`.

rite needs: spawning processes and waiting with a timeout, signals, a pty with resize,
`select`/`poll` on file descriptors, threads or async, and very fast startup so small fake commands
are cheap.

## 2. Reading `/proc` (performance and leak measurements)

- Memory per process: `/proc/PID/smaps_rollup` (PSS, RSS, Anonymous, Private) and `/proc/PID/status`
  (VmRSS, RssShmem).
- CPU: `/proc/PID/stat` fields 14 and 15, divided by `SC_CLK_TCK`.
- Wake-ups: `voluntary_ctxt_switches` per thread.
- Open files and threads: counting `/proc/PID/fd` and `/proc/PID/task`.
- Child processes: `/proc/PID/task/*/children`.
- Finding processes by `cmdline` or `comm`.
- Statistics on the results: median, growth over time, peaks.

rite needs: easy access to `/proc` (or built-in helpers for process stats), regexes, and simple
statistics.

## 3. D-Bus (the largest use)

Through PyGObject's `Gio` and `GLib`:

- Calling methods with typed arguments (`GLib.Variant("(sbxsbs)", …)`) and unpacking typed replies:
  - lull's MPRIS controls
  - lull's own `ShowTimer`
  - the tray icon (`Activate`) and tray menu (`com.canonical.dbusmenu` `Event` and `GetLayout`)
- Getting properties, such as `PlaybackStatus`.
- Listening for signals, such as a screen cast's stream being added.
- Acting as a D-Bus service: a fake KDE tray watcher and notification server that owns names,
  registers objects from XML introspection and runs a `GLib.MainLoop`.
- Passing file descriptors over D-Bus (`Gio.UnixFDList`, `dbus.types.UnixFd`), for KWin's screenshot
  interface.
- Driving Mutter's remote desktop to inject real mouse moves, clicks and key presses into the
  sandboxed desktop.

rite needs: a native D-Bus client and server with the D-Bus type system, signals, a main loop and
file-descriptor passing. This is the hardest piece to replace, and the most valuable.

## 4. Screenshots and checking images

- Taking screenshots through KWin `ScreenShot2` (raw pixels arriving through a pipe) and Mutter's
  screen cast.
- Pixel maths with numpy:
  - cropping
  - counting changed pixels between two shots (`np.any(a != b, axis=2).sum()`)
  - comparing against reference images
  - finding the window on screen
  - measuring how text sits inside a button
  - scoring video frames for damaged rows
- PIL for saving PNGs, opening reference PNGs and generating test WebP thumbnails.
- PNG by hand when PIL wasn't wanted: `zlib` plus `struct` to write chunks and CRCs, and a
  hand-written decoder to measure colours in a screenshot.

rite needs: image arrays with fast slicing and element-wise comparisons, and PNG and WebP reading
and writing.

## 5. Files and file formats

- JSON: reading lull's JSON-lines logs and tape's state, writing test data, building fake YouTube data.
- Binary formats with `struct`: PNG chunks, terminal size structures, and Zen browser's `mozLz4`
  session files. LZ4 compression and decompression were written in pure Python because the `lz4`
  module wouldn't build (no Python headers).
- INI-style config: rewriting a KDE colour scheme (`.colors`) section by section.
- Hostile test files:
  - random bytes
  - huge files
  - sparse 3 GB files (`truncate`)
  - FIFOs (`os.mkfifo`)
  - symlink farms: 150,000 links to test a giant music folder
  - file names that aren't valid UTF-8
  - names in 28 writing systems
- Watching files with inotify. tape's frame-rate test uses `ctypes` to call `libc.inotify_init1`
  directly, because Python has no built-in inotify.
- Unicode: `unicodedata` to work out character widths (wide East Asian characters, combining marks)
  for terminal layout tests.

rite needs: JSON, binary packing and unpacking, zlib and LZ4, INI parsing, inotify, FIFOs and sparse
files, real Unicode support, and a way to call C functions without writing a binding.

## 6. Sockets

- Unix sockets, both client and server: mpv's JSON IPC, and fake servers for lull's tests.

## 7. Sandbox plumbing (the shell around the Python)

- Shell scripts start private `dbus-daemon`, `pipewire`, `wireplumber`, `kwin_wayland` and `mutter`,
  wait for their sockets, set environment variables, then hand over to Python.
- In lull's timer stress test, Python itself kills KWin and restarts it.

rite needs: to be comfortable as both the script that starts services and the test that runs after
them.

## 8. Writing the tests themselves

- Small check and report helpers (`check(name, ok, detail)`), with a PASS/FAIL tally and a non-zero
  exit code.
- Waiting until a condition is true (`wait_for`, polling every 10–50 ms).
- Seeded randomness (`random.seed`) for storms of clicks and keys that can be repeated exactly.
- Turning a crash in one test into a failure instead of stopping the whole run (`try/except` per test).
- Shared helper modules between tests (`desk.py`, `world.py`, `glass_e2e.py` imported by
  `glass_stress.py`).

## 9. Quick throwaway scripts

- Zen browser tabs: decompress `mozLz4`, edit the JSON tab lists, compress it again, verify it, back
  it up.
- Patching source files with exact string replacements, with an assert that the old text exists.
- Cropping and scaling screenshots to show design prototypes.
- Checking a diff for private information before a push.

## Modules used

- Standard library: `os`, `sys`, `subprocess`, `signal`, `time`, `pathlib`, `json`, `re`, `shutil`,
  `struct`, `zlib`, `threading`, `queue`, `select`, `socket`, `pty`, `termios`, `fcntl`, `ctypes`,
  `random`, `statistics`, `collections`, `array`, `unicodedata`, `datetime`, `traceback`.
- Third-party: PyGObject (`gi`: Gio, GLib), dbus-python (only for `UnixFd`), numpy, Pillow.

## The most useful lessons for rite

1. D-Bus and screenshots are the real reasons Python was used. Everything else could be shell or
   Zig. A rite with built-in D-Bus, including the type system and passing file descriptors, plus
   image arrays, would replace most of it.
2. Startup speed matters. The fake commands run hundreds of times per test run.
3. Isolated runs matter. The tests always run `python3 -I`, which ignores the current folder and the
   user's own installed packages. rite should make that the default: no picking up code from the
   current folder.
4. Low-level Linux access is needed often: `/proc`, pty, inotify, FIFOs, signals, raw file
   descriptors and calling C directly. In Python these were awkward (ctypes for inotify) or missing
   (lz4).
5. The packages needed were just three: PyGObject, numpy and Pillow. If rite covers D-Bus, arrays and
   images natively, it needs no package manager for this kind of work.
