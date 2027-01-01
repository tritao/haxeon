// The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
#include <stdio.h>

typedef struct {
	int id;
	double x;
	double y;
	const char *label;
} Particle;

#define ITERATIONS 200

static double clampValue(double value) {
	double limit = 1000.0;
	if (value > limit)
		return limit;
	return value;
}

static double weigh(const Particle *p, const int *samples, int i) {
	Particle snapshot = *p;
	int window[4] = {samples[0], samples[1], samples[2], samples[3]};
	int index = i % 4;
	const char *tag = "weigh";
	double raw = snapshot.x * 0.5 + window[index];
	return clampValue(raw); // BP_FRAME
}

static double advance(Particle *p, const int *samples, int i) {
	Particle moved = *p;
	moved.x = moved.x + 0.25;
	moved.y = moved.y + 0.5;
	double gain = weigh(&moved, samples, i);
	p->x = moved.x;
	p->y = moved.y;
	return gain;
}

static double simulate(Particle *p, const int *samples, int i) {
	double gain = advance(p, samples, i);
	double bonus = gain * 0.5;
	return bonus;
}

int main(void) {
	Particle particle = {7, 1.0, 2.0, "probe"};
	int samples[8] = {3, 1, 4, 1, 5, 9, 2, 6};
	const char *name = "debug-speed";
	double total = 0.0;
	int count = 0;
	for (int step = 0; step < ITERATIONS; step++) {
		double delta = simulate(&particle, samples, step); // BP_LOOP
		total = total + delta;
		count = count + 1;
		int squared = count * count;
		int odd = squared % 2 == 1;
		(void)odd;
	}
	printf("%s %d %f\n", name, count, total);
	return 0;
}
