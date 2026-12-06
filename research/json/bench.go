package main

import (
	"bytes"
	"fmt"
	"os"
)

type Row struct {
	ID     int64     `json:"id"`
	Name   string    `json:"name"`
	OK     bool      `json:"ok"`
	Values []float64 `json:"values"`
}

type Reply struct {
	Items []Row `json:"items"`
}

func digest(id int64, name string, ok bool, n int) int64 {
	sum := id + int64(3*len(name)+int(name[0])+int(name[len(name)-1])+7*n)
	if ok {
		sum++
	}
	return sum
}

func main() {
	backend, mode, shape, filename := os.Args[1], os.Args[2], os.Args[3], os.Args[4]
	data, err := os.ReadFile(filename)
	must(err)
	decode := selectDecoder(backend)
	var count, check int64
	typed := func(row Row) {
		count++
		check += digest(row.ID, row.Name, row.OK, len(row.Values))
		for _, n := range row.Values {
			check += int64(n * 8)
		}
	}
	tree := func(v any) {
		row := v.(map[string]any)
		xs := row["values"].([]any)
		count++
		check += digest(int64(row["id"].(float64)), row["name"].(string), row["ok"].(bool), len(xs))
		for _, n := range xs {
			check += int64(n.(float64) * 8)
		}
	}
	if shape == "lines" {
		for len(data) > 0 {
			line, tail, found := bytes.Cut(data, []byte{'\n'})
			if !found {
				panic("missing record delimiter")
			}
			if mode == "typed" {
				var row Row
				must(decode(line, &row))
				typed(row)
			} else {
				var row any
				must(decode(line, &row))
				tree(row)
			}
			data = tail
		}
	} else if mode == "typed" {
		var root Reply
		must(decode(data, &root))
		for _, row := range root.Items {
			typed(row)
		}
	} else {
		var root any
		must(decode(data, &root))
		for _, row := range root.(map[string]any)["items"].([]any) {
			tree(row)
		}
	}
	fmt.Println(count, check)
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}
