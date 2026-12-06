# Peak memory in rite library calls

## Question

**Verified.** The 50 MB JSON reply peaked at 240.3 MiB in rite, 109.1 MiB in typed Zig std, and 120.9 MiB in typed Serde. The previous 100 MiB process benchmark measured 293 MiB in rite's low-level collector and 102 MiB in Rust. `PLAN.md` records 587 MB for rite and 307 MB for Python on a 300,000-record decode and encode. Where do these peaks come from, and which reductions also help latency? [JSON results](../json/README.md#results) · [Spawn results](../spawn/README.md#results) · [PLAN](../../PLAN.md)

## Options

| Candidate | What the experiment changes |
| --- | --- |
| **Verified.** Owned JSON output | `json.encode` and `json.pretty` use the existing SMP heap. The writer reserves space for the `Str` header and transfers the allocation and its true capacity directly into the result. The error path frees the writer. |
| **Verified.** Exact file size | Add `statx` sizing and direct ownership to `fs.read` on top of owned JSON output. Reserve the reported byte count plus an EOF byte. Continue growing if the size changes. The baseline already uses `statx` but rounds up and copies from the arena to `Str`. |
| **Verified.** Scoped JSON scratch | Reuse one growable buffer for escaped values. Give escaped object keys per-depth arenas, resetting each when its next sibling object or array opens. Keep ancestor key text available for duplicate checks and error paths. Retain at most 4 KiB at each reset. |
| **Verified.** Key sharing | Use struct slots to detect duplicates of known fields, retaining the existing duplicate set for unknown fields. Share short `Map[Str, T]` keys in a 64-slot, per-decode cache with byte comparison and separate references. Borrow map key text for the duration of the encoder's recursive call. |
| **Verified.** Short lists | Stage up to eight values on the stack, allocate their final backing at exact length, and switch to normal growth on item nine. |
| **Verified.** Compact boxes | Allocate the struct header and fields together. Give a JSON map one entry of backing on its first insert, then use standard growth. |
| **Verified.** Smaller string header | Use an 8-byte ReleaseFast header with 32-bit count and capacity, and the original tagged 16-byte layout in safety builds. The experiment bounds string allocation capacity at 4 GiB in ReleaseFast and leaves the value slot at 24 bytes. |
| **Verified.** Capture with reclamation | Keep fork, pidfd and poll. Read into capped, independently growable heap buffers. Compare copying into two strings, reserving an RC prefix and transferring ownership, seeding the capacity from `F_GETPIPE_SZ`, and reserving the exact known length. Probe one byte at the limit so an exact-length stream reaches EOF without a reallocation. |
| **Verified.** Direct native layout reference | Zig std decodes the same two shapes into typed native structs and typed slices. Run variants borrowing plain string bytes and owning every string. This isolates the endpoint for a more compact schema representation, with a different decoder and writer. |

**Verified.** rite already decodes JSON directly into the declared runtime type. Struct field labels are shared in the type table. Plain wire keys are slices while checking duplicates. `Map[Str, T]` keys are duplicated into owned strings, and decoded escaped text lives in call scratch in the baseline. The encoder duplicates each map key to record its diagnostic path and uses the schema's field names directly for structs. A recursive encoder frame keeps its integer key buffer live through the child call, so the experimental path can borrow it. [Decoder](../../src/lib/json.zig) · [Encoder](../../src/lib/json_encode.zig) · [Value layout](../../src/value.zig) · [Prototypes](prototypes.py)

