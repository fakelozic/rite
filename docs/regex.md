# Regular expressions

`use regex` brings in regular expressions with the syntax of Go and RE2. Matching never
backtracks: the time a search takes grows in step with the text, whatever the pattern, and every
call has a work budget (see [Limits](#limits)), so a pattern written by an agent can't hang a
script. In return there are no lookarounds and no backreferences; each is refused with a rewrite.

```rite
use regex

fn main()! {
    let re = regex.compile("(?P<key>\\w+)=(?P<value>[^ ]*)")?
    for m in re.find_all("host=example.org port=8080 debug=")? {
        print("{m.named("key") ?? ""}: {m.named("value") ?? ""}")
    }
}
```

## Writing a pattern in a rite string

A pattern is an ordinary `Str`, so two characters are written twice:

- `\` as `\\`: `"\\d+"` is the pattern `\d+`; `"\\\\"` matches one backslash.
- `{` and `}` as `{{` and `}}`: `"[0-9]{{4}}"` is the pattern `[0-9]{4}`. A single `{...}` puts
  a value in, so `"[0-9]{4}"` would be `[0-9]4`; `rite check` refuses that (E284).

When the pattern is a literal, `rite check` compiles it before the program runs and reports a bad
one at its exact characters (E282). A pattern built at run time is checked by `regex.compile`,
which fails with kind `invalid`. `regex.escape(text)` gives a pattern that matches exactly `text`.

## Functions

| Call | Gives | What it does |
| --- | --- | --- |
| `regex.compile(pattern)` | `regex.Pattern!` | checks and compiles a pattern; kind `invalid` with the byte and the fix |
| `regex.escape(text)` | `Str` | `text` with a `\` before each of `\.+*?()\|[]{}^$` |
| `re.is_match(text)` | `Bool!` | is there a match anywhere |
| `re.find(text)` | `regex.Match?!` | the first match, or `none` |
| `re.find_all(text)` | `List[regex.Match]!` | every match, left to right, none overlapping |
| `re.replace(text, with)` | `Str!` | every match replaced by `with`, taken literally |
| `re.replace_expand(text, template)` | `Str!` | every match replaced by `template`, with groups put in |
| `re.split(text)` | `List[Str]!` | the parts between the matches |

Every search can fail with kind `limit` when it goes over its work budget, so each one is
handled like any other call that can fail (`?`, `??` or `match`).

A `regex.Pattern` has one field, `source`, the pattern's text. A `regex.Match` has `start` and
`end` (byte offsets into the text, `end` not included) and `text`, the matched text. A
`regex.Span` has `start` and `end`.

| Call | Gives | What it does |
| --- | --- | --- |
| `m.group(i)` | `Str?` | the text of group `i` (`0` is the whole match); `none` when the group took no part |
| `m.named(name)` | `Str?` | the text of the group named `name` (`(?P<name>...)`) |
| `m.span(i)` | `regex.Span?` | the byte offsets of group `i` |

A group the pattern doesn't have (`m.group(3)` of a pattern with two groups, or a name it doesn't
have) is a bug in the program and stops it with exit 2, not an empty answer. A group that took no
part is `none`; a group that matched empty text is `""`:

```rite
use regex

fn main()! {
    let re = regex.compile("(\\w+)=(\\d*)|(-)")?
    if let m = re.find("port=")? {
        print(m.group(2) == none)
        print(m.group(2) ?? "unset")
        print(m.group(3) == none)
    }
}
```

The `regex` values are made only by the library: they can be read, printed, compared and passed
around, but not built with `{ ... }` or changed (E283). `==` compares what a value shows: two
matches are equal when their `start`, `end` and `text` are, whatever pattern or text they came
from.

## Which match

When several matches could start at the same place, the first alternative and the greediest repeat
win (leftmost-first, as in Go, Python and JavaScript; not the longest match as in POSIX `grep`).
`*?`, `+?` and `??` prefer fewer.

```rite
use regex

fn main()! {
    print(regex.compile("a|ab")?.find_all("ab")?)
    print(regex.compile("<.+>")?.find_all("<a><b>")?)
    print(regex.compile("<.+?>")?.find_all("<a><b>")?)
}
```

`find_all`, `replace` and `split` walk the matches as Go does. After an empty match the walk moves
on one character, and an empty match right where the previous match ended is skipped:

```rite
use regex

fn main()! {
    let re = regex.compile("x*")?
    print(re.replace("abc", "-")?)
    print(re.replace("axxb", "-")?)
    print(regex.compile(",")?.split("a,b,,c,")?)
    print(regex.compile("\\s+")?.split("  two words ")?)
}
```

`split` gives the parts between the matches. An empty match at the very start or end of the text
adds no part; a match that takes characters there adds an empty one (`"a,b,"` split on `,` ends
with `""`). Splitting the empty text gives `[""]`.

## Replacing

`replace` puts `with` in literally: a `$` is just a `$`. `replace_expand` reads a template:

| In the template | Gives |
| --- | --- |
| `$<1>` | the text of group 1 (`$<0>` is the whole match) |
| `$<name>` | the text of the group named `name` |
| `$$` | one `$` |

A group that took no part gives `""`. Any other `$` is an error (kind `invalid`): Python's `\1`
and Go's `$1` and `${1}` are refused, because in a rite string `{1}` puts the value `1` in, and
`$1x` could mean group 1 then `x` or a group named `1x`.

```rite
use regex

fn main()! {
    let date = regex.compile("(?P<y>\\d{{4}})-(?P<m>\\d{{2}})-(?P<d>\\d{{2}})")?
    print(date.replace_expand("due 2026-12-06", "$<d>/$<m>/$<y>")?)
    print(regex.compile("\\d+")?.replace("costs 40", "$$")?)
}
```

## Syntax

| Pattern | Matches |
| --- | --- |
| `.` | any character but `\n` (with `(?s)` also `\n`) |
| `[abc]`, `[^abc]`, `[a-z]` | one character from (or not from) the set |
| `[[:alpha:]]`, `[[:^digit:]]` | ASCII classes: `alnum alpha ascii blank cntrl digit graph lower print punct space upper word xdigit` |
| `\d` `\s` `\w` | ASCII digit, space (`\t \n \f \r` and space), word character (`[0-9A-Za-z_]`) |
| `\D` `\S` `\W` | not those |
| `\n` `\t` `\r` `\f` `\v` `\a` `\x41` `\x{1F600}` | that character |
| `\.` and any punctuation after `\` | that character |
| `x*` `x+` `x?` `x{n}` `x{n,}` `x{n,m}` | repeats, greedy; add `?` for fewest first |
| `xy`, `x\|y` | one then the other; either |
| `(x)`, `(?P<name>x)`, `(?:x)` | a group, a named group, a group that captures nothing |
| `^` `$` | start and end of the text (with `(?m)` of each line) |
| `\A` `\z` | start and end of the text, always |
| `\b` `\B` | at, not at, an ASCII word boundary |
| `(?i)` `(?m)` `(?s)`, `(?i:x)`, `(?-i)` | flags: ASCII case folding, multi-line, `.` takes `\n` |

Text is UTF-8: `.` and `[^a]` take one whole character, and offsets are bytes. Classes and `(?i)`
are ASCII only: `\w` doesn't take `é`, and `(?i)é` doesn't match `É`. In multi-line mode `$` is
before `\n`, so with Windows line ends (`\r\n`) write `\r?$`.

Not supported, each with the rewrite its error gives:

| Pattern | Instead |
| --- | --- |
| lookahead `(?=x)`, `(?!x)` | capture and check in rite |
| lookbehind `(?<=x)`, `(?<!x)` | capture the part before and check it in rite |
| backreference `\1`, `(?P=name)` | capture both and compare: `m.group(1) == m.group(2)` |
| `(?<name>x)` | `(?P<name>x)` |
| possessive `x*+`, atomic `(?>x)` | not needed: matching never backtracks |
| `\p{L}`, `\Z`, `\Q...\E`, `(?x)`, `(?U)` | written out by hand; `\z` for the end |
| `x**`, `{,n}`, `^*` | one repeat of a group: `(?:x*)+`; `{0,n}`; drop the repeat |

## Limits

These keep a pattern's memory and time bounded; each is checked when the pattern is compiled, and
an error names it.

| Limit | Value |
| --- | --- |
| pattern length | 32 KiB |
| nesting of groups and repeats | 64 |
| capture groups | 32 |
| a repeat count (`{n,m}`) | 1000 |
| compiled size (repeats expanded) | 4096 instructions |
| character ranges, all classes of the pattern together | 16,384 |

Every call that searches (`is_match`, `find`, and the walks `find_all`, `replace`,
`replace_expand` and `split`) has a work budget. One search is linear by construction, but how
much work each byte costs grows with the pattern: `.{1000}.{1000}.{1000}z` keeps thousands of
searches going at once. A walk runs a search from each match on, and with a pattern such as `a.*z|a` each of
those can read the rest of the text again. The budget, in steps (each step is one instruction of
the compiled pattern visited at one place in the text, or a copy of 32 group offsets):

- `min(8 × (instructions + 1), 2048)` per byte of text, plus 4,194,304 for any text,
- and never more than 2^30 (about 1.07 billion) or 512 per byte of text, whichever is more (512
  per byte is more from 2 MiB on).

A search costs the same per byte on a text of any size, so one within 512 steps per byte (and
within its pattern's own rate) gets its answer on any text, a 100 MB log included. A call takes
at most about 10 µs per byte and 4 to 6 seconds in all on texts up to 2 MiB, and at most about
3 µs per byte on bigger ones (about 5 minutes for 100 MB), whatever the pattern. Ordinary
patterns use 0.1 to 10 steps per byte, and patterns with long bounded repeats more
(`[^Q]{1,40}Q` about 110, a 300-word alternation of whole words about 240), under the budget at
any size. A big pattern that keeps hundreds of searches going at once (`[a-z]{500}Z`, about 1,000
steps per byte) works on a few MB but not on more. Past the budget the call fails with kind
`limit`, saying how much work it did and how to make the pattern cheaper. Split a very big text
into lines or parts first.

Text a match must hold makes a search fast. When every match starts with known bytes (`ERROR`,
`level=(WARN|ERROR)`, `(?i)warn`, `\d{4}-\d{2}`, even after a fixed-width part like a date), the
search jumps to them with vector instructions instead of reading every byte; when a match must
hold a word after a part whose length varies a lot (`id=[^\n]*expired`), a text without that
word is rejected in one scan, and a line without it is skipped. A pattern that is only such
bytes, or an alternation of them, never runs the full matcher. Where a match may start, a small
automaton (at most 256 states in about 56 KB, built as it goes) reads the text once to say
whether one does and where it ends, and the groups are then filled in inside that match alone.
It hands over to the full matcher on bytes above ASCII, on `\b`, `$` or a `^` after the first
character, and once it has read four times the text in one call. This changes speed, never
answers, and all of it counts toward the budget (a step per 16 bytes scanned, per 2 bytes read
by the automaton).

Results are bounded too: `find_all` and `split` stop with kind `limit` when the values they give
back would take more than 1 GiB (a match is about 220 bytes plus its text, and 8 to 16 bytes
more per group; a part about 50 bytes plus its text), and `replace` and `replace_expand` when they would make more
than 1 GiB of text.

Compiled patterns are kept by their text (the last 64, at most 4 MiB of them), so compiling the
same pattern in a loop is cheap. The memory a search needs while it runs is shared by all
patterns: at most about 4 MB for the biggest pattern with 32 groups, given back after the call.

## Coming from Python's `re`

| Python | rite |
| --- | --- |
| `re.compile(p)` | `regex.compile(p)?` |
| `r"\d+"` | `"\\d+"` (rite has no raw strings yet) |
| `re.search(p, s)` | `re.find(s)?` |
| `re.match(p, s)` | `re.find(s)?` with a pattern starting `^` (or `\A`) |
| `re.fullmatch(p, s)` | a pattern `^(?:...)$`, then `re.is_match(s)?` |
| `re.findall(p, s)` | `re.find_all(s)?`, then `m.text` or `m.group(1)` |
| `re.finditer(p, s)` | `for m in re.find_all(s)? { ... }` |
| `re.sub(p, r"\1", s)` | `re.replace_expand(s, "$<1>")?` |
| `re.sub(p, "x", s)` | `re.replace(s, "x")?` |
| `re.split(p, s)` | `re.split(s)?` (groups are not added to the parts) |
| `re.escape(s)` | `regex.escape(s)` |
| `m.group(1)` | `m.group(1)` (a `Str?`) |
| `m.groupdict()["name"]` | `m.named("name")` |
| `m.start()`, `m.end()`, `m.span(1)` | `m.start`, `m.end`, `m.span(1)` |
| `(?P<name>...)` | the same |
| `re.IGNORECASE` | `(?i)` at the start of the pattern (ASCII only) |

Python's `\d`, `\w` and `\s` take any Unicode digit, letter or space, and its `$` also matches
before a final `\n`; rite's are ASCII and `$` is the very end (use `\n?$` or `(?m)`).
