/* windows.h before hl.h: its SDK headers do not build after hl.h's definitions. */
#ifdef _WIN32
#	include <windows.h>
#else
#	include <pthread.h>
#endif
#include <hl.h>
#include <stdio.h>
#include <string.h>

/* The check of young collections (HL_GC_YOUNG_VERIFY=2) against the blocks a thread's allocation buffer has reserved and
   not handed out, of a running thread and of one that has ended (the argument "ended"). Such a block is free and keeps the words it held before; a stale word on a stack that points at it
   makes a mark follow them. What only that reaches is garbage, which a young collection may leave unmarked: the check
   must not report it. */

#ifdef _MSC_VER
#	define NOINLINE __declspec(noinline)
#else
#	define NOINLINE __attribute__((noinline))
#endif

HL_API void hl_gc_enable(bool enabled);

#define BLOCKS 6000
/* More than a buffer reserves at once (GC_TLAB_RUN). */
#define RESERVED_BYTES 16384
/* Statics are no roots: these addresses keep nothing alive. */
static void **sources[BLOCKS];
static void *targets[BLOCKS];
static void **reserved;
static void *target;
/* The last blocks allocated, kept so that their pages stay. */
static void *kept_source, *kept_target;

static NOINLINE void scrub_stack(void) {
	volatile char junk[16384];
	for(int i=0;i<(int)sizeof(junk);i++) junk[i] = 0;
}

static NOINLINE void allocate(void) {
	for(int i=0;i<BLOCKS;i++) {
		targets[i] = hl_gc_alloc_gen(NULL,8,MEM_KIND_NOPTR|MEM_ZERO);
		sources[i] = hl_gc_alloc_gen(NULL,16,MEM_KIND_RAW|MEM_ZERO);
	}
	/* scattered, so that the blocks one buffer reserves point all over the targets */
	for(int i=0;i<BLOCKS;i++) sources[i][1] = targets[i * 1709 % BLOCKS];
	kept_source = sources[BLOCKS-1];
	kept_target = targets[BLOCKS-1];
}

/* Takes one block of each size, which reserves those after it, and finds a reserved block whose old words point at a
   target that is on its page's free list and not reserved. */
static NOINLINE int reserve(void) {
	unsigned char *taken = hl_gc_alloc_gen(NULL,16,MEM_KIND_RAW|MEM_ZERO);
	unsigned char *low = hl_gc_alloc_gen(NULL,8,MEM_KIND_NOPTR|MEM_ZERO);
	for(int i=0;i<BLOCKS-1;i++) {
		unsigned char *block = (unsigned char*)sources[i], *held;
		if( block <= taken || block > taken + 64 * 16 ) continue;
		held = sources[i][1];
		if( held <= low + RESERVED_BYTES || held >= (unsigned char*)kept_target ) continue;
		reserved = sources[i];
		target = held;
		return 1;
	}
	return 0;
}

/* As reserve, on a thread that then ends. */
static int found;
#ifdef _WIN32
static DWORD WINAPI reserving_thread(LPVOID argument) {
#else
static void *reserving_thread(void *argument) {
#endif
	void *marker = NULL;
	(void)argument;
	hl_register_thread(&marker);
	found = reserve();
	hl_unregister_thread();
	return 0;
}

static int reserve_on_thread(void) {
#ifdef _WIN32
	HANDLE thread = CreateThread(NULL,0,reserving_thread,NULL,0,NULL);
	if( thread == NULL ) return 0;
	int joined = WaitForSingleObject(thread,INFINITE) == WAIT_OBJECT_0;
	CloseHandle(thread);
	return joined && found;
#else
	pthread_t thread;
	if( pthread_create(&thread,NULL,reserving_thread,NULL) ) return 0;
	return pthread_join(thread,NULL) == 0 && found;
#endif
}

/* Allocates until the target is handed out again, and drops it. */
static NOINLINE int reuse_target(void) {
	for(int i=0;i<BLOCKS*8;i++)
		if( hl_gc_alloc_gen(NULL,8,MEM_KIND_NOPTR|MEM_ZERO) == target ) return 1;
	return 0;
}

/* In a frame of its own, below the stack's registered top, so its stale word is one the collector scans. */
static NOINLINE int run(int ended) {
	allocate();
	scrub_stack();
	hl_gc_major();
	if( !(ended ? reserve_on_thread() : reserve()) ) { fputs("FAIL: no reserved block with its old words\n",stderr); return 2; }
	scrub_stack();
	void * volatile stale = reserved;
	hl_gc_collect(); /* marks the reserved block, through the stale word */
	if( !reuse_target() ) { fputs("FAIL: the target was not handed out again\n",stderr); return 3; }
	scrub_stack();
	hl_gc_collect(); /* the target is young garbage that only the reserved block's old words reach */
	return stale == (void*)reserved ? 0 : 4;
}

int main(int argc, char **argv) {
	void *marker = NULL;
	hl_global_init();
	hl_register_thread(&marker);
	hl_gc_enable(false);
	hl_add_root(&kept_source);
	hl_add_root(&kept_target);
	int status = run(argc > 1 && strcmp(argv[1],"ended") == 0);
	if( status ) return status;
	hl_remove_root(&kept_source);
	hl_remove_root(&kept_target);
	hl_unregister_thread();
	hl_global_free();
	puts("PASS: the young check leaves out what only a reserved block's old words reach");
	return 0;
}
