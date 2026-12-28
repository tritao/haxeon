// The Computer Language Benchmarks Game
// https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
//
// Follows fasta/1.hx: one generator, and lines collected in a byte buffer
package main

import (
	"os"
	"strconv"
)

const (
	width      = 60
	bufferSize = (width + 1) * 1024
)

const alu = "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG" +
	"GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA" +
	"CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT" +
	"ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA" +
	"GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG" +
	"AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC" +
	"AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA"

type frequency struct {
	code        byte
	probability float64
}

var iub = []frequency{
	{'a', 0.27}, {'c', 0.12}, {'g', 0.12}, {'t', 0.27}, {'B', 0.02},
	{'D', 0.02}, {'H', 0.02}, {'K', 0.02}, {'M', 0.02}, {'N', 0.02},
	{'R', 0.02}, {'S', 0.02}, {'V', 0.02}, {'W', 0.02}, {'Y', 0.02},
}

var homoSapiens = []frequency{
	{'a', 0.3029549426680}, {'c', 0.1979883004921}, {'g', 0.1975473066391}, {'t', 0.3015094502008},
}

var seed = 42

func random() float64 {
	const im, ia, ic = 139968, 3877, 29573
	seed = (seed*ia + ic) % im
	return float64(seed) / im
}

// writeLines writes n symbols in lines; fill appends the next count of them.
func writeLines(n int, fill func(line []byte, count int) []byte) {
	buffer := make([]byte, 0, bufferSize)
	for n > 0 {
		count := min(n, width)
		buffer = append(fill(buffer, count), '\n')
		if len(buffer) == bufferSize {
			os.Stdout.Write(buffer)
			buffer = buffer[:0]
		}
		n -= count
	}
	os.Stdout.Write(buffer)
}

func repeatFasta(header, sequence string, n int) {
	os.Stdout.WriteString(header)
	// The repeat is longer than a line. A second copy covers lines that wrap.
	doubled := sequence + sequence
	offset := 0
	writeLines(n, func(line []byte, count int) []byte {
		line = append(line, doubled[offset:offset+count]...)
		offset = (offset + count) % len(sequence)
		return line
	})
}

func randomFasta(header string, table []frequency, n int) {
	os.Stdout.WriteString(header)
	cumulative := make([]frequency, len(table))
	sum := 0.0
	for i, f := range table {
		sum += f.probability
		cumulative[i] = frequency{f.code, sum}
	}
	last := len(cumulative) - 1
	writeLines(n, func(line []byte, count int) []byte {
		for range count {
			r := random()
			pick := 0
			for pick < last && r >= cumulative[pick].probability {
				pick++
			}
			line = append(line, cumulative[pick].code)
		}
		return line
	})
}

func main() {
	n := 1000
	if len(os.Args) > 1 {
		n, _ = strconv.Atoi(os.Args[1])
	}
	repeatFasta(">ONE Homo sapiens alu\n", alu, n*2)
	randomFasta(">TWO IUB ambiguity codes\n", iub, n*3)
	randomFasta(">THREE Homo sapiens frequency\n", homoSapiens, n*5)
}
