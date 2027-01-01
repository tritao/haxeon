// Allocation and sweeping for Haxeon's wasm32 (linear-memory) backend.
//
// Haxeon links this module into every wasm32 output (docs/design/WASM_LINEAR_RUNTIME.md). It owns the heap's free
// lists; the guest marks live blocks and then calls haxeon_heap_sweep. The module has no data, globals or stack
// of its own: all state is the hx_heap the guest reserves and passes in, laid out as WasmLayout.HEAP_STATE_*.
//
// Every heap block starts with an 8-byte header (WasmLayout.GC_BLOCK_*) of two words, so payloads are 8-byte aligned:
//   +0  the size including the header, a multiple of 8, with the flags (allocated, marked, scan references) in the
//       three bits that leaves free;
//   +4  in an allocated block the payload's own address, by which the collector tells a reference from a word that
//       happens to point into the heap. Its low bit is set on a reference array's backing block, whose last word holds
//       the owning array (the guest writes both). In a free block, the next one on its list.
// A block is at least MIN_BLOCK_SIZE. Free blocks below SMALL_LIMIT sit on a list for their exact size, so a
// matching request pops one; larger ones sit on one list. A request without an exact match bumps through the region: one free block taken off a list
// and handed out from its start. What is left of the region always has a free block's header, so the heap can be
// walked at any time.
//
// With FLAG_GENERATIONAL the collector has two generations and moves nothing: a block that survives a collection keeps
// its mark, which makes it old. A minor collection marks from the roots and from the old blocks on dirty cards, where
// marking stops at every old block, and sweeps only the blocks allocated since the last collection, listed in the
// nursery. The guest dirties a card after every store into memory. A major collection clears the marks first and sweeps
// the whole heap.

#include <stdint.h>

#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#define HEADER_SIZE 8u
#define MIN_BLOCK_SIZE 16u
#define SIZE_FLAGS_OFFSET 0
#define OWNER_OFFSET 4
#define LINK_OFFSET 4
#define BLOCK_FLAGS 7u
#define BLOCK_OWNED_ARRAY 1u
#define BLOCK_ALLOCATED 1u
#define BLOCK_MARKED 2u
#define BLOCK_SCAN_REFERENCES 4u
#define MIN_ALLOCATION_BUDGET 262144
#define MAX_ALLOCATION_BUDGET 0x40000000u
#define SMALL_LIMIT 1024u
#define CLASS_COUNT (SMALL_LIMIT / 8u)
// Blocks are at least MIN_BLOCK_SIZE long, so no block belongs to the first two classes; they hold the region's bounds,
// which keeps hx_heap the size the guest reserves.
#define REGION_CURSOR 0
#define REGION_END 1
#define INLINE_ZERO_LIMIT 192u
#define FLAG_STRESS 1u
#define FLAG_STATS 2u
#define FLAG_GENERATIONAL 4u
// A card is 512 bytes. The table covers 32 MiB; addresses further apart share a card, which only costs scanning.
#define CARD_SHIFT 9u
#define CARD_COUNT 65536u
// A minor collection comes when the nursery's size was allocated, or the nursery list is full. The size doubles while
// much of it survives, as it does when the program builds structures larger than it, and halves back when little does.
#define MIN_NURSERY_BYTES 0x400000u
#define MAX_NURSERY_BYTES 0x1000000u
#define NURSERY_CAPACITY 0x80000u
// A major collection comes when the old blocks have grown to twice what the last one kept, and by at least this much.
#define MIN_MAJOR_GROWTH 0x1000000u
// Under stress every allocation collects, and every this many collections is a major one.
#define STRESS_MAJOR_PERIOD 8u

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
	// The payload of the list of blocks allocated since the last collection, 0 until the first one, and its length.
	uint32_t nursery;
	uint32_t nursery_count;
	// The payload of the crossing map: for each card from heap_start's, the lowest old block covering it, or 0.
	uint32_t map;
	uint32_t map_cards;
	uint32_t old_bytes;
	uint32_t old_limit;
	// Whether the collection now running is minor; a collection the guest starts itself is major.
	uint32_t minor;
	uint32_t want_major;
	// Where haxeon_heap_remembered stands.
	uint32_t scan_card;
	uint32_t scan_block;
	uint32_t scanned;
	uint32_t nursery_bytes;
	uint8_t cards[CARD_COUNT];
} hx_heap;

