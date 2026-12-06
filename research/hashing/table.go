package main

import (
	"fmt"
	"os"
	"strconv"
	"time"
)

func strKey(id int) string {
	var bytes = [12]byte{'k', 'e', 'y', '/'}
	const hex = "0123456789abcdef"
	for j := range 8 {
		bytes[11-j] = hex[(id>>(4*j))&15]
	}
	return string(bytes[:])
}

func bench[K comparable](n int, key func(int) K) {
	deletes := 128
	if n == 10_000_000 {
		deletes = 8
	}
	start := time.Now()
	m := make(map[K]uint64, n)
	for i := range n {
		m[key(i*53%n)] = uint64(i + 1)
	}
	insert := time.Since(start).Nanoseconds()
	start = time.Now()
	var hit uint64
	for i := range n {
		hit += m[key(i*31%n)]
	}
	ht := time.Since(start).Nanoseconds()
	start = time.Now()
	var miss uint64
	for i := range n {
		miss += m[key(n+i*31%n)]
	}
	mt := time.Since(start).Nanoseconds()
	start = time.Now()
	var walk uint64
	for _, v := range m {
		walk += v
	}
	it := time.Since(start).Nanoseconds()
	start = time.Now()
	for i := range deletes {
		delete(m, key((i*n/deletes)*53%n))
	}
	dt := time.Since(start).Nanoseconds()
	start = time.Now()
	var after uint64
	for _, v := range m {
		after += v
	}
	at := time.Since(start).Nanoseconds()

	expected := uint64(n) * uint64(n+1) / 2
	if hit != expected || miss != 0 || walk != expected || len(m) != n-deletes {
		panic("wrong checksum")
	}
	for i := range deletes {
		expected -= uint64(i*n/deletes + 1)
	}
	if after != expected {
		panic("wrong post-delete checksum")
	}
	fmt.Printf("insert=%d hit=%d miss=%d iterate=%d delete=%d after=%d sum=%d\n", insert, ht, mt, it, dt, at, after)
}

func main() {
	n, err := strconv.Atoi(os.Args[2])
	if err != nil || n < 128 {
		panic("expected a count >=128")
	}
	switch os.Args[1] {
	case "int":
		bench(n, func(id int) uint64 { return uint64(id)*4096 + 1 })
	case "str":
		bench(n, strKey)
	default:
		panic("expected int or str")
	}
}
