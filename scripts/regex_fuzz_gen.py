#!/usr/bin/env python3
# Make N random regex cases as JSON lines {"p": pattern, "t": text} for scripts/regex_fuzz.sh.
#   structured (default): patterns from the syntax rite supports (alternation, groups, named
#     groups, flags, classes, Perl classes, anchors, every repeat form, negated POSIX classes
#     under (?i), U+FFFD), texts over a small alphabet with UTF-8, U+FFFD, tabs and CRLF in it,
#     so matches are frequent and edge cases common (regex-check also runs every case on texts
#     with bad UTF-8 bytes, fast paths on and off: fixture.zig `fastPathsAgree`);
#   --any: patterns of random characters from the pattern alphabet (`(`, `[`, `\`, `{`, `[:`,
#     `:]`, ...), to fuzz the parser;
#   --lit: patterns made of literal words, the shapes the prefilters read (src/regex/filter.zig):
#     words, alternations of words, (?i) words, fixed repeats and classes, a word after `.*` or
#     `[^\n]*`, groups and assertions around them; texts made of the same words.
# Most texts are short (edge cases); one in five is long (`text_len`: 30-200 characters, about
# 40-450 bytes), so the prefilters' vector loops, which only run while two 32-byte vectors fit,
# see matches too, not only the scalar tail.
# Usage: regex_fuzz_gen.py N SEED [--any|--lit]
import json, random, sys

N, seed = int(sys.argv[1]), int(sys.argv[2])
anymode = len(sys.argv) > 3 and sys.argv[3] == "--any"
litmode = len(sys.argv) > 3 and sys.argv[3] == "--lit"
R = random.Random(seed)
TEXT = ["a", "a", "b", "b", "c", " ", "\t", "\n", "\r", "1", "é", "日", "_", "A", "B", ":", "[", "\ufffd"]
LIT = ["a", "b", "c", "a", "b", "é", " ", "\\n", "\\.", "A", "1", "日", "\\x41", "\\x{e9}", "\\x{fffd}", "\\x{10ffff}"]
CLS = ["[ab]", "[^a]", "[a-c]", "[^\\n]", "[\\d]", "[\\w ]", "[[:alpha:]]", "[é-ë]", "[]a]", "[a-]", "[^ab\\s]",
       "[[:^lower:]]", "[[:^upper:]b]", "[^[:^alpha:]]", "[[:]]", "[[:]", "[^\\x00-\\x{10FFFF}]", "[\\D]", "[^\\W]",
       # a space and a control byte: sorts like a folded letter pair ({c, 0x20}) but isn't one
       "[ \\t]", "[\\t ]", "[\\n ]", "[[:blank:]]", "[\\r ]"]
PERL = ["\\d", "\\w", "\\s", "\\D", "\\W", "\\S", "."]
ASSERT = ["^", "$", "\\b", "\\B", "\\A", "\\z"]
names = 0

def text_len():
    return R.randrange(30, 200) if R.random() < 0.2 else R.randrange(0, 14)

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
WORDS = ["ab", "abc", "ba", "cab", "aab", "bc", "é", "日a", "a1", "12", "\\.", "x"]
TWORDS = ["ab", "abc", "ba", "cab", "aab", "bc", "é", "日a", "a1", "12", "AB", "Ab", "aB", ".", "x", "1-2", "12-3", "\t"]

def word():
    w = R.choice(WORDS)
    return "(?i:" + w + ")" if R.random() < 0.15 else w

def lit_piece(d):
    r = R.random()
    if d > 2 or r < 0.3: return word()
    if r < 0.45: return "|".join(word() for _ in range(R.randrange(2, 5)))
    if r < 0.55: return R.choice(["[ab]", "[a-c]", "\\d", "[0-9]", "[aA]", "[^a]", ".", "[ \\t]", "[\\t ]"]) + R.choice(["", "{2}", "{1,2}", "+", "?"])
    if r < 0.65: return word() + R.choice(["[^\\n]*", ".*", "(?s:.*)", ".*?", "[^\\n]+", " ?"]) + word()
    if r < 0.75: return "(" + lit_piece(d + 1) + ")" + R.choice(["", "?", "{2}", "*"])
    if r < 0.85: return "(?:" + lit_piece(d + 1) + ")" + R.choice(["", "?", "{2}", "+"])
    return R.choice(["^", "$", "\\b", "\\B", "(?m)^", "(?m)$"]) + word()

def lit_pattern():
    p = "".join(lit_piece(0) for _ in range(R.randrange(1, 4)))
    if R.random() < 0.2: p = "(?i)" + p
    if R.random() < 0.2: p = "|".join([p, lit_piece(1)])
    return p

for _ in range(N):
    names = 0
    if litmode:
        p = lit_pattern()
        t = "".join(R.choice(TWORDS + [" ", "\n", "\r\n", "\ufffd"]) for _ in range(text_len()))
        print(json.dumps({"p": p, "t": t}, ensure_ascii=False))
        continue
    if anymode:
        p = "".join(R.choice(ANY) for _ in range(R.randrange(0, 12)))
    else:
        p = alt(0)
    t = "".join(R.choice(TEXT) for _ in range(text_len()))
    print(json.dumps({"p": p, "t": t}, ensure_ascii=False))
