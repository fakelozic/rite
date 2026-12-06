# Numeric text and interpolation formats for rite v0.1

## Question

**Verified.** rite uses signed 64-bit `Int` and IEEE binary64 `Float`. The lexer/parser,
string conversions and JSON decoder use Zig's numeric parsers. Runtime display and JSON
encoding use Zig's shortest float formatting with distinct display thresholds and exponent
spelling. PLAN §3 calls for checked interpolation specs such as `{x:.2}` and `{s:<20}`, and
fallible numeric string conversions. Which conversion kernels meet the speed and binary
budgets, and what should the checker accept? [Spec](../../SPEC.md) · [Plan §3, §7 and §9](../../PLAN.md) ·
[Literal parsing](../../src/parse_expr.zig) · [String conversions](../../src/builtins.zig) ·
[Display](../../src/value.zig) · [JSON writer](../../src/lib/json_encode.zig)

## Options

### Conversion kernels

| Candidate | Evidence |
| --- | --- |
| Ryu | **Documented.** Scales the round-trip interval with fixed-width integer arithmetic and cached powers and produces the shortest correctly rounded decimal. Scientific notation is the spelling in the measured C API. [Paper](https://doi.org/10.1145/3192366.3192369) · [Ryu v2.0](https://github.com/ulfjack/ryu/tree/v2.0) |
| Grisu-Exact | **Documented.** Grisu-family interval conversion with guaranteed shortest output, with rounding and decimal tie policies. **Verified.** Measured the vendored binary64 routine in Dragonbox 1.1.3 with nearest-even input intervals and decimal ties to even. [Reference](https://github.com/jk-jeon/Grisu-Exact) · [Pinned implementation](https://github.com/jk-jeon/dragonbox/tree/1.1.3/subproject/3rdparty/grisu_exact) |
| Schubfach | **Documented.** Chooses a decimal scale that lets it test a small set of integers against the binary rounding interval. **Verified.** Measured the binary64 Schubfach port bundled in Dragonbox 1.1.3. Its renderer can choose fixed notation. [Schubfach implementation and notes](https://github.com/abolz/Drachennest) · [Pinned implementation](https://github.com/jk-jeon/dragonbox/tree/1.1.3/subproject/3rdparty/schubfach) |
| Dragonbox | **Documented.** Schubfach-derived shortest conversion with a cached-power multiplication and specialized interval tests. Full and compact cache policies trade table bytes for reconstruction work. **Verified.** Both used the same scientific emitter. [Paper](https://fmt.dev/papers/Dragonbox.pdf) · [Dragonbox 1.1.3](https://github.com/jk-jeon/dragonbox/tree/1.1.3) |
| Zig shortest formatter | **Verified.** Installed 0.17.1 labels its implementation Ryu. The f64 scientific `std.fmt.float.render` path uses the full table in ReleaseFast and reconstructs cached powers in ReleaseSmall. The public writer wraps this renderer. [Zig float source](https://github.com/ziglang/zig/blob/master/lib/std/fmt/float.zig) |
| Eisel–Lemire / fast_float | **Documented.** A decimal mantissa and exponent feed a cached-power multiplication and rounding check. General decimal inputs still need a fallback in cases the fast result cannot resolve. fast_float implements full-token endpoints with explicit out-of-range status. [Algorithm paper](https://arxiv.org/abs/2101.11408) · [fast_float v8.1.0](https://github.com/fastfloat/fast_float/tree/v8.1.0) |
| Zig parser | **Verified.** Installed 0.17.1 first tries a bounded exact arithmetic path, then Eisel–Lemire and a fallback for ambiguous cases. Its broader grammar includes forms rite's JSON tokenizer must reject. **Documented.** C `strtod` is locale-dependent and offers prefix parsing. The benchmark forces the C locale and checks full consumption. [Zig parser source](https://github.com/ziglang/zig/blob/master/lib/std/fmt/parse_float.zig) · [strtod(3)](https://man7.org/linux/man-pages/man3/strtod.3.html) |
| Integer digit emission | **Verified.** The one-digit loop divides the unsigned magnitude by 10 and the digit-pair loop divides it by 100 and copies from a 200-byte table. Zig's installed decimal writer already uses pairs. The fixed-work C++ prototype computes decimal width from leading zeros and a powers-of-ten comparison, emits five four-digit groups and copies the significant tail. It avoids a per-digit loop and data-dependent source branches in magnitude and width selection. The variable-length final copy can still branch. All handle `-9223372036854775808` via unsigned magnitude. [Prototype](bench.cc) · [Zig writer source](https://github.com/ziglang/zig/blob/master/lib/std/Io/Writer.zig) |

### Format spec precedents

| Language | Evidence |
| --- | --- |
| Python | **Documented.** The general mini-language includes fill, `<^>=` alignment, sign, alternate prefixes, zero padding, width, grouping via comma/underscore, precision, radix and float presentation. An explicit `.2f` fixes two decimals. Precision has other meanings under other presentations. [Python mini-language](https://docs.python.org/3/library/string.html#format-specification-mini-language) |
| Rust | **Documented.** `format!` checks literal formats and formatting traits at compile time. It supports fill, alignment, sign, width, precision, hex, alternate prefixes and sign-aware zeros. Default output is locale-independent and the standard syntax has no grouping flag. [Rust std::fmt](https://doc.rust-lang.org/std/fmt/) |
| Go | **Documented.** Percent verbs carry flags, width and precision, with `*` for widths and precisions from arguments. Width uses runes. Precision depends on the verb and can mean input bytes for hexadecimal string formatting. Standard decimal formatting has no grouping verb. [Go fmt](https://pkg.go.dev/fmt) |
| Zig | **Verified.** Installed 0.17.1 Writer formatting is comptime parsed, with `{[argument][specifier]:[fill][alignment][width].[precision]}`, typed formats and numeric writer options. Decimal and scientific use `d` and `e`. There is no comma-grouping field in the grammar. [Zig Writer source](https://github.com/ziglang/zig/blob/master/lib/std/Io/Writer.zig) |

## Method

**Verified.** Run from the repo root.

```sh
research/numfmt/bench.sh > research/numfmt/results/bench.txt
```

**Verified.** The runner serializes with other research via the shared benchmark lock, pins CPU 2
(`BENCH_CPU` to override), disables cores, and caps address space at 1,500,000,000 bytes. It
checks pinned archive hashes and keeps tools, temporary files and data under
`.zig-cache/research/numfmt/`. C and C++ were compiled with GCC `-O3 -march=x86-64`. The static
no-libc Zig harness uses `-mcpu=x86_64` with ReleaseFast and ReleaseSmall. [Runner](bench.sh)

**Verified.** Each float-print, int-print and ordinary decimal-parse corpus contains 262,144
inputs. Short floats use signed decimal quotients with 0–6 decimal places plus boundary cases.
Wide floats sample finite binary64 bit patterns, with fixtures for signed zero, subnormals, the
normal boundary and the largest finite value. Short integers mostly fit seven decimal digits.
Wide integers span signed 64 bits. Both integer sets include the extrema and adjacent powers-of-ten
cases. Short and wide parse inputs are CPython's shortest decimal spellings of those floats.
The 32,783 hard decimal cases include long significands, decimal values around exact halfways and
the rounded-to-zero boundary, signed zero, and extreme finite magnitudes. [Generator](corpus.py)

**Verified.** The timed loops use preloaded inputs and a reusable buffer. They include emission
of actual text, a compiler barrier and a checksum from output length and edge bytes. Parse loops
include full conversion and a sum of returned bits. I/O, corpus generation, setup and verification
are outside the loops. The order is fixed, with one discarded warm-up and seven measured passes
per implementation. Every float output had to round-trip bit for bit and match CPython's
significant-digit count independently of notation. Integer output was compared against
`std::to_chars` in C++ and reparsed in Zig. Each decimal parser had to match the independently
generated CPython bits for all three input sets. [C++ harness](bench.cc) · [Zig harness](bench.zig)

**Verified.** The size probe isolates one exported Zig conversion per object. It sums emitted
`.text*` and `.rodata*` section bytes. Linker deduplication, already-present helpers, padding
and the C++ candidates' integrated footprint were outside that measurement. [Size probe](size.zig)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores and 12 logical CPUs,
16,185,508 KiB RAM, btrfs. CPU 2, GCC 16.2.1, Zig 0.17.1 and CPython 3.15.2.
[Raw results](results/bench.txt)

## Results

**Verified.** Figures are median nanoseconds per value over seven timed passes. Divide 1,000 by
the displayed time for millions of values per second. Raw output includes every trial.

| Shortest binary64 output | Short ns/value | Wide ns/value |
| --- | ---: | ---: |
| Ryu C | 33.39 | 34.92 |
| Grisu-Exact C++ | 25.43 | 34.53 |
| Dragonbox C++, full cache | **14.80** | **25.29** |
| Dragonbox C++, compact cache | 18.69 | 30.12 |
| Schubfach C++ | 19.08 | 30.78 |
| C++ `std::to_chars`, scientific | 39.87 | 40.18 |
| Zig ReleaseFast | 44.75 | 40.82 |
| Zig ReleaseSmall | 133.34 | 86.75 |

| Decimal → binary64 | Short ns/value | Wide ns/value | Hard ns/value |
| --- | ---: | ---: | ---: |
| fast_float C++ | **15.95** | **31.03** | **43.77** |
| C `strtod` | 57.11 | 168.97 | 229.80 |
| Zig ReleaseFast | 17.86 | 35.99 | 70.05 |
| Zig ReleaseSmall | 33.18 | 66.16 | 169.34 |

| Signed decimal integer output | Short ns/value | Wide ns/value |
| --- | ---: | ---: |
| One digit | 16.55 | 52.54 |
| Digit pairs | **8.07** | 25.55 |
| Fixed work and digit pairs | 9.94 | **10.50** |
| C++ `std::to_chars` | 18.34 | 35.46 |
| Zig ReleaseFast | 9.37 | 14.33 |
| Zig ReleaseSmall | 19.80 | 44.97 |

| Zig isolated text + read-only data | ReleaseFast bytes | ReleaseSmall bytes |
| --- | ---: | ---: |
| Shortest f64, scientific | 13,790 | 3,071 |
| Parse f64 | 27,307 | 25,277 |
| Format i64, decimal | 1,058 | 715 |

**Verified.** Zig's fixed formatter returned `3`, `-3`, `2.68`, `1.01` and `0.13` for
`2.5:.0`, `-2.5:.0`, `2.675:.2`, `1.005:.2` and `0.125:.2`. CPython returned `2`, `-2`,
`2.67`, `1.00` and `0.12` for the corresponding fixed formats. Zig 0.17.1's code rounds
the shortest mantissa by incrementing on discarded digit ≥5. The proposed rule rounds the
exact stored binary64 value, with ties to even. `-0.00` agreed in both. [Raw Zig probes](results/bench.txt) ·
[Zig rounding source](https://github.com/ziglang/zig/blob/master/lib/std/fmt/float.zig) ·
[Python fixed format](https://docs.python.org/3/library/string.html#format-specification-mini-language)

**Inferred.** The fastest measured formatter reaches about 68M short and 40M wide values/s.
It ran 3.0× and 1.6× as fast as Zig ReleaseFast in these loops. Different spellings and code
generation contribute to the ratios. The measurements do not establish interpreter or JSON
throughput. Fast_float's biggest lead comes from the synthetic long-decimal cases. The fixed-work
integer path wins on full-width values, while small magnitudes favor the pair loop.
No mixed text workload, fixed-precision throughput, SIMD batch conversion, locale handling,
per-kernel RSS, C++ integration size or first-try agent accuracy was measured.

## Decision

**Inferred.** Ship the existing Zig decimal parser, shortest float output and digit-pair
integer output initially, reusing code rite already links. Keep the JSON lexer in charge of
JSON number grammar. Preserve its current exponent thresholds, finite-only output and `.0`
convention, alongside the separate display style. Treat shortest digits and presentation
as separate steps. Prototype compact-cache Dragonbox in Zig if profile data shows shortest
formatting is material, then measure stripped rite text, data, startup and end-to-end
JSON with identical spelling. Use the fixed-work integer kernel only if real workloads contain
enough wide IDs to pay for its extra small-value work. An Eisel–Lemire replacement needs a
measurable parser-level win and bit-exact fallback parity before it earns extra code.

**Inferred.** For v0.1's `Str.to_int()` and `Str.to_float()`, trim only the existing ASCII blank
set, require one complete token and report kind `invalid` with the first bad byte and a
concrete fix. Int consumes signed base-10 digits and distinguishes overflow from a malformed
token. Float accepts signed decimal with optional exponent, reports overflow separately, and
rounds underflow to signed zero with the same binary64 rounding policy as JSON. A shared
conversion kernel can sit under distinct grammar front ends for source literals, JSON and
human text. Keep unsupported spellings out of permissive std parser branches with explicit
token validation and document the accepted grammar.

### Proposed interpolation grammar

**Inferred.** Within a hole, use `{expression:spec}`. The checker parses one literal format
spec at the outer interpolation depth. A colon nested in the rite expression still belongs
to that expression. Existing brace escaping and default `{expression}` keep their meanings.

```text
spec      = [alignment] [width] [","] ["." precision] [hex]
alignment = "<" | ">" | "^"
width     = [ "0" ] nonzero-digit digits
precision = "0" | nonzero-digit digits
hex       = "x" | "X"
digits    = {digit}
digit     = "0" | nonzero-digit
nonzero-digit = "1" … "9"
```

**Inferred.** A spec must contain at least one component. Alignment needs a width. Width is
1–4096 units and precision is 0–18 fractional digits. Decimal literals in the spec are
ASCII digits. Zero padding is the single leading `0` on a nonzero width, applies to numeric
values, and cannot be combined with explicit alignment or grouping. It follows the minus
sign. Width is a minimum, includes the sign, grouping and decimal punctuation, and never
truncates. Regular padding is ASCII spaces. Strings count Unicode scalar values for padding,
which gives deterministic output independent of terminal or locale. The extra odd center
space goes on the right. Default alignment is left for `Str` and right for numbers.

| Receiver | Accepted | Example |
| --- | --- | --- |
| `Str` | Width and optional alignment | `{name:<20}`, `{label:^12}` |
| `Int` | Width and alignment or zero padding, decimal grouping `,`, or `x`/`X` for hex | `{count:,}` → `1,234,567`, `{mask:08x}` → `000000ff` for 255 |
| `Float` | Width and alignment or zero padding. `.N` selects exactly N fixed decimal places. Grouping requires `.N`. | `{ratio:.2}`, `{price:>12,.2}` → `    1,234.50` for 1234.5 |
| Other displayable values | Bare interpolation | `{enabled}` |

**Inferred.** Group the integral decimal part in threes with ASCII comma and use ASCII dot.
Hex emits the sign and magnitude, with letter case from the spec and no implicit prefix.
A literal prefix in the template serves unsigned IDs. Fixed format uses the exact binary64
value, round-to-nearest ties-to-even at the requested decimal place, and preserves signed zero
and current display spellings of NaN and infinity. Use an exact fixed-precision renderer
backed by prechecked buffers and tables or integer limbs. Ryu's fixed-precision implementation
is an algorithm reference for that work. Float grouping operates after rounding, so
`999.999` at two places becomes `1,000.00`. The ordinary float formatter handles any
unqualified interpolation. [Ryu printf implementations](https://github.com/ulfjack/ryu/tree/master/ryu)

**Inferred.** Lower a checked spec to a small format descriptor on the interpolation node.
Reject unsupported types, flag combinations, excess widths and precision at the offending
format character. Example checker fixes include `{n:.2}` on `Int` → `{Float(n):.2}` for
fractional display, `{x:x}` on `Float` → `{Int(x):x}` when explicit truncation is intended,
`{p:,}` on `Float` → `{p:,.2}`, and `{s:20.8}` → `{s:20}` for padding. Keep the checker
suggestion for Float-to-Int conditional on the script's intent because the conversion can
panic out of range. Test each diagnostic span and fix with rite's §8 gate, including
hex extrema, signed zero, midpoint rounding, grouping after carry and brace-heavy
expressions. Dynamic width, custom fill, locale formats and a general printf grammar can be
evaluated once the first-try corpus demonstrates demand. [Correctness gate](../../PLAN.md#8-correctness)
