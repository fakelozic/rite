#!/usr/bin/env bash
# Size budgets, so growth is a visible decision and never an accident (rule 34: "tiny enough to
# throw it anywhere"; an AI must be able to read the whole spec in context).
#   - the stripped release binary (check.sh builds zig-out/bin/rite with ReleaseSafe first)
#   - `rite spec`, in bytes; tokens are estimated as bytes / 4
# Over budget fails the gate. To grow on purpose, raise the budget here in the same commit and
# say why in the commit message.
set -u
cd "$(dirname "$0")/.."
bin_budget=2080000   # 2026-12-06: 1,889,256 bytes (+10%) with the docs built in compressed; was 2,682,600
spec_budget=32000    # 2026-12-06: 28,997 bytes (~7,250 tokens); PLAN §2 aims for ~3,000 tokens
rite=${RITE_BIN:-./zig-out/bin/rite}
fail=0

mkdir -p .zig-cache/size
objcopy --strip-all "$rite" .zig-cache/size/rite-stripped || { echo "FAIL size: strip failed"; exit 1; }
bin=$(stat -c%s .zig-cache/size/rite-stripped)
rm -f .zig-cache/size/rite-stripped
spec=$("$rite" spec | wc -c)

echo "size: binary $bin bytes stripped (budget $bin_budget)"
echo "size: rite spec $spec bytes, ~$((spec / 4)) tokens (budget $spec_budget bytes; PLAN target ~3,000 tokens)"
if ((bin > bin_budget)); then echo "FAIL size: binary is $((bin - bin_budget)) bytes over budget"; fail=1; fi
if ((spec > spec_budget)); then echo "FAIL size: rite spec is $((spec - spec_budget)) bytes over budget"; fail=1; fi
((fail == 0)) || exit 1
echo "ok size budgets"
