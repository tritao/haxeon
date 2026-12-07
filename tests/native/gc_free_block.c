/* hl_gc_free_block: a freed block is handed out again before any collection and stops counting towards the next one, for
 * small fixed, variable and large blocks, on pages flushed since the last mark and pages not yet flushed. With
 * HL_GC_FREE_VERIFY the next full mark reports a freed block still reached, and freeing twice is fatal.
 *
 *   gc_free_block reuse     the reuse and counting checks, then random frees with collections running
 *   gc_free_block reached   (HL_GC_FREE_VERIFY=1) frees one kept block and many dropped ones, then collects
 *   gc_free_block twice     frees a block twice: a fatal error, by the next collection at the latest
 */
#ifdef _WIN32
#	include <windows.h>
#else
#	include <pthread.h>
#endif
#include <hl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

HL_API void hl_gc_enable(bool enabled);
HL_API double hl_gc_heap_bytes(void);
HL_PRIM double hl_gc_allocated_since_collection(void);
HL_API void hl_gc_write_barrier(void *address, size_t bytes);

#if defined(__GNUC__)
#	define NOINLINE __attribute__((noinline))
#else
#	define NOINLINE __declspec(noinline)
#endif

#define COUNT 4096
static void **holder;
static int failures;
static const char *mode;

#define CHECK(condition, message) do { if( !(condition) ) { fprintf(stderr,"FAIL: %s\n",message); failures++; } } while(0)

/* The holder is a collector block: a native storing a reference in it tells the young collections, as any native must. */
static void keep( int slot, void *value ) {
	holder[slot] = value;
	hl_gc_write_barrier(&holder[slot],sizeof(void*));
}

static void allocate_all( int size, int count, int kind ) {
	for(int i=0;i<count;i++) keep(i,hl_gc_alloc_gen(NULL,size,kind|MEM_ZERO));
}

static void free_all( int count ) {
	for(int i=0;i<count;i++) {
		hl_gc_free_block(holder[i]);
		holder[i] = NULL;
	}
}

/* Frees `count` blocks of `size` and allocates them again: the heap does not grow, and what was freed no longer counts.
   With `collect`, a collection runs between allocating and freeing, so the pages are not flushed yet when freed. */
static void reuse( const char *what, int size, int count, bool collect ) {
	allocate_all(size,count,MEM_KIND_NOPTR);
	if( collect ) hl_gc_major();
	double heap = hl_gc_heap_bytes(), since = hl_gc_allocated_since_collection();
	free_all(count);
	double freed = since - hl_gc_allocated_since_collection();
	char message[200];
	if( !collect ) {
		snprintf(message,sizeof(message),"%s: freeing does not take its bytes off the next collection's count",what);
		CHECK(freed >= (double)size * count * 0.9,message);
	}
	if( size >= (1 << 20) ) {
		snprintf(message,sizeof(message),"%s: a large block's page does not go back when freed",what);
		CHECK(hl_gc_heap_bytes() <= heap - (double)size * count * 0.9,message);
	}
	allocate_all(size,count,MEM_KIND_NOPTR);
	snprintf(message,sizeof(message),"%s: allocating again after freeing grows the heap (%.0f -> %.0f bytes)",what,heap,hl_gc_heap_bytes());
	CHECK(hl_gc_heap_bytes() <= heap,message);
	free_all(count);
}

/* Frees and allocates at random with collections running: a block handed out while still in use, or twice, shows as a
   kept block whose stamp changed. Sizes cover fixed, variable and large blocks. */
