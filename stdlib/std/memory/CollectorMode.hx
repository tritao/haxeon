package std.memory;

/**
 * High-level garbage collector tuning presets for `Collector.setMode`.
 *
 * - `Throughput`: favours total execution speed for batch and one-shot workloads, keeping marking stop-the-world (no
 *   write barrier) with a high minimum trigger so collections run infrequently.
 * - `Interactive`: favours short pauses for UI applications, games and responsive servers, enabling concurrent marking
 *   when the runtime supports it and bounding heap growth against live data.
 * - `LowMemory`: favours a smaller resident footprint with a tight live-data trigger and sparse-page evacuation.
 */
enum CollectorMode {
	/** Favours total throughput for batch and one-shot workloads (stop-the-world, high trigger floor). */
	Throughput;

	/** Favours short pauses for UI apps and interactive servers (concurrent marking when available, bounded live ratio). */
	Interactive;

	/** Favours a smaller resident heap (tight live ratio, sparse-page evacuation). */
	LowMemory;
}
