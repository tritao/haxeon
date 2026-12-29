// Allocation and sweeping for Haxeon's wasm32 (linear-memory) backend.
//
// Haxeon links this module into every wasm32 output (docs/design/WASM_LINEAR_RUNTIME.md). It owns the heap's free
// lists; the guest marks live blocks and then calls haxeon_heap_sweep. The module has no data, globals or stack
// of its own: all state is the hx_heap the guest reserves and passes in, laid out as WasmLayout.HEAP_STATE_*.
//
// Every heap block starts with a 16-byte header (WasmLayout.GC_BLOCK_*): its size including the header, flags
// (magic, allocated, marked, scan references), the owner the collector traces from, and a link that chains free
// blocks. Free blocks below SMALL_LIMIT sit on a list for their exact size, so a matching request pops one; larger
// ones sit on one list. A request without an exact match bumps through the region: one free block taken off a list
// and handed out from its start. What is left of the region always has a free block's header, so the heap can be
// walked at any time.

#include <stdint.h>

#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#define HEADER_SIZE 16u
#define SIZE_OFFSET 0
#define FLAGS_OFFSET 4
#define OWNER_OFFSET 8
#define LINK_OFFSET 12
#define BLOCK_MAGIC 0x48470000u
#define BLOCK_MAGIC_MASK 0xffff0000u
#define BLOCK_ALLOCATED 1u
#define BLOCK_MARKED 2u
#define BLOCK_SCAN_REFERENCES 4u
#define MIN_ALLOCATION_BUDGET 262144
#define MAX_ALLOCATION_BUDGET 0x40000000u
#define SMALL_LIMIT 1024u
#define CLASS_COUNT (SMALL_LIMIT / 8u)
// Blocks are at least a header long, so no block belongs to the first two classes; they hold the region's bounds,
// which keeps hx_heap the size the guest reserves.
#define REGION_CURSOR 0
#define REGION_END 1
#define INLINE_ZERO_LIMIT 192u
#define FLAG_STRESS 1u
#define FLAG_STATS 2u

typedef struct {
	uint32_t heap_start;
	uint32_t heap_top;
	int32_t budget;
	uint32_t live_bytes;
	uint32_t large_head;
	uint32_t flags;
	uint32_t allocation_count;
	uint32_t allocation_bytes;
	uint32_t largest_allocation;
	uint32_t collection_count;
	uint32_t classes[CLASS_COUNT];
} hx_heap;

// Marks from the guest's roots and then calls haxeon_heap_sweep.
__attribute__((import_module("haxeon_guest"), import_name("collect"))) extern void guest_collect(void);

#define WORD(address, offset) (*(uint32_t *)(uintptr_t)((address) + (offset)))

static uint32_t memory_bytes(void) {
	return (uint32_t)__builtin_wasm_memory_size(0) * 65536u;
}

static void push_free(hx_heap *heap, uint32_t block, uint32_t size) {
	uint32_t *head = size < SMALL_LIMIT ? &heap->classes[size >> 3] : &heap->large_head;
	WORD(block, SIZE_OFFSET) = size;
	WORD(block, FLAGS_OFFSET) = BLOCK_MAGIC;
	WORD(block, OWNER_OFFSET) = 0;
	WORD(block, LINK_OFFSET) = *head;
	*head = block;
}

// Returns what is left of the region to the free lists. Every size is a multiple of 8, and a remainder shorter than
// a header is handed out with the last block, so it is either empty or a whole block.
static void retire_region(hx_heap *heap) {
	uint32_t cursor = heap->classes[REGION_CURSOR], size = heap->classes[REGION_END] - cursor;
	heap->classes[REGION_CURSOR] = heap->classes[REGION_END] = 0;
	if (size != 0)
		push_free(heap, cursor, size);
}

// Carves `size` bytes off the start of the region, writing the block's size to its header; 0 when it does not fit.
static uint32_t bump(hx_heap *heap, uint32_t size) {
	uint32_t block = heap->classes[REGION_CURSOR], available = heap->classes[REGION_END] - block;
	if (available < size)
		return 0;
	if (available - size < HEADER_SIZE)
		size = available;
	else {
		WORD(block + size, SIZE_OFFSET) = available - size;
		WORD(block + size, FLAGS_OFFSET) = BLOCK_MAGIC;
		WORD(block + size, OWNER_OFFSET) = 0;
	}
	WORD(block, SIZE_OFFSET) = size;
	heap->classes[REGION_CURSOR] = block + size;
	return block;
}

