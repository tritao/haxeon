package std.memory;

#if wasm
#error "std.memory.Collector is not available on Wasm: Wasm32 collects on its own budget and Wasm GC leaves collection to the engine, and neither counts what it allocates"
#end
/**
 * The garbage collector: what it has counted, and its census of allocations by type. The counts are the whole process's:
 * measure an interval with nothing else running, as a test does.
 */
extern class Collector {
	/** Bytes allocated since the process started. */
	@:hlNative("std", "gc_total_allocated") public static function allocatedBytes():Float;

	/**
	 * Counts every allocation by type from now on, into the census; `stackEveryBytes` > 0 also samples call stacks once
	 * per that many allocated bytes.
	 */
	@:hlNative("std", "gc_census_start") public static function startCensus(stackEveryBytes:Int):Void;

	/** Stops counting allocations into the census, keeping what it counted. */
	@:hlNative("std", "gc_census_stop") public static function stopCensus():Void;

	/** Clears what the census counted. */
	@:hlNative("std", "gc_census_reset") public static function resetCensus():Void;

	/** Writes the census as JSON (per-type counts and bytes, sampled stacks with resolved names) to the file at `path`. */
	@:hlNative("haxeon_runtime", "__gc_census_dump") public static function writeCensus(path:String):Void;
}
