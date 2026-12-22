package compiler.core;

import portable.Collector;

/**
 * Collections at the ends of a compile's phases. At the end of a phase its data is dead and the live set is smallest, so a
 * collection there is cheap and frees the most; the byte trigger stays as the safety net within a phase. Every boundary
 * collects: a threshold on the bytes allocated since the last collection would make the peak depend on where the counter
 * stands, so that allocating less could skip a collection and raise it.
 *
 * What survives a phase lies scattered over the pages the phase filled, which a collection alone cannot give back, so the
 * boundary also compacts, where the process allows it (`ProcessMemory.oneShotCompile`).
 */
class PhaseCollections {
	static inline final MEGABYTE = 1024.0 * 1024.0;

	/** What a boundary copies at most: the copies are mapped before the pages they leave are released, at the end of a phase. */
	static inline final COPY_LIMIT_BYTES = 32.0 * MEGABYTE;

	/** Copy budget for a server's large/cold phase compaction. */
	static inline final SERVER_COPY_LIMIT_BYTES = 128.0 * MEGABYTE;

	/** Only compact a server phase once its heap is large enough to matter. */
	static inline final SERVER_MIN_HEAP_BYTES = 256.0 * MEGABYTE;

	/**
	 * A server build that starts from what a session or a query store holds only compacts a phase once this much was allocated since
	 * the previous compaction: it keeps nearly all it holds, so a collection stops it and frees nothing.
	 */
	static inline final SERVER_MIN_ALLOC_BYTES = 512.0 * MEGABYTE;

	/** Moving survivors must reclaim at least this much of the heap to repay the second collection. */
	static inline final SERVER_LEAST_FREED_BYTES = 64.0 * MEGABYTE;

	static inline final SERVER_LEAST_FREED_FRACTION = 0.125;

	@:processWide("the collector's count of allocated bytes at the last server phase compaction or request end")
	static var allocatedAtLastServerCheck = 0.0;

	/** Records the end of a server request so the next request's warm phases measure only their own allocations. */
	public static function markRequestEnd(allocatedBytes:Float):Void
		allocatedAtLastServerCheck = allocatedBytes;

	/**
	 * Ends phase `name`: collects when `enabled` (`CompileOptions.phaseCollections`), or on a large server
	 * phase when `compactWhenLarge`, which a `coldBuild`, one of the whole program from nothing, has more of.
	 */
	public static function end(name:String, enabled:Bool, compactWhenLarge:Bool = false, coldBuild:Bool = false):Void {
		Parallel.releaseWorkers();
		// The boundary's mark: a census there (`HAXEON_PEAK_CENSUS=ir-end`) is the phase's live data, which the performance guard gates.
		if (PeakProbe.on())
			PeakProbe.mark(name + "-end");
		if (enabled) {
			Collector.compact(COPY_LIMIT_BYTES);
			Collector.trim();
		} else if (compactWhenLarge && compactServerPhase(coldBuild)) {
			Collector.trim();
		} else {
			return;
		}
		if (PeakProbe.on())
			PeakProbe.mark("collected-" + name);
	}

	static function compactServerPhase(coldBuild:Bool):Bool {
		if (Collector.heapBytes() < SERVER_MIN_HEAP_BYTES)
			return false;
		var allocated = Collector.allocatedBytes();
		if (!coldBuild && allocated - allocatedAtLastServerCheck < SERVER_MIN_ALLOC_BYTES)
			return false;
		allocatedAtLastServerCheck = allocated;
		Collector.compactFreeing(SERVER_COPY_LIMIT_BYTES, SERVER_LEAST_FREED_BYTES, SERVER_LEAST_FREED_FRACTION);
		return true;
	}
}
