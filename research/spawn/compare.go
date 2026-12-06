package main

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
)

func check(ok bool) {
	if !ok {
		panic("child exit or output mismatch")
	}
}

func integer(text string) int {
	n, err := strconv.Atoi(text)
	if err != nil {
		panic(err)
	}
	return n
}

func procKiB(key string) int {
	data, err := os.ReadFile("/proc/self/status")
	if err != nil {
		panic(err)
	}
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, key) {
			return integer(strings.Fields(line)[1])
		}
	}
	panic("missing RSS metric")
}

func main() {
	op, mib, count, width := os.Args[1], integer(os.Args[2]), integer(os.Args[3]), integer(os.Args[4])
	pad := make([]byte, max(0, mib*1048576-procKiB("VmRSS:")*1024))
	for at := 0; at < len(pad); at += 4096 {
		pad[at] = byte(at / 4096)
	}
	resident := procKiB("VmRSS:")
	samples := make([]int64, 0, count)
	value := count
	begin := time.Now()
	if op == "capture" || op == "capture-exact" {
		var out, stderr bytes.Buffer
		if op == "capture-exact" {
			// ReadFrom reserves MinRead extra bytes before discovering EOF.
			capacity := integer(os.Args[6])/2 + bytes.MinRead
			out.Grow(capacity)
			stderr.Grow(capacity)
		}
		command := exec.Command(os.Args[5], "emit", os.Args[6])
		command.Stdout, command.Stderr = &out, &stderr
		check(command.Run() == nil)
		value = out.Len() + stderr.Len()
		check(value == integer(os.Args[6]) && out.Bytes()[0] == 'x' && stderr.Bytes()[stderr.Len()-1] == 'x')
	} else {
		for first := 0; first < count; first += width {
			pending := make([]*exec.Cmd, 0, width)
			for i := 0; i < min(count-first, width); i++ {
				before := time.Now()
				cmd := exec.Command("/bin/true")
				check(cmd.Start() == nil)
				if width == 1 {
					check(cmd.Wait() == nil)
				} else {
					pending = append(pending, cmd)
				}
				samples = append(samples, time.Since(before).Nanoseconds())
			}
			for _, cmd := range pending {
				check(cmd.Wait() == nil)
			}
		}
	}
	elapsed := time.Since(begin).Nanoseconds()
	slices.Sort(samples)
	p50, p95 := any("-"), any("-")
	if len(samples) != 0 {
		p50, p95 = samples[(count-1)/2], samples[(count*95+99)/100-1]
	}
	fmt.Printf("%d\t%d\t%d\t%v\t%v\t%d\t-\n", elapsed, procKiB("VmHWM:"), resident, p50, p95, value)
	runtime.KeepAlive(pad)
}
