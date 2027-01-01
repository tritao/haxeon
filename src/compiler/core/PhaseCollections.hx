package compiler.core;

/**
 * Collections at the ends of a compile's phases. At the end of a phase its data is dead and the live set is smallest, so a
 * collection there is cheap and frees the most; the byte trigger stays as the safety net within a phase. A boundary that
 * lowers the peak collects every time, and one that does not (`holdsPeak` false) never does: a threshold on the bytes
 * allocated since the last collection would make the peak depend on where the counter stands, so that allocating less could
 * skip a collection and raise it.
 *
 * What survives a phase lies scattered over the pages the phase filled, which a collection alone cannot give back, so the
 * boundary also compacts, where the process allows it (`ProcessMemory.oneShotCompile`). A compaction marks the live heap
 * twice, so a boundary costs about three marks' worth of work: one that leaves the peak where it was is not worth it. In a
 * one-shot compile those are the ends of the IR passes and of the backend, after which little is allocated: without them the
 * peak of builds from 80,000 lines to 250,000 moved by 3% at most.
 */
class PhaseCollections {
	static inline final MEGABYTE = 1024 * 1024;

	/**
	 * What a boundary copies at most: the copies are mapped before the pages they leave are released, at the end of a phase. A
	 * server's peak is at one of these boundaries, where four times this budget added about 30 MB to it in a build of 82,000
	 * lines.
	 */
	static inline final COPY_LIMIT_BYTES = 32 * MEGABYTE;

	/** Only compact a server phase once its heap is large enough to matter. */
	static inline final SERVER_MIN_HEAP_BYTES = 256 * MEGABYTE;

	/** Moving survivors must reclaim at least this much of the heap to repay the second collection. */
	static inline final SERVER_LEAST_FREED_BYTES = 64 * MEGABYTE;

	static inline final SERVER_LEAST_FREED_FRACTION = 0.125;

	/**
	 * Ends phase `name`: collects when `enabled` (`CompileOptions.phaseCollections`), or, in a server with a large heap
	 * (`compactWhenLarge`), when the build is a `coldBuild`, one that makes most of the program
	 * (`SessionState.buildsMostOfProgram`). A server build that takes most of it from a session or a query store keeps nearly
	 * all it allocates: a collection would stop it before its answer and free little, which the one after the request does as
	 * well (`ProcessMemory.betweenRequests`). `holdsPeak` says whether an `enabled` compile's memory peak depends on this
	 * boundary.
	 */
	public static function end(name:String, enabled:Bool, compactWhenLarge:Bool = false, coldBuild:Bool = false,
			holdsPeak:Bool = true):Void {
		Parallel.releaseWorkers();
		if (!HostGc.available)
			return;
		// The boundary's mark: a census there (`HAXEON_PEAK_CENSUS=ir-end`) is the phase's live data, which the performance guard gates.
		if (PeakProbe.on())
			PeakProbe.mark(name + "-end");
		if (enabled) {
			if (!holdsPeak)
				return;
			HostGc.compact(COPY_LIMIT_BYTES);
			HostGc.trim();
		} else if (compactWhenLarge && coldBuild && compactServerPhase()) {
			HostGc.trim();
		} else {
			return;
		}
		if (PeakProbe.on())
			PeakProbe.mark("collected-" + name);
	}

	static function compactServerPhase():Bool {
		if (HostGc.heapBytes() < SERVER_MIN_HEAP_BYTES)
			return false;
		HostGc.compactFreeing(COPY_LIMIT_BYTES, SERVER_LEAST_FREED_BYTES, SERVER_LEAST_FREED_FRACTION);
		return true;
	}
}