static void churn( void ) {
	unsigned int seed = 12345;
	static const int sizes[] = { 16, 48, 200, 1000, 3000, 20000, 300000 };
	for(int step=0;step<200000;step++) {
		seed = seed * 1103515245 + 12345;
		int slot = (int)((seed >> 8) % 512);
		int *block = (int*)holder[slot];
		if( block ) {
			int words = block[1];
			for(int i=2;i<words;i++)
				if( block[i] != slot * 7919 + i ) {
					fprintf(stderr,"FAIL: a kept block changed (slot %d, word %d)\n",slot,i);
					failures++;
					return;
				}
			if( block[0] != slot ) { fprintf(stderr,"FAIL: a kept block changed (slot %d)\n",slot); failures++; return; }
			if( (seed >> 20) & 1 ) hl_gc_free_block(block);
			holder[slot] = NULL;
		} else {
			int size = sizes[(seed >> 24) % (sizeof(sizes) / sizeof(sizes[0]))];
			int words = size / (int)sizeof(int);
			if( words > 64 ) words = 64;
			block = (int*)hl_gc_alloc_gen(NULL,size,MEM_KIND_NOPTR);
			block[0] = slot;
			block[1] = words;
			for(int i=2;i<words;i++) block[i] = slot * 7919 + i;
			keep(slot,block);
		}
	}
	for(int slot=0;slot<512;slot++) holder[slot] = NULL;
}

/* Leaves no word of the freed blocks in the dead part of the stack the mark scans. */
NOINLINE static void clear_stack( void ) {
	volatile void *scratch[2048];
	for(int i=0;i<2048;i++) scratch[i] = NULL;
}

/* Frees one block the holder keeps and DROPPED blocks nothing keeps. A stale word in a register or on the stack can still
   reach a dropped one, so the script asks only that the kept block is reported and that few dropped ones are. */
#define DROPPED 256
NOINLINE static void reached( void ) {
	void *kept = hl_gc_alloc_gen(NULL,64,MEM_KIND_NOPTR|MEM_ZERO);
	keep(0,kept);
	printf("kept=%p\n",kept);
	fflush(stdout);
	hl_gc_free_block(kept);
	for(int i=0;i<DROPPED;i++) hl_gc_free_block(hl_gc_alloc_gen(NULL,64,MEM_KIND_NOPTR|MEM_ZERO));
}

static void *run( void *unused ) {
	int marker = 0;
	(void)unused;
	hl_register_thread(&marker);
	holder = (void**)hl_gc_alloc_gen(NULL,COUNT * sizeof(void*),MEM_KIND_RAW|MEM_ZERO);
	hl_add_root(&holder);
	if( strcmp(mode,"reuse") == 0 ) {
		hl_gc_enable(false);
		reuse("small blocks",48,COUNT,false);
		reuse("small blocks after a collection",48,COUNT,true);
		reuse("variable blocks",2000,COUNT / 4,false);
		reuse("variable blocks after a collection",2000,COUNT / 4,true);
		reuse("large blocks",1 << 20,8,false);
		reuse("large blocks after a collection",1 << 20,8,true);
		hl_gc_free_block(NULL);
		hl_gc_enable(true);
		churn();
	} else if( strcmp(mode,"reached") == 0 ) {
		reached();
		clear_stack();
		hl_gc_major();
	} else if( strcmp(mode,"twice") == 0 ) {
		void *block = hl_gc_alloc_gen(NULL,64,MEM_KIND_NOPTR|MEM_ZERO);
		hl_gc_free_block(block);
		hl_gc_free_block(block);
		// A thread's frees are checked when its batch goes in: by the next collection at the latest.
		hl_gc_major();
		fprintf(stderr,"FAIL: freeing a block twice was not caught\n");
		failures++;
	}
	hl_remove_root(&holder);
	hl_unregister_thread();
	return NULL;
}

int main( int argc, char **argv ) {
	mode = argc > 1 ? argv[1] : "reuse";
	hl_global_init();
#	ifdef _WIN32
	HANDLE thread = CreateThread(NULL,0,(LPTHREAD_START_ROUTINE)run,NULL,0,NULL);
	WaitForSingleObject(thread,INFINITE);
#	else
	pthread_t thread;
	pthread_create(&thread,NULL,run,NULL);
	pthread_join(thread,NULL);
#	endif
	if( failures ) return 1;
	if( strcmp(mode,"reuse") == 0 )
		puts("PASS: freed blocks are handed out again without a collection and stop counting towards one");
	return 0;
}
