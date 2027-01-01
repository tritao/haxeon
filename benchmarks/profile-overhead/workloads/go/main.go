// The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language.
package main

import (
	"flag"
	"fmt"
	"os"
	"runtime"
	"runtime/pprof"
	"strconv"
	"time"
)

type Node struct {
	value       int
	left, right *Node
}

var state = 1

// Alive until the program exits, so a heap profile of live objects has something to show.
var retained *Node

func next() int {
	state = (state*75 + 74) % 65537
	return state
}

func build(depth int) *Node {
	value := next()
	if depth == 0 {
		return &Node{value: value}
	}
	return &Node{value, build(depth - 1), build(depth - 1)}
}

func total(node *Node) int {
	sum := node.value
	if node.left != nil && node.right != nil {
		sum = (sum + total(node.left) + total(node.right)) % 1000003
	}
	return sum
}

func update(table map[int]int, count, keys int) {
	for i := 0; i < count; i++ {
		table[next()%keys]++
	}
}

func lookup(table map[int]int, count, keys, start int) int {
	checksum := start
	for i := 0; i < count; i++ {
		checksum = (checksum + table[next()%keys]) % 1000003
	}
	return checksum
}

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func create(path string) *os.File {
	file, err := os.Create(path)
	check(err)
	return file
}

func main() {
	cpu := flag.String("cpuprofile", "", "write a CPU profile here")
	memory := flag.String("memprofile", "", "write a heap profile here, sampling allocations as the runtime does by default")
	flag.Parse()
	// Go samples allocations in every program that can write a heap profile, so a run without one turns that off.
	if *memory == "" {
		runtime.MemProfileRate = 0
	}
	var numbers [5]int
	for i := range numbers {
		value, err := strconv.Atoi(flag.Arg(i))
		check(err)
		numbers[i] = value
	}
	rounds, depth, operations, keys := numbers[0], numbers[1], numbers[2], numbers[3]
	retainedDepth := numbers[4]
	if *cpu != "" {
		file := create(*cpu)
		defer file.Close()
		// 1000 Hz, as the other sampling profilers here. StartCPUProfile says it cannot set its own 100 Hz, and keeps this.
		runtime.SetCPUProfileRate(1000)
		check(pprof.StartCPUProfile(file))
		defer pprof.StopCPUProfile()
	}
	started := time.Now()
	table := map[int]int{}
	checksum := 0
	retained = build(retainedDepth)
	for round := 0; round < rounds; round++ {
		checksum = (checksum*31 + total(build(depth))) % 1000003
		update(table, operations, keys)
		checksum = lookup(table, operations, keys, checksum)
	}
	fmt.Printf("checksum=%d\n", (checksum+total(retained))%1000003)
	fmt.Printf("work_ms=%f\n", float64(time.Since(started).Nanoseconds())/1e6)
	if *memory != "" {
		file := create(*memory)
		defer file.Close()
		runtime.GC()
		check(pprof.WriteHeapProfile(file))
	}
}
