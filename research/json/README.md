# JSON parsing, dynamic values and writing for rite v0.1

## Question

**Verified.** rite's current `json.decode(text)` uses the destination type, reports E280
when the checker has no destination, and walks the source directly into runtime values.
The scanner validates skipped fields as well as fields used by the declared type. Runtime
shape errors name the JSON path and input line and column. Syntax errors report a position.
`json.encode` and `json.pretty` already define compact output, two-space indentation and
stable object order. How should an agent process a large API response or logs whose schema
is unknown, while keeping typed reads fast and memory and binary size low?
[Spec](../../SPEC.md#json) · [Plan §7 and §9](../../PLAN.md) ·
[Decoder](../../src/lib/json.zig) · [Type check](../../src/lib/json_types.zig) ·
[Writer](../../src/lib/json_encode.zig)

## Options

### Parsing and representation

| Candidate | Evidence |
| --- | --- |
| Scalar recursive descent | **Verified.** rite's decoder scans bytes and descends through arrays and objects, validating duplicates with scratch maps and looking up declared fields by name. A plain string is a slice during scanning, then copied into an owned runtime `Str`. The separate C++ scalar prototype benchmarks direct typed construction and a conventional generic tree of owning strings and vectors. It assumes valid raw UTF-8 and its generic path retains duplicate entries. [rite decoder](../../src/lib/json.zig) · [Prototype](scalar.hh) |
| simdjson stages, tape and On-Demand | **Documented.** Stage 1 uses SIMD masks to locate structural and pseudo-structural offsets and check UTF-8, carrying string and escape state across blocks. Stage 2 walks offsets, validates the grammar and converts strings and numbers in the DOM path. Its tape is a contiguous sequence with tagged words and links that skip containers, plus a separate string buffer. On-Demand walks an indexed, padded input and parses on access, so unvisited values and out-of-order field access matter. [Paper](https://arxiv.org/abs/1902.08318) · [Tape](https://github.com/simdjson/simdjson/blob/v4.3.0/doc/tape.md) · [On-Demand](https://simdjson.github.io/simdjson/md_doc_2basics.html) |
| yyjson | **Documented.** A flat immutable DOM holds compact tagged values in contiguous storage and links past subtrees. A separate mutable representation supports edits. Default reading owns decoded strings, with an optional in-situ mode that needs writable padded storage. It offers integer, unsigned integer, double and raw-number modes, reports error byte offsets, and accepts duplicate object keys. **Verified.** The typed benchmark projects the native DOM into owned structs. [yyjson 0.12.0](https://github.com/ibireme/yyjson/tree/0.12.0) · [Representation and reader API](https://github.com/ibireme/yyjson/blob/0.12.0/src/yyjson.h) |
| Zig `std.json` | **Verified.** Installed 0.17.1 separates scanner, static typed reading and a generic `Value` with dynamic arrays and ordered object maps. `parseFromSliceLeaky` is useful with a caller-owned arena. Slice parsing can borrow unescaped strings. Dynamic parsing offers `number_string` and a flag to retain numeric text. The typed conversion rules differ from rite's deliberately strict lexer and type rules. [Scanner](https://github.com/ziglang/zig/blob/master/lib/std/json/Scanner.zig) · [Typed parser](https://github.com/ziglang/zig/blob/master/lib/std/json/static.zig) · [Dynamic values](https://github.com/ziglang/zig/blob/master/lib/std/json/dynamic.zig) |
| Rust `serde_json` | **Documented.** Serde can deserialize into a schema without a generic tree. `Value` is a six-case enum, with signed, unsigned and floating numeric accessors. Ordinary object maps sort keys unless `preserve_order` selects an insertion-ordered map. `arbitrary_precision` and `RawValue` provide distinct precision and deferred-parsing options. [Value](https://docs.rs/serde_json/1.0.149/serde_json/enum.Value.html) · [Map](https://docs.rs/serde_json/1.0.149/serde_json/map/index.html) · [RawValue](https://docs.rs/serde_json/1.0.149/serde_json/value/struct.RawValue.html) · [Features](https://docs.rs/crate/serde_json/1.0.149/features) |
| Rust `simd-json` | **Documented.** Exposes the parsed tape, owned and borrowed DOMs, and typed Serde deserialization. The borrowed DOM can use decoded string storage from the modified input. **Verified.** The benchmark uses reusable parser buffers, borrowing for the generic tree and owned strings in typed rows. [simd-json 0.15.1](https://docs.rs/simd-json/0.15.1/simd_json/) |
| Go `encoding/json` v1 and v2 | **Documented.** Typed reads fill structs. Dynamic reads give `any` with `map[string]any`, `[]any`, `float64`, `string`, `bool` and `nil`. V1's decoder has `UseNumber` for delayed conversion and `RawMessage` carries a JSON fragment for later decoding. V2 rejects duplicate names by default and matches struct fields case-sensitively. V1's traditional decoding accepts duplicates and case-folded struct names. [Go v1](https://pkg.go.dev/encoding/json) · [Go v2](https://pkg.go.dev/encoding/json/v2) · [Go migration notes](https://go.dev/blog/jsonv2-exp) |
| Python `json` and `orjson` | **Documented.** Python's standard decoder yields dict/list/int/float/etc., takes overrides for numeric conversion and object-pair handling and preserves dict insertion order. orjson exposes a faster native decoder into Python objects and has stricter handling of malformed UTF-8 and non-JSON numeric spellings. Both benchmark adapters build a separate slotted Python record for the typed comparison. [Python JSON](https://docs.python.org/3/library/json.html) · [orjson](https://pypi.org/project/orjson/3.13.0/) |

### Interface precedents

| Precedent | Evidence and interface implication |
| --- | --- |
| Go `any` and `RawMessage` | **Documented.** Type assertions or switches make a caller recover a type from `any`, and `RawMessage` postpones decoding an embedded fragment. **Inferred.** A closed tagged value and checked accessors keep the set of valid shapes visible. Keeping a validated numeric token can provide deferred conversion without exposing a general-purpose dynamic type. [Go v1](https://pkg.go.dev/encoding/json#RawMessage) |
| Rust `Value` | **Documented.** `get` returns `Option` on a missing key, bad index or incompatible container. Indexing with brackets can yield `Value::Null` in these cases. `as_` methods return options, and `pointer` follows RFC 6901. **Inferred.** Preserve the distinction between a present JSON null and a missing lookup. [serde_json::Value](https://docs.rs/serde_json/1.0.149/serde_json/enum.Value.html) |
| Swift Codable | **Documented.** `JSONDecoder.decode` takes a `Decodable` type. Keyed and unkeyed decoders distinguish container operations and carry a coding path in decoding context; keyed access provides `contains` and `decodeNil` for finer presence checks. **Inferred.** Keep contextual typed decode and path diagnostics alongside a data-specific dynamic value. [JSONDecoder](https://developer.apple.com/documentation/foundation/jsondecoder) · [Decoding context](https://developer.apple.com/documentation/swift/decodingerror/context) · [Keyed container](https://developer.apple.com/documentation/swift/keyeddecodingcontainer) |
| TypeScript `unknown` | **Documented.** Operations on unknown values require narrowing or an assertion. **Inferred.** A `kind()` test and explicitly typed extraction make narrowing discoverable without extending the language's type lattice. [TypeScript 3.0](https://www.typescriptlang.org/docs/handbook/release-notes/typescript-3-0.html#new-unknown-top-type) |
| jq paths and JSON Pointer | **Documented.** jq paths are arrays of object-key strings and array-index numbers; `getpath` consumes a path. RFC 6901 uses slash-delimited string tokens, escaping `~` and `/` and interpreting an index by its container. **Inferred.** Literal key/index steps fit rite's checker and make object key `"0"` and array index `0` unambiguous. RFC 6901 is a natural interop extension if tools need string paths. [jq getpath](https://jqlang.org/manual/#getpathpaths) · [RFC 6901](https://www.rfc-editor.org/rfc/rfc6901.html) |

## Method

**Verified.** Run from the repo root. The writer and current-rite scripts reuse the data
and pinned libraries from the first command.

```sh
research/json/bench.sh > research/json/results/decode.txt
research/json/write.sh > research/json/results/write.txt
research/json/current.sh > research/json/results/current.txt
```

**Verified.** The runner uses CPU 2 (`BENCH_CPU` overrides it), one heavy process at a time
under the shared research lock, and disables core dumps. Binaries, archives, package caches,
temporary files and corpora are under `.zig-cache/research/json/`. Inputs are pre-read for warm
file cache. Each candidate runs in a new process, discards one warm-up and measures five
rounds with rotated order (`BENCH_RUNS` overrides the count). Wall time includes startup, file
read, decoding, checksum walk, cleanup and the small measurement launcher. GNU time reports
per-process peak RSS. The default address-space ceiling is 1,500,000,000 bytes. Both Go API-tree
paths failed at this ceiling on every attempt and alone received a 3,000,000,000-byte retry.
The timings below use the successful retries for those two cells. [Runner](bench.sh) · [Trials](run.py)

**Verified.** The corpus uses one shared declared shape with signed ID, UTF-8 name, Boolean
status and a list of binary64 values. Envelope cases hold the rows in one `items` array.
The small and log cases are standalone objects delimited by LF, parsed and discarded one
at a time after the whole file is read. The latter uses log-style timestamp, request ID and
quoted service text. Numeric values are multiples of one eighth so every backend can compare
the same exact scaled integer checksum. The escape set includes literal control escapes,
Unicode escapes and surrogate pairs. The digest checks row count, IDs, booleans, string byte
length and edges, sample counts and sum. It is a sanity check for valid benchmark data.
All five files reuse the same fields so schema variation does not dominate.
[Generator and digest](corpus.py)

| Corpus | Bytes | Records | Result shape |
| --- | ---: | ---: | --- |
| API reply | 50,000,039 | 332,190 | Envelope, resource names and five numbers per item |
| Small objects | 3,000,028 | 48,148 | Independent LF-delimited short replies |
| Logs | 15,000,053 | 108,407 | LF-delimited log events |
| Numbers | 16,000,112 | 19,890 | Envelope, 64 samples per item |
| Escapes | 16,000,163 | 35,006 | Envelope, heavily escaped message text |

**Verified.** Scalar, Zig std, Rust Serde and Go use direct typed decoding. simdjson's
typed path uses On-Demand, reads every schema field in input order, and copies strings.
yyjson and both Python paths materialize typed rows after their DOM. Python's slotted
record materialization checks the field names required by its constructor. The annotation
itself does not perform runtime type validation. Generic mode uses each backend's native
tree, with simdjson DOM tape and yyjson immutable DOM. Input ownership and validation
differ across backends. Go v1 is built with `GOEXPERIMENT=nojsonv2` to select the legacy
engine and v2 with `GOEXPERIMENT=jsonv2`. Both run with `GOMAXPROCS=1` and default GC
settings. Zig uses ReleaseFast and baseline x86-64. C++ simdjson has runtime CPU dispatch.
Rust targets the host and enables serde_json's `float_roundtrip`. [C++](bench.cc) ·
[Zig](bench.zig) · [Rust](bench.rs) · [Go](bench.go) · [Python](bench.py)

**Verified.** Writer tests extract the decoded name strings from the API and escape
corpora, then write a compact or two-space JSON array into a reused output buffer.
Scalar and SSE2 variants share the actual escaping and output code. The timed difference
is how each finds the next quote, backslash or ASCII control byte. SSE2 loads only full
16-byte blocks and uses a scalar tail. The timer covers scan, copy, escape and formatting.
Every result matches the bytes from yyjson's format with equivalent settings. The order
alternates by round and results use seven in-process trials after one warm-up.
[Writer harness](writer.cc) · [Writer runner](write.sh)

**Verified.** The current-rite baseline builds a static ReleaseFast CLI from the checkout.
It runs a typed rite script with a row-count check. The LF cases use `Str.lines()`, which
materializes the line list before decoding each row. The baseline includes rite startup,
check, interpreter and real RC allocation. Its row-count check differs from the native
harness's full checksum walk. Six diagnostic fixtures exercise duplicate decoded keys,
syntax in skipped data, shape mismatch, unpaired surrogates, nesting limit and float
overflow. [Baseline script](current.rite) · [Runner](current.sh)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F with AVX2, 6 physical
cores / 12 logical CPUs, 16,185,508 KiB RAM, btrfs. Zig 0.17.1, GCC 16.2.1, Rust
1.100.1, Go 1.27.4, CPython 3.15.2 and orjson 3.13.0. [Raw metadata](results/decode.txt)

## Results

**Verified.** Cells show median wall ms / median peak RSS MiB, one median per metric.
Every successful parse run agreed with the corresponding deterministic digest. Bytes, hashes, elapsed
nanoseconds, RSS and Go retry outcomes are in the raw file. [Raw decode trials](results/decode.txt)

| Typed | API reply | Small objects | Logs | Numbers | Escapes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Scalar | 158.5 / 127.8 | 10.1 / 6.9 | 36.7 / 18.3 | 47.3 / 30.7 | 48.7 / 36.6 |
| simdjson On-Demand | 127.8 / 181.1 | 6.1 / 7.0 | 20.0 / 18.5 | 31.7 / 42.0 | 35.4 / 44.1 |
| yyjson + projection | 136.6 / 233.8 | 7.6 / 7.0 | 23.3 / 18.5 | 38.2 / 68.2 | 34.0 / 52.5 |
| Zig std | 181.5 / 109.1 | 17.1 / 3.4 | 53.0 / 14.9 | 61.1 / 28.4 | 57.1 / 30.6 |
| Rust serde_json | 134.8 / 120.9 | 12.1 / 5.1 | 41.3 / 16.6 | 37.8 / 29.4 | 37.1 / 30.4 |
| Rust simd-json | 168.4 / 300.5 | 10.7 / 5.1 | 31.5 / 16.6 | 51.9 / 89.0 | 42.6 / 55.9 |
| Go v1 | 603.2 / 165.7 | 57.0 / 9.6 | 175.2 / 33.5 | 210.2 / 36.9 | 119.8 / 43.2 |
| Go v2 | 351.1 / 153.0 | 30.5 / 9.5 | 101.6 / 32.4 | 127.4 / 38.2 | 81.7 / 43.6 |
| Python json + projection | 881.9 / 310.0 | 163.0 / 16.2 | 357.8 / 27.5 | 238.2 / 99.6 | 169.7 / 87.1 |
| Python orjson + projection | 676.6 / 376.0 | 105.3 / 16.5 | 200.8 / 27.9 | 173.9 / 122.1 | 129.4 / 92.2 |

| Generic tree | API reply | Small objects | Logs | Numbers | Escapes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Scalar owning nodes | 429.1 / 528.1 | 18.8 / 6.9 | 59.8 / 18.4 | 129.1 / 148.6 | 64.7 / 57.5 |
| simdjson DOM | 95.9 / 175.8 | 7.0 / 7.0 | 20.8 / 18.5 | 34.7 / 52.8 | 30.2 / 35.6 |
| yyjson immutable DOM | 98.9 / 170.3 | 6.9 / 7.0 | 20.8 / 18.5 | 34.1 / 56.8 | 28.5 / 39.8 |
| Zig std | 432.6 / 542.5 | 33.8 / 3.4 | 90.4 / 14.9 | 148.6 / 192.6 | 70.9 / 61.3 |
| Rust serde_json | 325.5 / 415.0 | 21.3 / 5.1 | 63.8 / 16.6 | 66.6 / 72.6 | 60.7 / 58.1 |
| Rust simd-json borrowed | 235.2 / 379.1 | 15.5 / 5.2 | 44.0 / 16.6 | 70.5 / 112.7 | 43.6 / 55.1 |
| Go v1 | 610.9 / 316.0* | 53.1 / 10.0 | 165.3 / 33.7 | 221.0 / 81.1 | 120.2 / 55.4 |
| Go v2 | 517.9 / 301.7* | 45.3 / 10.5 | 126.6 / 34.4 | 179.2 / 73.9 | 96.7 / 55.2 |
| Python json | 627.3 / 310.0 | 146.2 / 16.1 | 324.3 / 27.5 | 224.0 / 99.6 | 151.9 / 87.1 |
| Python orjson | 466.6 / 376.1 | 80.4 / 16.4 | 158.2 / 27.9 | 157.6 / 122.1 | 107.6 / 92.2 |

**Verified.** The two starred cells used the 3 GB retry after exhausting 1.5 GB of address
space. The successful physical resident memory was far below the virtual address-space
ceiling. The 50 MB API input took 93.7–97.7 ms for simdjson DOM and 95.6–103.4 ms for yyjson
tree. These are about 522 and 506 decimal MB/s at the respective medians. Zig std typed hit
109.1 MiB on the API input, versus 542.5 MiB in its generic mode. Rust serde_json typed used
120.9 MiB at 371 MB/s, versus 415.0 MiB at 154 MB/s in its generic mode.

**Verified.** The current rite CLI ran the same typed schema at 199 MB/s on the large API
reply. Its process peak includes actual rite values and string copies. Every fixture
failed with the expected diagnostic and input line and column. [Raw rite baseline and fixtures](results/current.txt)

| Current rite typed CLI | Median ms | Peak RSS MiB |
| --- | ---: | ---: |
| API reply | 250.7 | 240.3 |
| Small objects | 30.7 | 12.2 |
| Logs | 88.4 | 45.7 |
| Numbers | 77.6 | 61.2 |
| Escapes | 57.4 | 58.4 |

**Verified.** The measured GCC `-O3` library objects contained 179,116 bytes of simdjson and
259,559 bytes of yyjson text and read-only data, before linking and dead stripping. The
stripped static Zig test ELF is 326,824 bytes and contains both typed and generic program
paths plus runtime, file I/O and reporting. Neither object size nor harness ELF size is an
incremental link measurement for rite. [Size output](results/decode.txt)

**Verified.** Writer measurements are medians in ms across seven captured passes.
The API string set is 21,260,160 decoded bytes, and the escape set 8,961,389 decoded bytes.
The same source strings reach both scanners. [Raw writer trials](results/write.txt)

| Strings | Layout | Scalar ms | SSE2 ms | SSE2 GiB/s of decoded names |
| --- | --- | ---: | ---: | ---: |
| API resource names | Compact | 14.66 | 5.06 | 3.91 |
| API resource names | Pretty | 15.58 | 5.12 | 3.87 |
| Escape-heavy messages | Compact | 9.56 | 7.55 | 1.11 |
| Escape-heavy messages | Pretty | 9.42 | 7.46 | 1.12 |

**Inferred.** Flat trees are the strongest general-purpose baseline for the large
envelope. The comparison bundles allocation, string handling, duplicate/UTF-8 policy,
native layout, parsing and traversal. It does not isolate tape layout, SIMD or borrowing.
Full tree requirements also differ from a one-field lookup. The LF tests involve file
reads and per-record materialization, without a streaming reader or a multi-document SIMD
batch. The writer isolates string-array output, without arbitrary object traversal or
float rendering. Incremental release-build size, path lookups on very wide objects,
source pinning after small child extraction, live network input and malformed-input
performance remain unmeasured.

## Decision

### Reader and document

**Inferred.** Keep `json.decode(text)` as direct schema-driven construction.
Share the existing grammar, key comparison and diagnostics with `json.parse(text) -> json.Value!`.
First implement a scalar cursor over a compact immutable document. Use baseline SSE2 to
accelerate scanning long string spans when measurement shows a win, with bounded loads and
a scalar tail. A second prototype can build a block-local structural index and use it to
feed the same grammar. Adopt a full two-stage index or AVX2 dispatch only if the combined
time, peak memory, diagnostics and linked size beat the scalar design on the large envelope
and have acceptable small-record costs. x86-64 baseline SSE2 makes an initial one-binary
span scanner feasible. AVX2 needs CPU and OS feature detection and a baseline path.
[CPU requirements](https://github.com/simdjson/simdjson/blob/v4.3.0/doc/implementation-selection.md)

**Inferred.** One RC document owns the source `Str`, decoded escape bytes, value slots
and compact child tables. Use checked 32-bit offsets and indices with explicit overflow
errors. Put scalar tags and small payloads in the slots, with wide numbers or spans in side
storage as needed. Array slots refer to a contiguous range of child IDs for constant-time
indexing. Object slots refer to contiguous ordered entries containing key span and child
ID. Use a small linear scan and a lazy or thresholded index for larger objects, sized and
benchmarked separately. Use scratch stack frames to gather each open container's children
in order, including duplicate detection on decoded keys. The temporary edges and any index
must count toward peak allocation in the layout benchmark.

**Verified.** rite's RC string header lives directly before its bytes. A copied runtime
value retains its box, and mutation uses copy-on-write. A JSON `Str` borrowed from the middle
of the input has no such header. [RC layout and retain](../../src/rc.zig) · [Value semantics](../../SPEC.md#variables-functions-values)

**Inferred.** A `json.Value` handle holds a document reference and a slot ID. Child handles
remain valid after their parent or input variable drops. Plain strings and raw numbers can
initially be source spans. Escaped strings decode once into a document-owned pool.
`as_str()` and `number_text()` return detached ordinary RC strings. Holding a child handle
can keep an entire document live. Measure leaks, retention and access patterns with a 50 MB
parent and one surviving child, then compare a packed owning pool that releases the input.
Keep the dynamic tree immutable for v0.1. If editing becomes necessary, path-copy the changed
containers and share unmodified storage using existing value semantics.

### Checked interface

**Inferred.** Expose the six tags via `kind() -> json.Kind`. Use `get(key: Str) -> json.Value?`,
`index(i: Int) -> json.Value?`, `as_bool() -> Bool?`, `as_int() -> Int?`,
`as_float() -> Float?`, `as_str() -> Str?` and `number_text() -> Str?`. Negative/out-of-range
indices, missing names and mismatched tags yield `none`. JSON null is a present handle whose
kind is `null`. Add `len() -> Int?` for arrays and objects, plus `keys() -> List[Str]?` for
insertion-ordered names. Extend the checker-visible JSON type capability for dynamic values
so typed composites can contain and write them. For equality, compare arrays in order,
objects by members independently of order and number tokens by exact spelling as exposed
by `number_text()`. Consequently `1`, `1.0` and `1e0` are distinct dynamic number spellings.

**Inferred.** Use `at(path: List[json.Step]) -> json.Value?` with closed variants `key(Str)`
and `index(Int)`. An empty path returns the current handle. Both `if let` and `?? fail(…)`
support explicit extraction today. General optional chaining could later make
`root.get("a")?.index(0)?.as_int()` sugar for short-circuiting optional access, flattening
each hop to one optional. Current rite reserves postfix `?` for propagating errors,
so the v0.1 proposal uses existing control flow. [rite optionals](../../SPEC.md#optionals) ·
[rite error propagation](../../SPEC.md#errors)

```rite
let root = json.parse(text)?
let item = root.at([json.Step.key("items"), json.Step.index(0)]) ?? fail("expected items[0]")
let status = item.get("status") ?? fail("expected items[0].status")
let code = status.as_int() ?? fail("expected items[0].status to be an Int")
```

**Documented.** RFC 8259 gives decimal syntax and recommends unique object names.
It highlights the interoperability limits of excessively large magnitudes, and binary64
represents every integer from −(2⁵³−1) through +(2⁵³−1) exactly. [RFC 8259 §4 and §6](https://www.rfc-editor.org/rfc/rfc8259.html)

**Inferred.** Store integer tokens fitting signed 64 bits inline, except `-0` which keeps
its original token. Preserve the validated spelling of other numbers, including
out-of-range integers, decimal fractions and huge exponents. `as_int` follows the declared
`Int` rule and accepts only integer syntax in range. `as_float` explicitly rounds to binary64
and returns `none` on overflow. `number_text` provides an exact-data path for IDs, signatures
and passthrough. This representation requires no arbitrary-precision arithmetic. Allow
`1e400` in the dynamic document and preserve it on output. Retain typed Float's range check.
Reject duplicate decoded keys, preserve source order and maintain the current BOM,
depth and lone-surrogate rules. Use `invalid`, the first offending original byte offset,
1-based line and Unicode-scalar column, and a path when available. Compute line and column
at failure time. Point duplicates at the second occurrence and name the first position.
Give specific fixes for trailing commas, invalid escapes and number/key mismatches.
During implementation, test exact-fill limits, escaped duplicates and source positions,
including non-ASCII, BOM and CRLF.

### Writer

**Inferred.** Reuse `json.encode` and `json.pretty` for the dynamic value. Traverse object
entries in source order, typed structs in declaration order and rite maps in insertion
order. Use the same writer for compact and pretty, escape quotes, backslashes and C0 controls,
and copy other valid UTF-8 in contiguous spans. Port and measure the SSE2 escape scanner in
Zig against the current scalar span writer. Allocate the returned RC string with minimal
intermediate buffering, and verify bytes before optimizing float emission. Replay raw validated
number tokens from the dynamic tree and use shortest round-trip notation with the existing
thresholds for runtime floats. Treat sorted or canonical output as a separate explicit
protocol requirement. RFC 8785 specifies its own string ordering, numeric domain and
presentation constraints. [Current writer](../../src/lib/json_encode.zig) ·
[JSON canonicalization](https://www.rfc-editor.org/rfc/rfc8785.html) · [Numeric text research](../numfmt/README.md)
