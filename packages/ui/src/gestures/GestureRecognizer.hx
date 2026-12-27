package haxeon.ui.gestures;

import haxeon.ui.core.Handler;
import haxeon.ui.core.NodeId;

/**
 * What a gesture detector recognizes and what it calls: a value, so a detector built again with the same recognizers equals
 * the last one. Made by `tap`, `doubleTap`, `longPress`, `drag`, `swipe` and `pinch`. Its callbacks are handlers, so a
 * kept detector, and a gesture already in progress, call the caller's newest.
 */
struct GestureRecognizer implements Equatable {
	/** A swipe toward the left: a swipe event's `direction`. */
	public static inline final SwipeLeft:Int = -1;

	/** A swipe toward the right: a swipe event's `direction`. */
	public static inline final SwipeRight:Int = 1;

	/** Which gesture it recognizes. */
	public final kind:GestureKind;

	/**
	 * The distance, in pixels, that decides the gesture: how far a tap or long press may move, how far apart a double
	 * tap's taps may be, how far a drag or swipe must go.
	 */
	public final threshold:Float;

	/** The time window, in seconds, for gestures that have one: a long press's hold or a double tap's gap. */
	public final interval:Float;

	/** The slowest release, in px/s, that counts as a swipe; zero for the others. */
	public final minVelocity:Float;

	/** Called when a tap, double tap, long press or swipe is recognized. */
	public final onRecognized:Null<Handler<(GestureEvent) -> Void>>;

	/** Called when a drag or pinch begins. */
	public final onBegin:Null<Handler<(GestureEvent) -> Void>>;

	/** Called for each move of a drag and each change of a pinch. */
	public final onUpdate:Null<Handler<(GestureEvent) -> Void>>;

	/** Called when a drag or pinch ends; a drag's end event carries the release velocity. */
	public final onEnd:Null<Handler<(GestureEvent) -> Void>>;

	/** Throws when `threshold`, `interval` or `minVelocity` is negative or not finite. */
	function new(kind:GestureKind, threshold:Float, interval:Float, minVelocity:Float,
			?onRecognized:(GestureEvent) -> Void, ?onBegin:(GestureEvent) -> Void, ?onUpdate:(GestureEvent) -> Void,
			?onEnd:(GestureEvent) -> Void) {
		if (!finite(threshold) || !finite(interval) || !finite(minVelocity) || threshold < 0.0 || interval < 0.0
			|| minVelocity < 0.0) {
			throw Exception("Gesture thresholds, intervals and velocities must be finite and non-negative");
		}
		this.kind = kind;
		this.threshold = threshold;
		this.interval = interval;
		this.minVelocity = minVelocity;
		this.onRecognized = onRecognized == null ? null : Handler(onRecognized);
		this.onBegin = onBegin == null ? null : Handler(onBegin);
		this.onUpdate = onUpdate == null ? null : Handler(onUpdate);
		this.onEnd = onEnd == null ? null : Handler(onEnd);
	}

	/** Calls `onTap` for a release within `movementTolerance` pixels of the press, without a long press or drag. */
	public static function tap(?onTap:(GestureEvent) -> Void, movementTolerance:Float = 8.0):GestureRecognizer
		return GestureRecognizer(GestureKind.Tap, movementTolerance, 0.0, 0.0, onTap);

	/**
	 * Calls `onDoubleTap` for a second tap on the same target within `intervalSeconds` and `distanceTolerance` pixels of
	 * the first. Throws when `intervalSeconds` is zero.
	 */
	public static function doubleTap(?onDoubleTap:(GestureEvent) -> Void, intervalSeconds:Float = 0.30,
			distanceTolerance:Float = 24.0):GestureRecognizer {
		if (intervalSeconds == 0.0) throw Exception("A double tap needs a time window");
		return GestureRecognizer(GestureKind.DoubleTap, distanceTolerance, intervalSeconds, 0.0, onDoubleTap);
	}

