package main

import (
	"fmt"
	"os"
	"strconv"
)

const minDepth = 4

// An optional number: the zero value is absent.
type optional struct {
	number  int64
	present bool
}

type node struct {
	hash, value optional
	left, right *node
}

func newTree(depth int) *node {
	if depth < 1 {
		return &node{value: optional{1, true}}
	}
	return &node{left: newTree(depth - 1), right: newTree(depth - 1)}
}

func (n *node) calHash() {
	if n.hash.present {
		return
	}
	if n.value.present {
		n.hash = n.value
		return
	}
	n.left.calHash()
	n.right.calHash()
	n.hash = optional{n.left.hash.number + n.right.hash.number, true}
}

func (n *node) check() bool {
	if !n.hash.present {
		return false
	}
	return n.value.present || n.left.check() && n.right.check()
}

func main() {
	n := 10
	if len(os.Args) > 1 {
		n, _ = strconv.Atoi(os.Args[1])
	}
	maxDepth := max(minDepth+2, n)
	stretchDepth := maxDepth + 1
	stretch := newTree(stretchDepth)
	stretch.calHash()
	fmt.Printf("stretch tree of depth %d\t root hash: %d check: %t\n", stretchDepth, stretch.hash.number, stretch.check())
	longLived := newTree(maxDepth)

	for depth := minDepth; depth <= maxDepth; depth += 2 {
		iterations := 1 << (maxDepth - depth + minDepth)
		var sum int64
		for range iterations {
			tree := newTree(depth)
			tree.calHash()
			sum += tree.hash.number
		}
		fmt.Printf("%d\t trees of depth %d\t root hash sum: %d\n", iterations, depth, sum)
	}
	longLived.calHash()
	fmt.Printf("long lived tree of depth %d\t root hash: %d check: %t\n", maxDepth, longLived.hash.number, longLived.check())
}
