package haxeon.ui.host;

import haxe.Int64;
import std.memory.Collector;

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
	public var idleCollections(default, null):Int = 0;

	/** How many collections ran right after a frame because pressure passed `ForcePressure`. */
	public var forcedCollections(default, null):Int = 0;

	var inFrame = false;

	/** A scheduler that holds collection off during frames when `enabled`. */
	public function new(enabled:Bool)
		this.enabled = enabled;

	/**
	 * The scheduler the host asks for: `enabled` from its options (`DesktopUiHostOptions.frameCollection`). When enabled,
	 * the collector's least trigger becomes `MinTriggerBytes`, unless `HL_GC_MIN_TRIGGER`, read through `variable` (the
	 * process environment on the desktop), set one.
	 */
	public static function fromSettings(enabled:Bool, variable:String->Null<String>):FrameGcScheduler {
		if (enabled && variable("HL_GC_MIN_TRIGGER") == null)
			Collector.setMinimumTriggerBytes(MinTriggerBytes);
		return new FrameGcScheduler(enabled);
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
		return trigger <= 0 ? 0.0 : Int64.toFloat(Collector.allocatedBytesSinceCollection()) / Int64.toFloat(trigger);
	}
}
