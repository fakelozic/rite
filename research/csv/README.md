# CSV for rite

## Question

**Verified.** [PLAN §7 and §9](../../PLAN.md) put `csv` in the built-in library before the register VM.
[SPEC](../../SPEC.md) gives rite UTF-8 `Str`, checked fallible calls and contextual `json.decode`.
What parser, dialect and typed interface give useful CSV support with bounded memory, a small
static binary and a precise fix when input fails?

## Options

| Candidate | Evidence |
| --- | --- |
| Scalar state machine | **Verified.** The C prototype uses field start, bare field, quoted field, after quote, and pending CR. Bulk copying the bytes between syntax characters avoids copying byte by byte. The same state machine runs in all three C builds. [Prototype](parser.c) |
| Rust `csv-core` DFA or its direct state machine | **Verified.** The streaming core builds a compact byte-class DFA from its state transitions and writes dequoted bytes and field-end offsets into caller buffers. Its alternate NFA path computes transitions directly. The core always produces a parse, accepts bare CR by default and skips empty lines. The outer `csv` crate normally checks width, optionally validates UTF-8, and can reuse record buffers. A rite DFA would need explicit error transitions. [Core source](https://github.com/BurntSushi/rust-csv/blob/1.4.0/csv-core/src/reader.rs) · [Reader source](https://github.com/BurntSushi/rust-csv/blob/1.4.0/src/reader.rs) |
| `memchr` scanning | **Verified.** Inside a quoted field a single quote search suffices. Outside it, a delimiter pass plus quote, LF and CR searches work over windows of at most 64 bytes. The cap keeps the scanner linear on dense delimiters. The measured implementation calls glibc, so its result also reflects libc dispatch and call overhead. [Prototype](parser.c) |
| SIMD span scanning | **Verified.** The C variant compares 16 bytes at once with SSE2, combines syntax-character masks and finds the first set bit. The strict state machine still interprets every structural byte. It does bounded vector loads and uses the scalar tail on short spans. [Prototype](parser.c) |
| Two-stage SIMD quote masks | **Documented.** simdcsv and the simdjson paper describe masks over quote and structural positions. Quote parity carries across blocks. A bit-prefix XOR or carry-less multiply creates the interior mask. A doubled quote flips parity twice and is unescaped during decoding. **Inferred.** A streaming form can consume offsets a block at a time. For rite it also needs a validating stage, including quote placement and CRLF across blocks. Neither AVX2 nor PCLMUL is guaranteed by rite's x86-64 baseline. [simdcsv design](https://github.com/geofflangdale/simdcsv) · [MinIO simdcsv](https://github.com/minio/simdcsv) · [Quote-pair calculation](https://branchfree.org/2019/03/06/code-fragment-finding-quote-pairs-with-carry-less-multiply-pclmulqdq/) · [Parsing Gigabytes of JSON per Second](https://arxiv.org/abs/1902.08318) |

**Documented.** RFC 4180 describes CRLF records, an optional header and final terminator, doubled
quotes, embedded commas and newlines in quotes, space preservation, and equal record widths. RFC 7111
updates the registration to recommend UTF-8 when no charset is supplied. The later CSV update is
an expired Internet-Draft. [RFC 4180](https://www.rfc-editor.org/rfc/rfc4180.html) ·
[RFC 7111](https://www.rfc-editor.org/rfc/rfc7111.html) · [Draft status](https://datatracker.ietf.org/doc/draft-shafranovich-rfc4180-bis/)

**Documented.** Python exposes dialect options and separate list and header-based readers. Its
`DictReader` has independent handling for excess and missing fields, and `QUOTE_NOTNULL`
distinguishes an unquoted empty field from a quoted empty string. Go ignores blank lines, normalizes
CRLF even inside quoted fields, checks record width by default, and exposes a field's line and byte
column and the reader's input offset. [Python csv](https://docs.python.org/3/library/csv.html) ·
[Go encoding/csv](https://pkg.go.dev/encoding/csv)

**Documented.** Excel publishes tab-delimited export as a separate format and uses a UTF-8 BOM
to identify UTF-8 CSV on normal open. This gives practical reasons to accept either a configured
tab delimiter or a leading UTF-8 BOM. [Excel file formats](https://support.microsoft.com/en-us/excel/file-formats-that-are-supported-in-excel) ·
[Opening UTF-8 CSV in Excel](https://support.microsoft.com/en-us/excel/opening-csv-utf-8-files-correctly-in-excel)

## Method

**Verified.** From the repo root, run `research/csv/bench.sh`. The script caps inherited address
space at 1,500,000,000 bytes, disables core dumps and writes the corpus, tool caches and executables
under `.zig-cache/research/csv/`. It builds sequentially with pinned Rust dependencies, sets Go to one
logical processor, and measures on CPU 2 by default (`BENCH_CPU` overrides it). Go's build
uses tighter GC settings and Rust builds on the selected CPU to meet the address-space limit.

**Verified.** The deterministic ~100 MB ASCII corpus has six fields per row and a varied mix of
short and long unquoted runs, quoted separators, doubled quotes, embedded LF, empty fields,
LF/CRLF record ends, and one record without a final newline. The generator publishes its byte count
and SHA-256. Embedded CRLF is tested separately because Go normalizes it and would produce a
different checksum. Python's strict reader decodes UTF-8 text, Go reuses its record slice, Rust
reuses a `ByteRecord` or validates into `StringRecord`, and C decodes into a reused 64 KiB cell
buffer. The shared workload counts rows, fields and decoded bytes and sums the first and last byte
of each nonempty field. The checksum is a timed-run sanity check.

**Verified.** The driver pre-reads the corpus, discards one round and runs seven fresh processes per
parser with rotating order. It includes startup and file reads in monotonic wall time, including the small GNU time
launcher. GNU time reports Linux peak RSS for every run. C scanner sizes are the sum of
`.text*` and `.rodata*` in one `-Os` object per variant, including shared parser and CLI code, excluding linked libc. Timed C builds
use `-O3`. Complete ELF sizes in the raw results include different runtimes and drivers.

**Verified.** Separate fixtures compare full decoded output for UTF-8, BOM, quoted CR and LF,
CRLF/LF record endings, doubled quotes, comma/tab/semicolon and no final newline. They sweep seven
chunk sizes down to three bytes. The fixture also checks bare quotes, post-quote junk, unterminated
quotes, bare CR, a width mismatch and empty input. [Corpus generator](corpus.py) · [Fixture suite](check.py)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores / 12 logical CPUs,
15,806 MiB RAM, btrfs, CPU governor reported as `powersave`. GCC 16.2.1, Python 3.15.2, Go 1.27.4 and
Rust 1.100.1. [Run metadata](results/bench.txt)

## Results

**Verified.** Seven fresh processes per parser on 99,998,108 input bytes. Throughput uses
decimal MB/s and median wall time. Each timed run reports its own peak RSS. The compared
parsers agreed on 1,326,361 rows, 7,958,166 fields, 89,529,333 decoded bytes and the same
field-edge sum.

| Parser | Median ms (range) | MB/s | Median peak RSS KiB (range) | C object text + rodata |
| --- | ---: | ---: | ---: | ---: |
| Python `csv`, strict UTF-8 | 2,474.14 (2,397.20–2,542.74) | 40 | 10,232 (10,168–10,232) | — |
| Go `encoding/csv`, reused record | 165.53 (162.63–181.51) | 604 | 6,836 (6,836–6,964) | — |
| Rust `csv` DFA, reused byte record | 91.39 (88.98–97.11) | 1,094 | 2,348 (2,252–2,484) | — |
| Rust `csv` DFA, reused UTF-8 record | 98.49 (96.17–102.44) | 1,015 | 2,284 (2,212–2,488) | — |
| C scalar + strict transitions | 91.28 (89.32–111.05) | 1,096 | 1,956 (1,824–1,964) | 1,412 B |
| C `memchr` + strict transitions | 126.56 (121.47–135.93) | 790 | 1,964 (1,836–1,964) | 1,527 B |
| C SSE2 + strict transitions | 60.07 (54.86–62.69) | 1,665 | 1,836 (1,824–2,004) | 1,525 B |

**Verified.** SSE2 reduced median wall time by about 34% versus the scalar prototype
for an extra 113 B of C object text/read-only data. The median RSS differences across C modes
were small and their ranges overlapped. RSS includes process startup and buffers.

**Verified.** The pinned Rust NFA/debug path ran in a median 226.54 ms with 2,304 KiB peak RSS,
but produced a different field-edge sum. On a one-row fixture with no final newline
(`item-a,14,ac`), the expected sum is 499 and the NFA produced 105. The comparison table uses
the passing default DFA paths. [All samples and reproducer output](results/bench.txt)

**Inferred.** The C results establish a direction for scanner design. The prototype copies
decoded bytes and performs structural checks, while production still needs UTF-8 validation,
typed conversion, field positions, allocations and diagnostics. Linked size added to rite,
cold storage, syscall counts, wider SIMD quote masks and end-to-end typed throughput remain
unmeasured.

## Decision

### Reader format

**Inferred.** Use one strict streaming state machine with SSE2 span scanning and a scalar tail.
The measured SSE2 path fits the x86-64 target and avoids a CPU dispatch decision. Use a
fixed-size read buffer and keep state across reads, including three bytes of BOM detection, a pending CR, an escaped quote pair and
an incomplete UTF-8 sequence. Unescape only when needed. A typed number may parse from a borrowed
span within one parser call. Any `Str` handed to rite code gets an owned RC value.

| Input | Rite policy (**inferred**) |
| --- | --- |
| Quoted commas, doubled quotes, embedded CR/LF | Accept and preserve the bytes inside a quoted field after unescaping doubled quotes. |
| CRLF, LF, final record without newline | Accept all three, including LF and CRLF mixed between records. Reject a bare CR record ending with the fix to normalize line endings to LF or CRLF. |
| Encoding and BOM | Validate UTF-8 even in projected-out columns. Strip one UTF-8 BOM at byte 0 and preserve any later U+FEFF. Reject invalid UTF-8 with the first bad source byte and a fix to export as UTF-8. |
| Invalid quoting | Reject a quote in a bare cell, an unclosed quote, and bytes between a closing quote and the delimiter or record end. A literal interior quote must be doubled. Preserve spaces everywhere they are legal. |
| Empty and ragged input | A zero-byte or BOM-only file has zero records. A physical empty record is one empty field. A trailing delimiter creates one final empty field. By default width is set by the first record, or by the header. Missing columns are a width error even when the missing field's type is optional. Raw mode may explicitly request ragged rows and receives each exact width. |
| Dialect options | Comma by default. Allow a single printable ASCII byte or tab as the delimiter, excluding the quote. Keep the same explicit quote and escape rules for TSV. No dialect guessing or trimming. |
| Resource bounds | Grow scratch on demand with an overridable 16 MiB raw-record limit and an independently checked 65,536-column ceiling. Limit errors report observed size, limit and the option or input change that can fix it. |

### Typed API and streaming

**Verified.** The current checker has contextual built-in result types for JSON and special
checking for the closure passed to `sort_by_key`. User-defined generics and general callbacks are
outside the current spec. [Checker](../../src/check_call.zig) · [SPEC](../../SPEC.md)

**Inferred.** The following signatures are built-in contracts. Brackets in the argument column
indicate an optional trailing argument, and `T` is a checker-resolved schema. Typed input defaults
to a header. Raw input (`T = List[Str]`) defaults to positional rows and includes the first record.
All processing calls can fail and use the existing `?`, `??` or `match` rules.

| Call | Gives | Contract (**inferred**) |
| --- | --- | --- |
| `csv.options()`, `opts.delimiter(s)`, `opts.header(b)`, `opts.ragged(b)`, `opts.max_record_bytes(n)` | `csv.Options` | Value builder like `proc.cmd(...)`. The consuming call validates delimiter and limits. Ragged is raw-only. |
| `csv.decode(text [, opts])`, `csv.read(path [, opts])` | `List[T]!` | Contextual result type as with `json.decode`. Materializes all records, using the same incremental scanner for a file. |
| `csv.each(path, visit [, opts])` | `!` | `visit` names a declared `fn visit(row: T)` or `fn visit(row: T)!`. Open, parse and visit in row order. Close on EOF, callback failure or any early unwind. |
| `csv.fold(path, initial, step [, opts])` | `A!` | `step` names a declared `fn step(acc: A, row: T) -> A` or `-> A!`. Own the current accumulator and one decoded row. A failed step stops immediately and gets the source row in its call context. |
| `csv.encode(rows [, opts])`, `csv.write(path, rows [, opts])` | `Str!`, `!` | Infer schema from `List[T]`. Encode builds a string. Write sends one row at a time to the atomic temp-file path used by `fs.write`, publishing only after successful write/sync. |

**Inferred.** `each` and `fold` resolve a named function specially at the call site, like a built-in
callback. The function name remains a compile-time reference. No file handle or borrowed row
escapes the call. Peak parser memory is bounded by the input buffer, header mapping, largest
allowed row, and decoded values still retained by the caller. For example:

```rite
use csv

struct Sale {
    name: Str
    cents: Int
    note: Str?
}

fn add_sale(total: Int, sale: Sale) -> Int {
    return total + sale.cents
}

fn main()! {
    let sales: List[Sale] = csv.read("sample.csv")?
    let total = csv.fold("large.tsv", 0, add_sale, csv.options().delimiter("\t"))?
    print(total)
}
```

**Inferred.** Match typed headers exactly to declared field names in any order. Build the
column-to-field map once. Reject duplicate or empty names, ignore additional named columns,
error on missing required names and set an optional field with no declared column to `none`.
Headerless struct mode uses declaration order and exact width. Accept an empty typed input with
header mode disabled, or a header-only file with header mode enabled. A requested header that
never appears is a data error and suggests supplying it or using `.header(false)`.

**Inferred.** Start with `Str`, decimal `Int`, finite decimal `Float` (optional exponent), exact
`true`/`false`, payload-free enum names and optional forms of these. No conversion-time trimming,
case folding, grouping marks or guessing. Required `Str` receives either kind of empty cell as
`""`. For `T?`, a present but unquoted empty cell gives `none`. A quoted empty is converted as the
actual value `""` and fails for numeric types. Report missing record positions as width errors.
A list, map, nested struct or payload enum inside a row is a check error. Its fix is a flat
wire struct or raw cells followed by explicit conversion.

**Inferred.** Writer emits CRLF, preserves embedded newlines and spaces, quotes fields containing
the delimiter, quote, CR or LF, and doubles interior quotes. It quotes a sole empty string, an
optional present empty string, and any starting U+FEFF in the first field of the first record.
It writes `none` as an unquoted empty cell. A sole `none` therefore yields a blank physical record;
tools that ignore blank lines will omit it, so interoperability for such data requires an
explicit extra column or a user-level sentinel. Emit typed headers by default in declaration
order, omit the BOM by default, and use shortest round-trip finite floats. In raw header mode,
validate the first supplied record as the header and keep its original field names.

### Diagnostic contract

**Inferred.** Check errors point to the source call or schema field. Data errors use
`ErrorKind.invalid` and the existing rite call-site span. Include the path or `<text>`, 1-based
logical record (header included), 1-based CSV field number, 1-based physical line, header name
when available, and 0-based original byte offset (BOM included). Use the offending byte for
syntax/UTF-8 errors, the field start for conversion or duplicate names, and the record terminator
or EOF for missing fields. Add these as structured diagnostic fields when wired into `--json`.
Keep OS error kinds from `fs` and escape/truncate excerpts.

| Case | Example actionable message (**inferred**) |
| --- | --- |
| Unspecified schema | `csv.read needs a row type. Write let rows: List[Sale] = csv.read("sales.csv")? or use List[List[Str]] for raw cells.` |
| Wrong type | `csv.read("sales.csv"): record 7, field 2 (cents), line 9, byte 221: expected Int, got "19.5". Declare cents: Float if fractional values are valid, or correct this cell to an integer.` |
| Short row | `csv.read("sales.csv"): record 8, field 3 (note), line 10, byte 245: expected 3 fields, got 2. Add a trailing comma for an empty note.` |
| Broken quote | `csv.decode: record 2, field 1, line 2, byte 18: unexpected byte after closing quote. Double a quote inside the field, or put a comma or record ending after the closing quote.` |
| Invalid UTF-8 | `csv.read("sales.csv"): record 2, field 1, line 2, byte 18: invalid UTF-8 byte 0xFF. Export the file as UTF-8 and read it again.` |

**Inferred.** Gate the implementation on chunk-boundary and malformed fixtures, typed round
trips (including empty/missing distinctions), fd and temp-file cleanup, and actual rite typed
workloads with distributions of narrow rows, large cells and malformed input. Revisit DFA or
full SIMD only after profiling the validated, typed Zig path in the static binary.
