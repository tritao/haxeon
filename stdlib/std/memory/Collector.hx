package std.memory;

#if wasmgc
#error "std.memory.Collector is not available on Wasm GC, which leaves collection to the engine"
#end
#if !wasm
// Only the HashLink presets read it, and the module is not available on Wasm.
import std.process.Environment;
#end

/**
 * The garbage collector: collecting, what it has counted, how it decides when to collect, and its censuses. Counts and
 * sizes are integers, times are in seconds. The counts are the whole process's: measure an interval with nothing else
 * running, as a test does. wasm32's collector collects everything at once and counts only its collections, so `collect`,
 * `collectFully` and `collections` are all it has.
 */
class Collector {
	/**
	 * Collects now, as the collector would next: only what was allocated since the last collection when young
	 * collections are on and no full one is due, else everything. The call for a host that picks its own times, such as
	 * between frames.
	 */
	@:hlNative("haxeon_runtime", "__collector_collect") public static extern function collect():Void;

	/**
	 * Collects everything now, and gives empty pages back. Values that returned calls left on the stack below the caller keep
	 * nothing alive, as they might in a collection the runtime starts.
	 */
	@:hlNative("haxeon_runtime", "__collector_collect_fully") public static extern function collectFully():Void;

	/** Unmaps any remaining empty collector pages and returns free C-heap memory to the OS. */
	@:only(hl) @:hlNative("haxeon_runtime", "__collector_trim") public static extern function trim():Void;

	/**
	 * Lets `compact` move objects, for the rest of the process. An object's identity hash is otherwise its address, so this
	 * has to come before the program uses any object as a map's key: false, and nothing ever moves, when one was.
	 */
	@:only(hl) @:hlNative("std", "gc_allow_moving") public static extern function allowMoving():Bool;

	/**
	 * Collects everything, then moves what the emptiest pages still hold together and gives those pages back, copying no more
	 * than `copyLimitBytes`. For the end of a phase whose data just died: its survivors lie scattered over pages that would
	 * otherwise stay mapped. The program stops for it, with `setConcurrentMark` too: about twice as long as for a whole
	 * collection that stops it. True when it moved pages; false when it only collected, as without `allowMoving`.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_compact") public static extern function compact(copyLimitBytes:Int64):Bool;

	/**
	 * `compact`, where the pages move only when together they give back at least `leastFreedBytes` and `leastFreedFraction`
	 * of the heap the collection left: moving them is the second collection, which a small or tightly packed heap does not
	 * repay. For a program that compacts whatever it did, such as a server between requests.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_compact_freeing") public static extern function compactFreeing(copyLimitBytes:Int64,
			leastFreedBytes:Int64, leastFreedFraction:Float):Bool;

	/** Collections since the process started. */
	@:hlNative("haxeon_runtime", "__collector_collections") public static extern function collections():Int64;

	/**
	 * Lets the collector collect when allocation reaches its trigger (`enabled`), or not. A heap that may not collect
	 * grows until it may again: pair turning it off with `collect` at points the program chooses.
	 */
	@:only(hl) @:hlNative("std", "gc_enable") public static extern function setAutomatic(enabled:Bool):Void;

	/** Bytes allocated since the process started. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_allocated_bytes") public static extern function allocatedBytes():Int64;

	/** Allocations made since the process started. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_allocations") public static extern function allocations():Int64;

	/** Bytes the heap holds in pages now. */
	@:only(hl) @:hlNative("haxeon_runtime", "__collector_heap_bytes") public static extern function heapBytes():Int64;

	/** Bytes allocated since the last collection. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_allocated_bytes_since_collection") public static extern function allocatedBytesSinceCollection():Int64;

	/**
	 * The bytes allocated after a collection at which the next one starts: the heap's size times `triggerFraction`, and
	 * never fewer than `minimumTriggerBytes`.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_trigger_bytes") public static extern function triggerBytes():Int64;

	/** The fraction of the heap that may be allocated between collections (0.2 unless set, kept within 0.05 to 4). */
	@:only(hl) @:hlNative("std", "gc_get_mark_threshold") public static extern function triggerFraction():Float;

	/** Sets `triggerFraction`. */
	@:only(hl) @:hlNative("std",
		"gc_set_mark_threshold") public static extern function setTriggerFraction(fraction:Float):Void;

	/** The fewest bytes allocated between two collections, however small the heap. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_minimum_trigger_bytes") public static extern function minimumTriggerBytes():Int64;

	/**
	 * Sets `minimumTriggerBytes`. A short process with a large live heap collects far less often with a larger one, for
	 * that much more peak memory.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_set_minimum_trigger_bytes") public static extern function setMinimumTriggerBytes(bytes:Int64):Void;

	/**
	 * The trigger as a multiple of what the last collection found alive: once the bytes allocated since then exceed this
	 * times the live bytes, the next collection starts. 0, unless set, leaves the trigger to `triggerFraction`; either
	 * way `minimumTriggerBytes` still applies.
	 */
	@:only(hl) @:hlNative("std", "gc_get_live_ratio") public static extern function liveTriggerRatio():Float;

