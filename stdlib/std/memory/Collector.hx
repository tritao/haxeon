package std.memory;

#if wasmgc
#error "std.memory.Collector is not available on Wasm GC, which leaves collection to the engine"
#end
import haxe.Int64;

/**
 * The garbage collector: collecting, what it has counted, how it decides when to collect, and its censuses. Counts and
 * sizes are integers, times are in seconds. The counts are the whole process's: measure an interval with nothing else
 * running, as a test does. wasm32's collector collects everything at once and counts only its collections, so `collect`,
 * `collectFully` and `collections` are all it has.
 */
extern class Collector {
	/**
	 * Collects now, as the collector would next: only what was allocated since the last collection when young
	 * collections are on and no full one is due, else everything. The call for a host that picks its own times, such as
	 * between frames.
	 */
	@:hlNative("haxeon_runtime", "__collector_collect") public static function collect():Void;

	/** Collects everything now, and gives empty pages back. */
	@:hlNative("haxeon_runtime", "__collector_collect_fully") public static function collectFully():Void;

	/** Collections since the process started. */
	@:hlNative("haxeon_runtime", "__collector_collections") public static function collections():Int64;

	/**
	 * Lets the collector collect when allocation reaches its trigger (`enabled`), or not. A heap that may not collect
	 * grows until it may again: pair turning it off with `collect` at points the program chooses.
	 */
	@:only(hl) @:hlNative("std", "gc_enable") public static function setAutomatic(enabled:Bool):Void;

	/** Bytes allocated since the process started. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_allocated_bytes") public static function allocatedBytes():Int64;

	/** Allocations made since the process started. */
	@:only(hl) @:hlNative("haxeon_runtime", "__collector_allocations") public static function allocations():Int64;

	/** Bytes the heap holds in pages now. */
	@:only(hl) @:hlNative("haxeon_runtime", "__collector_heap_bytes") public static function heapBytes():Int64;

	/** Bytes allocated since the last collection. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_allocated_bytes_since_collection") public static function allocatedBytesSinceCollection():Int64;

	/**
	 * The bytes allocated after a collection at which the next one starts: the heap's size times `triggerFraction`, and
	 * never fewer than `minimumTriggerBytes`.
	 */
	@:only(hl) @:hlNative("haxeon_runtime", "__collector_trigger_bytes") public static function triggerBytes():Int64;

	/** The fraction of the heap that may be allocated between collections (0.2 unless set, kept within 0.05 to 4). */
	@:only(hl) @:hlNative("std", "gc_get_mark_threshold") public static function triggerFraction():Float;

	/** Sets `triggerFraction`. */
	@:only(hl) @:hlNative("std",
		"gc_set_mark_threshold") public static function setTriggerFraction(fraction:Float):Void;

	/** The fewest bytes allocated between two collections, however small the heap. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_minimum_trigger_bytes") public static function minimumTriggerBytes():Int64;

	/**
	 * Sets `minimumTriggerBytes`. A short process with a large live heap collects far less often with a larger one, for
	 * that much more peak memory.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_set_minimum_trigger_bytes") public static function setMinimumTriggerBytes(bytes:Int64):Void;

	/** Seconds spent marking, in total. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_marking_seconds") public static function markingSeconds():Float;

	/** How long the last collection paused the program, in seconds. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_last_pause_seconds") public static function lastPauseSeconds():Float;

	/** The longest a collection has paused the program, in seconds. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_longest_pause_seconds") public static function longestPauseSeconds():Float;

	/** Whether this system can collect a slice at a time (`collectIncrementally`); where it cannot, a slice collects fully. */
	@:only(hl) @:hlNative("std", "gc_incremental_supported") public static function canCollectIncrementally():Bool;

	/**
	 * Collects for about `budgetSeconds` (more than 0, at most 0.1), starting a collection when none is under way, and
	 * answers whether the collection finished.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_collect_incrementally") public static function collectIncrementally(budgetSeconds:Float):Bool;

	/** Whether a collection taken a slice at a time has started and not finished marking. */
	@:only(hl) @:hlNative("std", "gc_incremental_pending") public static function isMarking():Bool;

	/** Whether a collection taken a slice at a time has finished marking and is giving memory back. */
	@:only(hl) @:hlNative("std", "gc_incremental_reclaiming") public static function isReclaiming():Bool;

	/**
	 * Begins a frame: until `endFrame`, the slices the collector takes on its own and `collectIncrementally`'s share
	 * `budgetSeconds` (at least 0, at most 0.1, or infinite for no limit). Zero puts slices off until the frame ends;
	 * pressure may still collect fully.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_begin_frame") public static function beginFrame(budgetSeconds:Float):Void;

	/** Ends the frame `beginFrame` began, and its budget. */
	@:only(hl) @:hlNative("std", "gc_frame_end") public static function endFrame():Void;

	/** Seconds of the frame's budget left; infinite outside a frame, or in one without a limit. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_frame_seconds_left") public static function frameSecondsLeft():Float;

	/**
	 * Counts every allocation by type from now on, into the census; `stackEveryBytes` > 0 also samples call stacks once
	 * per that many allocated bytes.
	 */
	@:only(hl) @:hlNative("std", "gc_census_start") public static function startCensus(stackEveryBytes:Int):Void;

	/** Stops counting allocations into the census, keeping what it counted. */
	@:only(hl) @:hlNative("std", "gc_census_stop") public static function stopCensus():Void;

	/** Clears what the census counted. */
	@:only(hl) @:hlNative("std", "gc_census_reset") public static function resetCensus():Void;

	/** Writes the census as JSON (per-type counts and bytes, sampled stacks with resolved names) to the file at `path`. */
	@:only(hl) @:hlNative("haxeon_runtime", "__gc_census_dump") public static function writeCensus(path:String):Void;

	/**
	 * Collects, then prints what is alive to stderr as `census LABEL ...` lines: per size class, by type, by nearest owner
	 * and by path from the roots. `HL_GC_CENSUS_*` settings shape it.
	 */
	@:only(hl) @:hlNative("haxeon_runtime", "__gc_census") public static function printLiveCensus(label:String):Void;

	/** Writes a dump of the whole heap to the file at `path`, for HashLink's memory tools. */
	@:only(hl) @:hlNative("haxeon_runtime", "__gc_dump_memory") public static function writeHeapDump(path:String):Void;
}
