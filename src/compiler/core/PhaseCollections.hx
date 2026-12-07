package compiler.core;

/**
 * Collections at the ends of a compile's phases. At the end of a phase its data is dead and the live set is smallest, so a
 * collection there is cheap and frees the most; the byte trigger stays as the safety net within a phase. Every boundary
 * collects: a threshold on the bytes allocated since the last collection would make the peak depend on where the counter
 * stands, so that allocating less could skip a collection and raise it.
 */
class PhaseCollections {
	/** Ends phase `name`: collects when `enabled` (`CompileOptions.phaseCollections`). */
	public static function end(name:String, enabled:Bool):Void {
		// The boundary's mark: a census there (`HAXEON_PEAK_CENSUS=ir-end`) is the phase's live data, which the performance guard gates.
		if (PeakProbe.on())
			PeakProbe.mark(name + "-end");
		#if hl
		if (!enabled)
			return;
		collect();
		if (PeakProbe.on())
			PeakProbe.mark("collected-" + name);
		#end
	}

	#if hl
	@:hlNative("std", "gc_major") static function collect():Void {}
	#end
}
