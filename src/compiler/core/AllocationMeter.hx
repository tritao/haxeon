package compiler.core;

import std.memory.Collector;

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
		return {
			bytes: Collector.allocatedBytes().toFloat(),
			count: Collector.allocations().toFloat(),
			collections: Collector.collections().toFloat(),
			markMicros: Collector.markingSeconds() * 1e6
		};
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
