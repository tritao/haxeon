#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
out_dir=$haxeon_suite_out # this suite's own directory: every file it writes and reads back goes there
artifact="$out_dir/wasm-gc-invariants.wasm"
normal_artifact="$out_dir/wasm-gc-budget.wasm"
map_artifact="$out_dir/wasm-gc-map-object.wasm"

source "$root_dir/scripts/lib/haxeon-compiler.sh"

mkdir -p "$out_dir"
haxeon_compile \
	--target=wasm32 --wasm-memory-stats --wasm-gc-stress --export=wasm-gc-invariants.exercise --export=wasm-gc-invariants.rootSnapshotExercise \
	--export=wasm-gc-invariants.throwThroughRoots --export=wasm-gc-invariants.reallocateLargeArray --export=wasm-gc-invariants.allocationBurst \
	--export=wasm-gc-invariants.runtimeRootFrameExercise \
	--export=wasm-gc-invariants.growBeyondInitialMemory --export=wasm-gc-invariants.referenceArrayRootExercise \
	--export=wasm-gc-invariants.referenceArrayGrowthExercise \
	--export=wasm-gc-invariants.cycleExercise --export=wasm-gc-invariants.enumRootExercise \
	--export=wasm-gc-invariants.closureRootExercise --export=wasm-gc-invariants.iteratorRootExercise --output="$artifact" \
	--export=wasm-gc-invariants.returnRootExercise \
	--entry=wasm-gc-invariants --root="$root_dir/tests/programs" "$root_dir/tests/programs/wasm-gc-invariants.hx"

haxeon_compile \
	--target=wasm32 --wasm-memory-stats --export=wasm-gc-invariants.allocationBurst \
	--export=wasm-gc-invariants.growBeyondInitialMemory --export=wasm-gc-invariants.deepGraphExercise \
	--export=wasm-gc-invariants.wideGraphExercise --output="$normal_artifact" \
	--entry=wasm-gc-invariants --root="$root_dir/tests/programs" "$root_dir/tests/programs/wasm-gc-invariants.hx"

haxeon_compile \
	--target=wasm32 --wasm-gc-stress --output="$map_artifact" \
	--entry=map-object --root="$root_dir/tests/programs" "$root_dir/tests/programs/map-object.hx"

node - "$artifact" "$normal_artifact" "$map_artifact" <<'JS'
const fs = require("fs");
const artifact = process.argv[2];
const normalArtifact = process.argv[3];
const mapArtifact = process.argv[4];

