#include <hl.h>
#include <stdio.h>
#include <stdlib.h>

HL_API void hl_gc_enable(bool);
HL_API bool hl_gc_get_concurrent_mark(void);
HL_API double hl_gc_heap_bytes(void);
HL_API double hl_gc_get_min_trigger(void);
HL_API void hl_gc_set_min_trigger(double);
HL_API void hl_gc_set_live_ratio(double);
HL_API double hl_gc_collections(void);

#define MIB (1 << 20)

static int check(double minimum, double trigger) {
	double actual = hl_gc_get_min_trigger(), reported = hl_gc_trigger_bytes();
	if(actual == minimum && reported == trigger) return 1;
	fprintf(stderr,"heap %.0f: minimum %.0f (expected %.0f), trigger %.0f (expected %.0f)\n",
		hl_gc_heap_bytes(),actual,minimum,reported,trigger);
	return 0;
}

int main(int argc, char **argv) {
	int marker = 0;
	hl_global_init();
	hl_register_thread(&marker);
	if(argc == 2) {
		/* Concurrent marking is unavailable on some allocator builds. */
		double floor = (argv[1][0] == 'c' ? (hl_gc_get_concurrent_mark() ? 64 : 48) : atoi(argv[1])) * MIB;
		if(!check(floor,floor)) return 1;
	} else {
		if(!check(48*MIB,48*MIB)) return 2;
		double before = hl_gc_collections();
		for(int i=0;i<52;i++) hl_gc_alloc_noptr(MIB);
		if(hl_gc_collections() != before+1) return 3;
		hl_gc_enable(false);
		while(hl_gc_heap_bytes() < 108*MIB) hl_gc_alloc_noptr(MIB);
		double half = hl_gc_heap_bytes()/2;
		if(!check(half,half)) return 4;
		hl_gc_set_live_ratio(0.5);
		if(!check(64*MIB,64*MIB)) return 5;
		hl_gc_set_live_ratio(0);
		if(!check(half,half)) return 6;
		while(hl_gc_heap_bytes() < 132*MIB) hl_gc_alloc_noptr(MIB);
		if(!check(64*MIB,64*MIB)) return 7;
		hl_gc_set_min_trigger(32*MIB);
		if(!check(32*MIB,32*MIB)) return 8;
		hl_gc_set_min_trigger(0);
		if(hl_gc_get_min_trigger() != 0 || hl_gc_trigger_bytes() >= 32*MIB) return 9;
	}
	hl_unregister_thread();
	hl_global_free();
	return 0;
}
