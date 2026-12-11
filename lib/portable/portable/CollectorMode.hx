package portable;

#if haxeon
/** High-level garbage collector tuning presets (`std.memory.CollectorMode` under Haxeon). */
typedef CollectorMode = std.memory.CollectorMode;
#else
/** High-level garbage collector tuning presets (`std.memory.CollectorMode` under Haxeon). */
enum CollectorMode {
	/** Favours total throughput for batch and one-shot workloads (stop-the-world, high trigger floor). */
	Throughput;

	/** Favours short pauses for UI apps and interactive servers (concurrent marking when available, bounded live ratio). */
	Interactive;

	/** Favours a smaller resident heap (tight live ratio, sparse-page evacuation). */
	LowMemory;
}
#end
