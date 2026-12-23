#include <hl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The runtime's pools (hl_alloc): what they give out is aligned, zeroed when asked, never shared, and kept until the pool
 * is freed, for small values, for tables larger than any block, and for both mixed as a program's types mix them. */

#define CHECK(condition) do { if( !(condition) ) { fprintf(stderr,"pool_blocks.c:%d: %s\n",__LINE__,#condition); exit(1); } } while( 0 )

typedef struct {
	unsigned char *at;
	int size;
	unsigned char value;
} taken;

static unsigned int state = 1;

static int next_random( int limit ) {
	state = state * 1103515245u + 12345u;
	return (int)((state >> 8) % (unsigned int)limit);
}

static int next_size( int turn ) {
	if( turn % 997 == 0 ) return (1 << 21) - 64 + next_random(128); /* around a huge page */
	if( turn % 499 == 0 ) return 1 + next_random(5 << 20);
	if( turn % 41 == 0 ) return 1 + next_random(60000);
	return 1 + next_random(200);
}

static void fill_and_check( int turns ) {
	hl_alloc pool;
	taken *all = (taken*)malloc(sizeof(taken) * turns);
	hl_alloc_init(&pool);
	CHECK(hl_malloc(&pool,0) == NULL);
	for( int i=0; i<turns; i++ ) {
		taken *t = all + i;
		t->size = next_size(i + 1);
		t->value = (unsigned char)(i * 7 + 1);
		if( i & 1 ) {
			t->at = (unsigned char*)hl_zalloc(&pool,t->size);
			for( int j=0; j<t->size; j++ ) CHECK(t->at[j] == 0);
		} else
			t->at = (unsigned char*)hl_malloc(&pool,t->size);
		CHECK(((size_t)t->at & (sizeof(void*) - 1)) == 0);
		memset(t->at,t->value,t->size);
	}
	for( int i=0; i<turns; i++ )
		for( int j=0; j<all[i].size; j++ ) CHECK(all[i].at[j] == all[i].value);
	hl_free(&pool);
	CHECK(pool.cur == NULL);
	/* A freed pool starts again. */
	CHECK(hl_zalloc(&pool,24) != NULL);
	hl_free(&pool);
	free(all);
}

/* A module's code holds the pool it is allocated in, which hl_free must then not write to once it is gone. */
static void free_pool_inside_itself( int size ) {
	hl_alloc pool, *inside;
	hl_alloc_init(&pool);
	inside = (hl_alloc*)hl_zalloc(&pool,sizeof(hl_alloc));
	*inside = pool;
	hl_malloc(inside,size);
	hl_malloc(inside,64);
	hl_malloc(inside,size / 2 + 1);
	hl_free(inside);
}

int main( void ) {
	fill_and_check(1);
	fill_and_check(300);
	fill_and_check(4000);
	free_pool_inside_itself(100);
	free_pool_inside_itself(100000);
	free_pool_inside_itself(5 << 20);
	printf("PASS: the runtime's pools give out aligned memory of their own at every size and free all of it\n");
	return 0;
}
