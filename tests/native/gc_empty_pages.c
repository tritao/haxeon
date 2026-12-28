/* windows.h before hl.h: its SDK headers do not build after hl.h's definitions. */
#ifdef _WIN32
#	include <windows.h>
#else
#	include <pthread.h>
#	include <sys/mman.h>
#	include <unistd.h>
#endif
#include <hl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

HL_API void hl_gc_enable(bool enabled);
HL_API double hl_gc_heap_bytes(void);
HL_API double hl_gc_collections(void);
static void *anchor;
static int failures, finalizers, reused;
/* The span of the small blocks phase 0 allocated, all garbage once it returns. */
static unsigned char *small_low, *small_high;
static void finalize(void *value) { (void)value; finalizers++; }
static void *allocate(void *argument) {
	int marker = 0, phase = *(int*)argument;
	hl_register_thread(&marker);
	/* Mode 4 uses a separate worker for each mutation so young pointers never
	   appear on the collector thread's conservative stack. */
	if( phase == 2 ) {
		void **middle = hl_gc_alloc_gen(NULL,3*sizeof(void*),MEM_KIND_RAW|MEM_ZERO);
		middle[0] = hl_gc_alloc_gen(NULL,1<<20,MEM_KIND_NOPTR|MEM_ZERO);
		*(unsigned char*)middle[0] = 42;
		middle[1] = hl_gc_alloc_gen(NULL,2<<20,MEM_KIND_NOPTR|MEM_ZERO);
		((void**)anchor)[0] = middle;
		hl_gc_write_barrier(anchor,sizeof(void*));
		hl_unregister_thread();
		return NULL;
	}
	if( phase == 3 ) {
		void **middle = ((void**)anchor)[0];
		middle[1] = NULL;
		middle[2] = hl_gc_alloc_gen(NULL,512<<10,MEM_KIND_NOPTR|MEM_ZERO);
		*(unsigned char*)middle[2] = 43;
		hl_gc_write_barrier(middle+1,2*sizeof(void*));
		hl_unregister_thread();
		return NULL;
	}
	if( phase == 0 ) {
		anchor = hl_gc_alloc_gen(NULL,8<<20,MEM_KIND_NOPTR|MEM_ZERO);
		hl_add_root(&anchor);
		memset(anchor,0x5a,8<<20);
		for(int i=0;i<(64<<20)/24;i++) {
			unsigned char *p = hl_gc_alloc_gen(NULL,24,MEM_KIND_RAW|MEM_ZERO);
			if( !small_low || p < small_low ) small_low = p;
			if( p > small_high ) small_high = p;
			memset(p,0xa5,24);
		}
	} else {
		for(int round=0;round<1000;round++) {
			unsigned char *again = hl_gc_alloc_gen(NULL,24,MEM_KIND_RAW);
			if( again >= small_low && again <= small_high ) reused++;
			memset(again,0xa5,24);
			for(int size=1;size<=40;size++) {
				unsigned char *p = hl_gc_alloc_gen(NULL,size,MEM_KIND_RAW|MEM_ZERO);
				int allocated = hl_gc_get_memsize(p);
				for(int index=0;index<allocated;index++) if(p[index] != 0) failures++;
				memset(p,0xa5,allocated);
				p = hl_gc_alloc_gen(NULL,size,MEM_KIND_RAW);
				allocated = hl_gc_get_memsize(p);
				for(int index=size;index<allocated;index++) if(p[index] != 0) failures++;
				memset(p,0xa5,allocated);
			}
		}
	}
	for(int i=0;i<1024;i++) {
		void **p = hl_gc_alloc_gen(NULL,2*sizeof(void*),MEM_KIND_FINALIZER|MEM_ZERO);
		p[0] = (void*)finalize;
	}
	hl_unregister_thread();
	return NULL;
}
#ifdef _WIN32
static DWORD WINAPI allocate_thread(LPVOID phase) {
	allocate(phase);
	return 0;
}
#endif
/* Allocates on a thread of its own and waits for it. */
static int run(int phase) {
#ifdef _WIN32
	HANDLE thread = CreateThread(NULL,0,allocate_thread,&phase,0,NULL);
	if( thread == NULL ) return 0;
	int joined = WaitForSingleObject(thread,INFINITE) == WAIT_OBJECT_0;
	CloseHandle(thread);
	return joined;
#else
	pthread_t thread;
	if(pthread_create(&thread,NULL,allocate,&phase)) return 0;
	return pthread_join(thread,NULL)==0;
#endif
}
#ifdef __linux__
/* The first system page of phase 0's small blocks that is resident, or NULL. */
static void *resident_small(void) {
	long os_page = sysconf(_SC_PAGESIZE);
	for(uintptr_t at=(uintptr_t)small_low & ~(uintptr_t)(os_page-1); at<=(uintptr_t)small_high; at+=os_page) {
		unsigned char resident = 0;
		if( mincore((void*)at,os_page,&resident) == 0 && (resident & 1) ) return (void*)at;
	}
	return NULL;
}
#endif
int main(int argc, char **argv) {
	int marker=0, mode;
	if(argc!=2) return 2;
	mode=atoi(argv[1]);
	hl_global_init(); hl_register_thread(&marker); hl_gc_enable(false);
	if(mode == 4) {
		/* Separate size classes keep anchor and middle on distinct cards. */
		anchor = hl_gc_alloc_gen(NULL,512,MEM_KIND_RAW|MEM_ZERO);
		hl_add_root(&anchor);
		hl_gc_major();
		if(!run(2)) return 3;
		hl_gc_collect();
		if(!run(3)) return 3;
		hl_gc_collect(); /* Retrace through the unchanged anchor, release the 2 MiB page. */
		hl_gc_collect(); /* Retrace through the newly promoted middle without further writes. */
		hl_gc_trim();
		void **middle = ((void**)anchor)[0];
		if(*(unsigned char*)middle[0] != 42 || *(unsigned char*)middle[2] != 43) return 18;
		if(hl_gc_heap_bytes() >= 3*(double)(1<<20)) return 19;
		hl_remove_root(&anchor);
		hl_unregister_thread(); hl_global_free();
		return 0;
	}
	if(!run(0)) return 3;
	/* Start with an allocation-triggered collection on the dirty heap. The following explicit collection must
	   discard even the pages the automatic sweep offered to Linux for lazy reclamation. */
	if(mode == 2 || mode == 3 || mode == 5) {
		double before = hl_gc_collections();
		hl_gc_enable(true);
		hl_gc_alloc_noptr(1024);
		hl_gc_enable(false);
		if(mode != 3 && hl_gc_collections() <= before) { fprintf(stderr,"automatic collection did not run\n"); return 17; }
	}
	if(mode == 5) {
#ifdef __linux__
		/* The sweeper keeps the pages' memory for reuse, and gives it back once no collection has come for a while. */
		double collections = hl_gc_collections();
		usleep(500000);
		if(!resident_small()) { fprintf(stderr,"reusable pages lost their memory at once\n"); return 20; }
		for(int wait=0;wait<200 && resident_small();wait++) usleep(100000);
		if(hl_gc_collections() != collections) return 21;
#endif
	} else if(mode == 3) hl_gc_collect();
	else hl_gc_major();
	double heap=hl_gc_heap_bytes();
	if(heap > (8+4+2)*(double)(1<<20)) { fprintf(stderr,"budget exceeded: %.0f\n",heap); return 4; }
	if(mode && heap <= 9*(double)(1<<20)) { fprintf(stderr,"no empty-page retention: %.0f\n",heap); return 5; }
#ifdef __linux__
	/* Retained pages stay mapped but give their memory back: none of phase 0's small blocks is resident. */
	void *at = resident_small();
	if(at) { fprintf(stderr,"empty page still resident: %p\n",at); return 10; }
#endif
	if(mode == 3) hl_gc_major();
	if(finalizers != 1024 || !run(1)) return 6;
	if(failures || (mode && !reused)) { fprintf(stderr,"zeroing/reuse failure: %d %d\n",failures,reused); return 7; }
	hl_gc_major(); hl_gc_major();
	if(finalizers != 2048) return 8;
	hl_remove_root(&anchor); anchor=NULL;
	for(int i=0;i<6;i++) hl_gc_major();
	heap=hl_gc_heap_bytes();
	if(heap > 2*(double)(1<<20)) { fprintf(stderr,"old peak not shed: %.0f\n",heap); return 9; }
	/* A collection the program does not ask to finish (hl_gc_collect, as at frame ends and between requests) leaves the
	   empty pages to the sweeper thread, which gives them back after the pause. */
	for(int i=0;i<32*1024;i++) hl_gc_alloc_noptr(1024);
	if(hl_gc_heap_bytes() < 24*(double)(1<<20)) { fprintf(stderr,"garbage not allocated: %.0f\n",hl_gc_heap_bytes()); return 11; }
	hl_gc_collect();
	for(int wait=0; wait<500 && hl_gc_heap_bytes() > (4+2)*(double)(1<<20); wait++) {
#ifdef _WIN32
		Sleep(10);
#else
		usleep(10000);
#endif
	}
	heap=hl_gc_heap_bytes();
	if(heap > (4+2)*(double)(1<<20)) { fprintf(stderr,"empty pages not given back after a collection: %.0f\n",heap); return 12; }
	/* hl_gc_trim synchronously unmaps all empty pages left by an async collection or retained in the budget pool. */
	void *kept = hl_gc_alloc_gen(NULL,1024,MEM_KIND_NOPTR|MEM_ZERO);
	memset(kept,0x3c,1024);
	hl_add_root(&kept);
	for(int i=0;i<32*1024;i++) hl_gc_alloc_noptr(1024);
	if(hl_gc_heap_bytes() < 24*(double)(1<<20)) { fprintf(stderr,"trim garbage not allocated: %.0f\n",hl_gc_heap_bytes()); return 13; }
	hl_gc_collect();
	hl_gc_trim();
	heap=hl_gc_heap_bytes();
	if(heap > 2*(double)(1<<20)) { fprintf(stderr,"hl_gc_trim did not release empty pages synchronously: %.0f\n",heap); return 14; }
	for(int i=0;i<1024;i++) if(((unsigned char*)kept)[i] != 0x3c) { fprintf(stderr,"live block corrupted across hl_gc_trim\n"); return 15; }
	unsigned char *fresh = hl_gc_alloc_gen(NULL,64,MEM_KIND_RAW|MEM_ZERO);
	for(int i=0;i<64;i++) if(fresh[i] != 0) { fprintf(stderr,"post-trim MEM_ZERO allocation not zeroed\n"); return 16; }
	hl_remove_root(&kept);
	kept = NULL;
	hl_unregister_thread(); hl_global_free();
	puts("PASS: empty-page budget, reuse, release, zeroing, padding, finalizers and heap shrink, in the pause and after it");
	return 0;
}
