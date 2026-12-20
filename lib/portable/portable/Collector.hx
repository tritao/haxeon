package portable;

/**
 * The garbage collector, whichever compiler built the program: `std.memory.Collector` under Haxeon, the same natives bound
 * directly under stock Haxe, whose `hl.Gc` lacks most of them. Counts are `Float`s so both builds share one type. Off
 * HashLink, a build that stock Haxe type-checks for another target, the calls do nothing and the counts are 0, as on Wasm GC,
 * which leaves collection to the engine.
 */
class Collector {
	/** Collects as the collector would next: only what is young when young collections are on and no full one is due. */
	public static function collect():Void {
		#if (haxeon && !wasmgc)
		std.memory.Collector.collect();
		#elseif hl
		Natives.collect();
		#end
	}

	/** Collects everything now. */
	public static function collectFully():Void {
		#if (haxeon && !wasmgc)
		std.memory.Collector.collectFully();
		#elseif hl
		Natives.major();
		#end
	}

	/** Releases all currently empty collector pages and trims free C-heap memory back to the OS. */
	public static function trim():Void {
		#if (haxeon && hl)
		std.memory.Collector.trim();
		#elseif (hl && !haxeon)
		Natives.trim();
		#end
	}

	/** Lets `compact` move objects; false when it is too late to (`std.memory.Collector.allowMoving`). */
	public static function allowMoving():Bool {
		#if (haxeon && hl)
		return std.memory.Collector.allowMoving();
		#elseif hl
		return Natives.allowMoving();
		#else
		return false;
		#end
	}

	/**
	 * Collects everything, then empties the emptiest pages, copying at most `copyLimitBytes`; returns whether it moved any
	 * (`std.memory.Collector.compact`).
	 */
	public static function compact(copyLimitBytes:Float):Bool
		return compactFreeing(copyLimitBytes, 0, 0);

	/**
	 * `compact`, moving the pages only when they give back at least `leastFreedBytes` and `leastFreedFraction` of the heap
	 * (`std.memory.Collector.compactFreeing`).
	 */
	public static function compactFreeing(copyLimitBytes:Float, leastFreedBytes:Float, leastFreedFraction:Float):Bool {
		#if (haxeon && hl)
		return std.memory.Collector.compactFreeing(haxe.Int64.fromFloat(copyLimitBytes),
			haxe.Int64.fromFloat(leastFreedBytes),
			leastFreedFraction);
		#elseif hl
		return Natives.compact(copyLimitBytes, leastFreedBytes, leastFreedFraction);
		#else
		return false;
		#end
	}

	/** Sets the fewest bytes allocated between two collections (`std.memory.Collector.setMinimumTriggerBytes`). */
	public static function setMinimumTriggerBytes(bytes:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setMinimumTriggerBytes(haxe.Int64.fromFloat(bytes));
		#elseif hl
		Natives.setMinTrigger(bytes);
		#end
	}

	/** Sets the trigger as a multiple of what the last collection found alive (`std.memory.Collector.setLiveTriggerRatio`). */
	public static function setLiveTriggerRatio(ratio:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setLiveTriggerRatio(ratio);
		#elseif hl
		Natives.setLiveRatio(ratio);
		#end
	}

	/** Sets the size of the heap a collection starts at, 0 for none (`std.memory.Collector.setHeapTargetBytes`). */
	public static function setHeapTargetBytes(bytes:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setHeapTargetBytes(haxe.Int64.fromFloat(bytes));
		#elseif hl
		Natives.setHeapTarget(bytes);
		#end
	}

	/** Sets the fraction of the heap that may be allocated between collections (`std.memory.Collector.setTriggerFraction`). */
	public static function setTriggerFraction(fraction:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setTriggerFraction(fraction);
		#elseif hl
		Natives.setMarkThreshold(fraction);
		#end
	}

	/** Enables or disables sparse-page evacuation during full collections (`std.memory.Collector.setEvacuation`). */
	public static function setEvacuation(enabled:Bool):Void {
		#if (haxeon && hl)
		std.memory.Collector.setEvacuation(enabled);
		#elseif hl
		Natives.setEvacuation(enabled);
		#end
	}

