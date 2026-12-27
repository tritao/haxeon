package hl;

#if wasm
#error "hl.Gc is not available on Wasm, which has no HashLink collector: std.memory.Collector is the collector on every target that has one"
#end
/** `stats` as an array: bytes allocated in total, allocations made, and current heap bytes. */
@:hlNative("haxeon_runtime", "__gc_stats")
extern function gcStats():Array<Float>;

/**
 * HashLink's counters, as Haxe's hl.Gc.stats: bytes allocated in total, allocations made, and current heap bytes. A module
 * function of hl.Gc, so it is called as `hl.Gc.stats()`, beside the natives the extern class binds.
 */
function stats():{totalAllocated:Float, allocationCount:Float, currentMemory:Float} {
	var values = gcStats();
	return {totalAllocated: values[0], allocationCount: values[1], currentMemory: values[2]};
}

/** HashLink's garbage collector: its counters, for measuring an interval, and its controls. */
extern class Gc {
	/** Bytes allocated since the process started. */
	@:hlNative("std", "gc_total_allocated") public static function totalAllocated():Float;

	/** Major collections since the process started. */
	@:hlNative("std", "gc_collections") public static function collections():Float;

	/** Microseconds spent marking, in total. */
	@:hlNative("std", "gc_mark_micros") public static function markMicros():Float;

	/** How long the last collection paused the program, in microseconds. */
	@:hlNative("std", "gc_last_pause_micros") public static function lastPauseMicros():Float;

	/** The longest a collection has paused the program, in microseconds. */
	@:hlNative("std", "gc_max_pause_micros") public static function maxPauseMicros():Float;

	/** Bytes the heap holds in pages now. */
	@:hlNative("std", "gc_heap_bytes") public static function heapBytes():Float;

	/** Bytes allocated since the last collection. */
	@:hlNative("std", "gc_allocated_since_collection") public static function allocatedSinceCollection():Float;

	/** Actual automatic collection threshold, including the allocation floor. */
	@:hlNative("std", "gc_trigger_bytes") public static function triggerBytes():Float;

	/** Collects now, fully. */
	@:hlNative("std", "gc_major") public static function major():Void;

	/**
		Collects now, as the collector would next: only what was allocated since the last collection when young
		collections are on (HL_GC_YOUNG=1) and no full one is due, else fully. The call for a host that picks its own
		times, such as between frames.
	 **/
	@:hlNative("std", "gc_collect") public static function collect():Void;

	/** Unmaps all currently empty collector pages (including the retained pool) and trims C malloc memory. */
	@:hlNative("std", "gc_trim") public static function trim():Void;

	/** Enables or disables automatic collections. Disabled heaps grow until re-enabled, so pair with `major()` at idle points. */
	@:hlNative("std", "gc_enable") public static function enable(enabled:Bool):Void;

	/** Fraction of the heap that may be allocated between collections (default 0.2, clamped to 0.05...4). */
	@:hlNative("std", "gc_set_mark_threshold") public static function setMarkThreshold(fraction:Float):Void;

	/** The fraction `setMarkThreshold` set. */
	@:hlNative("std", "gc_get_mark_threshold") public static function markThreshold():Float;

	/** The least allocation between two major collections, in bytes. A short process with a large live heap collects far
		less often with a larger one, for that much more peak memory. */
	@:hlNative("std", "gc_set_min_trigger") public static function setMinTrigger(bytes:Float):Void;

	/** The bytes `setMinTrigger` set. */
	@:hlNative("std", "gc_get_min_trigger") public static function minTrigger():Float;

	/** Writes a heap dump to `fileName`, as Haxe's hl.Gc.dumpMemory. */
	@:hlNative("haxeon_runtime",
		"__gc_dump_memory") public static function dumpMemory(fileName:String = "hlmemory.dump"):Void;
	/** Counts every allocation by type from now on; `stackEveryBytes` > 0 also samples call stacks once per that many allocated bytes. */
	@:hlNative("std", "gc_census_start") public static function censusStart(stackEveryBytes:Int):Void;

	/** Stops counting allocations, keeping what was counted. */
	@:hlNative("std", "gc_census_stop") public static function censusStop():Void;

	/** Clears what the census counted. */
	@:hlNative("std", "gc_census_reset") public static function censusReset():Void;

	/** Writes the census as JSON (per-type counts and bytes, sampled stacks with resolved names) to the file at `path`. */
	@:hlNative("haxeon_runtime", "__gc_census_dump") public static function censusDump(path:String):Void;

	/**
	 * Collects, then prints what is alive to stderr as `census <label> ...` lines: per size class, by type, by nearest owner
	 * and by path from the roots. `HL_GC_CENSUS_*` settings shape it (the fork's `gc_census.c`).
	 */
	@:hlNative("haxeon_runtime", "__gc_census") public static function census(label:String):Void;
}
