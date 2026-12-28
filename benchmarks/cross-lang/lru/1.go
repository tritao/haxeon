package main

import (
	"container/list"
	"fmt"
	"os"
	"strconv"
)

type lcg uint32

func (seed *lcg) next() uint32 {
	*seed = (1103515245**seed + 12345) % (1 << 31)
	return uint32(*seed)
}

type pair struct {
	key, value uint32
}

type lru struct {
	size    int
	lookup  map[uint32]*list.Element
	entries *list.List
}

func newLRU(size int) *lru {
	return &lru{size, make(map[uint32]*list.Element, size), list.New()}
}

func (c *lru) get(key uint32) (uint32, bool) {
	entry, ok := c.lookup[key]
	if !ok {
		return 0, false
	}
	c.entries.MoveToBack(entry)
	return entry.Value.(*pair).value, true
}

func (c *lru) put(key, value uint32) {
	if entry, ok := c.lookup[key]; ok {
		entry.Value.(*pair).value = value
		c.entries.MoveToBack(entry)
	} else if c.entries.Len() == c.size {
		oldest := c.entries.Front()
		data := oldest.Value.(*pair)
		delete(c.lookup, data.key)
		data.key, data.value = key, value
		c.lookup[key] = oldest
		c.entries.MoveToBack(oldest)
	} else {
		c.lookup[key] = c.entries.PushBack(&pair{key, value})
	}
}

func main() {
	size, n := 100, 10000
	if len(os.Args) > 2 {
		size, _ = strconv.Atoi(os.Args[1])
		n, _ = strconv.Atoi(os.Args[2])
	}
	mod := uint32(size * 10)
	rng0, rng1 := lcg(0), lcg(1)
	cache := newLRU(size)
	hit, missed := 0, 0
	for range n {
		n0 := rng0.next() % mod
		cache.put(n0, n0)
		n1 := rng1.next() % mod
		if _, ok := cache.get(n1); ok {
			hit++
		} else {
			missed++
		}
	}
	fmt.Printf("%d\n%d\n", hit, missed)
}
