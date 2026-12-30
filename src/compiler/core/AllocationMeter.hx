package compiler.core;

#if !wasm
import std.memory.Collector;
#end

typedef AllocationSnapshot = {
	final bytes:Float;
	final count:Float;
	final collections:Float;
	final markMicros:Float;
}

typedef PhaseAllocation = {
	final name:String;
	final bytes:Float;
	final count:Float;
	final collections:Float;
	final markMicros:Float;
}

/** Lightweight counters at compiler phase boundaries. */
class AllocationMeter {
	public static function sample():AllocationSnapshot {
		#if wasm
		return {bytes: 0.0, count: 0.0, collections: 0.0, markMicros: 0.0};
		#else
		return {
			bytes: Collector.allocatedBytes().toFloat(),
			count: Collector.allocations().toFloat(),
			collections: Collector.collections().toFloat(),
			markMicros: Collector.markingSeconds() * 1e6
		};
		#end
	}

	public static function delta(name:String, before:AllocationSnapshot, after:AllocationSnapshot):PhaseAllocation {
		return {
			name: name,
			bytes: after.bytes - before.bytes,
			count: after.count - before.count,
			collections: after.collections - before.collections,
			markMicros: after.markMicros - before.markMicros
		};
	}
}
