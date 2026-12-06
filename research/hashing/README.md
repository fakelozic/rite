# Hashing and ordered tables for rite v0.1

## Question

**Verified.** `Map[K, V]` already promises insertion order, including `for (k, v)`,
`keys()`, `values()` and decoded JSON object members. Maps accept `Int`, `Str` and `Bool`
keys. The v0.1 plan adds `Set[T]` without specifying its order or member restrictions.
The current map uses `std.array_hash_map.Custom(Key, Value, KeyCtx, true)` with a
32-bit truncation of streaming Wyhash, seed zero and a type tag. Reads compare key
contents. Deletion calls Zig's order-preserving remove. What layout and hash keep
iteration predictable and reduce time and memory? [Spec](../../SPEC.md) · [Plan §3 and §9](../../PLAN.md) ·
[Runtime keys](../../src/value.zig) · [Deletion](../../src/builtins.zig#L83)

**Verified.** A Map copy retains one reference to the box. A write to a shared box
allocates a new map, reinserts all keys and values and retains each shared string key
and boxed value. A `for` loop retains the map it walks. Map equality checks each key and
value by lookup independently of insertion order. String equality is by bytes, and
a stored string owns a reference to those bytes. [Copy and release](../../src/rc.zig) ·
[Map iteration](../../src/interp_stmt.zig#L65) · [Equality](../../src/value.zig#L96)

## Options

### Hash functions

| Candidate | Design and applicability |
| --- | --- |
| Wyhash | **Verified.** Zig 0.17.1 ships both one-shot and streaming entry points. Its one-shot is already available without a dependency. The Rust benchmark uses final3, which is a separate implementation and API. **Documented.** Wyhash is non-cryptographic and uses multiply-and-fold mixing. [Zig distribution](https://ziglang.org/download/) · [Wyhash](https://github.com/wangyi-fudan/wyhash) · [Rust final3](https://docs.rs/wyhash/0.6.0/wyhash/final3/) |
| Rapidhash V3 | **Documented.** A multiply-based successor to Wyhash with default and derived secrets. Its seeded Rust API distinguishes public C++-compatible secret constants from deriving all the secrets. [Rapidhash](https://github.com/Nicoshev/rapidhash) · [Rust V3 API](https://docs.rs/rapidhash/4.5.1/rapidhash/v3/) |
| Foldhash fast | **Documented.** Multiply-fold, with fast and quality variants and seeding support. Its authors describe minimal DoS resistance and exclude security use cases. **Verified.** The pinned hashbrown uses the fast variant by default. [Foldhash 0.1.5](https://docs.rs/foldhash/0.1.5/foldhash/) · [Hashbrown](https://github.com/rust-lang/hashbrown) |
| aHash | **Documented.** Keyed hasher with an AES-instruction path and a portable fallback. AES acceleration depends on the target features used at build time and the deployment CPU. The crate describes hash-table use and provides no cryptographic guarantee. [aHash 0.8.12](https://docs.rs/ahash/0.8.12/ahash/) |
| FxHash | **Documented.** The pinned rustc-hash uses polynomial mixing and a finishing rotation. It has different byte and integer write paths. It targets trusted compiler inputs. [rustc-hash 2.1.3](https://docs.rs/rustc-hash/2.1.3/rustc_hash/struct.FxHasher.html) |
| SipHash-1-3 | **Documented.** A reduced-round keyed SipHash and the current Rust standard map's default for flood resistance. A 128-bit secret is used with a 64-bit result. Zig supplies a no-libc-compatible implementation. [Rust HashMap](https://doc.rust-lang.org/std/collections/struct.HashMap.html) · [SipHash design](https://eprint.iacr.org/2012/351) |
| Other Zig std options | **Verified.** Zig 0.17.1 ships XXH3, XXH64, CityHash64 and `std.hash.int`, among others. The first three expose seeded byte hashing. The integer helper mixes a fixed-width integer and lacks an independent secret-key interface. FNV, CRC, Murmur and other widths were surveyed in `lib/std/hash.zig` and omitted from timing. [Zig standard library](https://ziglang.org/documentation/0.17.0/std/) |

**Inferred.** A secret process seed makes identical precomputed input families less
portable across runs. Statistical spread on synthetic keys cannot establish resistance
to adaptive inputs. Seed secrecy, the hash design and bounds on probing and capacity all
matter. Insertion order decouples the language-visible ordering from the hash seed.
An explicit `hash` library API is a distinct contract from table placement.
[Current hash built-in](../../src/lib/hash.zig)

### Table layouts and order

| Layout | Behavior |
| --- | --- |
| Sparse linear probing | **Inferred.** One contiguous bucket array is easy to walk and probe. Contiguous displacement can create long clusters. Backward-shift deletion repairs the cluster, and walking across unused buckets makes iteration cost track capacity. |
| Sparse Robin Hood | **Documented.** Inserting swaps with less-displaced keys, bounding variation in search distance. The search can terminate when the stored displacement falls below the search distance. Backward shifting on delete preserves the invariant. **Inferred.** Moving full entries increases write traffic. Local displacement repair still leaves iteration in physical bucket order. [Robin Hood analysis](https://cglab.ca/~morin/publications/hashing/robinhood-siamjc.pdf) |
| SwissTable | **Documented.** Abseil separates compact control bytes from entries and tests a group of short hash fingerprints at once, with SIMD where available. hashbrown is Rust's port. Go's implementation uses groups within extendible subtables and documents its own iteration rules. A sparse SwissTable's controls track occupancy. The raw buckets provide no insertion-order contract. [Abseil design](https://abseil.io/about/design/swisstables) · [Hashbrown](https://github.com/rust-lang/hashbrown) · [Go maps](https://go.dev/blog/swisstable) |
| Zig `std.HashMapUnmanaged` | **Verified.** Installed 0.17.1 uses sparse keys and values and byte metadata with short fingerprints, linear probing and tombstones. The iterator walks occupancy metadata, and its order follows the bucket layout. The benchmark uses 87% maximum load as a comparison point. [Zig hash map source](https://github.com/ziglang/zig/blob/master/lib/std/hash_map.zig) |
| Zig `std.array_hash_map.Custom` | **Verified.** Installed 0.17.1 uses parallel dense entry arrays, a scan for sufficiently small maps and then a separate index whose entry width grows with capacity. It can cache each value of the 32-bit hash. `orderedRemove` shifts entries and fixes index positions. `swapRemove` preserves the dense layout by moving the last element. `clone` copies the entry arrays and rebuilds the index from cached hashes when enabled. [Zig type history](https://ziglang.org/download/0.16.0/release-notes.html) |
| Compact ordered dict | **Documented.** CPython's combined dict places entry indices and dummy states in the sparse part and keeps a separate insertion-ordered entries array. Deletion can leave holes rather than shift all later entries. Updating a mapping leaves its order intact. Deleting and reinserting puts the key last. **Inferred.** rite can borrow this separation with stored key hashes, stable compaction and a smaller typed payload. [CPython layout](https://github.com/python/cpython/blob/main/Objects/dictobject.c) · [Python dict order](https://docs.python.org/3/library/stdtypes.html#mapping-types-dict) |
| Set or array specialization | **Documented.** Python's set has no order promise. Lua's adaptive table uses array and hash storage and integer density affects placement. **Inferred.** A rite Set can reuse the ordered engine with a zero-byte value payload. A tiny `Bool`-only representation is possible with the order encoded in its state. [Python sets](https://docs.python.org/3/library/stdtypes.html#set-types-set-frozenset) · [Lua table source](https://www.lua.org/source/5.4/ltable.c.html) |

**Inferred.** Insertion order makes scripts repeatable for the same insertion history and
keeps JSON and iteration consistent. A dense array makes traversal cheap. Deleting with
holes defers the shifting cost to occasional stable compaction. Sorted order either pays
for a sort of the live entries at traversal time, maintains an additional sorted index or
substitutes an ordered tree with different lookup and update costs. Unspecified order
allows scanning the physical table and seed-dependent order, which would change the Map
contract. A user explicitly asking for sorted keys can pay for that operation at its call site.

## Method

**Verified.** From the repo root, run all five phases or select a phase.

```sh
research/hashing/run.sh
research/hashing/run.sh hashes > research/hashing/results/hashes.txt
research/hashing/run.sh tables > research/hashing/results/tables.txt
research/hashing/run.sh sizes > research/hashing/results/sizes.txt
research/hashing/run.sh cow > research/hashing/results/cow.txt
research/hashing/run.sh seeds > research/hashing/results/seeds.txt
prlimit --as=1500000000 -- python3 research/hashing/summarize.py
```

**Verified.** The runner pins builds and runs to CPU 2, disables core dumps and serializes
with the closure runner. Cargo uses the included lockfile. The Lua source, when needed, is
downloaded from its publisher and checked against the pinned archive digest. The Go build
can reuse compatible artifacts from an existing research Go cache. All build, test and
default benchmark invocations use a 1,500,000,000-byte address-space cap. A failed 10M run
gets one fresh-process attempt at 3,000,000,000 bytes with both outcomes recorded.
Generated files stay in `.zig-cache/research/`. Run settings include `BENCH_CPU`,
`BENCH_COUNTS` for tables, and `BENCH_RUNS`. [Runner](run.sh) ·
[Dependency lockfile](Cargo.lock) · [Lua archive checksums](https://www.lua.org/ftp/)

**Verified.** The hash loop walks the same deterministic byte corpus at each length, drawing
overlapping slices from a hot 32 KiB range plus up to 4 KiB of overflow. Counts range from
3M down to about 23K hashes. Measurements use monotonic time, consume the digest in a sum
and compare preinitialized test-seed material with fixed seed material. The string path
takes byte slices. An eight-byte slice is an integer serialization with no object decoding.
The native integer variants also test a typed word or dedicated mixer. The legacy rite
string setting includes the tag write, streaming calls and 32-bit truncation. The AES row
uses an explicitly AES-enabled Rust build. The hash loops use separate builds and the
compiler can optimize different implementations differently. Use the tables as throughput
on this corpus, including loop and input-addressing cost. [Rust probe](hash.rs) ·
[Zig probe](hash.zig)

**Verified.** The hash quality probe uses 100K distinct values per family. The families are
sequential 64-bit words, words with the lower 12 or 32 bits held at zero, and 12-byte keys
with an eight-byte common prefix and a varying four-byte suffix. It records the occupancy,
largest bucket and extra placements in the lowest and highest 17-bit projections, plus
repeats across the full result and its low 32 bits. These are synthetic stress patterns.
Secret recovery and adaptive inputs were outside the measurements. The seed
overhead probe times 1,000 warm calls of 16 bytes each through glibc's `getrandom`
entry point and 1,000 through the Linux syscall, excluding printing.

**Verified.** The table probe inserts 1K, 100K or 10M distinct keys in a fixed
permutation. Keys are sparse integers `id * 4096 + 1` or 12 ASCII bytes `key/` followed
by eight hex digits. Lookups follow a different cyclic permutation. Misses use keys drawn
from the adjacent unused range. The operations are reserve plus insert, hit, miss, iterate,
delete and iterate again. Delete removes 128 dispersed entries at the smaller sizes and
8 at 10M so the same ordered-delete workload finishes for every layout. Three samples per
case rotate order after a discarded 1K warm-up. Each recorded sample is a fresh process.
Times are monotonic wall clock except Lua, which reports CPU time through `os.clock()`.
Peak RSS is GNU time's maximum for the whole process. The native tables and Go can reserve
in advance. Python and Lua grow dynamically. [C prototypes](table.c) · [Zig baselines](table.zig) ·
[Hashbrown](table.rs) · [Go](table.go) · [Python](table.py) · [Lua](table.lua)

**Verified.** C and Zig use the same small multiply-fold mixer and fixed benchmark seed.
It isolates table layout effects and is a prototype, independent of the production hash
recommendation. Rust, Python, Lua and Go use their ordinary table hashing. Implementations
generate keys in the timed phases. Native C, Zig and Rust store short fixed bytes in their
entries. Python, Lua and Go have their runtime's usual string representation and allocation
costs. Iteration sums Map values or counts Set entries. Every run checks hits, misses and
post-delete count/sum. Ordered native paths check survivor order. The C layouts also run a
deterministic mixed-operation check against a reference array. Sort samples allocate and sort
a temporary dense copy of the results, then traverse it once. Clone samples compare
Zig's `clone` with reinserting all keys in order, both without rite's RC. Sort and clone
use one sample per size and key kind and their process peaks are separate from the main table runs.
A separate probe measures the current rite Map detach and a cached-hash detach with RC, both
with boxed string values.

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores /
12 logical CPUs, 15,806 MiB RAM and btrfs. CPU 2 used the `powersave` governor. GCC
16.2.1, Zig 0.17.1 with the LLVM backend, Rust 1.100.1, CPython 3.15.2, Lua 5.4.9 and
Go 1.27.4. Native C and Zig target baseline x86-64. The C probe links glibc. Zig table
and hash probes are no-libc binaries. [Table metadata](results/tables.txt) · [Hash metadata](results/hashes.txt)

## Results

### Hash throughput and quality

**Verified.** Median ns/hash over three samples. All columns except the rightmost use
the nonzero fixture seed. The 4 KiB results correspond to about 44.0 GB/s for Rapidhash,
33.9 GB/s for Zig Wyhash and 5.5 GB/s for Zig SipHash-1-3 on this hot input.
The FxHash typed row differs from its byte row at 8 B. Zig's integer helper is measured at
8 B. [Raw hash measurements](results/hashes.txt)

| Hasher | 4 B | 8 B | 12 B | 16 B | 24 B | 32 B | 64 B | 256 B | 4 KiB | Fixed 8 / 12 B |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| wyhash-final3 | 2.54 | 2.55 | 2.80 | 2.67 | 2.82 | 2.78 | 4.07 | 8.48 | 124.39 | 2.60 / 2.62 |
| rapidhash-v3 | 1.49 | 1.50 | 1.51 | 1.50 | 2.13 | 2.14 | 3.02 | 7.79 | 93.08 | 1.50 / 1.50 |
| foldhash-fast | 1.26 | 1.16 | 1.16 | 1.18 | 2.31 | 2.53 | 3.24 | 7.56 | 100.62 | 1.15 / 1.16 |
| ahash-portable | 1.64 | 1.66 | 1.68 | 1.68 | 2.36 | 2.32 | 3.68 | 12.59 | 254.46 | 1.68 / 1.77 |
| fxhash | 1.37 | 1.39 | 1.40 | 1.39 | 1.84 | 1.84 | 2.77 | 8.07 | 168.88 | 1.55 / 1.45 |
| siphash13 | 4.52 | 5.34 | 5.39 | 6.66 | 7.99 | 9.36 | 14.87 | 49.30 | 744.03 | 5.65 / 5.81 |
| fxhash-u64 | 1.48 | 0.85 | 1.39 | 1.38 | 1.84 | 1.85 | 2.79 | 8.01 | 171.81 | 0.85 / 1.39 |
| ahash-aes | 1.55 | 1.48 | 1.44 | 1.45 | 1.37 | 1.37 | 1.74 | 6.28 | 79.49 | 1.48 / 1.44 |
| zig_wyhash | 1.72 | 1.65 | 1.65 | 1.71 | 2.39 | 2.37 | 3.33 | 7.81 | 120.74 | 1.68 / 1.67 |
| zig_wy_stream | 10.05 | 10.10 | 9.86 | 11.81 | 10.86 | 12.19 | 18.21 | 24.25 | 148.81 | 10.72 / 9.68 |
| zig_xxh3 | 2.76 | 2.88 | 2.31 | 2.29 | 4.19 | 4.19 | 6.85 | 932.14 | 7324.59 | 2.81 / 2.41 |
| zig_xxh64 | 1.95 | 2.07 | 2.36 | 2.45 | 3.01 | 5.72 | 7.16 | 18.30 | 257.51 | 2.17 / 2.44 |
| zig_city64 | 2.53 | 2.78 | 2.79 | 2.79 | 3.14 | 3.14 | 5.08 | 16.96 | 198.42 | 2.87 / 2.80 |
| zig_sip13 | 11.68 | 11.84 | 12.27 | 12.54 | 12.81 | 13.87 | 17.40 | 51.48 | 742.02 | 11.91 / 12.12 |
| zig_int | — | 1.14 | — | — | — | — | — | — | — | 1.09 / — |

**Verified.** At 12 B, seeded one-shot Zig Wyhash ran at 1.65 ns, current rite-style
streaming and truncation at 9.86 ns and Zig SipHash-1-3 at 12.27 ns. Using a nonzero key
with the preinitialized state cost little compared with the fixed-seed measurements.
Zig's `XxHash3.hash` showed a reproducible throughput drop at 256 B and 4 KiB with both
seeds under this build. Its source switches to a separate long-input path above 240
bytes. These runs establish the crossover for this Zig build. [Hash results](results/hashes.txt)

**Verified.** Each row below shows a seeded patterned-input check using 100K distinct
inputs and 131,072 possible projected buckets. Excess is the number of inputs beyond
the first in their bucket. A uniform independent allocation would be expected to have
about 30,050 excess placements in either projection. A 32-bit digest is expected to
have about 1.16 duplicate pairs at this sample size. [Raw quality measurements](results/hashes.txt)

| Hash and input | Low 17 excess / max bucket | High 17 excess / max bucket | Repeats, full / low 32 |
| --- | ---: | ---: | ---: |
| Zig Wyhash, sequential words | 30,098 / 7 | 30,046 / 7 | 0 / 1 |
| Rapidhash, shared prefix | 30,052 / 7 | 30,011 / 7 | 0 / 1 |
| SipHash-1-3, lower 32 zero | 30,012 / 7 | 30,392 / 8 | 0 / 1 |
| Foldhash fast, sequential words | 29,808 / 7 | 57,358 / 9 | 0 / 2 |
| Foldhash fast, shared prefix | 17,072 / 2 | 29,194 / 7 | 0 / 0 |
| FxHash typed word, lower 32 zero | 46,719 / 2 | 99,936 / 1,563 | 0 / 0 |

**Verified.** In the tested groups all measured 64-bit implementations had zero full
repeats. The rite-style 32-bit stream produced up to two repeats per group.
The typed FxHash example used 64 high-bit buckets out of 131,072 despite distinct
full results. SipHash-1-3 from Zig and Rust produced identical quality counts and
per-corpus throughput checksums for the fixture seed and key bytes.

**Inferred.** Check bucket selection and the fingerprint projection separately.
Both feed table performance, and a full collision count alone misses biased bits.
The very low Foldhash excess on the shared-prefix family likewise shows structured
placement. This family can improve one probe pattern and still provides little
information about adaptive resistance.

### Table timings and memory

**Verified.** Median ns per operation and median process peak RSS in MiB. Each cell is
integer / 12-byte string. The iteration columns divide by the corresponding live count.
Delete divides the timed batch by 128 at 1K and 100K or by eight at 10M. All successful
10M Go samples required the 3,000,000,000-byte address-space cap after a failure at
1,500,000,000. Every other primary sample used the default cap. [Raw table samples](results/tables.txt)

**Verified. 1,000 entries.**

| Runtime | Insert | Hit | Miss | Iterate | Delete | Iterate after | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| C linear | 23.1 / 40.5 | 9.8 / 22.9 | 17.1 / 29.5 | 6.8 / 6.8 | 31.5 / 44.1 | 8.4 / 8.2 | 1.9 / 1.9 |
| C Robin Hood | 24.5 / 51.4 | 11.0 / 24.5 | 17.1 / 28.7 | 7.3 / 6.7 | 28.2 / 41.1 | 7.6 / 7.4 | 1.9 / 1.9 |
| C ordered dense | 21.6 / 34.4 | 11.3 / 25.6 | 17.1 / 27.1 | 0.3 / 0.3 | 14.0 / 28.0 | 0.7 / 0.7 | 1.9 / 1.9 |
| Zig HashMap | 16.6 / 20.7 | 10.2 / 12.3 | 16.3 / 19.5 | 7.5 / 7.0 | 11.2 / 14.9 | 8.1 / 8.3 | 0.7 / 0.7 |
| Zig ArrayHashMap | 24.8 / 34.4 | 12.3 / 14.9 | 17.0 / 20.1 | 0.4 / 0.4 | 696.0 / 856.8 | 0.3 / 0.3 | 0.6 / 0.6 |
| Zig ArrayHashMap Set | 18.8 / 23.2 | 14.2 / 16.5 | 16.3 / 18.8 | 0.3 / 1.1 | 735.2 / 793.3 | 0.3 / 1.1 | 0.6 / 0.7 |
| Rust hashbrown | 11.8 / 18.7 | 2.9 / 7.9 | 2.9 / 7.4 | 1.4 / 1.8 | 6.1 / 12.6 | 1.7 / 1.8 | 2.3 / 2.2 |
| Go map | 20.0 / 59.1 | 6.8 / 43.3 | 8.1 / 34.8 | 9.7 / 9.6 | 27.7 / 51.3 | 10.2 / 10.4 | 1.9 / 2.0 |
| Lua table | 57.0 / 261.0 | 25.0 / 142.0 | 28.0 / 205.0 | 26.0 / 32.0 | 31.2 / 156.2 | 26.4 / 32.1 | 2.7 / 2.9 |
| Python dict | 116.9 / 234.8 | 105.2 / 228.4 | 106.0 / 245.4 | 4.7 / 5.1 | 179.8 / 314.8 | 7.2 / 4.7 | 10.3 / 10.3 |
| Python set | 97.7 / 216.5 | 104.3 / 215.6 | 107.4 / 226.9 | 23.2 / 29.5 | 197.2 / 334.4 | 25.5 / 30.7 | 10.3 / 10.4 |

**Verified. 100,000 entries.**

| Runtime | Insert | Hit | Miss | Iterate | Delete | Iterate after | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| C linear | 27.3 / 60.3 | 17.6 / 39.1 | 31.1 / 46.0 | 2.7 / 2.8 | 68.8 / 81.4 | 3.1 / 2.9 | 4.8 / 5.7 |
| C Robin Hood | 34.6 / 73.4 | 25.5 / 42.9 | 24.7 / 43.1 | 3.1 / 3.1 | 54.2 / 68.3 | 2.7 / 2.8 | 4.8 / 5.8 |
| C ordered dense | 23.1 / 44.0 | 24.8 / 56.9 | 32.0 / 48.7 | 0.4 / 0.5 | 30.2 / 75.9 | 0.5 / 0.6 | 4.6 / 5.4 |
| Zig HashMap | 18.3 / 22.1 | 15.5 / 18.5 | 24.6 / 28.9 | 2.9 / 2.9 | 17.3 / 21.6 | 2.7 / 2.8 | 2.6 / 3.1 |
| Zig ArrayHashMap | 20.9 / 45.8 | 18.4 / 23.5 | 16.8 / 20.4 | 0.3 / 0.3 | 251,315.0 / 270,456.6 | 0.3 / 0.3 | 4.5 / 4.9 |
| Zig ArrayHashMap Set | 17.5 / 23.2 | 14.8 / 20.8 | 15.2 / 18.7 | 0.4 / 1.0 | 243,671.3 / 294,644.1 | 0.4 / 1.1 | 3.6 / 4.0 |
| Rust hashbrown | 9.9 / 17.2 | 4.2 / 11.9 | 4.3 / 12.1 | 1.2 / 1.1 | 12.4 / 20.5 | 1.1 / 1.2 | 4.4 / 5.3 |
| Go map | 25.9 / 91.2 | 12.1 / 88.2 | 22.3 / 56.0 | 7.2 / 7.1 | 43.5 / 91.8 | 7.1 / 7.2 | 4.1 / 10.2 |
| Lua table | 61.5 / 278.4 | 28.1 / 178.0 | 32.6 / 304.1 | 24.3 / 87.3 | 46.9 / 359.4 | 23.4 / 70.8 | 7.2 / 16.7 |
| Python dict | 269.9 / 314.4 | 167.1 / 459.8 | 126.3 / 268.4 | 4.6 / 3.9 | 288.4 / 489.7 | 4.9 / 4.0 | 23.0 / 23.8 |
| Python set | 150.0 / 263.0 | 140.1 / 294.6 | 119.8 / 272.4 | 22.9 / 61.5 | 269.2 / 565.4 | 22.3 / 59.2 | 18.6 / 21.1 |

**Verified. 10,000,000 entries.**

| Runtime | Insert | Hit | Miss | Iterate | Delete | Iterate after | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| C linear | 43.0 / 147.1 | 27.7 / 124.7 | 64.6 / 138.3 | 6.0 / 6.8 | 174.9 / 346.2 | 6.3 / 7.0 | 385.7 / 513.8 |
| C Robin Hood | 46.7 / 155.1 | 31.0 / 126.6 | 36.9 / 127.5 | 6.5 / 7.0 | 129.5 / 226.4 | 5.9 / 6.6 | 385.7 / 513.8 |
| C ordered dense | 48.1 / 149.4 | 57.1 / 238.0 | 83.2 / 190.4 | 1.0 / 1.4 | 217.0 / 345.2 | 1.0 / 1.4 | 294.6 / 370.9 |
| Zig HashMap | 42.3 / 51.4 | 36.3 / 45.6 | 36.5 / 42.8 | 4.7 / 4.9 | 147.1 / 163.8 | 4.8 / 5.0 | 272.5 / 336.5 |
| Zig ArrayHashMap | 51.5 / 145.6 | 85.7 / 112.7 | 55.0 / 69.6 | 0.4 / 0.4 | 104,478,386.5 / 113,024,385.4 | 0.4 / 0.4 | 319.3 / 357.4 |
| Zig ArrayHashMap Set | 47.6 / 66.4 | 78.1 / 104.9 | 54.7 / 67.8 | 0.6 / 1.2 | 109,836,718.4 / 124,565,236.8 | 0.6 / 1.2 | 243.0 / 281.1 |
| Rust hashbrown | 34.7 / 52.6 | 23.8 / 53.5 | 11.6 / 27.4 | 2.0 / 2.3 | 211.5 / 244.0 | 1.9 / 2.3 | 274.3 / 402.3 |
| Go map | 99.2 / 181.4 | 37.4 / 262.7 | 38.0 / 180.4 | 7.7 / 8.5 | 409.5 / 837.2 | 7.6 / 8.5 | 292.2 / 832.3 |
| Lua table | 176.0 / 667.1 | 107.2 / 472.2 | 106.8 / 547.4 | 21.4 / 151.4 | 375.0 / 1,500.0 | 21.1 / 153.1 | 578.6 / 1,429.0 |
| Python dict | 420.3 / 485.3 | 496.7 / 648.5 | 361.0 / 460.0 | 4.4 / 4.5 | 2,391.9 / 3,151.1 | 4.4 / 4.3 | 1,092.4 / 1,164.3 |
| Python set | 293.0 / 339.2 | 325.4 / 406.7 | 247.2 / 340.6 | 63.4 / 67.2 | 3,050.2 / 3,712.2 | 63.3 / 67.4 | 722.1 / 879.4 |

**Verified.** At 10M string entries, C's ordered dense layout used 371 MiB peak RSS
versus 514 MiB for C linear. Iteration took 1.4 versus 6.8 ns per live entry. The
same dense layout took 238 ns for a hit and 190 ns for a miss. Rust hashbrown hit in
53.5 ns and missed in 27.4 ns. Zig ArrayHashMap iterated in 0.4 ns per entry but took
113 ms per ordered deletion. The C dense prototype's eight deletions cost
345 ns each. Those deletions left holes and did not cover rebuild costs. At 10M, the
zero-payload Zig Set saved approximately 76 MiB on strings or integers compared with
the corresponding Zig ordered Map. [Table samples](results/tables.txt)

**Inferred.** The native sparse tables are useful references for the lookup cost of an
ordered design. On this workload, placing the index and entries in different arrays
makes misses and randomly placed hits costly at large sizes. The C dense table checks
entry hashes after following indices. A control array that rejects most candidates before
that indirection is the next layout to test. Peak RSS includes per-runtime allocation and
input generation, especially for boxed external runtimes. No single row represents the
footprint of a rite Map with real variable-length, reference-counted keys.

### Sorted order and first write after a copy

**Verified.** One sample per row and key kind. Times are for a complete operation in
milliseconds, integer / string. Sorting included the scratch copy, `qsort` and one
traversal. The clone samples use the native Zig integer or byte-array entries. The
10M string sorted traversal peaked at 981 MiB, compared with 371 MiB for ordinary
dense traversal. [Sort and clone samples](results/tables.txt)

| Entries | Copy and sort live entries | Zig cached-hash clone | Zig reinsertion |
| ---: | ---: | ---: | ---: |
| 1,000 | 0.064 / 0.104 | 0.013 / 0.014 | 0.009 / 0.018 |
| 100,000 | 7.04 / 15.01 | 1.36 / 1.47 | 2.10 / 2.30 |
| 10,000,000 | 921 / 1,910 | 290 / 299 | 506 / 531 |

**Verified.** A second probe imports rite's actual RC and Map code. In this build,
`Key` and `Value` each occupy 24 bytes and a boxed `Str` has a 16-byte header before
its UTF-8 bytes. Each entry held a boxed string value. The string-key rows also held
boxed 12-byte keys. The test times a shared first write's detach path and then a
cached-hash clone with the required retain for each string key and boxed value.
It checks the copy shares the original string storage and that replacing a value
on one map preserves the original and the other copy. The alternate always runs
second, with a warm source and both previous maps still alive. [COW probe](cow.zig) ·
[COW samples](results/cow.txt)

| Entries | Actual `uniqueMap`, ms int / str | Cached-hash clone with retains, ms int / str |
| ---: | ---: | ---: |
| 1,000 | 0.047 / 0.044 | 0.023 / 0.023 |
| 100,000 | 6.57 / 6.56 | 2.57 / 2.73 |

**Inferred.** Cached-hash cloning is a practical improvement to test in the current
Map before changing its storage. In a compact layout, copy live shallow records and
clone or rebuild the index from cached hashes. Strings can share the existing backing
bytes because each table owns a reference. A standalone string write must detach
before changing those bytes. A deletion drops the matching key and value once. Clear
the dead record so compaction and box destruction can skip it. Update an existing
value in its original position and keep its existing owned key. When allocating a
detached table, publish it only once its index and ownership are complete. Unwind
partial allocation cleanly and release the old box after publication. A worker can
reuse the same process hash secret when constructing its own deep copy. Refcounts
and entry storage remain worker-owned under the [thread ownership design](../threads/README.md).

### Binary and seeding costs

**Verified.** Median warm time to request 16 bytes from the Linux syscall was 212 ns
(216 ns at the 95th percentile). The glibc entry point measured 17 ns median on this
machine. The call timings include the clock readings. Cold process overhead,
early-boot entropy behavior and time for a once-per-process initialization guard
were outside this measurement. [Raw seed samples](results/seeds.txt)

**Verified.** With Zig LLVM `ReleaseSmall` and a runtime length input, the exported
one-function object's combined text and read-only data were 583 bytes for SipHash-1-3,
885 bytes for one-shot Wyhash, 1,615 bytes for the rite-style Wyhash stream,
1,729 bytes for CityHash64, 2,802 bytes for XXH64 and 10,231 bytes for XXH3.
The integer probe includes a Wyhash fallback for widths other than eight bytes.
These are object section sizes. The linked incremental cost in rite is unmeasured.
The table and hash executables had neither an ELF interpreter nor dynamic dependencies.
[Object size samples](results/sizes.txt) · [Size probe](hash_size.zig)

## Decision

**Inferred.** Keep insertion order for Map and specify it for Set. Replacement preserves
position, and removing then reinserting appends. Define set equality by membership.
Start with the existing key families `Int`, `Str` and `Bool` for Set so both
collections can use the same hashing and equality rules. Use a zero-width value
column for Set and consider a tiny direct representation for `Bool` keys.
Existing JSON encoding, decoding and loop snapshots can keep their order.

**Inferred.** Prefer a compact ordered table with live entries in insertion order,
a separate narrow index, an explicit deleted state and stable compaction when
holes or probe work cross a threshold. Reserve entry headroom so a delete or two
at capacity does not lead immediately to a rebuild. An insertion writes a new dense
entry at the end, and compaction preserves relative order. Benchmark these
operations on churn before selecting thresholds. The measured C index is a
deletion and iteration prototype. Compare it with a compact fingerprint index
that rejects mismatches before fetching the entry. Use Zig's existing ordered
implementation and cached-hash COW improvement as the low-complexity baseline.
Switch only after profiling JSON/name-heavy lookups, mixed updates and short-lived tiny
maps with real rite values. The measured dense C probe can justify eliminating
per-delete shifts, while its large-string lookup costs merit further index work.

**Inferred.** Use a secret per process for placement, initialized once from the OS
before use. Use Zig's built-in SipHash-1-3 for untrusted `Str` and `Int` keys in
v0.1, with a fixed-width integer encoding and no tag mix in an already typed table.
Prefer a fixed fixture seed only in tests. Handle entropy initialization explicitly
so production does not silently use a public default. The warm syscall cost is
paid once, and lookup timing with the ordinary secret is close to the fixed-key
loop. A fast one-shot Wyhash path remains worth measuring for proven trusted internal
keys. Rapidhash and aHash shorten hot hash loops in the Rust probes. Their
integration cost and resistance under rite's workload need separate evaluation.
[Linux getrandom](https://man7.org/linux/man-pages/man2/getrandom.2.html) ·
[Rust HashMap rationale](https://doc.rust-lang.org/std/collections/struct.HashMap.html)

**Inferred.** Follow up with real 1–64 entry maps, variable-size boxed strings and
long-path lookups, deletion churn including full rebuild, a compact SIMD index,
repeated COW writes and the final linked binary size. That separates hashing cost
from integer/string representation, allocator behavior and interpreter dispatch.
This study timed the hash functions in isolation and the table layouts with a
shared prototype mixer. It provides no end-to-end timing for a production
SipHash/compact-table combination.