	/** Sets the maximum fraction of live bytes copied per evacuating collection (`std.memory.Collector.setEvacuationBudget`). */
	public static function setEvacuationBudget(fraction:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setEvacuationBudget(fraction);
		#elseif hl
		Natives.setEvacuationBudget(fraction);
		#end
	}

	/** Sets the minimum reclaimable sparse-page fraction required to trigger evacuation (`std.memory.Collector.setEvacuationSparsity`). */
	public static function setEvacuationSparsity(fraction:Float):Void {
		#if (haxeon && hl)
		std.memory.Collector.setEvacuationSparsity(fraction);
		#elseif hl
		Natives.setEvacuationSparsity(fraction);
		#end
	}

	/**
	 * Turns concurrent marking on or off (`std.memory.Collector.setConcurrentMark`); returns whether it is on. Off HashLink
	 * it is never on.
	 */
	public static function setConcurrentMark(enabled:Bool):Bool {
		#if (haxeon && hl)
		return std.memory.Collector.setConcurrentMark(enabled);
		#elseif hl
		return Natives.setConcurrentMark(enabled);
		#else
		return false;
		#end
	}

	/**
	 * Applies a high-level garbage collector tuning preset (`std.memory.Collector.setMode`): `Interactive` turns concurrent
	 * marking on unless `HAXEON_GC_CONCURRENT_MARK` or `HL_GC_CONCURRENT_MARK` pins it.
	 */
	public static function setMode(mode:CollectorMode):Void {
		#if (haxeon && hl)
		std.memory.Collector.setMode(mode);
		#elseif hl
		switch mode {
			case Throughput:
				var cm = presetConcurrentMark(false);
				Natives.setMinTrigger(64.0 * 1024.0 * 1024.0);
				Natives.setLiveRatio(1.0);
				if (cm) {
					presetEvacuationDisable();
					Natives.setConcurrentMark(true);
				} else {
					Natives.setConcurrentMark(false);
					presetEvacuation(true, 0.20, 0.25);
				}
			case Interactive:
				presetEvacuationDisable();
				Natives.setMinTrigger(32.0 * 1024.0 * 1024.0);
				Natives.setLiveRatio(0.75);
				Natives.setConcurrentMark(presetConcurrentMark(true));
			case LowMemory:
				var cm = presetConcurrentMark(false);
				Natives.setMinTrigger(16.0 * 1024.0 * 1024.0);
				Natives.setLiveRatio(0.50);
				if (cm) {
					presetEvacuationDisable();
					Natives.setConcurrentMark(true);
				} else {
					Natives.setConcurrentMark(false);
					presetEvacuation(true, 0.30, 0.15);
				}
		}
		#end
	}

	#if (hl && !haxeon)
	static function presetEvacuationDisable():Void {
		if (Sys.getEnv("HL_GC_EVAC") == null)
			Natives.setEvacuation(false);
	}

	static function presetEvacuation(enabled:Bool, budget:Float, sparsity:Float):Void {
		if (Sys.getEnv("HL_GC_EVAC") == null)
			Natives.setEvacuation(enabled);
		if (Sys.getEnv("HL_GC_EVAC_BUDGET_PCT") == null)
			Natives.setEvacuationBudget(budget);
		if (Sys.getEnv("HL_GC_EVAC_SPARSITY_PCT") == null)
			Natives.setEvacuationSparsity(sparsity);
	}
	/** Concurrent marking for a preset that wants `preset`: what the environment pins, else `preset` (as Haxeon's `setMode`). */
	static function presetConcurrentMark(preset:Bool):Bool {
		var requested = Sys.getEnv("HAXEON_GC_CONCURRENT_MARK");
		if (requested != null) {
			switch StringTools.trim(requested).toLowerCase() {
				case "1", "true", "yes", "on":
					return true;
				case "0", "false", "no", "off":
					return false;
				case _:
			}
		}
		var runtime = Sys.getEnv("HL_GC_CONCURRENT_MARK");
		return runtime != null ? runtime == "1" : preset;
	}
	#end

	/** Bytes allocated since the process started. */
	public static function allocatedBytes():Float {
		#if (haxeon && hl)
		return std.memory.Collector.allocatedBytes().toFloat();
		#elseif hl
		return hl.Gc.stats().totalAllocated;
		#else
		return 0.0;
		#end
	}

