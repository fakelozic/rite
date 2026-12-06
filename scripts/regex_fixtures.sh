#!/usr/bin/env bash
# Rebuild the regex test tables in src/regex/testdata/ from Go's regexp (needs `go`; nothing is
# downloaded): rite.jsonl from rite's own cases (rite.in.jsonl), go_find.jsonl from the
# `findTests` table of the local Go's src/regexp/find_test.go. See src/regex/testdata/README.md.
set -euo pipefail
cd "$(dirname "$0")/.."
out=.zig-cache/research/regex
mkdir -p "$out"
export GOCACHE="$PWD/$out/gocache" GOFLAGS=-mod=mod
(cd research/regex/oracle && prlimit --as=3000000000 go build -o "../../../$out/oracle" . && prlimit --as=3000000000 go build -o "../../../$out/gofind" ./gofind)
"$out/oracle" < src/regex/testdata/rite.in.jsonl > src/regex/testdata/rite.jsonl
"$out/gofind" "$(go env GOROOT)/src/regexp/find_test.go" | "$out/oracle" > src/regex/testdata/go_find.jsonl
echo "go $(go env GOVERSION): $(wc -l < src/regex/testdata/rite.jsonl) rite cases, $(wc -l < src/regex/testdata/go_find.jsonl) Go cases"