(async () => {
	const bytes = fs.readFileSync(artifact);
	const {instance} = await WebAssembly.instantiate(bytes, {});
	const {exports} = instance;
	const assertHeapBlocks = () => {
		const view = new DataView(exports.memory.buffer);
		const end = exports["haxeon.memory.heap_top"]();
		let cursor = exports["haxeon.memory.heap_base"]();
		if (cursor % 8 !== 0)
			throw new Error(`GC heap base ${cursor} leaves payloads unaligned`);
		// A block is two header words: size and flags, then the payload's address (low bit set on an array backing
		// block) or, when free, the next block of its list.
		const free = new Set(), links = [];
		while (cursor < end) {
			const word = view.getUint32(cursor, true);
			const size = (word & ~7) >>> 0;
			const owner = view.getUint32(cursor + 4, true);
			if (size < 16 || cursor + size > end)
				throw new Error(`Invalid inline GC block size ${size} at ${cursor}`);
			if ((word & 1) !== 0) {
				if ((owner & ~1) >>> 0 !== cursor + 8)
					throw new Error(`Invalid inline GC block owner at ${cursor}`);
				if ((owner & 1) !== 0) {
					const array = view.getUint32(cursor + size - 4, true);
					if (array % 8 !== 0 || array < exports["haxeon.memory.heap_base"]() + 8 || array >= end)
						throw new Error(`Array backing block at ${cursor} names no array: ${array}`);
				}
			} else {
				if (word !== size)
					throw new Error(`Free GC block kept flags at ${cursor}`);
				free.add(cursor);
				if (owner !== 0)
					links.push(owner);
			}
			cursor += size;
		}
		for (const link of links)
			if (!free.has(link))
				throw new Error(`Free list links to ${link}, which is no free block`);
		if (cursor !== end)
			throw new Error(`GC block walk ended at ${cursor}, expected heap_top ${end}`);
	};
	if (exports.main() !== 42)
		throw new Error("GC allocator invariant fixture returned the wrong value");
	const largestAllocation = exports["haxeon.memory.largest_allocation_bytes"]();
	if (largestAllocation <= 0 || largestAllocation > exports["haxeon.memory.allocated_bytes"]())
		throw new Error("Peak Wasm allocation diagnostic is inconsistent");
	const heapTop = exports["haxeon.memory.heap_top"]();
	const rootBase = exports["haxeon.memory.root_base"]();
	const rootLimit = exports["haxeon.memory.root_limit"]();
	if (rootLimit <= rootBase || exports["haxeon.memory.root_top"]() !== rootBase)
		throw new Error("Shadow-root stack did not begin in its declared range");
	assertHeapBlocks();
	if (exports["haxeon.memory.metadata_top"]() !== exports["haxeon.memory.metadata_base"]())
		throw new Error("inline GC block headers unexpectedly allocated out-of-line metadata");
	// An array that survived a minor collection is old, and only a major one, at least every eighth under stress, frees
	// and coalesces it: the heap stops growing once one has run.
	const reallocate = () => {
		for (let index = 0; index < 16; index++)
			if (exports["wasm-gc-invariants.reallocateLargeArray"]() !== 1024)
				throw new Error("GC coalescing fixture returned the wrong value");
		return exports["haxeon.memory.heap_top"]();
	};
	const coalescedTop = reallocate();
	if (coalescedTop - heapTop > 16 * 4096 || reallocate() !== coalescedTop)
		throw new Error("GC failed to coalesce adjacent dead blocks before a large reallocation");
	assertHeapBlocks();
	if (exports["wasm-gc-invariants.referenceArrayRootExercise"]() !== 39)
		throw new Error("GC failed to trace active reference-array elements");
	if (exports["wasm-gc-invariants.referenceArrayGrowthExercise"]() !== 39)
		throw new Error("GC failed to trace reference-array elements after backing-store growth");
	assertHeapBlocks();
	if (exports["wasm-gc-invariants.cycleExercise"]() !== 39)
		throw new Error("GC failed to terminate and preserve a cyclic reference graph");
	if (exports["wasm-gc-invariants.enumRootExercise"]() !== 39)
		throw new Error("GC failed to trace the active reference-bearing enum case");
	if (exports["wasm-gc-invariants.closureRootExercise"]() !== 39)
		throw new Error("GC failed to trace a bound closure receiver");
	if (exports["wasm-gc-invariants.iteratorRootExercise"]() !== 39)
		throw new Error("GC failed to trace an iterator's source array");
	if (exports["wasm-gc-invariants.returnRootExercise"]() !== 42)
		throw new Error("GC failed to retain a reference used only by a return terminator");
	assertHeapBlocks();
	if (exports["wasm-gc-invariants.exercise"](24) !== 42)
		throw new Error("GC free-list exercise returned the wrong value");
	const afterReuse = exports["haxeon.memory.heap_top"]();
	if (exports["wasm-gc-invariants.exercise"](24) !== 42 || exports["haxeon.memory.heap_top"]() !== afterReuse)
		throw new Error(`GC free-list reuse kept growing heap_top past ${afterReuse}`);
	assertHeapBlocks();
	if (exports["wasm-gc-invariants.rootSnapshotExercise"]() !== 42)
		throw new Error("GC root-snapshot exercise returned the wrong value");
	if (exports["wasm-gc-invariants.runtimeRootFrameExercise"](2000) !== 0)
		throw new Error("Runtime helper calls did not restore their shadow-root frames");
	if (exports["haxeon.memory.root_top"]() !== rootBase)
		throw new Error("Runtime helper calls leaked shadow-root stack space");
	console.log("PASS: Wasm runtime helper shadow-root frames are balanced");
	const afterRootWarmup = exports["haxeon.memory.heap_top"]();
	for (let index = 0; index < 4; index++) {
		if (exports["wasm-gc-invariants.rootSnapshotExercise"]() !== 42)
			throw new Error("GC root-snapshot exercise returned the wrong value");
	}
	const afterRootReuse = exports["haxeon.memory.heap_top"]();
	if (afterRootReuse !== afterRootWarmup)
		throw new Error(`GC stale shadow roots grew heap_top from ${afterRootWarmup} to ${afterRootReuse}`);
	assertHeapBlocks();
	for (let index = 0; index < 5000; index++) {
		let caught = false;
		try {
			exports["wasm-gc-invariants.throwThroughRoots"]();
		} catch (error) {
			if (!(error instanceof WebAssembly.Exception))
				throw error;
			caught = true;
		}
		if (!caught)
			throw new Error("Expected throwThroughRoots to raise a Wasm exception");
	}
	assertHeapBlocks();
	console.log("PASS: Wasm GC free-list split/unlink and exceptional root-frame cleanup");
	const normalBytes = fs.readFileSync(normalArtifact);
	const {instance: normalInstance} = await WebAssembly.instantiate(normalBytes, {});
	const normal = normalInstance.exports;
	if (normal.main() !== 42)
		throw new Error("Normal-policy GC fixture returned the wrong value");
	const collectionsBeforeBurst = normal["haxeon.memory.collection_count"]();
	if (normal["wasm-gc-invariants.allocationBurst"](128) !== 42)
		throw new Error("Normal-policy allocation burst returned the wrong value");
	if (normal["haxeon.memory.collection_count"]() !== collectionsBeforeBurst)
		throw new Error("Normal Wasm allocation policy collected during a small allocation burst");
	const pagesBeforeGrowth = normal.memory.buffer.byteLength;
	const collectionsBeforeGrowth = normal["haxeon.memory.collection_count"]();
	if (normal["wasm-gc-invariants.growBeyondInitialMemory"]() !== 20000)
		throw new Error("Normal-policy heap-growth fixture returned the wrong value");
	if (normal.memory.buffer.byteLength <= pagesBeforeGrowth)
		throw new Error("Heap-growth fixture did not grow linear memory");
	if (normal["haxeon.memory.collection_count"]() <= collectionsBeforeGrowth)
		throw new Error("Allocator grew linear memory without first collecting under pressure");
	console.log("PASS: Wasm GC allocation budget and collect-before-grow policy");
	if (normal["wasm-gc-invariants.deepGraphExercise"](20000) !== 42)
		throw new Error("Iterative GC failed to retain a deep reference graph");
	if (normal["wasm-gc-invariants.wideGraphExercise"](30000) !== 42)
		throw new Error("Iterative GC failed to retain a wide graph through its worklist");
	console.log("PASS: Wasm GC iterative tracing handles deep and wide graphs");
	const mapBytes = fs.readFileSync(mapArtifact);
	const {instance: mapInstance} = await WebAssembly.instantiate(mapBytes, {});
	if (mapInstance.exports.main() !== 42)
		throw new Error("Stress collection corrupted reference map keys/values");
	console.log("PASS: Wasm GC tracing preserves reference map entries");
})().catch(error => {
	console.error(error);
	process.exitCode = 1;
});
JS
