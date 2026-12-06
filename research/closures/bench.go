package main

import (
	"fmt"
	"os"
	"runtime"
	"strconv"
	"time"
)

//go:noinline
func run(n, chunk int, filter bool) uint64 {
	var sum uint64
	for start := 0; start < n; start += chunk {
		a, b, c, d := uint64(3), uint64(5), uint64(7), uint64(9)
		f := func(x uint64) uint64 { return x + a + b + c + d }
		sum += consume(f, start, min(start+chunk, n), filter)
	}
	return sum
}

//go:noinline
func consume(f func(uint64) uint64, start, end int, filter bool) uint64 {
	var sum uint64
	if filter {
		for i := start; i < end; i++ {
			if f(uint64(i))&1 == 0 {
				sum += uint64(i) + 1
			}
		}
	} else {
		for i := start; i < end; i++ {
			sum += f(uint64(i))
		}
	}
	return sum
}

func main() {
	n, err := strconv.Atoi(os.Args[1])
	if err != nil || n <= 0 {
		panic("expected a positive count")
	}
	fmt.Printf("repr=go n=%d\n", n)
	for _, chunk := range []int{n, 1024, 1} {
		for _, filter := range []bool{false, true} {
			runtime.GC()
			var before, after runtime.MemStats
			runtime.ReadMemStats(&before)
			start := time.Now()
			sum := run(n, chunk, filter)
			elapsed := time.Since(start)
			runtime.ReadMemStats(&after)
			m, mode := uint64(n), "map"
			expected := m*(m-1)/2 + 24*m
			if filter {
				mode = "filter"
				half := (m + 1) / 2
				expected = half * half
			}
			if sum != expected {
				panic("wrong checksum")
			}
			fmt.Printf("mode=%s chunk=%d ns=%d sum=%d heap_allocs=%d\n",
				mode, chunk, elapsed.Nanoseconds(), sum, after.Mallocs-before.Mallocs)
		}
	}
}
