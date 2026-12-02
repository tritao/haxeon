package haxeon.ui.host;

import hl.Gc;

/**
 * Keeps garbage collections out of frames. HashLink collects stop-the-world whenever allocation since
 * the last collection passes a fraction of the heap, which lands the pause inside whichever frame
 * happened to allocate. While a frame renders, automatic collection is off; the collection runs
 * afterwards, immediately when allocation pressure has passed `forceAtPressure` times the normal
 * trigger (so continuous animation cannot grow the heap without bound), or when the host goes idle.
 * With HL_GC_INCREMENTAL=1, frame boundaries advance marking in best-effort slices;
 * the allowance is shared with explicit steps during rendering. Idle and emergency
 * collections still finish synchronously.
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
	public static inline final MinTriggerBytes = 32.0 * 1024 * 1024;

	/** Whether frames hold collection off at all; when false every method does nothing. */
	public final enabled:Bool;

	/** How many collections ran because the host went idle. */
	public var idleCollections(default, null):Int = 0;

	/** How many collections ran right after a frame because pressure passed `ForcePressure`. */
	public var forcedCollections(default, null):Int = 0;

	/** Whether frame boundaries advance incremental marking: asked for, and supported by the collector. */
	public final incremental:Bool;

	/** How long each incremental marking slice may run, in microseconds. */
	public final sliceMicros:Float;

	/** How many incremental marking slices ran after frames. */
	public var incrementalSlices(default, null):Int = 0;
	var inFrame = false;

	/** A scheduler, `incremental` when the collector supports it, with slices of `sliceMicros` (1000 when out of range). */
	public function new(enabled:Bool, incremental:Bool = false, sliceMicros:Float = 1000.0) {
		this.enabled = enabled;
		this.incremental = enabled && incremental && Gc.incrementalSupported();
		this.sliceMicros = sliceMicros > 0.0 && sliceMicros <= 100000.0 ? sliceMicros : 1000.0;
	}

	/**
	 * The scheduler the host's settings ask for, read through `variable` (the process environment on the desktop).
	 * `MATERIA_FRAME_GC=0` turns frame-boundary collection off so it can be compared against the default. When on, the
	 * collector's least trigger becomes `MinTriggerBytes`, unless `HL_GC_MIN_TRIGGER` set one.
	 */
	public static function fromSettings(variable:String->Null<String>):FrameGcScheduler {
		var setting = variable("MATERIA_FRAME_GC");
		var enabled = setting == null || setting != "0";
		if (enabled && variable("HL_GC_MIN_TRIGGER") == null)
			Gc.setMinTrigger(MinTriggerBytes);
		return new FrameGcScheduler(enabled, variable("HL_GC_INCREMENTAL") == "1");
	}

	/** Turns automatic collection off while a frame renders; a second call before `endFrame` does nothing. */
	public function beginFrame():Void {
		if (!enabled || inFrame)
			return;
		inFrame = true;
		if (incremental)
			Gc.beginFrame(sliceMicros);
		Gc.enable(false);
	}

	/** Safe to call repeatedly and after a failed frame. */
	public function endFrame():Void {
		if (!enabled || !inFrame)
			return;
		inFrame = false;
		Gc.enable(true);
		try {
			if (pressure() >= ForcePressure) {
				forcedCollections++;
				Gc.collect();
			} else if (incremental && Gc.frameRemaining() > 0.0
				&& (Gc.incrementalPending() || pressure() >= IdlePressure)) {
				incrementalSlices++;
				Gc.step(sliceMicros);
			}
		} catch (error:Dynamic) {
			if (incremental) Gc.endFrame();
			throw error;
		}
		if (incremental) Gc.endFrame();
	}

	/** Called when nothing is pending: collect now rather than inside a later frame. */
	public function idle():Void {
		if (!enabled || inFrame || (!Gc.incrementalPending() && pressure() < IdlePressure))
			return;
		idleCollections++;
		Gc.collect();
	}

	function pressure():Float {
		var trigger = Gc.triggerBytes();
		return trigger <= 0.0 ? 0.0 : Gc.allocatedSinceCollection() / trigger;
	}
}
