#!/bin/bash
# Stress tests that catch slow or leaky memory handling: each program must finish within its
# time and memory budget (peak RSS), far below what quadratic copying or never freeing would
# need, and print what it should. Also: a value nested millions of levels deep is compared,
# printed and freed without a crash, and deep recursion ends with a panic, not a stack overflow.
set -u
cd "$(dirname "$0")/.."
rite=$PWD/zig-out/bin/rite
d=.zig-cache/stress-test
rm -rf "$d" && mkdir -p "$d"
pass=0; fail=0
# check NAME MAX_SECONDS MAX_MB WANT_EXIT WANT_OUTPUT_START  (program in $d/NAME.rite)
check() {
  local name=$1 secs=$2 mb=$3 want_exit=$4 want=$5 out kb t code
  out=$( { /usr/bin/time -f "%e %M" -o "$d/$name.time" prlimit --core=0 --as=4000000000 timeout 60 "$rite" "$d/$name.rite" 2>"$d/$name.err"; } )
  code=$?
  read -r t kb < "$d/$name.time" 2>/dev/null || { t=999; kb=0; }
  [[ $t == *Command* ]] && read -r t kb < <(tail -1 "$d/$name.time")
  if [[ $code != "$want_exit" ]]; then echo "FAIL stress $name: exit $code, want $want_exit: $(head -c 300 "$d/$name.err")"; fail=$((fail+1)); return; fi
  if [[ $out != "$want"* ]]; then echo "FAIL stress $name: output [${out:0:100}], want [$want...]"; fail=$((fail+1)); return; fi
  if (( kb > mb * 1024 )); then echo "FAIL stress $name: used $((kb/1024)) MB, budget $mb MB"; fail=$((fail+1)); return; fi
  if awk -v t="$t" -v s="$secs" 'BEGIN{exit !(t > s)}'; then echo "FAIL stress $name: took $t s, budget $secs s"; fail=$((fail+1)); return; fi
  pass=$((pass+1))
}

# a string built piece by piece (`+=` and `s = s + x`) grows in place: linear, not quadratic
cat > "$d/strbuild.rite" <<'EOF'
fn main() {
    var s = ""
    var t = ""
    for i in 0..300000 {
        s += "x"
        t = t + "yz"
    }
    print(s.len() + t.len())
}
EOF
check strbuild 5 60 0 900000

# passing a big list to a function shares it instead of copying it
cat > "$d/listpass.rite" <<'EOF'
fn first(xs: List[Int]) -> Int {
    return xs[0]
}
fn main() {
    var xs: List[Int] = []
    for i in 0..100000 {
        xs.push(i)
    }
    var t = 0
    for i in 0..20000 {
        t += first(xs)
    }
    print(t)
}
EOF
check listpass 5 60 0 0

# temporaries in a loop are freed
cat > "$d/temps.rite" <<'EOF'
fn main() {
    var n = 0
    for i in 0..2000000 {
        let s = "item {i} of many"
        let parts = s.split(" ")
        n += parts.len() + s.len()
    }
    print(n)
}
EOF
check temps 15 40 0 46888890

# changing a copy never changes the original, and changing a struct's list in a loop is linear
cat > "$d/cow.rite" <<'EOF'
struct Bag {
    items: List[Int]
    fn add(var self, x: Int) {
        self.items.push(x)
    }
}
fn main() {
    var b = Bag { items: [] }
    for i in 0..200000 {
        b.add(i)
    }
    let snap = b
    b.add(-1)
    var m: Map[Str, List[Int]] = {}
    m["k"] = []
    for i in 0..200000 {
        m["k"].push(i)
    }
    let m2 = m
    m["k"].push(7)
    print("{b.items.len()} {snap.items.len()} {m["k"].len()} {m2["k"].len()}")
}
EOF
check cow 5 80 0 "200001 200000 200001 200000"

# a value nested 2 million levels deep: freed without overflow; comparing it stops cleanly
cat > "$d/deep.rite" <<'EOF'
enum Chain {
    end
    link(next: Chain, v: Int)
}
fn main() {
    var a = Chain.end
    var b = Chain.end
    for i in 0..2000000 {
        a = Chain.link(a, i)
        b = Chain.link(b, i)
    }
    print("built")
    print(a == b)
}
EOF
check deep 20 2000 2 built
grep -q "nested too deeply to compare" "$d/deep.err" || { echo "FAIL stress deep: $(head -c 300 "$d/deep.err")"; fail=$((fail+1)); }

# recursion with no base case: a panic at the depth limit, never a crash
cat > "$d/recurse.rite" <<'EOF'
fn down(n: Int) -> Int {
    return down(n + 1) + 1
}
fn main() {
    print(down(0))
}
EOF
check recurse 5 400 2 ""
grep -q "calls deep" "$d/recurse.err" || { echo "FAIL stress recurse: $(head -c 300 "$d/recurse.err")"; fail=$((fail+1)); }

