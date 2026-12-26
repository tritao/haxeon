package compiler.query;

/**
 * Memory retention class for a query kind or retained session store (`docs/design/COMPILER_FOUNDATIONS.md`, gap 3).
 *
 * - `Decides`: inputs, digests, recorded reads, facts, summaries, and dependency graphs that decide reuse; kept as small as possible.
 * - `Output`: final lowered functions, encoded sections, slots, manifests, and running-module state; kept packed.
 * - `Recomputable`: intermediate forms (syntax trees, canonical modules, typed/generated/stage IR forms, warm caches) that can be
 *   recomputed to the exact same value from inputs and `Decides` state; packed or evictable.
 * - `History`: rollback and retraction snapshots and undo logs retained so a refused publication can return to an earlier state.
 * - `Scratch`: build-local or request-local working buffers that must retain 0 bytes between requests.
 */
enum abstract QueryMemoryClass(Int) to Int {
	var Decides = 0;
	var Output = 1;
	var Recomputable = 2;
	var History = 3;
	var Scratch = 4;

	public static inline final COUNT = 5;

	public static function label(memoryClass:QueryMemoryClass):String
		return switch memoryClass {
			case Decides: "decides";
			case Output: "output";
			case Recomputable: "recomputable";
			case History: "history";
			case Scratch: "scratch";
		};
}

/** Per-kind retained memory accounting reported by `QueryDatabase.memoryByKind()` and `SessionMemoryReport`. */
typedef QueryKindMemory = {
	final name:String;
	final memoryClass:QueryMemoryClass;
	final declared:Bool;
	final persists:Bool;
	final entries:Int;
	final liveEntries:Int;
	final estimatedBytes:Int;
	final historyBytes:Int;
	final scratchBytes:Int;
}