	/**
	 * Sets `liveTriggerRatio`. A process that keeps a large live set across many short tasks, such as a server, bounds
	 * its peak to a multiple of that set with it, where a heap-sized trigger grows with the garbage the heap keeps pages for.
	 */
	@:only(hl) @:hlNative("std",
		"gc_set_live_ratio") public static extern function setLiveTriggerRatio(ratio:Float):Void;

	/**
	 * The size of the heap a collection starts at: once what the last collection found alive and what was allocated since
	 * come to this many bytes. 0, unless set, leaves the trigger to the settings above. Past it, when more than the target is
	 * alive, `liveTriggerRatio` and `minimumTriggerBytes` decide.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_heap_target_bytes") public static extern function heapTargetBytes():Int64;

	/**
	 * Sets `heapTargetBytes`. For a process whose live set grows and shrinks as it runs, such as a compile: its collections
	 * come where the heap is large instead of at even distances, which lowers the peak for the same number of them.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_set_heap_target_bytes") public static extern function setHeapTargetBytes(bytes:Int64):Void;

	/** Whether sparse line pages are evacuated during full collections. */
	@:only(hl) @:hlNative("std", "gc_get_evacuation") public static extern function evacuation():Bool;

	/** Enables or disables sparse-page evacuation during full collections. */
	@:only(hl) @:hlNative("std", "gc_set_evacuation") public static extern function setEvacuation(enabled:Bool):Void;

	/** Maximum fraction of live bytes copied per evacuating collection (0.01 to 1.0). */
	@:only(hl) @:hlNative("std", "gc_get_evacuation_budget") public static extern function evacuationBudget():Float;

	/** Sets `evacuationBudget` (clamped to 0.01 to 1.0). */
	@:only(hl) @:hlNative("std",
		"gc_set_evacuation_budget") public static extern function setEvacuationBudget(fraction:Float):Void;

	/** Minimum reclaimable sparse-page fraction of the line heap required to trigger evacuation (0.0 to 1.0). */
	@:only(hl) @:hlNative("std", "gc_get_evacuation_sparsity") public static extern function evacuationSparsity():Float;

	/** Sets `evacuationSparsity` (clamped to 0.0 to 1.0). */
	@:only(hl) @:hlNative("std",
		"gc_set_evacuation_sparsity") public static extern function setEvacuationSparsity(fraction:Float):Void;

	/**
	 * Whether full collections mark concurrently: worker threads mark the heap while the program runs, which pauses only
	 * twice per collection and briefly, for a write barrier on pointer stores while a mark is under way.
	 */
	@:only(hl) @:hlNative("std", "gc_get_concurrent_mark") public static extern function concurrentMark():Bool;

	/**
	 * Turns concurrent marking on or off, and returns whether it is on. Turning it on collects once with the world
	 * stopped, which turns young collections off; turning it off drops a mark under way. It stays off in a build without
	 * threads and alongside `HL_GC_YOUNG=1`, evacuation or the collector's checking modes.
	 */
	@:only(hl) @:hlNative("std",
		"gc_set_concurrent_mark") public static extern function setConcurrentMark(enabled:Bool):Bool;

	/**
	 * Arranges collections as `policy` says, turning young collections and concurrent marking on or off while the program
	 * runs, and returns whether the collector now follows it. `FullOnly`, `AutoYoung` and `KeepYoung` first turn
	 * concurrent marking off. `FullOnly` collects everything once when young collections are on, and then they are off.
	 * False from `AutoYoung` where the build or `HL_GC_YOUNG` has no young collections; from `KeepYoung`, which collects
	 * everything once, where the runtime or the program's code cannot take them; and from `ConcurrentMark`, which
	 * collects once with the world stopped, in a build without threads and alongside `HL_GC_YOUNG=1`, evacuation or the
	 * collector's checking modes, leaving the policy as it was.
	 */
	@:only(hl) public static function setPolicy(policy:CollectorPolicy):Bool {
		// The runtime's `HL_GC_POLICY_*` numbers.
		return setPolicyNumber(switch policy {
			case FullOnly: 0;
			case AutoYoung: 1;
			case KeepYoung: 2;
			case ConcurrentMark: 3;
		});
	}

	@:only(hl) @:hlNative("std", "gc_set_policy") static extern function setPolicyNumber(policy:Int):Bool;

