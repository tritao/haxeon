package compiler.core;

#if !wasm
import std.memory.Collector;
#end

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
	static inline final MEGABYTE = 1024 * 1024;

	/** What a boundary copies at most: the copies are mapped before the pages they leave are released, at the end of a phase. */
	static inline final COPY_LIMIT_BYTES = 32 * MEGABYTE;

	/** Copy budget for a server's large/cold phase compaction. */
	static inline final SERVER_COPY_LIMIT_BYTES = 128 * MEGABYTE;

	/** Only compact a server phase once its heap is large enough to matter. */
	static inline final SERVER_MIN_HEAP_BYTES = 256 * MEGABYTE;

	/** Moving survivors must reclaim at least this much of the heap to repay the second collection. */
	static inline final SERVER_LEAST_FREED_BYTES = 64 * MEGABYTE;

	static inline final SERVER_LEAST_FREED_FRACTION = 0.125;

	/**
	 * Ends phase `name`: collects when `enabled` (`CompileOptions.phaseCollections`), or, in a server with a large heap
	 * (`compactWhenLarge`), when the build is a `coldBuild`, one of the whole program from nothing. A server build that starts from
	 * what a session or a query store holds keeps nearly all it allocates: a collection would stop it before its answer and free
	 * little, which the one after the request does as well (`ProcessMemory.betweenRequests`).
	 */
	public static function end(name:String, enabled:Bool, compactWhenLarge:Bool = false, coldBuild:Bool = false):Void {
		Parallel.releaseWorkers();
		#if !wasm
		// The boundary's mark: a census there (`HAXEON_PEAK_CENSUS=ir-end`) is the phase's live data, which the performance guard gates.
		if (PeakProbe.on())
			PeakProbe.mark(name + "-end");
		if (enabled) {
			Collector.compact(COPY_LIMIT_BYTES);
			Collector.trim();
		} else if (compactWhenLarge && coldBuild && compactServerPhase()) {
			Collector.trim();
		} else {
			return;
		}
		if (PeakProbe.on())
			PeakProbe.mark("collected-" + name);
		#end
	}

	#if !wasm
	static function compactServerPhase():Bool {
		if (Collector.heapBytes() < SERVER_MIN_HEAP_BYTES)
			return false;
		Collector.compactFreeing(SERVER_COPY_LIMIT_BYTES, SERVER_LEAST_FREED_BYTES, SERVER_LEAST_FREED_FRACTION);
		return true;
	}
	#end
}
