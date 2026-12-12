#include <hlmodule.h>
#include <stdio.h>

extern void *hl_hialloc(void);
extern void hl_hiset(void *, int, vdynamic *);
extern bool hl_hiremove(void *, int);
extern vdynamic *hl_higet(void *, int);
extern varray *hl_hikeys(void *);
extern void *hl_hiwalk(void *);
extern int hl_hiend(void *);
extern int hl_hinext(void *, void *, int, int);
extern int hl_hikey(void *, int);
extern int hl_map_walk_translate(void *, int);
extern void *hl_map_walk_successor(void *);

#define CHECK(expr) do { if( !(expr) ) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#expr); return 1; } } while(0)

static unsigned long long allocations(void) {
	unsigned long long bytes, count, heap, collections, micros;
	hl_gc_profile_stats(&bytes,&count,&heap,&collections,&micros);
	return count;
}

static void *map;

static int churn(int size) {
	map = hl_hialloc();
	for( int i = 0; i < size; i++ )
		hl_hiset(map,i,hl_make_dyn(&i,&hlt_i32));

	// Let the table reach its steady capacity before checking same-size rebuilds.
	for( int round = 0; round < 2; round++ ) {
		unsigned long long before = allocations();
		for( int i = round * size * 10; i < (round + 1) * size * 10; i++ ) {
			vdynamic *value = hl_higet(map,i);
			CHECK(value && value->v.i == i % size);
			CHECK(hl_hiremove(map,i));
			hl_hiset(map,i + size,value);
		}
		if( round ) CHECK(allocations() == before);
	}
	hl_gc_major();
	int first = 20 * size;
	varray *keys = hl_hikeys(map);
	CHECK(keys->size == size);
	for( int i = 0; i < size; i++ ) {
		CHECK(hl_aptr(keys,int)[i] == first + i);
		vdynamic *value = hl_higet(map,first + i);
		CHECK(value && value->v.i == i);
	}

	// A paused walk skips deleted keys and never visits later insertions, even across rebuilds.
	void *walk = hl_hiwalk(map);
	int end = hl_hiend(map), pos = hl_hinext(map,walk,0,end);
	CHECK(pos >= 0 && hl_hikey(map,pos) == first);
	pos++;
	for( int i = 1; i < size; i += 2 ) CHECK(hl_hiremove(map,first + i));
	for( int i = 0; i < size * 3; i++ ) hl_hiset(map,-1-i,hl_higet(map,first));
	while( hl_hinext(map,walk,pos,end) == -2 ) {
		pos = hl_map_walk_translate(walk,pos);
		end = hl_map_walk_translate(walk,end);
		walk = hl_map_walk_successor(walk);
		CHECK(walk);
	}
	for( int i = 2; i < size; i += 2 ) {
		pos = hl_hinext(map,walk,pos,end);
		CHECK(pos >= 0 && hl_hikey(map,pos) == first + i);
		pos++;
	}
	CHECK(hl_hinext(map,walk,pos,end) == -1);
	return 0;
}

int main(void) {
	int marker = 0;
	hl_global_init();
	hl_register_thread(&marker);
	hl_add_root(&map);
	CHECK(churn(16) == 0);
	CHECK(churn(256) == 0);
	puts("PASS: fixed-size map churn reuses storage and preserves live entries and iteration order");
	return 0;
}
