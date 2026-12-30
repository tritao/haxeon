package haxeon.ui.host;

#if !wasm
import std.memory.Collector;
import std.memory.CollectorMode;

/**
 * Keeps garbage collections out of frames. HashLink collects stop-the-world whenever allocation since
 * the last collection passes a fraction of the heap, which lands the pause inside whichever frame
 * happened to allocate. While a frame renders, automatic collection is off; the collection runs
 * afterwards, immediately when allocation pressure has passed `forceAtPressure` times the normal
 * trigger (so continuous animation cannot grow the heap without bound), or when the host goes idle.
 */
class FrameGcScheduler {
	/** Pressure is bytes allocated since the last collection over the collector's own trigger size. */
	public static inline final IdlePressure = 0.5;

	/** The pressure past which the collection runs right after a frame instead of waiting for the host to go idle. */
	public static inline final ForcePressure = 3.0;

	/**
	 * The least allocation between two collections in a UI host, below the collector's default. Idle collections are not
	 * seen, and each collection's pause is set by the live data it marks rather than by the trigger, so a lower floor
	 * mostly lowers how far the heap grows, most of all under continuous animation (`ForcePressure` times this).
	 */
	public static inline final MinTriggerBytes = 32 * 1024 * 1024;

	/** Whether frames hold collection off at all; when false every method does nothing. */
	public final enabled:Bool;

	/** How many collections ran because the host went idle. */
	public private(set) var idleCollections:Int = 0;

	/** How many collections ran right after a frame because pressure passed `ForcePressure`. */
	public private(set) var forcedCollections:Int = 0;

	var inFrame = false;

	/** A scheduler that holds collection off during frames when `enabled`. */
	public function new(enabled:Bool)
		this.enabled = enabled;

	/**
	 * The scheduler the host asks for: `enabled` from its options (`HostDiagnostics.frameCollection`), and `mode` from
	 * `UiHostOptions.collectorMode`. Applies `mode` while respecting explicit `HL_GC_*` environment variables; when
	 * `mode` is null and `enabled` is true, sets the collector's minimum trigger to `MinTriggerBytes` unless
	 * `HL_GC_MIN_TRIGGER` was set.
	 */
	public static function fromSettings(enabled:Bool, variable:(String) -> Null<String>,
			?mode:CollectorMode):FrameGcScheduler {
		if (mode != null)
			applyMode(mode, variable);
		else if (enabled && variable("HL_GC_MIN_TRIGGER") == null)
			Collector.setMinimumTriggerBytes(MinTriggerBytes);
		return FrameGcScheduler(enabled);
	}

	static function applyMode(mode:CollectorMode, variable:(String) -> Null<String>):Void {
		var keepMinTrigger = variable("HL_GC_MIN_TRIGGER") != null;
		var keepLiveRatio = variable("HL_GC_LIVE_RATIO") != null;
		var keepEvac = variable("HL_GC_EVAC") != null;
		var keepEvacBudget = variable("HL_GC_EVAC_BUDGET_PCT") != null;
		var keepEvacSparsity = variable("HL_GC_EVAC_SPARSITY_PCT") != null;
		var keepConcurrentMark = variable("HL_GC_CONCURRENT_MARK") != null;
		if (!keepMinTrigger && !keepLiveRatio && !keepEvac && !keepEvacBudget && !keepEvacSparsity
			&& !keepConcurrentMark) {
			Collector.setMode(mode);
			return;
		}
		switch mode {
			case Throughput:
				if (!keepConcurrentMark)
					Collector.setConcurrentMark(false);
				if (!keepMinTrigger)
					Collector.setMinimumTriggerBytes(384 * 1024 * 1024);
				if (!keepLiveRatio)
					Collector.setLiveTriggerRatio(0.0);
				if (!keepEvac)
					Collector.setEvacuation(true);
				if (!keepEvacBudget)
					Collector.setEvacuationBudget(0.20);
				if (!keepEvacSparsity)
					Collector.setEvacuationSparsity(0.25);
			case Interactive:
				if (!keepEvac)
					Collector.setEvacuation(false);
				if (!keepMinTrigger)
					Collector.setMinimumTriggerBytes(MinTriggerBytes);
				if (!keepLiveRatio)
					Collector.setLiveTriggerRatio(0.75);
				if (!keepConcurrentMark)
					Collector.setConcurrentMark(true);
			case LowMemory:
				if (!keepConcurrentMark)
					Collector.setConcurrentMark(false);
				if (!keepMinTrigger)
					Collector.setMinimumTriggerBytes(MinTriggerBytes);
				if (!keepLiveRatio)
					Collector.setLiveTriggerRatio(0.50);
				if (!keepEvac)
					Collector.setEvacuation(true);
				if (!keepEvacBudget)
					Collector.setEvacuationBudget(0.30);
				if (!keepEvacSparsity)
					Collector.setEvacuationSparsity(0.15);
		}
	}

	/** Turns automatic collection off while a frame renders; a second call before `endFrame` does nothing. */
	public function beginFrame():Void {
		if (!enabled || inFrame)
			return;
		inFrame = true;
		Collector.setAutomatic(false);
	}

	/** Safe to call repeatedly and after a failed frame. */
	public function endFrame():Void {
		if (!enabled || !inFrame)
			return;
		inFrame = false;
		Collector.setAutomatic(true);
		if (pressure() >= ForcePressure) {
			forcedCollections++;
			Collector.collect();
		}
	}

	/** Called when nothing is pending: collect now rather than inside a later frame. */
	public function idle():Void {
		if (!enabled || inFrame || pressure() < IdlePressure)
			return;
		idleCollections++;
		Collector.collect();
	}

	function pressure():Float {
		var trigger = Collector.triggerBytes();
		return trigger <= 0 ? 0.0 : Collector.allocatedBytesSinceCollection().toFloat() / trigger.toFloat();
	}
}
#end