// Makes a free block of at least `size` bytes the region: the first large one that fits, else the smallest larger
// size class that has one. 0 when there is none.
static int refill_region(hx_heap *heap, uint32_t size) {
	uint32_t block = 0, previous = 0;
	for (uint32_t candidate = heap->large_head; candidate != 0; candidate = WORD(candidate, LINK_OFFSET)) {
		if (WORD(candidate, SIZE_OFFSET) >= size) {
			block = candidate;
			if (previous == 0)
				heap->large_head = WORD(block, LINK_OFFSET);
			else
				WORD(previous, LINK_OFFSET) = WORD(block, LINK_OFFSET);
			break;
		}
		previous = candidate;
		HAXEON_FUEL_BACKEDGE();
	}
	for (uint32_t index = size >> 3; block == 0 && index < CLASS_COUNT; index++) {
		if (heap->classes[index] != 0) {
			block = heap->classes[index];
			heap->classes[index] = WORD(block, LINK_OFFSET);
		}
		HAXEON_FUEL_BACKEDGE();
	}
	if (block == 0)
		return 0;
	retire_region(heap);
	heap->classes[REGION_CURSOR] = block;
	heap->classes[REGION_END] = block + WORD(block, SIZE_OFFSET);
	return 1;
}

// Returns a free block of at least `size` bytes, its size in its header (the only out-parameter that needs no C
// stack, which the module has none of); 0 when none fits.
static uint32_t take_free(hx_heap *heap, uint32_t size) {
	if (size < SMALL_LIMIT) {
		uint32_t *head = &heap->classes[size >> 3];
		uint32_t block = *head;
		if (block != 0) {
			*head = WORD(block, LINK_OFFSET);
			return block;
		}
	}
	uint32_t block = bump(heap, size);
	if (block == 0 && refill_region(heap, size))
		block = bump(heap, size);
	return block;
}

// Clears a reused block's payload for Haxe's zero defaults; its header is written in full. Short payloads, nearly
// all of them, are cheaper to store than to pass to memory.fill, which engines call out of line (volatile keeps
// clang from turning the loop back into one).
static void clear_payload(uint32_t block, uint32_t size) {
	if (size > INLINE_ZERO_LIMIT) {
		__builtin_memset((void *)(uintptr_t)(block + HEADER_SIZE), 0, size - HEADER_SIZE);
		return;
	}
	for (uint32_t at = block + HEADER_SIZE, end = block + size; at < end; at += 8u) {
		*(volatile uint64_t *)(uintptr_t)at = 0;
		HAXEON_FUEL_BACKEDGE();
	}
}

// Grows memory to hold `end` bytes, and by at least half of what it already has, so that a filling heap grows, and
// collects for want of room, a logarithmic number of times. Pages never written are not resident, so the headroom
// costs address space only. An embedder's memory limit may leave room for the request but not for the headroom.
static void grow_memory(uint32_t end) {
	uint32_t pages = (uint32_t)__builtin_wasm_memory_size(0);
	uint32_t needed = memory_bytes() >= end ? 0 : (end - memory_bytes() + 65535u) / 65536u;
	uint32_t wanted = pages / 2u > needed && pages / 2u <= 65535u - pages ? pages / 2u : needed;
	if (__builtin_wasm_memory_grow(0, wanted) == (__SIZE_TYPE__)-1 &&
		needed != 0 && __builtin_wasm_memory_grow(0, needed) == (__SIZE_TYPE__)-1)
		__builtin_trap();
}

// The next collection comes after allocating twice as many bytes as the last one kept, so the heap settles near three
// times its live size. A collection costs about what the live set and the heap do, so the headroom sets how much of a
// run it takes: twice the live size rather than once halves the collections, and more than that gains little.
static void replenish_budget(hx_heap *heap, uint32_t size) {
	int32_t next = heap->live_bytes >= MAX_ALLOCATION_BUDGET / 2u ? (int32_t)MAX_ALLOCATION_BUDGET
		: (int32_t)(heap->live_bytes * 2u);
	if (next < MIN_ALLOCATION_BUDGET)
		next = MIN_ALLOCATION_BUDGET;
	heap->budget = next - (int32_t)size;
}