// The guest addresses the card table itself (WasmLayout.HEAP_STATE_CARDS).
_Static_assert(__builtin_offsetof(hx_heap, cards) == 40 + CLASS_COUNT * 4 + 12 * 4, "card table offset");

// Marks from the guest's roots and then calls haxeon_heap_sweep.
__attribute__((import_module("haxeon_guest"), import_name("collect"))) extern void guest_collect(void);

#define WORD(address, offset) (*(uint32_t *)(uintptr_t)((address) + (offset)))
#define BLOCK_SIZE(block) (WORD(block, SIZE_FLAGS_OFFSET) & ~BLOCK_FLAGS)

static uint32_t memory_bytes(void) {
	return (uint32_t)__builtin_wasm_memory_size(0) * 65536u;
}

static void push_free(hx_heap *heap, uint32_t block, uint32_t size) {
	uint32_t *head = size < SMALL_LIMIT ? &heap->classes[size >> 3] : &heap->large_head;
	WORD(block, SIZE_FLAGS_OFFSET) = size;
	WORD(block, LINK_OFFSET) = *head;
	*head = block;
}

// Returns what is left of the region to the free lists. Every size is a multiple of 8, and a remainder shorter than
// a block is handed out with the last one, so it is either empty or a whole block.
static void retire_region(hx_heap *heap) {
	uint32_t cursor = heap->classes[REGION_CURSOR], size = heap->classes[REGION_END] - cursor;
	heap->classes[REGION_CURSOR] = heap->classes[REGION_END] = 0;
	if (size != 0)
		push_free(heap, cursor, size);
}

// Carves `size` bytes off the start of the region, writing the block's size to its header; 0 when it does not fit.
__attribute__((always_inline)) static inline uint32_t bump(hx_heap *heap, uint32_t size) {
	uint32_t block = heap->classes[REGION_CURSOR], available = heap->classes[REGION_END] - block;
	if (available < size)
		return 0;
	if (available - size < MIN_BLOCK_SIZE)
		size = available;
	else {
		WORD(block + size, SIZE_FLAGS_OFFSET) = available - size;
		WORD(block + size, LINK_OFFSET) = 0;
	}
	WORD(block, SIZE_FLAGS_OFFSET) = size;
	heap->classes[REGION_CURSOR] = block + size;
	return block;
}

