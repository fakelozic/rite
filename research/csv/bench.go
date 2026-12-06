package main

import (
	"bufio"
	"encoding/csv"
	"fmt"
	"io"
	"os"
)

func main() {
	f, err := os.Open(os.Args[1])
	if err != nil {
		panic(err)
	}
	defer f.Close()
	r := csv.NewReader(bufio.NewReaderSize(f, 65536))
	r.ReuseRecord = true
	var rows, fields, bytes, edges uint64
	for {
		record, err := r.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			panic(err)
		}
		rows++
		fields += uint64(len(record))
		for _, cell := range record {
			bytes += uint64(len(cell))
			if len(cell) > 0 {
				edges += uint64(cell[0]) + uint64(cell[len(cell)-1])
			}
		}
	}
	fmt.Println(rows, fields, bytes, edges)
}
