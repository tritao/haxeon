package compiler.core;

#if !wasm
import std.memory.Collector;
#end

/**
 * Cross-target garbage collector helpers for compiler code that also runs on Wasm GC,
 * where `std.memory.Collector` is unavailable.
 */
class HostGc {
	/** Whether host collector metrics and compaction are available on this target. */
	public static inline final available:Bool = #if wasm false #else true #end;

	public static inline function allocatedBytes():Float {
		#if wasm
		return 0.0;
		#else
		return Collector.allocatedBytes().toFloat();
		#end
	}

	public static inline function allocations():Float {
		#if wasm
		return 0.0;
		#else
		return Collector.allocations().toFloat();
		#end
	}

	public static inline function collections():Float {
		#if wasm
		return 0.0;
		#else
		return Collector.collections().toFloat();
		#end
	}

	public static inline function markingSeconds():Float {
		#if wasm
		return 0.0;
		#else
		return Collector.markingSeconds();
		#end
	}

	public static inline function heapBytes():Int64 {
		#if wasm
		return 0;
		#else
		return Collector.heapBytes();
		#end
	}

	public static inline function compact(copyLimitBytes:Int64):Void {
		#if !wasm
		Collector.compact(copyLimitBytes);
		#end
	}

	public static inline function compactFreeing(copyLimitBytes:Int64, leastFreedBytes:Int64,
			leastFreedFraction:Float):Void {
		#if !wasm
		Collector.compactFreeing(copyLimitBytes, leastFreedBytes, leastFreedFraction);
		#end
	}

	public static inline function trim():Void {
		#if !wasm
		Collector.trim();
		#end
	}

	public static inline function printLiveCensus(label:String):Void {
		#if !wasm
		Collector.printLiveCensus(label);
		#end
	}
}