	/** Allocations made since the process started. */
	public static function allocations():Float {
		#if (haxeon && hl)
		return std.memory.Collector.allocations().toFloat();
		#elseif hl
		return hl.Gc.stats().allocationCount;
		#else
		return 0.0;
		#end
	}

	/** Bytes the heap holds in pages now. */
	public static function heapBytes():Float {
		#if (haxeon && hl)
		return std.memory.Collector.heapBytes().toFloat();
		#elseif hl
		return hl.Gc.stats().currentMemory;
		#else
		return 0.0;
		#end
	}

	/** Collections since the process started. */
	public static function collections():Float {
		#if (haxeon && !wasmgc)
		return std.memory.Collector.collections().toFloat();
		#elseif hl
		return Natives.collections();
		#else
		return 0.0;
		#end
	}

	/** Seconds spent marking, in total. */
	public static function markingSeconds():Float {
		#if (haxeon && hl)
		return std.memory.Collector.markingSeconds();
		#elseif hl
		return Natives.markMicros() / 1e6;
		#else
		return 0.0;
		#end
	}

	/** Counts every allocation by type from now on; `stackEveryBytes` > 0 also samples call stacks that often. */
	public static function startCensus(stackEveryBytes:Int):Void {
		#if (haxeon && hl)
		std.memory.Collector.startCensus(stackEveryBytes);
		#elseif hl
		Natives.censusStart(stackEveryBytes);
		#end
	}

	/** Stops counting allocations into the census. */
	public static function stopCensus():Void {
		#if (haxeon && hl)
		std.memory.Collector.stopCensus();
		#elseif hl
		Natives.censusStop();
		#end
	}

	/** Writes the census as JSON to the file at `path`. */
	public static function writeCensus(path:String):Void {
		#if (haxeon && hl)
		std.memory.Collector.writeCensus(path);
		#elseif hl
		@:privateAccess Natives.censusDump(path.toUtf8());
		#end
	}

	/** Collects, then prints what is alive to stderr as `census LABEL ...` lines. Stock Haxe's build has no census to print. */
	public static function printLiveCensus(label:String):Void {
		#if (haxeon && hl)
		std.memory.Collector.printLiveCensus(label);
		#end
	}

	/** Writes a dump of the whole heap to the file at `path`, for HashLink's memory tools. */
	public static function writeHeapDump(path:String):Void {
		#if (haxeon && hl)
		std.memory.Collector.writeHeapDump(path);
		#elseif hl
		hl.Gc.dumpMemory(path);
		#end
	}
}

#if (hl && !haxeon)
/** The natives stock Haxe's `hl.Gc` does not bind. */
@:keep private extern class Natives {
	@:hlNative("std", "gc_collect") static function collect():Void;
	@:hlNative("std", "gc_major") static function major():Void;
	@:hlNative("std", "gc_trim") static function trim():Void;
	@:hlNative("std", "gc_allow_moving") static function allowMoving():Bool;
	@:hlNative("std", "gc_compact") static function compact(limit:Float, leastFreed:Float, leastFraction:Float):Bool;
	@:hlNative("std", "gc_set_min_trigger") static function setMinTrigger(bytes:Float):Void;
	@:hlNative("std", "gc_set_live_ratio") static function setLiveRatio(ratio:Float):Void;
	@:hlNative("std", "gc_set_heap_target") static function setHeapTarget(bytes:Float):Void;
	@:hlNative("std", "gc_set_mark_threshold") static function setMarkThreshold(fraction:Float):Void;
	@:hlNative("std", "gc_set_evacuation") static function setEvacuation(enabled:Bool):Void;
	@:hlNative("std", "gc_set_evacuation_budget") static function setEvacuationBudget(fraction:Float):Void;
	@:hlNative("std", "gc_set_evacuation_sparsity") static function setEvacuationSparsity(fraction:Float):Void;
	@:hlNative("std", "gc_set_concurrent_mark") static function setConcurrentMark(enabled:Bool):Bool;
	@:hlNative("std", "gc_collections") static function collections():Float;
	@:hlNative("std", "gc_mark_micros") static function markMicros():Float;
	@:hlNative("std", "gc_census_start") static function censusStart(stackEveryBytes:Int):Void;
	@:hlNative("std", "gc_census_stop") static function censusStop():Void;
	@:hlNative("std", "gc_census_dump") static function censusDump(path:hl.Bytes):Void;
}
#end
