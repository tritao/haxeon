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
@:nullSafety(Strict)
class PhaseCollections {
	/** What a boundary copies at most: the copies are mapped before the pages they leave are released, at the end of a phase. */
	static inline final COPY_LIMIT_BYTES = 32.0 * 1024 * 1024;

	/** Ends phase `name`: collects when `enabled` (`CompileOptions.phaseCollections`). */
	public static function end(name:String, enabled:Bool):Void {
		Parallel.releaseWorkers();
		// The boundary's mark: a census there (`HAXEON_PEAK_CENSUS=ir-end`) is the phase's live data, which the performance guard gates.
		if (PeakProbe.on())
			PeakProbe.mark(name + "-end");
		if (!enabled)
			return;
		Collector.compact(COPY_LIMIT_BYTES);
		Collector.trim();
		if (PeakProbe.on())
			PeakProbe.mark("collected-" + name);
	}
}