// Makes a free block of at least `size` bytes the region: the first large one that fits, else the smallest larger
// size class that has one. 0 when there is none.
static int refill_region(hx_heap *heap, uint32_t size) {
	uint32_t block = 0, previous = 0;
	for (uint32_t candidate = heap->large_head; candidate != 0; candidate = WORD(candidate, LINK_OFFSET)) {
		if (BLOCK_SIZE(candidate) >= size) {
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
	heap->classes[REGION_END] = block + BLOCK_SIZE(block);
	return 1;
}

// Returns a free block of at least `size` bytes, its size in its header (the only out-parameter that needs no C
// stack, which the module has none of); 0 when none fits.
__attribute__((always_inline)) static inline uint32_t take_free(hx_heap *heap, uint32_t size) {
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
// run it takes: twice the live size rather than once halves the collections, and more than that gains little. A minor
// collection costs what survives it, so generations collect every NURSERY_BYTES instead.
static void replenish_budget(hx_heap *heap, uint32_t size) {
	int32_t next = heap->live_bytes >= MAX_ALLOCATION_BUDGET / 2u ? (int32_t)MAX_ALLOCATION_BUDGET
		: (int32_t)(heap->live_bytes * 2u);
	if (next < MIN_ALLOCATION_BUDGET)
		next = MIN_ALLOCATION_BUDGET;
	if (heap->flags & FLAG_GENERATIONAL)
		next = heap->nursery_bytes != 0 ? (int32_t)heap->nursery_bytes : (int32_t)MIN_NURSERY_BYTES;
	heap->budget = next - (int32_t)size;
}

static void collect(hx_heap *heap, uint32_t size) {
	heap->minor = heap->nursery != 0 && !heap->want_major;
	if ((heap->flags & FLAG_STRESS) != 0 && (heap->collection_count + 1u) % STRESS_MAJOR_PERIOD == 0)
		heap->minor = 0;
	guest_collect();
	if ((heap->flags & FLAG_STRESS) == 0)
		replenish_budget(heap, size);
}

// Takes a block of `size` bytes at the top of the heap, growing memory when `grow` or when it does not fit.
static uint32_t extend(hx_heap *heap, uint32_t size, int grow) {
	uint32_t block = heap->heap_top;
	if (size > 0xFFFF0000u - block)
		__builtin_trap();
	uint32_t end = block + size;
	if (grow || memory_bytes() < end)
		grow_memory(end);
	heap->heap_top = end;
	WORD(block, SIZE_FLAGS_OFFSET) = size;
	return block;
}

static void write_header(uint32_t block, uint32_t flags) {
	WORD(block, SIZE_FLAGS_OFFSET) |= BLOCK_ALLOCATED | flags;
	WORD(block, OWNER_OFFSET) = block + HEADER_SIZE;
}

// A zeroed block for the collector's own tables: marked, so no minor collection looks at it, and holding no references.
static uint32_t take_table(hx_heap *heap, uint32_t payload) {
	uint32_t size = ((payload + 7u) & ~7u) + HEADER_SIZE, block = take_free(heap, size);
	if (block != 0)
		clear_payload(block, BLOCK_SIZE(block));
	else {
		// Memory above the top may hold what the mark stack left.
		// Memory above the top is zero, as for any allocation there: the mark stack clears what it pops.
		block = extend(heap, size, 0);
	}
	write_header(block, BLOCK_MARKED);
	return block + HEADER_SIZE;
}

// Makes the crossing map cover every card below `end`, keeping its entries.
static void reserve_map(hx_heap *heap, uint32_t end) {
	uint32_t cards = (end >> CARD_SHIFT) - (heap->heap_start >> CARD_SHIFT) + 1u;
	if (cards <= heap->map_cards)
		return;
	uint32_t capacity = cards * 2u, old = heap->map, map = take_table(heap, capacity * 4u);
	if (old != 0) {
		__builtin_memcpy((void *)(uintptr_t)map, (void *)(uintptr_t)old, heap->map_cards * 4u);
		push_free(heap, old - HEADER_SIZE, BLOCK_SIZE(old - HEADER_SIZE));
	}
	heap->map = map;
	heap->map_cards = capacity;
}

// Records an old block in the crossing map, which must cover it.
static void note_old(hx_heap *heap, uint32_t block, uint32_t size) {
	uint32_t base = heap->heap_start >> CARD_SHIFT;
	for (uint32_t card = (block >> CARD_SHIFT) - base, last = ((block + size - 1u) >> CARD_SHIFT) - base; card <= last;
		card++) {
		uint32_t *entry = (uint32_t *)(uintptr_t)(heap->map + card * 4u);
		if (*entry == 0 || *entry > block)
			*entry = block;
		HAXEON_FUEL_BACKEDGE();
	}
}

/** Returns a zeroed payload of at least `requested` bytes. */
__attribute__((export_name("haxeon_heap_alloc"))) uint32_t haxeon_heap_alloc(hx_heap *heap, uint32_t requested) {
	if (requested > 0x7FFFFFFFu - HEADER_SIZE - 7u)
		__builtin_trap();
	uint32_t payload = (requested + 7u) & ~7u;
	uint32_t size = payload + HEADER_SIZE < MIN_BLOCK_SIZE ? MIN_BLOCK_SIZE : payload + HEADER_SIZE;
	if (heap->flags & FLAG_STATS) {
		heap->allocation_count++;
		heap->allocation_bytes += payload;
		if (heap->largest_allocation < payload)
			heap->largest_allocation = payload;
	}
	int collected = 0;
	if ((heap->flags & FLAG_STRESS) || heap->budget < (int32_t)size || heap->nursery_count == NURSERY_CAPACITY) {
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
		clear_payload(block, BLOCK_SIZE(block));
	else
		// The collector's mark stack grows memory above the heap a page at a time, so the request may fit after a
		// collection that reclaimed nothing for it. Grow all the same, or every further page would collect again.
		block = extend(heap, size, pressed);
	write_header(block, BLOCK_SCAN_REFERENCES);
	if (heap->nursery != 0)
		WORD(heap->nursery + heap->nursery_count++ * 4u, 0) = block;
	return block + HEADER_SIZE;
}

// Checks a header met walking the heap; a malformed one means the heap was corrupted.
static void check_block(uint32_t block, uint32_t word, uint32_t top) {
	uint32_t size = word & ~BLOCK_FLAGS;
	if (size < MIN_BLOCK_SIZE || size > top - block ||
		((word & BLOCK_ALLOCATED) != 0 && (WORD(block, OWNER_OFFSET) & ~BLOCK_OWNED_ARRAY) != block + HEADER_SIZE))
		__builtin_trap();
}

/** Starts a collection, before the guest marks its roots: a major one forgets which blocks are old. */
__attribute__((export_name("haxeon_heap_begin"))) void haxeon_heap_begin(hx_heap *heap) {
	heap->scan_card = heap->scan_block = heap->scanned = 0;
	if ((heap->flags & FLAG_GENERATIONAL) == 0 || heap->minor)
		return;
	for (uint32_t block = heap->heap_start, top = heap->heap_top; block < top;) {
		uint32_t word = WORD(block, SIZE_FLAGS_OFFSET);
		check_block(block, word, top);
		WORD(block, SIZE_FLAGS_OFFSET) = word & ~BLOCK_MARKED;
		block += word & ~BLOCK_FLAGS;
		HAXEON_FUEL_BACKEDGE();
	}
}

/**
 * In a minor collection, the payload of the next old block on a dirty card, whose references the guest traces; 0 when
 * there is none left.
 */
__attribute__((export_name("haxeon_heap_remembered"))) uint32_t haxeon_heap_remembered(hx_heap *heap) {
	if (!heap->minor)
		return 0;
	uint32_t base = heap->heap_start >> CARD_SHIFT, top = heap->heap_top;
	uint32_t count = (top >> CARD_SHIFT) - base + 1u;
	if (count > heap->map_cards)
		count = heap->map_cards;
	for (; heap->scan_card < count; heap->scan_card++, heap->scan_block = 0) {
		uint32_t card = base + heap->scan_card;
		HAXEON_FUEL_BACKEDGE();
		if (!heap->cards[card & (CARD_COUNT - 1u)])
			continue;
		uint32_t block = heap->scan_block != 0 ? heap->scan_block : WORD(heap->map + heap->scan_card * 4u, 0);
		if (block == 0)
			continue;
		uint32_t start = card << CARD_SHIFT, end = start + (1u << CARD_SHIFT);
		while (block < end && block < top) {
			uint32_t word = WORD(block, SIZE_FLAGS_OFFSET), size = word & ~BLOCK_FLAGS;
			check_block(block, word, top);
			uint32_t wanted = BLOCK_ALLOCATED | BLOCK_MARKED | BLOCK_SCAN_REFERENCES;
			// A block larger than a card is returned for its first dirty one.
			if (block + size > start && (word & wanted) == wanted && block != heap->scanned) {
				heap->scanned = block;
				heap->scan_block = block + size;
				return block + HEADER_SIZE;
			}
			block += size;
			HAXEON_FUEL_BACKEDGE();
		}
	}
	return 0;
}

// Frees a run of dead young blocks, giving it back to the region when the region starts where it ends.
static void free_run(hx_heap *heap, uint32_t start, uint32_t end) {
	if (end == heap->classes[REGION_CURSOR] && end != heap->classes[REGION_END]) {
		heap->classes[REGION_CURSOR] = start;
		WORD(start, SIZE_FLAGS_OFFSET) = heap->classes[REGION_END] - start;
		WORD(start, LINK_OFFSET) = 0;
	} else
		push_free(heap, start, end - start);
}

// Frees the unmarked blocks of the nursery, adjacent ones as one, and records the marked ones as old.
static void sweep_nursery(hx_heap *heap) {
	uint32_t old_bytes = heap->old_bytes, run_start = 0, run_end = 0, count = heap->nursery_count;
	for (uint32_t index = 0; index < count; index++) {
		uint32_t block = WORD(heap->nursery + index * 4u, 0), size = BLOCK_SIZE(block);
		if (WORD(block, SIZE_FLAGS_OFFSET) & BLOCK_MARKED) {
			reserve_map(heap, block + size);
			note_old(heap, block, size);
			heap->old_bytes += size;
		} else if (run_start != 0 && block == run_end)
			run_end += size;
		else {
			if (run_start != 0)
				free_run(heap, run_start, run_end);
			run_start = block;
			run_end = block + size;
		}
		HAXEON_FUEL_BACKEDGE();
	}
	if (run_start != 0)
		free_run(heap, run_start, run_end);
	uint32_t survived = heap->old_bytes - old_bytes, nursery = heap->nursery_bytes;
	if (survived > nursery / 8u && nursery < MAX_NURSERY_BYTES)
		heap->nursery_bytes = nursery * 2u;
	else if (survived < nursery / 32u && nursery > MIN_NURSERY_BYTES)
		heap->nursery_bytes = nursery / 2u;
	heap->live_bytes = heap->old_bytes;
	heap->want_major = heap->old_bytes > heap->old_limit;
}

// Frees every allocated block the guest did not mark and rebuilds the free lists from runs of adjacent free blocks.
// With generations the survivors stay marked and fill the crossing map anew.
static void sweep_heap(hx_heap *heap) {
	int generational = (heap->flags & FLAG_GENERATIONAL) != 0;
	if (generational && heap->nursery != 0) {
		// The tables were unmarked with the rest of the heap.
		WORD(heap->nursery - HEADER_SIZE, SIZE_FLAGS_OFFSET) |= BLOCK_MARKED;
		if (heap->map != 0) {
			WORD(heap->map - HEADER_SIZE, SIZE_FLAGS_OFFSET) |= BLOCK_MARKED;
			__builtin_memset((void *)(uintptr_t)heap->map, 0, heap->map_cards * 4u);
		}
		reserve_map(heap, heap->heap_top);
	}
	// Empties the lists and the region, whose bounds sit in the first two classes; the walk finds them all again.
	for (uint32_t index = 0; index < CLASS_COUNT; index++) {
		heap->classes[index] = 0;
		HAXEON_FUEL_BACKEDGE();
	}
	heap->large_head = 0;
	uint32_t live = 0, run_start = 0, top = heap->heap_top;
	for (uint32_t block = heap->heap_start; block < top;) {
		uint32_t word = WORD(block, SIZE_FLAGS_OFFSET), size = word & ~BLOCK_FLAGS;
		check_block(block, word, top);
		if ((word & (BLOCK_ALLOCATED | BLOCK_MARKED)) == (BLOCK_ALLOCATED | BLOCK_MARKED)) {
			live += size;
			if (run_start != 0)
				push_free(heap, run_start, block - run_start);
			run_start = 0;
			if (!generational)
				WORD(block, SIZE_FLAGS_OFFSET) = word & ~BLOCK_MARKED;
			else if (heap->map != 0)
				note_old(heap, block, size);
		} else if (run_start == 0)
			run_start = block;
		block += size;
		HAXEON_FUEL_BACKEDGE();
	}
	if (run_start != 0)
		push_free(heap, run_start, top - run_start);
	heap->live_bytes = live;
	if (!generational)
		return;
	heap->old_bytes = live;
	heap->old_limit = live + (live > MIN_MAJOR_GROWTH ? live : MIN_MAJOR_GROWTH);
	heap->want_major = 0;
	if (heap->nursery == 0) {
		// The first collection: from now on allocations are listed, and the old blocks mapped.
		uint32_t nursery = take_table(heap, NURSERY_CAPACITY * 4u);
		reserve_map(heap, heap->heap_top);
		for (uint32_t block = heap->heap_start; block < heap->heap_top; block += BLOCK_SIZE(block)) {
			if (WORD(block, SIZE_FLAGS_OFFSET) & BLOCK_MARKED)
				note_old(heap, block, BLOCK_SIZE(block));
			HAXEON_FUEL_BACKEDGE();
		}
		heap->nursery = nursery;
		heap->nursery_bytes = MIN_NURSERY_BYTES;
	}
}

/**
 * Ends a collection, after the guest marked: frees what it did not reach. Traps on a malformed block, which means the
 * heap was corrupted.
 */
__attribute__((export_name("haxeon_heap_sweep"))) void haxeon_heap_sweep(hx_heap *heap) {
	heap->collection_count++;
	if (heap->minor)
		sweep_nursery(heap);
	else
		sweep_heap(heap);
	if (heap->flags & FLAG_GENERATIONAL)
		__builtin_memset(heap->cards, 0, CARD_COUNT);
	heap->nursery_count = 0;
	heap->minor = 0;
}