# many programs started one after another: no memory kept per program
cat > "$d/spawns.rite" <<'EOF'
use proc
fn main()! {
    var n = 0
    for i in 0..400 {
        n += proc.run_line(["echo", "{i}"])?.len()
    }
    print(n)
}
EOF
check spawns 10 30 0 1090

# big output read from many programs: each run's buffers are freed (100 x 8 MB would be 800 MB)
cat > "$d/bigout.rite" <<'EOF'
use proc
fn main()! {
    var n = 0
    for i in 0..100 {
        let r = proc.exec(["sh", "-c", "head -c 4000000 /dev/zero; head -c 4000000 /dev/zero >&2"])?
        n += r.out.len() + r.err.len()
    }
    print(n)
}
EOF
check bigout 10 80 0 800000000

# JSON written and read back: 50k records, linear in time and memory
cat > "$d/json.rite" <<'EOF2'
use json
struct Rec {
    id: Int
    name: Str
    tags: List[Str]
    score: Float?
}
fn main()! {
    var xs: List[Rec] = []
    for i in 0..50000 {
        xs.push(Rec { id: i, name: "user {i}", tags: ["a", "b"], score: none })
    }
    let text = json.encode(xs)?
    let back: List[Rec] = json.decode(text)?
    print("{back.len()} {back[49999].name} {text.len()}")
}
EOF2
check json 5 120 0 "50000 user 49999"

# regex: memory that stays proportional (checkpoint-4 review items 4-6)
# 64 distinct big patterns (32 groups, ~3,900 instructions) are cached as programs only, with one
# shared VM scratch: ~14 MB, not 281 MB (4.3 MB of scratch kept per pattern)
cat > "$d/rxcache.rite" <<'EOF2'
use regex
fn main()! {
    var groups = ""
    for _ in 0..32 {
        groups = groups + "(.)"
    }
    var found = 0
    for i in 0..64 {
        let re = regex.compile(groups + ".{{1000}}.{{1000}}.{{1000}}.{{900}}" + "{i}")?
        if re.find("xxxxxxxxxx")? == none {
            found += 1
        }
    }
    print(found)
}
EOF2
check rxcache 5 40 0 "64"
# find_all: 1M one-byte matches take ~240 MB (364 MB when every match held six fields), and 100k
# matches with 32 groups ~80 MB (246 MB when the groups were a List of Ints)
cat > "$d/rxfindall.rite" <<'EOF2'
use regex
fn main()! {
    var text = "a"
    for text.len() < 1000000 {
        text = text + text
    }
    let ms = regex.compile("a")?.find_all(text[0..1000000])?
    print("{ms.len()} {ms[999999].start}")
}
EOF2
check rxfindall 5 290 0 "1000000 999999"
cat > "$d/rxgroups.rite" <<'EOF2'
use regex
fn main()! {
    var groups = "(a)"
    for _ in 0..31 {
        groups = groups + "(b)?"
    }
    var text = "a"
    for text.len() < 100000 {
        text = text + text
    }
    let ms = regex.compile(groups)?.find_all(text[0..100000])?
    print("{ms.len()} {ms[99999].span(1)} {ms[99999].group(2) == none}")
}
EOF2
check rxgroups 5 120 0 "100000 regex.Span { start: 99999, end: 100000 } true"
# replace: 100 MiB of output peaks at ~105 MB (the output grows in place and becomes the result
# without a copy), not 266 MB
cat > "$d/rxreplace.rite" <<'EOF2'
use regex
fn main()! {
    var text = "a"
    for text.len() < 102400 {
        text = text + text
    }
    var with = "b"
    for with.len() < 1024 {
        with = with + with
    }
    print(regex.compile("a")?.replace(text[0..102400], with)?.len())
}
EOF2
check rxreplace 5 150 0 "104857600"

# a reader that stops early (`| head`) ends the program quietly (141, like SIGPIPE), and a full
# disk is a plain message, not "a bug in rite"
cat > "$d/pipe.rite" <<'EOF2'
fn main() {
    for i in 0..200000 {
        print("line {i}")
    }
}
EOF2
"$rite" "$d/pipe.rite" 2>"$d/pipe.err" | head -1 > /dev/null
codes=("${PIPESTATUS[@]}")
if [[ ${codes[0]} == 141 && ! -s "$d/pipe.err" ]]; then pass=$((pass+1)); else echo "FAIL stress pipe: exit ${codes[0]}: $(head -c 200 "$d/pipe.err")"; fail=$((fail+1)); fi
"$rite" "$d/pipe.rite" > /dev/full 2>"$d/full.err"; code=$?
if [[ $code == 1 ]] && grep -q "no space left" "$d/full.err"; then pass=$((pass+1)); else echo "FAIL stress full: exit $code: $(head -c 200 "$d/full.err")"; fail=$((fail+1)); fi

echo "stress: $pass passed, $fail failed"
((fail == 0))