	/**
	 * Calls `onLongPress` once the pointer has been held `durationSeconds` without moving `movementTolerance` pixels.
	 * Throws when `durationSeconds` is zero.
	 */
	public static function longPress(?onLongPress:(GestureEvent) -> Void, durationSeconds:Float = 0.50,
			movementTolerance:Float = 8.0):GestureRecognizer {
		if (durationSeconds == 0.0) throw Exception("A long press needs a hold time");
		return GestureRecognizer(GestureKind.LongPress, movementTolerance, durationSeconds, 0.0, onLongPress);
	}

	/** A drag that begins once the pointer has moved `threshold` pixels: `onStart`, then `onMove`, then `onEnd`. */
	public static function drag(threshold:Float = 6.0, ?onStart:(GestureEvent) -> Void, ?onMove:(GestureEvent) -> Void,
			?onEnd:(GestureEvent) -> Void):GestureRecognizer
		return GestureRecognizer(GestureKind.Drag, threshold, 0.0, 0.0, null, onStart, onMove, onEnd);

	/**
	 * Calls `onSwipe` for a horizontal flick: a release faster than `minVelocity` px/s after moving `minDistance` pixels,
	 * more horizontal than vertical. The event's `direction` is `SwipeLeft` or `SwipeRight`.
	 */
	public static function swipe(?onSwipe:(GestureEvent) -> Void, minVelocity:Float = 600.0,
			minDistance:Float = 48.0):GestureRecognizer
		return GestureRecognizer(GestureKind.Swipe, minDistance, 0.0, minVelocity, onSwipe);

	/**
	 * A pinch between two pointers pressed on the same detector. Each event's `scale` is the pointers' distance over their
	 * starting distance and its `focusX`/`focusY` their midpoint. While a pinch is active the two pointers make no tap, drag
	 * or swipe.
	 */
	public static function pinch(?onBegin:(GestureEvent) -> Void, ?onUpdate:(GestureEvent) -> Void,
			?onEnd:(GestureEvent) -> Void):GestureRecognizer
		return GestureRecognizer(GestureKind.Pinch, 0.0, 0.0, 0.0, null, onBegin, onUpdate, onEnd);

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/** What a gesture recognizer recognized, or which recognizer it is. */
enum GestureKind implements Equatable {
	/** One tap. */
	Tap;
	/** Two taps in quick succession. */
	DoubleTap;
	/** A press held without moving. */
	LongPress;
	/** A drag began. */
	DragStart;
	/** A drag moved. */
	Drag;
	/** A drag ended. */
	DragEnd;
	/** The two-pointer pinch recognizer; its events are `PinchStart`, `PinchUpdate` and `PinchEnd`. */
	Pinch;
	/** A pinch began. */
	PinchStart;
	/** A pinch changed scale. */
	PinchUpdate;
	/** A pinch ended. */
	PinchEnd;
	/** A fast horizontal flick: the recognizer and its event. */
	Swipe;
}

/** Position and pointer data emitted by a Haxe gesture recognizer. */
class GestureEvent {
	/** What was recognized. */
	public final kind:GestureKind;

	/** The detector's widget. */
	public final target:NodeId;

	/** The pointer that made the gesture. */
	public final pointerId:Int;

	/** Where the pointer went down, x. */
	public final startX:Float;

	/** Where the pointer went down, y. */
	public final startY:Float;

	/** Where the pointer is now, x. */
	public final x:Float;

	/** Where the pointer is now, y. */
	public final y:Float;

	/** How far it moved from where it went down, x; zero for taps. */
	public final deltaX:Float;

	/** How far it moved from where it went down, y; zero for taps. */
	public final deltaY:Float;

	/** How long since the pointer went down. */
	public final elapsedSeconds:Float;
	/** Pointer velocity in px/s over the last 100 ms; set on drag end and swipe, zero otherwise. */
	public final velocityX:Float;

	/** The vertical velocity, in px/s, as `velocityX`. */
	public final velocityY:Float;
	/** Pinch events: current distance between the pointers over the starting distance (1.0 at start). */
	public final scale:Float;
	/** Pinch events: midpoint between the pointers. */
	public final focusX:Float;

	/** The y of the pinch midpoint. */
	public final focusY:Float;
	/** Swipe events: `GestureRecognizer.SwipeLeft` or `SwipeRight`; zero otherwise. */
	public final direction:Int;

