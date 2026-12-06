#!/usr/bin/env bash
# Peak-memory budgets for big library calls (research/memory/README.md, "Built"): reading a
# 50 MB file, decoding and encoding 50 MB of JSON, 300,000 records round trip, a 1M-key map,
# and small calls repeated 10,000 times. Each program runs once under a 1.5 GB address-space cap
# (`prlimit --as`; the interpreter's 1 GiB thread stack counts against it), with RITE_LEAKCHECK=1,
# and must print what it should and stay under its peak RSS budget (GNU time %M).
# Budgets are for the ReleaseSafe build check.sh makes (what rite ships). It needs ~10 MiB more
# than ReleaseFast on the API reply: std's safety lock makes every list box 40 bytes (a 64-byte
# slot) instead of 32. The numbers in the comments are 2026-12-06, ReleaseSafe: before -> after.
# The inputs (~165 MB, scripts/memory_inputs.py) are made in .zig-cache and deleted at the end,
# unless KEEP_INPUTS=1. RITE_BIN picks another binary.
set -u
cd "$(dirname "$0")/.."
rite=${RITE_BIN:-$PWD/zig-out/bin/rite}
d=.zig-cache/memory-test
in=$d/in
mkdir -p "$d"
python3 scripts/memory_inputs.py "$in" || { echo "FAIL memory: making the inputs failed"; exit 1; }
cleanup() { [[ ${KEEP_INPUTS:-0} == 1 ]] || rm -rf "$in"; }
trap cleanup EXIT
export RITE_LEAKCHECK=1
ulimit -c 0
pass=0; fail=0

# case NAME BUDGET_MIB WANT_OUTPUT INPUT  (program on stdin)
case_() {
  local name=$1 mib=$2 want=$3 input=$4 out code kb t
  cat > "$d/$name.rite"
  out=$(/usr/bin/time -f "%M %e" -o "$d/$name.time" prlimit --core=0 --as="${MEM_AS:-1500000000}" -- \
    timeout 120 "$rite" run "$d/$name.rite" "$in/$input" 2>"$d/$name.err" | tr '\n' ' ')
  code=${PIPESTATUS[0]}
  read -r kb t < <(tail -1 "$d/$name.time")
  printf 'memory: %-15s %7.1f MiB (budget %d MiB) %6s s\n' "$name" "$(awk -v k="$kb" 'BEGIN{print k/1024}')" "$mib" "$t"
  if [[ $code != 0 || ${out% } != "$want" ]]; then
    echo "FAIL memory $name: exit $code, output [${out:0:200}], want [$want]: $(head -c 300 "$d/$name.err")"; fail=$((fail+1)); return
  fi
  if ((kb > mib * 1024)); then echo "FAIL memory $name: peak $((kb / 1024)) MiB, budget $mib MiB"; fail=$((fail+1)); return; fi
  pass=$((pass+1))
}

# fs.read: one buffer the size of the file becomes the Str (121.6 -> 50.1 MiB)
case_ read 53 50000039 api.json <<'EOF'
use env, fs
fn main()! {
    print(fs.read(env.args()[0])?.len())
}
EOF

# typed decode of a 50 MB API reply (250.5 -> 199.7 MiB; ReleaseFast 240.1 -> 189.4, under the
# research's 200 MiB budget for it)
cat > "$d/reply.part" <<'EOF'
use env, fs, json
struct Row {
    id: Int
    name: Str
    ok: Bool
    values: List[Float]
}
struct Reply {
    items: List[Row]
}
EOF
case_ api 210 332190 api.json < <(cat "$d/reply.part" - <<'EOF'
fn main()! {
    let reply: Reply = json.decode(fs.read(env.args()[0])?)?
    print(reply.items.len())
}
EOF
)

# the same shape, every name escaped: escapes decode into one reused buffer, not a new one each
# (258.5 -> 155.6 MiB)
case_ escapes 170 "266549 37" escapes.json < <(cat "$d/reply.part" - <<'EOF'
fn main()! {
    let reply: Reply = json.decode(fs.read(env.args()[0])?)?
    print(reply.items.len())
    print(reply.items[0].name.len())
}
EOF
)

# json.encode of a 50 MB string: the output buffer becomes the Str, no arena growth, no copy
# (205.2 -> 101.1 MiB; the floor is input + output, 101 MiB)
case_ encode 110 53321944 api.json <<'EOF'
use env, fs, json
fn main()! {
    print(json.encode(fs.read(env.args()[0])?)?.len())
}
EOF

# 300,000 records: decode, keep, encode (574.2 -> 208.1 MiB; decode only: 482.7 -> 208.1)
cat > "$d/rec.part" <<'EOF'
use env, fs, json
struct Rec {
    id: Int
    name: Str
    score: Float
    ok: Bool
    tags: List[Str]
    meta: Map[Str, Float]
    opt: Int?
    kids: List[Rec]
}
EOF
case_ records 230 "300000 38082705" records.json < <(cat "$d/rec.part" - <<'EOF'
fn main()! {
    let recs: List[Rec] = json.decode(fs.read(env.args()[0])?)?
    var t = 0.0
    for r in recs {
        t += r.score
    }
    print(recs.len())
    print(json.encode(recs)?.len())
}
EOF
)
case_ records-decode 230 300000 records.json < <(cat "$d/rec.part" - <<'EOF'
fn main()! {
    let recs: List[Rec] = json.decode(fs.read(env.args()[0])?)?
    print(recs.len())
}
EOF
)

# 1,000,000 keys: the map itself refuses a duplicate key, no second set of every key
# (191.6 -> 155.9 MiB)
case_ keys 170 "1000000 19888891" keys.json <<'EOF'
use env, fs, json
fn main()! {
    let m: Map[Str, Int] = json.decode(fs.read(env.args()[0])?)?
    print(m.len())
    print(json.encode(m)?.len())
}
EOF

# small calls: startup-sized (2.5 MiB), and 10,000 round trips stay flat
case_ tiny 6 1 tiny.json < <(cat "$d/reply.part" - <<'EOF'
fn main()! {
    let reply: Reply = json.decode(fs.read(env.args()[0])?)?
    print(reply.items.len())
}
EOF
)
case_ tiny-records 6 "1 104" tiny-records.json < <(cat "$d/rec.part" - <<'EOF'
fn main()! {
    let recs: List[Rec] = json.decode(fs.read(env.args()[0])?)?
    print(recs.len())
    print(json.encode(recs)?.len())
}
EOF
)
case_ repeat 8 600000 tiny.json < <(cat "$d/reply.part" - <<'EOF'
fn main()! {
    let input = fs.read(env.args()[0])?
    var total = 0
    for i in 0..10000 {
        let reply: Reply = json.decode(input)?
        total += json.encode(reply)?.len()
    }
    print(total)
}
EOF
)

echo "memory: $pass passed, $fail failed"
((fail == 0)) || exit 1