**Documented.** `statx` reports which fields are valid, and `F_GETPIPE_SZ` reports kernel buffer capacity in bytes. The pipe hint is an initial allocation size. A trusted, bounded HTTP `Content-Length` can supply a full-body reservation. [statx(2)](https://man7.org/linux/man-pages/man2/statx.2.html) · [F_GETPIPE_SZ](https://man7.org/linux/man-pages/man2/F_GETPIPE_SZ.2const.html) · [HTTP Semantics §8.6](https://www.rfc-editor.org/rfc/rfc9110.html#name-content-length)

**Verified.** The LSP reader already allocates exactly the validated `Content-Length` for each request body, capped at 64 MiB. The library benchmarks here use file and pipe inputs. [LSP read](../../src/lsp/protocol.zig)

## Method

**Verified.** From the repo root, run the full matrix and the separate diagnostic and budget checks.

```sh
research/memory/bench.sh
research/memory/bench.sh run --mode profiles
research/memory/bench.sh verify
research/memory/bench.sh run --mode gate
```

**Verified.** The builds use the `cb7624a` tree. The runner copies it into `.zig-cache/research/memory/`, applies one patch per variant, and links x86-64 ReleaseFast stripped executables. Variants share an empty docs bundle, so CLI size deltas exclude bundled docs. The capture variant is a standalone harness using the real `spawn` collector and the `proc.exec` string materialization path for valid UTF-8. It raises the per-stream cap to match the 100 MiB fixture. `cap-small` uses 8 MiB total in both streams, within the current public limit. The capture parent has no deliberate RSS padding. [Builder](bench.sh) · [Source copies](prepare.py) · [Capture harness](capture.zig)

**Verified.** The runner uses one heavy process at a time via the shared research lock, CPU 2, disabled core dumps, and `prlimit` at 1,500,000,000 bytes. A 300,000-record trial alone retries at 3,000,000,000 bytes on an out-of-memory error. The CLI reserves up to a 1 GiB interpreter thread stack, so the address limit can be hit earlier than the RSS values suggest. GNU time measures process peak RSS. Wall time includes launcher, startup, read or capture, parse, output checks and teardown. Five rotating rounds follow one discarded warm-up. Inputs are warm in file cache. Profile probes are built or invoked separately and excluded from timing medians. [Runner](run.py) · [Interpreter stack](../../src/main.zig) · [Stage probe](profile.zig)

| Corpus | Input and validation |
| --- | --- |
| **Verified.** API | 50,000,039 bytes, 332,190 rows. Identical SHA-256 to the JSON research fixture. Decode and check the row count. |
| **Verified.** Records | 44,682,704 bytes, 300,000 rows, same SHA-256 as the original cached PLAN input. Decode, retain the objects, and encode one output. Rite also walks the scores as in the original script. Its output is 38,082,705 UTF-8 bytes. Compare output lengths within each rite case. |
| **Verified.** Read only | Read the API file, check its length, and return. This isolates the file stage from the larger decode peak. |
| **Verified.** Small | A one-row reply and a one-record round trip. (10,000) in-process reply decode and encode iterations measure steady-state small calls. |
| **Verified.** Capture | Same emitter as the spawn research, alternating bytes between stdout and stderr. Check stream lengths and edge bytes. The 100 MiB, 8 MiB and 1 KiB pairs each split the total equally. |

**Verified.** Python uses its standard library. Lua 5.4.9 uses OpenResty Lua CJSON 2.1.0.10 and a small two-pipe C adapter that calls `lua_pushlstring`. Lua's standard `io.popen` exposes one file handle. The comparators exercise the same data and retain decoded rows or both output streams. Lua and Zig native use their own numeric formatting and report different encode lengths. Python reports character count. They do not perform the same type checks or reject the same malformed input. [Python adapter](compare.py) · [Lua adapter](compare.lua) · [Lua two-pipe adapter](capture_lua.c) · [Native shape adapter](native.zig) · [Lua I/O reference](https://www.lua.org/manual/5.4/manual.html#pdf-io.popen)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores and 12 logical CPUs, 16,185,508 KiB RAM, btrfs. Zig 0.17.1, CPython 3.15.2, Lua 5.4.9, glibc 2.44. All new timings are from this machine. [Raw trials](results/trials.tsv)

## Results

### Where the bytes go

**Verified.** Values occupy 24 bytes per slot. Int, Float and Bool payloads are inline. Lists and structs have 32-byte RC boxes, maps have 40-byte boxes, and nonempty strings have 16-byte headers. The heap's small size classes round to powers of two. Large allocations use page mappings. With this Zig arena, an allocation can grow or be freed in place only at the live tail. After moving, newly allocated backing prevents the previous buffer from being reclaimed at that point. The interpreter resets library scratch after each call, with a 1 MiB retention limit. [RC and copy-on-write](../../src/rc.zig) · [Dispatch](../../src/stdlib_run.zig) · [Zig SMP allocator](https://github.com/ziglang/zig/blob/master/lib/std/heap/SmpAllocator.zig) · [Zig arena](https://github.com/ziglang/zig/blob/master/lib/std/heap/ArenaAllocator.zig)

**Verified.** API decode has no escaped-string scratch. At the end of decode the tracked heap requests 180.0 MiB, with 240.9 MiB charged by size class or page rounding. The actual RSS is 240.0 MiB. Of the requested bytes, the wire file is 47.7 MiB, list backing 56.3 MiB (10.7 MiB requested capacity beyond element count), struct field slots 30.4 MiB, list and struct boxes 20.3 MiB, and name bytes and headers 25.3 MiB. Each five-element float list starts with six slots, requests 144 bytes and takes a 256-byte slot. Exact backing requests 120 bytes and takes 128. That class change across 332,190 lists accounts for 40.6 MiB. The earlier `fs.read` stage reaches 97.5 MiB when 47.7 MiB of scratch bytes and the final input `Str` coexist. It falls below the decode peak. [Profile](results/profiles.txt)

**Verified.** The 300,000-record decode reaches 464.0 MiB RSS. The tracked heap requests 296.5 MiB, including 42.6 MiB input, about 89.3 MiB of map backing, 54.9 MiB of struct fields, 48.3 MiB of list backing (27.7 MiB beyond element count), 38.9 MiB of container boxes, and 22.5 MiB of string text and headers. The map backing figure is the tracked residual after subtracting the other categories and includes small interpreter allocations. All 300,000 maps have a single entry and about 312 bytes of backing each, for six slots. An exact entry needs 52 bytes. The SMP slots are 512 and 64 bytes respectively. Allocator size classes charge 425.1 MiB in total. Escape buffers for the repeated `b\u00e9` tag alone contribute 36.9 MiB of last-generation requested capacity in the decode arena. The input `Str` is released before encoding. [Profile](results/profiles.txt)

**Verified.** The record writer has 36.3 MiB of current output in a 48.9 MiB writer buffer. Moved-from generations account for 97.9 MiB of abandoned capacity and 97.9 MiB of copied text. A final 36.3 MiB `Str` copy raises the instrumented peak from 519.3 MiB to 555.6 MiB. The per-key path copies request another 300,000 bytes. Those allocations also interrupt in-place growth. In the key-sharing profile, borrowing path keys reduces copied writer generations from 97.9 to 46.0 MiB, and deduplicating map keys reduces heap size-class charges by 9.2 MiB. The arena reports 253.3 MiB of capacity at that point. Capacity includes untouched pages, so the RSS attribution uses the copied and written byte counters. [Profile](results/profiles.txt) · [Encoder](../../src/lib/json_encode.zig)

**Verified.** In the profiled 100 MiB capture, the two live payloads are 100 MiB with 132.9 MiB of buffer capacity. Moved-from buffers account for 247.0 MiB of capacity and 246.7 MiB of old payload bytes. Parent RSS is 347.3 MiB before copying and 447.3 MiB afterward. The 100 MiB increase is the final two `Str` copies. On SMP-backed heap growth, `mremap` can move the mapping itself, so a pointer move counts as a generation change without necessarily copying any bytes. With ownership transfer the profile stays near 101 MiB. Variation in when reads happen can change the baseline growth history. The older 293 MiB measurement used a page-backed arena and measured the spawn module below the interpreter's copies and UTF-8 validation. [New capture profile](results/profiles.txt) · [Earlier capture harness](../spawn/rite_bench.zig)

### Runtime implementation comparison

- **Verified.** CPython's C JSON decoder writes directly to dicts and lists. It memoizes decoded keys over one call and reuses the canonical string. The encoder grows a Unicode writer and finishes it into a Python string. POSIX dual-stream `subprocess` accumulates byte chunks and joins them at the end, which exposes roughly two captured payloads at peak. [CPython JSON](https://github.com/python/cpython/blob/v3.15.2/Modules/_json.c#L702-L773) · [CPython encoder](https://github.com/python/cpython/blob/v3.15.2/Modules/_json.c#L1323-L1390) · [CPython subprocess](https://github.com/python/cpython/blob/v3.15.2/Lib/subprocess.py#L2139-L2252)
- **Verified.** Lua's `TValue` stores its tag and payload together, with arrays and hashed fields handled in separate parts of tables. Lua 5.4 interns short strings up to 40 bytes by default. CJSON builds Lua tables directly, uses one token buffer across the call, and interns keys on `lua_pushlstring` via Lua. CJSON reserves token scratch to input length, but writes decoded token bytes as needed. Lua's standard `read_all` grows a scratch buffer and copies the text into a Lua string via `luaL_pushresult`. The two-pipe adapter uses reallocating buffers and frees each after materializing the corresponding Lua string. [Lua values](https://www.lua.org/source/5.4/lobject.h.html) · [Lua strings](https://www.lua.org/source/5.4/lstring.c.html#luaS_newlstr) · [Lua short string limit](https://www.lua.org/source/5.4/llimits.h.html#LUAI_MAXSHORTLEN) · [Lua table](https://www.lua.org/source/5.4/ltable.c.html) · [Lua file reads](https://www.lua.org/source/5.4/liolib.c.html#read_all) · [Lua buffer finish](https://www.lua.org/source/5.4/lauxlib.c.html#luaL_pushresult) · [CJSON](https://github.com/openresty/lua-cjson/blob/2.1.0.10/lua_cjson.c#L1169-L1319)
- **Verified.** Go v1 `Unmarshal` validates the input and fills struct fields using cached type metadata, growing slices of their declared element type. The v2 tokenizer can use existing `bytes.Buffer` bytes directly. `os/exec` copies concurrently into caller-supplied writers. A `bytes.Buffer` exposes its byte slice without an extra copy, but capacity growth copies and previous allocations wait for GC. The prior Go capture needed presizing at the 1.5 GB address limit. [Go v1 decoder](https://github.com/golang/go/blob/go1.27.4/src/encoding/json/decode.go) · [Go v2 tokenizer](https://github.com/golang/go/blob/go1.27.4/src/encoding/json/jsontext/decode.go) · [Go process pipes](https://github.com/golang/go/blob/go1.27.4/src/os/exec/exec.go#L546-L585) · [Go buffer](https://github.com/golang/go/blob/go1.27.4/src/bytes/buffer.go) · [Earlier capture results](../spawn/README.md#results)
- **Verified.** Serde's typed visitor constructs destination values directly. `serde_json` reuses one string scratch `Vec` and can borrow plain string slices when the target type allows borrowing. The earlier Serde API fixture owns its names and keeps numeric samples in typed storage. Rust `Command::output` drains both streams into two `Vec<u8>`s that become `Output` fields. No output join or string conversion is required. [Serde deserializer](https://github.com/serde-rs/json/blob/v1.0.149/src/de.rs) · [Serde string reading](https://github.com/serde-rs/json/blob/v1.0.149/src/read.rs#L461-L501) · [Earlier Rust JSON adapter](../json/bench.rs) · [Rust process API](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/process.rs#L2363-L2395)

### Benchmarks

**Verified.** Cells show median wall milliseconds / median peak RSS MiB. ELF deltas compare stripped binaries within a harness. The baseline CLI is 1,654,448 bytes, and the baseline capture harness is 260,288 bytes. The Zig native adapter is 355,704 bytes. The Lua executable is 307,672 bytes, its CJSON module 33,736 bytes, and its capture module 10,704 bytes. [All samples, checks and binary sizes](results/trials.tsv)

| JSON path | 50 MB reply | 300k round trip | 10k tiny round trips | CLI ELF Δ B |
| --- | ---: | ---: | ---: | ---: |
| rite baseline | 226.55 / 239.89 | 546.09 / 555.37 | 9.83 / 2.06 | +0 |
| Owned writer | 229.55 / 239.89 | 494.16 / 463.82 | 10.08 / 2.06 | +16 |
| Owned writer + exact file | 218.17 / 239.82 | 478.69 / 463.82 | 9.85 / 2.07 | +1,104 |
| Scoped escapes | 226.17 / 239.89 | 531.33 / 555.12 | 10.25 / 2.07 | +2,896 |
| Shared keys and borrowed paths | 222.25 / 239.89 | 502.21 / 493.97 | 9.56 / 2.07 | +1,088 |
| Exact short lists | 214.09 / 199.27 | 518.10 / 500.45 | 9.90 / 2.07 | +2,064 |
| Compact boxes | 224.02 / 229.89 | 493.51 / 418.17 | 9.42 / 2.19 | +144 |
| 8-byte string header | 224.09 / 239.90 | 535.55 / 541.49 | 9.95 / 2.07 | +1,416 |
| Combined | 182.95 / 189.20 | 360.20 / 216.79 | 9.21 / 2.07 | +8,648 |
| CPython json | 465.65 / 261.61 | 990.67 / 301.57 | — | — |
| Lua 5.4 + CJSON | 439.58 / 215.34 | 954.44 / 299.13 | — | — |
| Zig native, borrowed strings | 170.14 / 109.12 | 349.74 / 313.00 | — | — |
| Zig native, owned strings | 184.04 / 129.38 | 369.81 / 315.25 | — | — |

| Isolated stage | Baseline | Scoped escapes | Shared keys | Exact file | Combined |
| --- | ---: | ---: | ---: | ---: | ---: |
| 300k decode only | 369.96 / 463.82 | 349.16 / 426.95 | 354.50 / 454.70 | — | 242.33 / 216.20 |
| 50 MB read only | 36.28 / 97.44 | — | — | 22.09 / 49.69 | 21.78 / 49.70 |

| JSON path | One-row decode | One-record round trip |
| --- | ---: | ---: |
| rite baseline | 1.34 / 2.06 | 1.35 / 2.06 |
| Owned writer | 1.34 / 2.06 | 1.34 / 2.06 |
| Owned writer + exact file | 1.30 / 2.07 | 1.31 / 2.07 |
| Scoped escapes | 1.33 / 2.07 | 1.32 / 2.07 |
| Shared keys and borrowed paths | 1.32 / 2.07 | 1.33 / 2.07 |
| Exact short lists | 1.34 / 2.07 | 1.34 / 2.07 |
| Compact boxes | 1.33 / 2.19 | 1.33 / 2.19 |
| 8-byte string header | 1.31 / 2.07 | 1.32 / 2.07 |
| Combined | 1.30 / 2.07 | 1.33 / 2.07 |
| CPython json | 20.75 / 12.47 | 20.67 / 12.60 |
| Lua 5.4 + CJSON | 1.46 / 2.59 | 1.49 / 2.65 |
| Zig native, borrowed strings | 1.08 / 0.68 | 1.09 / 0.64 |
| Zig native, owned strings | 1.05 / 0.64 | 1.07 / 0.69 |

| Capture path | 100 MiB | 8 MiB | 1 KiB | Harness ELF Δ B |
| --- | ---: | ---: | ---: | ---: |
| Arena + final copy | 162.53 / 438.00 | 12.62 / 30.62 | 1.35 / 1.68 | +0 |
| Heap growth + final copy | 80.27 / 200.38 | 7.90 / 16.38 | 1.32 / 1.68 | +3,456 |
| Heap growth + transfer | 50.86 / 100.38 | 5.30 / 8.38 | 1.33 / 1.62 | +3,360 |
| Pipe-sized seed + transfer | 50.43 / 100.38 | 5.16 / 8.38 | 1.32 / 1.78 | +4,320 |
| Exact reservation + transfer | 50.48 / 100.38 | 4.97 / 8.38 | 1.33 / 1.68 | +3,328 |
| CPython subprocess | 109.25 / 212.91 | 27.63 / 28.47 | 20.97 / 12.60 | — |
| Lua 5.4 + two-pipe adapter | 84.68 / 152.65 | 8.42 / 14.58 | 1.80 / 2.58 | — |

**Verified.** Scope resets alone remove 36.9 MiB and about 21 ms from the isolated 300,000-record decode. The unchanged writer still sets the peak in the round trip. In the combined run, the final-value footprint is low enough that the reduced decode phase comes close to the full round-trip peak. [Raw trials](results/trials.tsv)

**Verified.** The combined rite CLI uses less RSS and finishes sooner than the measured Python and Lua adapters on both JSON workloads. The Zig native API reference remains smaller. The combined CLI handled the full record case under the default 1.5 GB address-space ceiling. Every single-change rite CLI in the full record case used the permitted 3 GB retry. The 50 MB and capture cases completed under the default ceiling. [Raw limits and samples](results/trials.tsv)

**Inferred.** Individual RSS gains overlap when the peak moves to a different phase. Use the combined row to estimate joint effects. The 1 KiB and one-record timings are near startup and scheduling overhead. Use the 10,000-round-trip case when evaluating small-call latency. [Raw trials](results/trials.tsv)

## Decision

1. **Inferred.** Move capture buffers onto the SMP heap and make the result take ownership. Expect about 338 MiB less RSS and roughly 3× faster capture on the 100 MiB fixture. Preserve the public 16 MiB per-stream limit. Carry the allocation capacity through newline trimming. Drop stderr when returning stdout alone, and transfer or free both buffers on every exit path. The 8 MiB fixture proves a gain within the public limit. [Capture prototype](capture.py) · [Current proc wrapper](../../src/lib/proc.zig)
2. **Inferred.** Move `json.encode` and `json.pretty` output to the same owned buffer pattern. The change alone saves about 92 MiB and 52 ms on the record round trip. The growable buffer can retain spare capacity. Shrink by remapping if the allocator can do so without a new copy. [Writer prototype](prototypes.py) · [Writer profile](results/profiles.txt)
3. **Inferred.** Right-size small container backing before changing `Value`. The exact list variant saves about 41 MiB on the API and 55 MiB on the records. The compact box variant saves about 10 MiB on the API and 137 MiB on records whose maps each hold just one entry. Split the struct and map changes for integration so growth and mutation costs can be checked separately. The small-list prototype changed the median by 0.07 ms per 10,000 repeated short calls in isolation. The combined prototype recovered that difference. [Allocation variants](prototypes.py) · [Raw trials](results/trials.tsv)
4. **Inferred.** Keep direct typed JSON decode. Use existing struct slots for seen fields, and scope escaped token buffers to their users. Add bounded map key sharing and borrow diagnostic key text while the encoder frame is live. Profile these changes at each phase, since a lower decode peak can sit below the writer's high-water mark. [Decoder variants](prototypes.py) · [Profiles](results/profiles.txt)
5. **Inferred.** Adopt the exact `statx`-sized file buffer. It saves about 48 MiB and 14 ms on a standalone read of the API file. Use validated sizes where the protocol supplies one. Heap growth already reaches the same 100.4 MiB capture peak with a 64 KiB seed, a pipe-size hint, or exact reservation, so a pipe-size query offers little here. [Read and capture trials](results/trials.tsv)
6. **Inferred.** Keep the 16-byte string header for the first rollout. The 8-byte prototype saves about 14 MiB on the historical records and no visible RSS on the API. A wider capacity fallback and safety tags should remain available in a production design. Explore typed numeric backing and flat struct storage next. Native typed layout is a useful endpoint for the API case, where the open gap is about 60–80 MiB after the combined prototype. [Native adapter](native.zig) · [Raw trials](results/trials.tsv)

### Gates for integration

| Case | Peak RSS budget |
| --- | ---: |
| 50 MB typed API reply | 200 MiB |
| 300,000 records, decode and encode | 230 MiB |
| 300,000 records, decode only | 230 MiB |
| 50 MB `fs.read` only | 52 MiB |
| One reply, one record round trip, and 1 KiB capture | 6 MiB each |
| 10,000 small JSON round trips | 8 MiB |
| 8 MiB dual-stream capture | 12 MiB |
| 100 MiB dual-stream capture with research cap | 110 MiB |

**Verified.** The memory gate checks the highest RSS of three single-CPU trials for each workload. It accepts a production CLI for JSON via `--rite-bin`; capture budgets currently exercise the low-level prototype. The diagnostic checks compare output and status against the baseline with `RITE_LEAKCHECK=1`. Fixtures cover plain and escaped duplicate keys, nested escaped paths and skipped data, invalid UTF-8, an empty regular file, short-array growth, cleanup after a partial list parse, and multi-entry map growth with cache evictions. [Gate implementation](run.py) · [Budget runs](results/budgets.tsv) · [Diagnostic runs](results/fixtures.tsv)

**Inferred.** Apply the same caps to the production CLI after wiring capture into `proc`. Compare exact bytes and UTF-8 diagnostics for empty, uneven, invalid and one-byte-over-limit streams. Check timeout and early child exit, OOM cleanup, repeated captures, and `run_line` trimming followed by string growth. For files, cover a FIFO, an empty file, truncation and growth after `statx`, and invalid UTF-8. For JSON, retain the diagnostic and leak checks and compare repeated short-call timings on the same pinned CPU. [Current proc behavior](../../src/lib/proc.zig) · [Current fs behavior](../../src/lib/fs.zig)

**Verified limitations.** This study did not measure HTTP delivery, production adoption for lossy reads or lossy stderr, full-CLI 100 MiB capture, skewed stream output, allocator failure injection, syscall counts, cold reads, or an inline-string representation. The capture benchmark excludes child RSS and kernel pipe pages. Lua and Python comparisons use their ordinary container representations. The native reference changes parser and writer as well as representation, so its time is an endpoint measurement. [Method](#method) · [Previous capture syscall counts](../spawn/README.md#results)

## Built

**Verified.** Decisions 2-5 are in the tree (2026-12-06, on top of `4dcaba9`); capture (decision 1) is built on a separate branch, and the 8-byte string header (decision 6) stays unbuilt. Each row below was measured on the machine above: median of five runs after one warm-up, CPU 2, `prlimit --as` 3 GB, GNU time peak RSS, x86-64 ReleaseFast, the gate's programs and inputs (`scripts/memory_test.sh`, `scripts/memory_inputs.py`: api.json and records.json have the research corpus's SHA-256). Cells are wall ms / peak MiB. [Gate](../../scripts/memory_test.sh) · [Inputs](../../scripts/memory_inputs.py)

| Case | Before (`4dcaba9`) | After | What changed it |
| --- | ---: | ---: | --- |
| `fs.read` of 50 MB | 36.81 / 97.5 | 22.57 / 49.9 | one `statx`-sized heap buffer becomes the Str |
| 50 MB API reply, typed decode | 236.51 / 240.1 | 189.42 / 189.4 | exact short lists, struct box + fields in one block, the input read without a copy |
| 50 MB reply, every name escaped | 222.39 / 250.1 | 165.15 / 147.1 | one reused escape buffer |
| `json.encode` of a 50 MB string | 170.55 / 205.0 | 122.71 / 101.0 | heap writer buffer becomes the Str |
| 300k records, decode + encode | 527.77 / 555.7 | 331.70 / 198.6 | all of the above, shared `[]`, shared short strings |
| 300k records, decode only | 383.70 / 464.0 | 221.56 / 198.6 | the decode part of the same |
| `Map[Str, Int]` of 1M keys, decode + encode | 358.66 / 189.0 | 240.46 / 136.6 | the map itself refuses a repeated key |
| one-row reply | 1.91 / 2.2 | 1.91 / 2.2 | — |
| one-record round trip | 1.85 / 2.4 | 1.89 / 2.4 | — |
| 10,000 small round trips | 10.86 / 2.4 | 10.15 / 2.4 | — |

**Verified.** Step by step, same method: the exact file buffer alone took `fs.read` from 97.5 to 49.7 MiB and 36.8 to 22.5 ms. The owned encoder alone took the string encode from 205.0 to 100.9 MiB and the record round trip from 555.7 to 464.1 MiB, where the decode became the peak. In ReleaseSafe, the decoder changes of the research (scoped escapes, duplicate checks without a key set, exact short lists, compact struct boxes, shared short map keys) took the records from 482.7 to 244.3 MiB; one shared empty list per call took them to 226.0 MiB, and sharing short string values through the same 64-slot cache to 208.1 MiB. That last step was not in the research: measured in ReleaseFast it took records from 216.5 to 198.6 MiB and was faster on every case (API 192.6 → 187.5 ms, records 340.1 → 332.2 ms, 10,000 small round trips 10.34 → 10.26 ms, two runs of nine). [Decoder](../../src/lib/json.zig) · [File reader](../../src/lib/readall.zig) · [Encoder](../../src/lib/json_encode.zig)

**Verified.** The gate runs each case once in the ReleaseSafe build that `scripts/check.sh` makes, which is the build rite ships, with `RITE_LEAKCHECK=1` and a 1.5 GB address-space cap. Before → after (MiB): `fs.read` 121.6 → 50.1, API 250.5 → 199.7, escaped 258.5 → 155.6, encode 205.2 → 101.1, records 574.2 → 208.1, decode only 482.7 → 208.1, 1M keys 191.6 → 155.9, small cases 2.5 → 2.5. ReleaseSafe needs about 10 MiB more than ReleaseFast on the API reply because std's `SafetyLock` adds 8 bytes to every `ArrayList`, so each list box is 40 bytes and takes a 64-byte slot. The gate's API budget is therefore 210 MiB instead of the research's 200 (which ReleaseFast meets at 189.4); the others are the research's (records 230, `fs.read` 53, small 6 and 8) or the new measurement plus about 10% (escaped 170, encode 110, 1M keys 170). Every big case fails its budget on `4dcaba9`. [Gate](../../scripts/memory_test.sh)

**Verified.** A struct keeps its fields in its box's block only for field counts where that block's size class is no bigger than the box's and the fields' apart (the SMP heap rounds to powers of two): 4 fields take 128 bytes instead of 32 + 128, but 5 fields (`regex.Match`) would take 256 instead of 32 + 128. Co-allocating every struct, as the prototype did, raised the stress gate's 1M `find_all` matches from 238 to 324 MB; with the rule it is 238 MB again. [Struct boxes](../../src/rc.zig)

**Verified.** Correctness: old and new binaries print the same output and the same error messages, with `RITE_LEAKCHECK=1`, on generated inputs over six types (Int, Str and Bool map keys with escapes and duplicates, lists of 0-20 items with failures at every position, structs with escaped, repeated and unknown keys) and on 7,000 records of the earlier JSON fuzz kit, which also compares against Python's reading. The safety build found one bug that ReleaseFast ran past: key levels were indexed by depth, but arrays didn't add one. `tests/cases/lib_json_memory.rite` checks that the sharing never shows (changing a decoded `[]` or a shared string changes only that place) and `tests/cases/lib_fs_read_sizes.rite` reads `/proc` (size 0), empty files and sizes around the probe; `src/lib/readall.zig` tests size hints that are exact, too small, too big and unknown, and every allocation failing in turn.

**Verified.** The docs bundle is built in compressed (`tools/deflate.zig`, std's raw deflate at the best level) and inflated only by `rite --docs`. The bundle has grown since the research: 896,208 bytes, not 591,854. std flate makes it 97,534 bytes, `gzip -9` 97,182, `zstd -19` 69,576 and `xz -9e` 67,148; std has no zstd or xz encoder, so the build couldn't make those without a tool that isn't always there. The stripped ReleaseSafe binary went from 2,682,600 to 1,889,256 bytes (−793,344): the inflater costs about 5.3 KB, not the research's ~18 KB. The size gate's budget went from 3,000,000 to 2,080,000 bytes (the new size plus about 10%). [Packer](../../tools/deflate.zig) · [Size gate](../../scripts/size_test.sh)

**Did not reproduce as stated.** The 127 MiB `fs.read` peak (commit `4dcaba9`) is 121.6 MiB in ReleaseSafe here and 97.5 MiB in ReleaseFast (the research's 97.44 reproduces). The "186 MiB escaped decode" and "191 MiB encode of a 50 MiB list" used inputs this study doesn't have; the cases above (every row escaped: 250.1 MiB; a 50 MB string: 205.0 MiB) replace them.