	/** An event for recognized `kind` on `target`. */
	public function new(kind:GestureKind, target:NodeId, pointerId:Int, startX:Float, startY:Float,
			x:Float, y:Float, deltaX:Float, deltaY:Float, elapsedSeconds:Float, velocityX:Float = 0.0,
			velocityY:Float = 0.0, scale:Float = 1.0, focusX:Float = 0.0, focusY:Float = 0.0, direction:Int = 0) {
		this.kind = kind;
		this.target = target;
		this.pointerId = pointerId;
		this.startX = startX;
		this.startY = startY;
		this.x = x;
		this.y = y;
		this.deltaX = deltaX;
		this.deltaY = deltaY;
		this.elapsedSeconds = elapsedSeconds;
		this.velocityX = velocityX;
		this.velocityY = velocityY;
		this.scale = scale;
		this.focusX = focusX;
		this.focusY = focusY;
		this.direction = direction;
	}
}

/** Pointer velocity in px/s from the samples of the last 100 ms. */
class VelocityTracker {
	/** How far back, in seconds, samples count. */
	public static inline final WindowSeconds:Float = 0.1;
	static inline final Capacity:Int = 32;
	static inline final Mask:Int = 31;
	final times:Array<Float> = [for (_ in 0...Capacity) 0.0];
	final xs:Array<Float> = [for (_ in 0...Capacity) 0.0];
	final ys:Array<Float> = [for (_ in 0...Capacity) 0.0];
	var head:Int = 0;
	var count:Int = 0;

	/** The horizontal velocity `compute` found, in px/s. */
	public private(set) var velocityX:Float = 0.0;

	/** The vertical velocity `compute` found, in px/s. */
	public private(set) var velocityY:Float = 0.0;

	/** A tracker with no samples. */
	public function new() {}

	/** Drops every sample and zeroes the velocity. */
	public function reset():Void {
		head = 0;
		count = 0;
		velocityX = 0.0;
		velocityY = 0.0;
	}

	/** Records the pointer at `x`, `y` at `time` seconds. */
	public function add(time:Float, x:Float, y:Float):Void {
		if (count == Capacity) {
			head = (head + 1) & Mask;
			count--;
		}
		var slot = (head + count) & Mask;
		times[slot] = time;
		xs[slot] = x;
		ys[slot] = y;
		count++;
		while (count > 2 && time - times[head] > WindowSeconds) {
			head = (head + 1) & Mask;
			count--;
		}
	}

	/** Updates velocityX and velocityY; a pointer that has rested for the whole window has none. */
	public function compute(now:Float, reversalSlop:Float = 0.0):Void {
		velocityX = 0.0;
		velocityY = 0.0;
		var n = count;
		if (n < 2)
			return;
		var lastSlot = (head + n - 1) & Mask;
		if (now - times[lastSlot] > WindowSeconds)
			return;
		var first = 0;
		while (first < n - 1 && times[lastSlot] - times[(head + first) & Mask] > WindowSeconds)
			first++;
		velocityX = axisVelocity(xs, first, n - 1, reversalSlop);
		velocityY = axisVelocity(ys, first, n - 1, reversalSlop);
	}

	// Scroll releases follow the last stroke on each axis. Walk back to its turning point,
	// ignoring small corrections and leaving the full window intact for other recognizers.
	function axisVelocity(values:Array<Float>, first:Int, last:Int, slop:Float):Float {
		var lastVal = values[(head + last) & Mask];
		if (slop > 0) {
			var i = last;
			while (i > first && (lastVal - values[(head + i) & Mask]).abs() < slop) i--;
			var direction = lastVal > values[(head + i) & Mask] ? 1 : -1;
			var turn = i;
			var turnVal = values[(head + turn) & Mask];
			while (i > first) {
				i--;
				var val = values[(head + i) & Mask];
				var delta = (val - turnVal) * direction;
				if (delta >= slop) {
					first = turn;
					break;
				}
				if (delta < 0) {
					turn = i;
					turnVal = val;
				}
			}
		}
		var firstSlot = (head + first) & Mask;
		var elapsed = times[(head + last) & Mask] - times[firstSlot];
		if (elapsed < 0.004) return 0.0;
		return (lastVal - values[firstSlot]) / elapsed;
	}
}
