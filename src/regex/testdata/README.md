# Regex test tables

Each line is a JSON object: a pattern `p`, a text `t`, and what Go's `regexp` (go1.27.4) gives
for them: `m` every match with its groups as byte offsets (`FindAllStringSubmatchIndex`, -1 for a
group that took no part), `s` `Split(t, -1)`, `r` `ReplaceAllLiteralString(t, "<>")`, `x`
`ReplaceAllString(t, "<${1}>")` when the pattern has groups (rite's template for it is
`<$<1>>`), or `e` when Go rejects the pattern.
`src/regex/fixture_test.zig` checks rite against every line. Rebuild both with
`bash scripts/regex_fixtures.sh` (uses the local Go; downloads nothing).

| File | Patterns and texts from | License |
| --- | --- | --- |
| `rite.in.jsonl`, `rite.jsonl` | rite's own cases | MPL-2.0, like rite |
| `go_find.jsonl` | the `findTests` table of `src/regexp/find_test.go` in go1.27.4 (the Go source tree shipped with that release), read with `go/parser` | BSD-3-Clause, The Go Authors: see [LICENSE-go](LICENSE-go) |

rite departs from Go in a few documented places, so these tables leave them out and
`src/regex/regex_test.zig` tests them on their own: `(?i)` folds ASCII letters only (Go folds
all of Unicode), splitting an empty text gives one empty field for every pattern, and rite
refuses some patterns Go accepts (`^*`, `a{,3}`, `(?<name>...)`, a lone `{`).
