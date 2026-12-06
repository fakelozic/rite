"""Python's `re` answers for common syntax, in the oracle's JSON-lines format (matches only):
    python3 -I research/regex/compare_py.py OUT.jsonl
then `regex-check OUT.jsonl` compares rite's engine with them (bench and docs: README.md).

Each case is a pattern both engines accept, on a few texts. Offsets are converted from Python's
code points to UTF-8 bytes. A pattern Python rejects is written with `e`. The cases where the two
are expected to differ are marked with a reason and listed by `--expected`.
"""
import json
import re
import sys

# (pattern, texts, why they differ or None)
CASES = [
    (r"abc", ["xabcabc", "ab"], None),
    (r"a|ab", ["ab"], None),
    (r"ab|a", ["ab"], None),
    (r"(a|ab)(c|bcd)", ["abcd"], None),
    (r"a*", ["baaac", ""], "an empty match right after a match: Python 3.7+ keeps it, Go and rite skip it"),
    (r"a*?", ["aa"], "after an empty match Python searches the same place again for a longer one; Go and rite move on"),
    (r"a+?b", ["aaab"], None),
    (r"<.+?>", ["<a><b>"], None),
    (r"<.+>", ["<a><b>"], None),
    (r"x{2,3}", ["xxxxxxx"], None),
    (r"x{2,}?", ["xxxx"], None),
    (r"x{0}y", ["xy"], None),
    (r"\d+", ["a12b345", "٣"], "`\\d` on non-ASCII digits: Python takes `٣`, rite is ASCII"),
    (r"\w+", ["héllo wörld", "a_b9"], "`\\w` on `é`: Python takes Unicode letters, rite is ASCII"),
    (r"\s+", ["a \t\nb", "a b"], "`\\s` on U+00A0: Python takes Unicode spaces, rite is ASCII"),
    (r"\s", ["a\vb"], "`\\s` and `\\v`: Python takes it, Go and rite don't"),
    (r"[a-c]+", ["xabcx"], None),
    (r"[^a-c]+", ["abxyzc"], None),
    (r"[\d.]+", ["v1.25 ok"], None),
    (r"[\w-]+", ["a-b c_d"], None),
    (r"\bis\b", ["this is it"], None),
    (r"\Bis", ["this is"], None),
    (r"^a", ["a\na"], None),
    (r"a$", ["a\na", "a\n"], "`$` before a final `\\n`: Python matches there, Go and rite only at the very end"),
    (r"(?m)^\w+", ["one\ntwo\r\nthree"], None),
    (r"(?m)\w+$", ["one\ntwo"], None),
    (r"(?m)a\r?$", ["a\r\na"], None),
    (r"\Aab", ["abab"], None),
    (r"ab\Z", ["abab"], "`\\Z`: rite refuses it (write `\\z`)"),
    (r"(?i)hello", ["HeLLo"], None),
    (r"(?i)straße", ["STRASSE", "STRAßE"], None),
    (r"(?i)é", ["É"], "`(?i)` on non-ASCII letters: Python folds them, rite is ASCII"),
    (r"(?s)a.b", ["a\nb"], None),
    (r"a.b", ["a\nb", "aéb"], None),
    (r"(\w+)@(\w+)\.com", ["x joe@mail.com y"], None),
    (r"(?P<k>\w+)=(?P<v>\w*)", ["a=1 b="], None),
    (r"(a)|(b)", ["b"], None),
    (r"(a)?b", ["b"], None),
    (r"(a*)+", ["b"], "an empty group in a nullable loop: Go and rite report the group as unset"),
    (r"(a|b)*c", ["abac"], None),
    (r"(?:ab)+", ["ababx"], None),
    (r"\$\d+\.\d{2}", ["cost $12.50"], None),
    (r"\x41\x{42}", ["AB"], "`\\x{42}`: Python doesn't know it"),
    (r"[[:alpha:]]+", ["ab1"], "POSIX classes: Python reads `[[:alpha:]]` as a set of `[:alph`"),
    (r"\p{L}", ["a"], "`\\p{L}`: Python's `re` doesn't have it; rite refuses it"),
    (r"é+", ["ééx", "e"], None),
    (r"[^a]", ["é"], None),
    (r"\.", ["a.b"], None),
    (r"a{,2}", ["aaa"], "`{,n}`: Python reads it as `{0,n}`, Go as literal text; rite refuses it"),
    (r"(?=a)", ["a"], "lookahead: rite refuses it"),
    (r"(a)\1", ["aa"], "backreference: rite refuses it"),
    (r"\d{3}-\d{4}", ["call 555-1234 now"], None),
    (r"^\s*#", ["  # c", "x # c"], None),
    (r"[A-Z][a-z]+", ["Hello World"], None),
    (r"\d+(?:\.\d+)?", ["1 2.5 3."], None),
    (r"(\d+)-(\d+)", ["10-20, 30-40"], None),
    (r",\s*", ["a, b,c"], None),
    (r"", ["ab"], None),
    (r"x*", ["axxb"], "an empty match right after a match: Python 3.7+ keeps it, Go and rite skip it"),
]


def byte_offsets(text):
    """Code point index -> UTF-8 byte offset."""
    out, n = [], 0
    for ch in text:
        out.append(n)
        n += len(ch.encode())
    out.append(n)
    return out


def answer(pat, text):
    try:
        r = re.compile(pat)
    except re.error as e:
        return {"p": pat, "t": text, "e": str(e)}
    b = byte_offsets(text)
    rows = []
    for m in r.finditer(text):
        row = []
        for g in range(r.groups + 1):
            s, e = m.span(g)
            row += [-1, -1] if s < 0 else [b[s], b[e]]
        rows.append(row)
    return {"p": pat, "t": text, "m": rows}


def main():
    if sys.argv[1] == "--expected":
        for pat, _, why in CASES:
            if why:
                print(f"{pat}: {why}")
        return
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        for pat, texts, _ in CASES:
            for t in texts:
                f.write(json.dumps(answer(pat, t), ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
