#include <hl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

HL_API void hl_gc_enable(bool);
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
	if(argc == 2 && !strcmp(argv[1],"feedback")) {
		for(int i=0;i<8192;i++) hl_gc_alloc_noptr(4096);
		hl_gc_major();
		if(!check(4*MIB,getenv("HL_GC_YOUNG_TRIGGER") ? MIB : 4*MIB)) return 10;
	} else if(argc == 2) {
		double floor = atoi(argv[1]) * MIB;
		if(!check(floor,floor)) return 1;
	} else {
		if(!check(64*MIB,64*MIB)) return 2;
		double before = hl_gc_collections();
		for(int i=0;i<52;i++) hl_gc_alloc_noptr(MIB);
		if(hl_gc_collections() != before) return 3;
		for(int i=0;i<16;i++) hl_gc_alloc_noptr(MIB);
		if(hl_gc_collections() != before+1) return 4;
		hl_gc_enable(false);
		while(hl_gc_heap_bytes() < 108*MIB) hl_gc_alloc_noptr(MIB);
		if(!check(64*MIB,64*MIB)) return 5;
		hl_gc_set_live_ratio(0.5);
		if(!check(64*MIB,64*MIB)) return 6;
		hl_gc_set_live_ratio(0);
		hl_gc_set_min_trigger(32*MIB);
		if(!check(32*MIB,32*MIB)) return 8;
		hl_gc_set_min_trigger(0);
		if(hl_gc_get_min_trigger() != 0 || hl_gc_trigger_bytes() >= 32*MIB) return 9;
	}
	hl_unregister_thread();
	hl_global_free();
	return 0;
}