static void collect(hx_heap *heap, uint32_t size) {
	guest_collect();
	if ((heap->flags & FLAG_STRESS) == 0)
		replenish_budget(heap, size);
}

/** Returns a zeroed payload of at least `requested` bytes. */
__attribute__((export_name("haxeon_heap_alloc"))) uint32_t haxeon_heap_alloc(hx_heap *heap, uint32_t requested) {
	if (requested > 0x7FFFFFFFu - HEADER_SIZE - 7u)
		__builtin_trap();
	uint32_t payload = (requested + 7u) & ~7u, size = payload + HEADER_SIZE;
	if (heap->flags & FLAG_STATS) {
		heap->allocation_count++;
		heap->allocation_bytes += payload;
		if (heap->largest_allocation < payload)
			heap->largest_allocation = payload;
	}
	int collected = 0;
	if (heap->flags & FLAG_STRESS) {
		guest_collect();
		collected = 1;
	} else if (heap->budget < (int32_t)size) {
		collect(heap, size);
		collected = 1;
	} else
		heap->budget -= (int32_t)size;
	uint32_t block = take_free(heap, size);
	// Collection on memory pressure is mandatory even before the budget runs out.
	int pressed = 0;
	if (block == 0 && !collected && (memory_bytes() < heap->heap_top || memory_bytes() - heap->heap_top < size)) {
		collect(heap, size);
		block = take_free(heap, size);
		pressed = 1;
	}
	if (block != 0)
		// Grown pages are already zero.
		clear_payload(block, WORD(block, SIZE_OFFSET));
	else {
		block = heap->heap_top;
		if (size > 0xFFFF0000u - block)
			__builtin_trap();
		uint32_t end = block + size;
		// The collector's mark stack grows memory above the heap a page at a time, so the request may fit after a
		// collection that reclaimed nothing for it. Grow all the same, or every further page would collect again.
		if (pressed || memory_bytes() < end)
			grow_memory(end);
		heap->heap_top = end;
		WORD(block, SIZE_OFFSET) = size;
	}
	WORD(block, FLAGS_OFFSET) = BLOCK_MAGIC | BLOCK_ALLOCATED | BLOCK_SCAN_REFERENCES;
	WORD(block, OWNER_OFFSET) = block + HEADER_SIZE;
	WORD(block, LINK_OFFSET) = 0;
	return block + HEADER_SIZE;
}

/**
 * Frees every allocated block the guest did not mark, clears the marks, and rebuilds the free lists from runs of
 * adjacent free blocks. Traps on a malformed block, which means the heap was corrupted.
 */
__attribute__((export_name("haxeon_heap_sweep"))) void haxeon_heap_sweep(hx_heap *heap) {
	// Empties the lists and the region, whose bounds sit in the first two classes; the walk finds them all again.
	for (uint32_t index = 0; index < CLASS_COUNT; index++) {
		heap->classes[index] = 0;
		HAXEON_FUEL_BACKEDGE();
	}
	heap->large_head = 0;
	heap->collection_count++;
	uint32_t live = 0, run_start = 0, top = heap->heap_top;
	for (uint32_t block = heap->heap_start; block < top;) {
		uint32_t size = WORD(block, SIZE_OFFSET), flags = WORD(block, FLAGS_OFFSET);
		if (size < HEADER_SIZE || (size & 7u) != 0 || size > top - block || (flags & BLOCK_MAGIC_MASK) != BLOCK_MAGIC)
			__builtin_trap();
		if ((flags & (BLOCK_ALLOCATED | BLOCK_MARKED)) == (BLOCK_ALLOCATED | BLOCK_MARKED)) {
			live += size;
			if (run_start != 0)
				push_free(heap, run_start, block - run_start);
			run_start = 0;
			WORD(block, FLAGS_OFFSET) = flags & ~BLOCK_MARKED;
		} else if (run_start == 0)
			run_start = block;
		block += size;
		HAXEON_FUEL_BACKEDGE();
	}
	if (run_start != 0)
		push_free(heap, run_start, top - run_start);
	heap->live_bytes = live;
}
