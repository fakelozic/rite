#!/usr/bin/env python3
# Make N random regex cases as JSON lines {"p": pattern, "t": text} for scripts/regex_fuzz.sh.
#   structured (default): patterns from the syntax rite supports (alternation, groups, named
#     groups, flags, classes, Perl classes, anchors, every repeat form, negated POSIX classes
#     under (?i), U+FFFD), texts over a small alphabet with UTF-8, U+FFFD and CRLF in it, so
#     matches are frequent and edge cases common (regex-check also runs every case on texts
#     with bad UTF-8 bytes, fast paths on and off: fixture.zig `fastPathsAgree`);
#   --any: patterns of random characters from the pattern alphabet (`(`, `[`, `\`, `{`, `[:`,
#     `:]`, ...), to fuzz the parser.
# Usage: regex_fuzz_gen.py N SEED [--any]
import json, random, sys

N, seed = int(sys.argv[1]), int(sys.argv[2])
anymode = len(sys.argv) > 3 and sys.argv[3] == "--any"
R = random.Random(seed)
TEXT = ["a", "a", "b", "b", "c", " ", "\n", "\r", "1", "é", "日", "_", "A", "B", ":", "[", "\ufffd"]
LIT = ["a", "b", "c", "a", "b", "é", " ", "\\n", "\\.", "A", "1", "日", "\\x41", "\\x{e9}", "\\x{fffd}", "\\x{10ffff}"]
CLS = ["[ab]", "[^a]", "[a-c]", "[^\\n]", "[\\d]", "[\\w ]", "[[:alpha:]]", "[é-ë]", "[]a]", "[a-]", "[^ab\\s]",
       "[[:^lower:]]", "[[:^upper:]b]", "[^[:^alpha:]]", "[[:]]", "[[:]", "[^\\x00-\\x{10FFFF}]", "[\\D]", "[^\\W]"]
PERL = ["\\d", "\\w", "\\s", "\\D", "\\W", "\\S", "."]
ASSERT = ["^", "$", "\\b", "\\B", "\\A", "\\z"]
names = 0

def atom(d):
    global names
    r = R.random()
    if d > 3 or r < 0.35: return R.choice(LIT)
    if r < 0.5: return R.choice(CLS)
    if r < 0.6: return R.choice(PERL)
    if r < 0.68: return R.choice(ASSERT)
    k = R.random()
    if k < 0.35: return "(" + alt(d + 1) + ")"
    if k < 0.65: return "(?:" + alt(d + 1) + ")"
    if k < 0.75:
        names += 1
        return "(?P<n%d>" % names + alt(d + 1) + ")"
    return "(?" + R.choice(["i", "m", "s", "is", "-i", "i-s"]) + ":" + alt(d + 1) + ")"

def rep(d):
    a = atom(d)
    if a in ASSERT or R.random() < 0.6: return a
    q = R.choice(["*", "+", "?", "{2}", "{0,2}", "{1,}", "{0}", "{1,3}"])
    if R.random() < 0.3: q += "?"
    return a + q

def concat(d):
    s = "".join(rep(d) for _ in range(R.randrange(0, 4)))
    if R.random() < 0.05: s = "(?" + R.choice(["i", "m", "s"]) + ")" + s
    return s

def alt(d):
    return "|".join(concat(d) for _ in range(1 if R.random() < 0.7 else R.randrange(2, 4)))

ANY = list("()[]{}|*+?.^$\\-:,<>=!PabcÉ019dswbBAzZxnpQkg ") + ["(?", "(?:", "(?P<", "[:alpha:]", "\\x{", "{2,", "é",
       "[:]", ":]", "[[:", "[:^", "\\x{fffd}", "[:lower:]"]
for _ in range(N):
    names = 0
    if anymode:
        p = "".join(R.choice(ANY) for _ in range(R.randrange(0, 12)))
    else:
        p = alt(0)
    t = "".join(R.choice(TEXT) for _ in range(R.randrange(0, 14)))
    print(json.dumps({"p": p, "t": t}, ensure_ascii=False))
