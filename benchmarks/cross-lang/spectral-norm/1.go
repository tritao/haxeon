package main

import (
	"fmt"
	"math"
	"os"
	"strconv"
)

func evalA(i, j int) float64 {
	return 1 / float64((i+j)*(i+j+1)/2+i+1)
}

func timesU(u, au []float64) {
	for i := range au {
		sum := 0.0
		for j, x := range u {
			sum += evalA(i, j) * x
		}
		au[i] = sum
	}
}

func transposeTimesU(u, au []float64) {
	for i := range au {
		sum := 0.0
		for j, x := range u {
			sum += evalA(j, i) * x
		}
		au[i] = sum
	}
}

func main() {
	n := 100
	if len(os.Args) > 1 {
		n, _ = strconv.Atoi(os.Args[1])
	}
	u, v, w := make([]float64, n), make([]float64, n), make([]float64, n)
	for i := range u {
		u[i] = 1
	}
	for range 10 {
		timesU(u, w)
		transposeTimesU(w, v)
		timesU(v, w)
		transposeTimesU(w, u)
	}
	var vBv, vv float64
	for i := range u {
		vBv += u[i] * v[i]
		vv += v[i] * v[i]
	}
	fmt.Printf("%.9f\n", math.Sqrt(vBv/vv))
}
