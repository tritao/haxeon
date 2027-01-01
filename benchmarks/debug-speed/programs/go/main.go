// The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
package main

import "fmt"

type Particle struct {
	id    int
	x     float64
	y     float64
	label string
}

const iterations = 200

func clampValue(value float64) float64 {
	limit := 1000.0
	if value > limit {
		return limit
	}
	return value
}

func weigh(p *Particle, samples *[8]int, i int) float64 {
	snapshot := *p
	window := [4]int{samples[0], samples[1], samples[2], samples[3]}
	index := i % 4
	tag := "weigh"
	raw := snapshot.x*0.5 + float64(window[index])
	_ = tag
	return clampValue(raw) // BP_FRAME
}

func advance(p *Particle, samples *[8]int, i int) float64 {
	moved := *p
	moved.x = moved.x + 0.25
	moved.y = moved.y + 0.5
	gain := weigh(&moved, samples, i)
	p.x = moved.x
	p.y = moved.y
	return gain
}

func simulate(p *Particle, samples *[8]int, i int) float64 {
	gain := advance(p, samples, i)
	bonus := gain * 0.5
	return bonus
}

func main() {
	particle := Particle{7, 1.0, 2.0, "probe"}
	samples := [8]int{3, 1, 4, 1, 5, 9, 2, 6}
	name := "debug-speed"
	total := 0.0
	count := 0
	for step := 0; step < iterations; step++ {
		delta := simulate(&particle, &samples, step) // BP_LOOP
		total = total + delta
		count = count + 1
		squared := count * count
		odd := squared%2 == 1
		_ = odd
	}
	fmt.Println(name, count, total)
}
