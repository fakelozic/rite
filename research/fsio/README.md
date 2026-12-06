# File I/O on Linux

## Question

What should rite promise when a write returns, and which Linux I/O paths give the best time and memory for whole files, lines, copies and directory trees?

**Verified (rite 12fe3d9).** The spec gives `fs.write` and `fs.copy` atomic replacement with mode preservation. The implementation stages in a sibling, fsyncs it, closes it, renames it and attempts a directory fsync. It returns success if opening that directory fails or if its fsync fails with an errno other than `EIO`. It resolves destination symlinks by path before staging. `fs.copy` uses `copy_file_range` with a 64 KiB fallback. `readFd` uses `statx` as a size hint and reads through EOF. `fs.read` then validates and copies into a `Str`. `fs.lines` reads the whole file before splitting it into owned strings. `list` and `walk` use a 32 KiB getdents buffer, stat every entry, sort by name and materialize `fs.Info` records. Scratch allocations can accumulate until the walk ends. [Spec](../../SPEC.md#fs) · [Plan §7](../../PLAN.md#7-linux-library--effects-milestone-2) · [fs.zig](../../src/lib/fs.zig) · [ctx.zig](../../src/lib/ctx.zig) (Publication superseded 2026-12-06: see [Built](#built-every-sync-checked-one-folder-fd-2026-12-06).)

## Options

### Publishing a file

**Documented.** Atomic name replacement and persistence have separate contracts. `renameat` replaces an existing name atomically for live lookups on the same filesystem. Open descriptors and other hard links continue to refer to the old inode. `fsync(file)` persists data and inode metadata, whereas `fdatasync(file)` persists the data and metadata required to read it, including length. Persisting a new directory entry requires syncing the containing directory. These guarantees assume successful calls, functioning recovery and storage honoring flushes. An error after publication leaves the new file potentially visible. [rename(2)](https://man7.org/linux/man-pages/man2/rename.2.html) · [fsync(2)](https://man7.org/linux/man-pages/man2/fsync.2.html)

**Documented contract applied to the measured protocols.** Assume a durable old file and durable ancestors, with staging and publication in the same directory. Newly created ancestors require their own namespace persistence. The rows describe what an application may rely on after the indicated calls succeed.

| Protocol | Live visibility | Crash or power loss |
| --- | --- | --- |
| Truncate then write, no sync | Readers can see empty or partial contents | Old data can be lost before the new data is durable |
| Truncate then write, directory sync only | Same partial visibility | Directory sync provides no general file-data guarantee |
| Truncate then write, file fsync or fdatasync | Same partial visibility | Completed data is durable at a previously durable name. A newly created name needs directory sync. An interruption during the update can lose old data |
| Truncate then write, both syncs | Same partial visibility | Completed data and name are durable. An interruption before completion still exposes the in-place update |
| Stage then rename, no sync or directory sync only | Old or new inode at the target | No general guarantee of complete new data. With only directory sync, the name can be committed before its payload |
| Stage, file sync, rename | Old or new inode at the target | New payload was flushed. Persistence of the final name remains filesystem-dependent |
| Stage, file sync, rename, directory sync | Old or new inode at the target | A successful return persists replacement. Before directory sync returns the rename outcome is uncertain. Use file fsync to include metadata such as a required mode change |

**Documented.** With a named sibling, an interruption before rename can leave the stage visible. `O_TMPFILE` creates an unnamed inode that the kernel reclaims when it loses its last reference if publication has not occurred. Link directly for create-if-absent, since `linkat` fails with `EEXIST` for a present destination. Replacement still needs a staging link and rename. `O_EXCL` with `O_TMPFILE` disables later linking. `AT_EMPTY_PATH` has access checks, and `/proc/self/fd/N` with `AT_SYMLINK_FOLLOW` is an alternative when procfs is available. `RENAME_NOREPLACE` gives atomic create-if-absent with a named stage, `RENAME_EXCHANGE` swaps two names and leaves the old inode at the other name, and `RENAME_WHITEOUT` serves overlay filesystems. Flags do not add a persistence barrier. **Verified.** Both link forms succeeded on the measured kernel. [open(2)](https://man7.org/linux/man-pages/man2/open.2.html) · [linkat(2)](https://man7.org/linux/man-pages/man2/link.2.html) · [renameat2(2)](https://man7.org/linux/man-pages/man2/rename.2.html) · [Raw samples](results/bench.tsv)

| Filesystem | What its documentation or implementation adds |
| --- | --- |
| ext4 | **Documented.** With `auto_da_alloc` and the default `data=ordered`, recognized replace-via-rename and replace-via-truncate patterns order the new data before the corresponding journal commit. The calls do not wait for that commit, and behavior depends on mount options and pattern recognition. Keep both syncs for durable replacement. [ext4 mount options](https://docs.kernel.org/admin-guide/ext4.html) |
| Btrfs | **Verified (Linux v7.0 source).** File fsync waits for ordered extents and uses the tree log or a full transaction commit. The log tracks affected names across link, unlink and rename. **Documented.** Tree-log replay recovers fsync work after a crash. CoW and metadata consistency alone do not promise that an unsynced update will survive. [File sync](https://github.com/torvalds/linux/blob/v7.0/fs/btrfs/file.c#L1557) · [Tree log](https://raw.githubusercontent.com/torvalds/linux/v7.0/fs/btrfs/tree-log.c) · [Btrfs mount options](https://btrfs.readthedocs.io/en/latest/ch-mount-options.html) |
| XFS | **Documented.** Delayed metadata logging groups transactions before they become persistent. **Verified (Linux v7.0 source).** File fsync writes back data and forces the required inode log sequence and cache flushes. Directory fsync forces the directory inode log. Use the directory barrier to make publication durable. [XFS logging design](https://docs.kernel.org/filesystems/xfs/xfs-delayed-logging-design.html) · [XFS fsync](https://github.com/torvalds/linux/blob/v7.0/fs/xfs/xfs_file.c#L69) |

**Documented.** Power-failure studies found filesystem- and configuration-dependent ordering and recovery behavior, including fsync error handling. The protocol above uses the documented Linux contract. [Pillai et al., OSDI 2014](https://www.usenix.org/conference/osdi14/technical-sessions/presentation/pillai) · [Rebello et al., ATC 2020](https://www.usenix.org/conference/atc20/presentation/rebello)

### Reading, copying and traversing

- **Documented.** Sized reads still handle short reads, EOF, shrinkage, growth and files reporting zero bytes before reading. A read-only private mapping avoids the page-cache-to-heap copy for stable inputs, but a concurrent truncate can raise `SIGBUS`, and empty files need separate handling. Buffered line scanning can retain only the current chunk and a partial line. [read(2)](https://man7.org/linux/man-pages/man2/read.2.html) · [mmap(2)](https://man7.org/linux/man-pages/man2/mmap.2.html)
- **Documented.** `FICLONE` shares extents within a supporting filesystem. `copy_file_range` may reflink, offload or copy in the kernel, can return short counts, and can fail across filesystems. `sendfile` can copy to a regular file on Linux. A loop can fall back from the current offset for unsupported operations and preserve errors such as `EIO` and `ENOSPC`. Sparse-file preservation calls for a separate contract and tests. [FICLONE](https://man7.org/linux/man-pages/man2/FICLONE.2const.html) · [copy_file_range(2)](https://man7.org/linux/man-pages/man2/copy_file_range.2.html) · [sendfile(2)](https://man7.org/linux/man-pages/man2/sendfile.2.html)
- **Documented.** `getdents64` returns unsorted entries and may return `DT_UNKNOWN`. `statx` may return more or fewer fields than requested, so check `stx_mask` for required fields. Type hints can avoid a stat in a names-only traversal that handles `DT_UNKNOWN`. [getdents64(2)](https://man7.org/linux/man-pages/man2/getdents.2.html) · [statx(2)](https://man7.org/linux/man-pages/man2/statx.2.html)
- **Documented.** `statx`, `io_uring` and `openat2` first shipped in Linux 4.11, 5.1 and 5.6. Linux 7.0 adds filesystem error reporting through fanotify and further ring filtering. `openat2` supports `BENEATH` for directory-relative confinement, `IN_ROOT` to reinterpret the fd as the lookup root, and controls for symlinks, magic links and mount crossing. Use `CACHED` with a path for handling `EAGAIN`. `STATX_WRITE_ATOMIC` reports capabilities for bounded atomic writes and does not publish path replacements. [statx(2)](https://man7.org/linux/man-pages/man2/statx.2.html) · [io_uring_setup(2)](https://man7.org/linux/man-pages/man2/io_uring_setup.2.html) · [openat2(2)](https://man7.org/linux/man-pages/man2/openat2.2.html) · [Linux 7.0 changes](https://kernelnewbies.org/Linux_7.0) · [RWF_ATOMIC](https://man7.org/linux/man-pages/man2/readv.2.html)

### Other runtimes

| Runtime | Verified in upstream source |
| --- | --- |
| Go 1.27.4 | `os.ReadFile` sizes from stat and grows through EOF. `os.WriteFile` truncates in place and closes. `os.ReadDir` sorts, and Linux `io.Copy` file fast paths include `copy_file_range`, with `splice` or `sendfile` depending on endpoint types. [os/file.go](https://github.com/golang/go/blob/go1.27.4/src/os/file.go) · [os/dir.go](https://github.com/golang/go/blob/go1.27.4/src/os/dir.go) · [Linux copy paths](https://github.com/golang/go/blob/go1.27.4/src/os/zero_copy_linux.go) |
| Rust 1.100.1 | `fs::read` uses a metadata hint and `read_to_end`, `fs::write` creates or truncates and writes all, and `BufRead` offers buffered line reads. `read_dir` wraps platform directory iteration. Linux `fs::copy` uses the standard-library I/O copy path with file metadata for kernel offload. [std fs](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/fs.rs) · [Unix fs](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/sys/fs/unix.rs) · [Linux offload](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/sys/io/kernel_copy/linux.rs) |
| CPython 3.15.2 | Raw `FileIO.readall` uses size information when available and grows. `BufferedReader` handles line iteration and `FileIO` opens writes with `O_TRUNC`. `os.scandir` uses `readdir` and caches metadata. `shutil.copyfile` tries `copy_file_range`, `sendfile` and buffered copying on Linux as applicable. [FileIO](https://github.com/python/cpython/blob/v3.15.2/Modules/_io/fileio.c) · [Buffered I/O](https://github.com/python/cpython/blob/v3.15.2/Modules/_io/bufferedio.c) · [scandir](https://github.com/python/cpython/blob/v3.15.2/Modules/posixmodule.c) · [shutil](https://github.com/python/cpython/blob/v3.15.2/Lib/shutil.py) |
| Bun 1.4.5 | `Bun.file` whole-file I/O uses file metadata and a read loop. `Bun.write` uses file-write jobs for memory sources and fast copy paths for file sources. Linux copy code can try `FICLONE`, `copy_file_range`, `sendfile` and a buffered fallback. Directory APIs live under `node:fs`. [ReadFile](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/runtime/webcore/blob/read_file.rs) · [WriteFile](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/runtime/webcore/blob/write_file.rs) · [Copy paths](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/sys/copy_file.rs) · [Node fs](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/runtime/node/node_fs.rs) |

## Method

**Verified.** Run `bash research/fsio/bench.sh` from the repo. The driver creates and cleans up fixtures under disk-backed `.zig-cache/research/fsio/`, caps address space at 1.5 GB, disables core dumps and runs one benchmark at a time. `--quick` uses one trial and a smaller tree. The full run uses three randomized trials per case. Times below are medians, with sizes in binary units. Peak RSS is Linux `VmHWM` in KiB, including runtime startup. Optimized C isolates the primitives and skips rite's validation, sorts and result allocations. [Driver](run.py) · [Native benchmark](bench.c) · [Raw TSV](results/bench.tsv)

**Verified.** Saves use deterministic printable pseudo-random data with a newline every 80 bytes, a durable existing destination for replacement, and 1,000 new siblings for the many-file case. Setup and final length checks are outside timing, as is opening the held parent directory fd. `batch` syncs each file with `fdatasync` and the parent once at the end. Native durable copy syncs the stage, renames and syncs the directory. Reads time warm runs and, at 100 MiB, runs after best-effort `POSIX_FADV_DONTNEED` outside timing. The ordinary read/mmap comparison consumes one byte per page plus the last byte. The full-scan pair sums every byte. Line paths count lines without retaining them. [Native benchmark](bench.c)

**Verified.** The directory cases count names in one flat directory and traverse a two-level tree with 1,000 empty files per subdirectory. The batch-stat tree case times predetermined leaf paths. Ring cases include setup and teardown and use unregistered data buffers. Full ring reads chain direct open, read and close. Split ring reads batch reads with ordinary opens and closes. Runtime comparisons use byte I/O and the same fixtures. Their durable save wrappers create a fresh name, their walks stat and count each entry, and timing excludes startup. The runtime copy comparison does not sync. [Driver](run.py) · [Python tasks](compare.py) · [Bun tasks](compare.js)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F with 6 cores and 12 logical CPUs, 15.4 GiB RAM. Fixtures lived on NVMe Btrfs mounted with `compress=zstd:1`, `ssd` and `discard=async`. Python 3.15.2 and Bun 1.4.5. The allowed workspace did not contain ext4 or XFS mounts. [Raw run header](results/bench.tsv)

## Results

**Verified.** Btrfs saves in milliseconds per file, with the last column giving elapsed seconds for 1,000 1 KiB files. File sync means fsync except where marked data sync. No-sync times stop after close or publication. At 100 MiB, compression and background writeback coincided with substantial trial variance, so small differences do not support a ranking.

| Publication and barriers | 1 KiB ms | 1 MiB ms | 100 MiB ms | 1,000 files s |
| --- | ---: | ---: | ---: | ---: |
| Plain, none | 0.075 | 0.85 | 21.4 | 0.010 |
| Plain, file only | 0.806 | 1.80 | 414 | |
| Plain, directory only | 0.088 | 0.86 | 22.1 | |
| Plain, both | 0.802 | 1.77 | 437 | 3.09 |
| Named rename, none | 0.186 | 0.79 | 23.4 | 0.029 |
| Named rename, file only | 1.08 | 1.85 | 426 | |
| Named rename, directory only | 0.94 | 1.77 | 410 | |
| Named rename, both | 1.77 | 2.61 | 428 | 3.35 |
| Named rename, data + directory | 1.88 | 3.23 | 415 | 3.52 |
| Named rename, data per file + one directory sync | | | | 1.65 |
| Unnamed then link and rename, none | 0.226 | 0.55 | 22.4 | 0.033 |
| Unnamed then link and rename, both | 1.66 | 3.35 | 426 | 3.55 |
| Link unnamed to fresh name, both | 1.69 | 3.15 | 430 | 2.06 |
| Named RENAME_NOREPLACE, both, fresh name | 1.96 | 2.55 | 428 | |
| Named RENAME_EXCHANGE, unlink old stage, both | 1.78 | 3.17 | 2,510 | |

**Verified (harness).** With the directory fd held and a single successful write, the plain path needs three foreground syscalls, the named path four, and the unnamed replacement five. File and directory barriers add one syscall apiece. The exchange row includes unlinking the replaced inode before the directory barrier. The raw file includes file-only data sync, direct `AT_EMPTY_PATH` linking and further write trials. Timings alone cannot establish durability after power loss. [Raw write samples](results/bench.tsv)

**Verified.** Per-read times for the stable native fixture. The 100 MiB heap reads and fully resident mappings peaked at about 102 MiB of process RSS.

| Path | 1 KiB warm µs | 1 MiB warm µs | 100 MiB warm ms | 100 MiB after drop request ms |
| --- | ---: | ---: | ---: | ---: |
| Sized read | 1.14 | 67 | 39.1 | 52.8 |
| Growing read, 64 KiB requests | 1.01 | 72 | 39.8 | 56.5 |
| mmap, touch each page | 2.75 | 33 | 1.36 | 49.9 |
| Sized read, full checksum | 1.34 | 196 | 54.2 | 68.0 |
| mmap, full checksum | 2.83 | 166 | 16.0 | 46.8 |

**Verified.** The 100 MiB warm line scan took 17.0, 13.4, 12.4, 12.1 and 13.3 ms with 4, 16, 64, 256 and 1,024 KiB chunks. Peak RSS was 1.8 MiB at 64 KiB. After a drop request the same scans ranged from 44.9 to 46.4 ms. These scans counted lines. Returning separate strings costs additional work and memory. [Raw read and scan samples](results/bench.tsv)

**Verified.** Native copy time in ms, listed as no barrier / durable publication.

| Copy path | 1 KiB | 1 MiB | 100 MiB |
| --- | ---: | ---: | ---: |
| 64 KiB read/write | 0.12 / 2.05 | 0.85 / 5.95 | 20.9 / 429 |
| sendfile | 0.13 / 2.23 | 0.18 / 7.08 | 14.9 / 84.1 |
| copy_file_range | 0.18 / 2.10 | 0.055 / 1.56 | 0.135 / 2.07 |
| FICLONE | 0.18 / 1.99 | 0.105 / 1.19 | 0.052 / 2.11 |

**Inferred.** Sub-millisecond unsynced `copy_file_range` at 100 MiB is consistent with Btrfs sharing extents. Extent sharing was not inspected in that row. `FICLONE` requests sharing explicitly. [Raw copy samples](results/bench.tsv) · [copy_file_range(2)](https://man7.org/linux/man-pages/man2/copy_file_range.2.html)

**Verified.** A flat 100,000-name list took 10.0, 7.07, 6.51, 6.27, 6.24 and 6.34 ms with 4, 16, 32, 64, 256 and 1,024 KiB buffers. Including EOF, those sizes issued 783, 197, 99, 50, 14 and 5 getdents calls. With 32 KiB, names-only walks visited 100,100 and 1,001,000 entries in 6.41 and 63.5 ms. Adding a stat per entry brought that to 56.8 and 572 ms. At 1,001,000 entries, changing 32 KiB to 256 KiB yielded the same 2,002 getdents calls and similar elapsed time. Native 32 KiB traversal stayed around 1.9 MiB RSS with discarded results. [Raw directory samples](results/bench.tsv)

**Verified.** Ring batching total time in ms, including setup and teardown. The read rows use depth 64 and the stat rows depth 256.

| Batch | Plain syscalls | Ring |
| --- | ---: | ---: |
| Read 100 × 1 KiB | 0.093 | 0.156 linked |
| Read 10,000 × 1 KiB | 13.23 | 13.23 linked, 12.64 split |
| Stat 100 files | 0.037 | 0.121 |
| Stat 10,000 files | 5.53 | 9.64 |
| Stat 100,000 tree leaves | 52.7 | 58.2 |

**Verified.** Setup and teardown alone cost 26–27 µs. The 10,000-read split improvement was about 4%, with overlapping individual samples. The benchmark's stripped ELF grew 4,096 B and its reported text size grew 2,428 B with the ring paths compiled in. This is an isolated GCC benchmark delta. At depth 64 the linked read path reduces 30,000 ordinary open/read/close calls to about 157 ring submission calls plus setup and teardown. The kernel still processes all 30,000 operations. For 10,000 stat calls, type-only, rite's six-field mask, BASIC_STATS and BASIC_STATS plus birth time measured 5.55, 5.53, 5.47 and 5.31 ms. Over 10,000 opens and closes, `openat` took 8.70 ms and `openat2` took 8.68 ms with no flags, 9.21 ms with BENEATH, 8.99 ms with BENEATH plus NO_XDEV/NO_MAGICLINKS/NO_SYMLINKS, and 8.87 ms with CACHED on hot paths. Neither the smaller mask nor CACHED gave a dependable speed gain here. [Raw ring, stat and open samples](results/bench.tsv)

**Verified.** Python and Bun public API times in ms, with peak MiB in parentheses for selected tasks. The 100 MiB durable save trials show material variance on the compressed filesystem.

| Task | Python 3.15.2 | Bun 1.4.5 |
| --- | ---: | ---: |
| Read 100 MiB into bytes | 38.3 (113) | 34.0 (128) |
| Count 100 MiB of lines | 52.4 (13) | 51.2 (50) |
| Copy 100 MiB, no barrier | 0.123 | 0.263 |
| Save 100 MiB without staging or barriers | 13.5 | 75.1 |
| Save 100 MiB with named stage and both syncs | 445 | 85.7 |
| Read 10,000 × 1 KiB | 56.9 | 90.0 |
| Walk/stat 1,001,000 entries | 1,130 (13) | 1,156 (49) |

**Verified limitations.** No power-cut, fault-injection, physical cache flush verification, XFS or ext4 timing was performed. The drop request was advisory. No cross-mount copy, true cold-directory cache, concurrent mutation, sort/materialization timing, or SQPOLL was measured. The first full run lost its 1 KiB Bun line-stream case to a runtime failure. The isolated retry passed all three trials with a 37.96 µs per-file median. Rerun it with `bash research/fsio/bench.sh --bun-lines`. [Full raw results](results/bench.tsv) · [Bun line retry](results/bun-lines.tsv)

## Built: every sync checked, one folder fd (2026-12-06)

**Verified.** The durability gap described above was real. Run with the 0f100ac binary, [scripts/fs_test.sh](../../scripts/fs_test.sh) uses a seccomp filter to make `fsync` fail with ENOSPC on one fd number at a time. When the folder's fsync failed, `fs.write` returned success. In a folder with mode 0333 (writable, not readable) the file was published with no folder sync at all. [fs_write.zig](../../src/lib/fs_write.zig) now opens the target's folder once and stages, renames and syncs through that fd. Every sync failure is an error. A failure before the rename leaves the old file and no temporary file; one after it says the new file is in place but may not survive a crash. A folder that can't be opened for reading is refused before anything is written. The new binary passes all four checks; the old one fails three.

**Verified.** `fs.copy` already used `copy_file_range` before this change, with the read/write loop only as a fallback (as the first section says). The 2.1 ms vs 429 ms contrast compares the native `copy_file_range` row with the native read/write row; it was never rite's copy path. Measured with `rite run research/fsio/copy_bench.rite FROM TO N` (ReleaseFast, durable atomic replace each time, Btrfs zstd:1, random data):

| rite, per call | 1 MiB | 100 MiB |
| --- | ---: | ---: |
| `fs.copy` before (0f100ac) | 1.20–1.33 ms | 1.25–1.30 ms |
| `fs.copy` after | 1.24–1.25 ms | 1.15–1.25 ms |

A durable `fs.write` of 1 KiB took 1.22–1.26 ms before and 1.20–1.23 ms after; 1 MiB took 1.55–1.84 ms before and 1.53–1.72 ms after (two runs of each binary, interleaved). The two fsyncs dominate, and the folder fd adds no measurable cost. **Verified.** The fallback copies the full content for a Btrfs → tmpfs → Btrfs round trip and for procfs and sysfs sources that report size 0 (`/proc/self/status`, `/proc/cpuinfo`, `/sys/kernel/mm/transparent_hugepage/enabled`).

**Skipped.** A `FICLONE` attempt. `copy_file_range` already shares extents on Btrfs, and the unsynced difference (0.135 vs 0.052 ms at 100 MiB) is far below the cost of the two syncs. Also skipped: `O_TMPFILE` staging, an explicitly non-durable write, a batch write, a streaming line reader and ring batching. They are new APIs or showed no dependable gain above.

## Decision

- **Inferred.** Keep durable same-directory atomic replacement as the `fs.write` and `fs.copy` default. Resolve the intended target while keeping its parent open, stage with exclusive creation, apply the required mode, fsync the file, rename, then fsync that directory fd. Surface every sync failure and distinguish errors after publication from errors before it. One dirfd avoids reopening a different parent if the path changes during the operation.
- **Inferred.** Offer an explicitly named atomic write without durability for disposable outputs and a batch with one barrier per parent for durable bulk work. The batch has a durable completion boundary and per-name publication. An interruption can leave partial publication. Reserve direct truncation for a separate opt-in that needs inode continuity. Treat `O_TMPFILE` as a staging candidate for interruption cleanup or create-if-absent, with a named fallback. Replacement timing does not justify requiring it.
- **Inferred.** Keep heap reads for general mutable paths. Use `statx` as a regular-file capacity hint, grow only when bytes arrive past it, and move owned data into the final `Str` when the allocator permits. Provide a 64 KiB streaming line iterator with bounded line length and UTF-8 handling across chunk boundaries. Reserve mmap for explicitly mapped stable inputs.
- **Inferred.** Keep range copy with buffered fallback. Benchmark a single `FICLONE` attempt on eligible sources and test sparse and cross-mount cases before adding another fallback. Keep the 32 KiB directory buffer and descriptor-relative traversal. A streaming names-only API offers a larger improvement than changing buffer size. Preserve sorting and metadata for the current `list` and `walk`.
- **Inferred.** Use plain syscalls and purpose-specific masks by default. Use `openat2` when effects require resolution constraints. Revisit a shared ring for an explicit bulk API when representative cold or concurrent I/O shows a repeatable throughput gain that covers setup, kernel resources and code size.