	/**
	 * Applies a high-level tuning preset (`Throughput`, `Interactive` or `LowMemory`), configuring the trigger floor,
	 * live-data ratio, evacuation and concurrent marking together. Individual controls may be called afterwards to
	 * refine the preset. `Interactive` turns concurrent marking on (`setPolicy(ConcurrentMark)`) and the others turn it
	 * off (`setPolicy(AutoYoung)`), which leaves a `FullOnly` or `KeepYoung` policy as it is where marking was off, unless
	 * `HAXEON_GC_CONCURRENT_MARK` (`1`/`true`/`yes`/`on` or `0`/`false`/`no`/`off`) or else `HL_GC_CONCURRENT_MARK`
	 * (on only when `1`, as the runtime reads it at startup) is set: then that setting applies in every preset.
	 */
	@:only(hl) public static function setMode(mode:CollectorMode):Void {
		switch mode {
			case Throughput:
				var cm = presetConcurrentMark(false);
				setMinimumTriggerBytes(64 * 1024 * 1024);
				setLiveTriggerRatio(1.0);
				if (cm) {
					presetEvacuationDisable();
					presetMarking(true);
				} else {
					presetMarking(false);
					presetEvacuation(true, 0.20, 0.25);
				}
			case Interactive:
				// Evacuation and concurrent marking are mutually exclusive in the runtime: disable evacuation first so
				// concurrent marking can turn on when threads are available.
				presetEvacuationDisable();
				setMinimumTriggerBytes(32 * 1024 * 1024);
				setLiveTriggerRatio(0.75);
				presetMarking(presetConcurrentMark(true));
			case LowMemory:
				var cm = presetConcurrentMark(false);
				setMinimumTriggerBytes(16 * 1024 * 1024);
				setLiveTriggerRatio(0.50);
				if (cm) {
					presetEvacuationDisable();
					presetMarking(true);
				} else {
					presetMarking(false);
					presetEvacuation(true, 0.30, 0.15);
				}
		}
	}

	/** Turns concurrent marking on or off for a preset. Off where it is off already, so the young policy stays. */
	@:only(hl) static function presetMarking(concurrent:Bool):Void {
		if (concurrent)
			setPolicy(ConcurrentMark);
		else if (concurrentMark())
			setPolicy(AutoYoung);
	}

	@:only(hl) static function presetEvacuationDisable():Void {
		if (Environment.variable("HL_GC_EVAC") == null)
			setEvacuation(false);
	}

	@:only(hl) static function presetEvacuation(enabled:Bool, budget:Float, sparsity:Float):Void {
		if (Environment.variable("HL_GC_EVAC") == null)
			setEvacuation(enabled);
		if (Environment.variable("HL_GC_EVAC_BUDGET_PCT") == null)
			setEvacuationBudget(budget);
		if (Environment.variable("HL_GC_EVAC_SPARSITY_PCT") == null)
			setEvacuationSparsity(sparsity);
	}

	/** Concurrent marking for a preset that wants `preset`: what the environment pins, else `preset` (see `setMode`). */
	@:only(hl) static function presetConcurrentMark(preset:Bool):Bool {
		var requested = Environment.variable("HAXEON_GC_CONCURRENT_MARK");
		if (requested != null) {
			switch requested.trim().toLowerCase() {
				case "1", "true", "yes", "on":
					return true;
				case "0", "false", "no", "off":
					return false;
				case _:
			}
		}
		var runtime = Environment.variable("HL_GC_CONCURRENT_MARK");
		return runtime != null ? runtime == "1" : preset;
	}

	/** Seconds spent marking, in total. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_marking_seconds") public static extern function markingSeconds():Float;

	/** How long the last collection paused the program, in seconds. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_last_pause_seconds") public static extern function lastPauseSeconds():Float;

	/** The longest a collection has paused the program, in seconds. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__collector_longest_pause_seconds") public static extern function longestPauseSeconds():Float;

	/**
	 * Counts every allocation by type from now on, into the census; `stackEveryBytes` > 0 also samples call stacks once
	 * per that many allocated bytes.
	 */
	@:only(hl) @:hlNative("std", "gc_census_start") public static extern function startCensus(stackEveryBytes:Int):Void;

	/** Stops counting allocations into the census, keeping what it counted. */
	@:only(hl) @:hlNative("std", "gc_census_stop") public static extern function stopCensus():Void;

	/** Clears what the census counted. */
	@:only(hl) @:hlNative("std", "gc_census_reset") public static extern function resetCensus():Void;

	/** Writes the census as JSON (per-type counts and bytes, sampled stacks with resolved names) to the file at `path`. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__gc_census_dump") public static extern function writeCensus(path:String):Void;

	/**
	 * Collects, then prints what is alive to stderr as `census LABEL ...` lines: per size class, by type, by nearest owner
	 * and by path from the roots. `HL_GC_CENSUS_*` settings shape it.
	 */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__gc_census") public static extern function printLiveCensus(label:String):Void;

	/** Writes a dump of the whole heap to the file at `path`, for HashLink's memory tools. */
	@:only(hl) @:hlNative("haxeon_runtime",
		"__gc_dump_memory") public static extern function writeHeapDump(path:String):Void;
}
