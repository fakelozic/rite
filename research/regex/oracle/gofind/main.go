// Command gofind prints the pattern and text of every entry of `findTests` in Go's
// src/regexp/find_test.go (path given as the argument) as JSON lines {"p": ..., "t": ...},
// reading the file with go/parser so every string literal is decoded exactly as Go does.
package main

import (
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"strconv"
)

func main() {
	f, err := parser.ParseFile(token.NewFileSet(), os.Args[1], nil, 0)
	if err != nil {
		panic(err)
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	ast.Inspect(f, func(n ast.Node) bool {
		vs, ok := n.(*ast.ValueSpec)
		if !ok || len(vs.Names) != 1 || vs.Names[0].Name != "findTests" {
			return true
		}
		for _, e := range vs.Values[0].(*ast.CompositeLit).Elts {
			el := e.(*ast.CompositeLit).Elts
			p, err1 := strconv.Unquote(el[0].(*ast.BasicLit).Value)
			t, err2 := strconv.Unquote(el[1].(*ast.BasicLit).Value)
			if err1 != nil || err2 != nil {
				panic("bad literal")
			}
			if err := enc.Encode(map[string]string{"p": p, "t": t}); err != nil {
				panic(err)
			}
		}
		return false
	})
}
