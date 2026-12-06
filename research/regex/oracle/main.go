// Command oracle reads JSON lines {"p": pattern, "t": text} on stdin and writes what Go's
// regexp finds for each, as JSON lines: every match with its groups (FindAllStringSubmatchIndex),
// Split(t, -1), ReplaceAllLiteralString(t, "<>") and, when the pattern has groups,
// ReplaceAllString(t, "<${1}>"). A pattern Go rejects gives {"e": message}.
// rite checks its engine against these answers (src/regex/fixture.zig, scripts/regex_fuzz.sh).
package main

import (
	"bufio"
	"encoding/json"
	"os"
	"regexp"
)

type in struct {
	P string `json:"p"`
	T string `json:"t"`
}

type out struct {
	P string   `json:"p"`
	T string   `json:"t"`
	E string   `json:"e,omitempty"`
	M [][]int  `json:"m"`
	S []string `json:"s"`
	R string   `json:"r"`
	X *string  `json:"x,omitempty"`
}

func main() {
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	for sc.Scan() {
		var c in
		if err := json.Unmarshal(sc.Bytes(), &c); err != nil {
			panic(err)
		}
		o := out{P: c.P, T: c.T}
		re, err := regexp.Compile(c.P)
		if err != nil {
			o.E = err.Error()
		} else {
			o.M = re.FindAllStringSubmatchIndex(c.T, -1)
			if o.M == nil {
				o.M = [][]int{}
			}
			o.S = re.Split(c.T, -1)
			if o.S == nil {
				o.S = []string{}
			}
			o.R = re.ReplaceAllLiteralString(c.T, "<>")
			if re.NumSubexp() > 0 {
				x := re.ReplaceAllString(c.T, "<${1}>")
				o.X = &x
			}
		}
		if err := enc.Encode(o); err != nil {
			panic(err)
		}
	}
	if err := sc.Err(); err != nil {
		panic(err)
	}
}
