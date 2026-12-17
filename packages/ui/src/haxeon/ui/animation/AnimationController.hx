package haxeon.ui.animation;

import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import std.reactive.ReactiveRuntime;

/** Time-based scalar tween controller retained in Haxe widget state. */
class AnimationController implements Animation implements Observable {
	/** The tween's current value. */
	public var value(default, null):Float;

	/** Whether a tween is running. */
	public var active(get, never):Bool;
	@:unobservable var running:Bool;

	function get_active():Bool
		return running && (scheduler == null || (registration != null && registration.active));

	/** Whether this controller currently has an active registration with a scheduler. */
	public function isScheduled():Bool
		return running && registration != null && registration.active;

	/** Called with each new value. */
	@:unobservable public var onUpdate:Null<Float->Void>;

	/** Called when a tween reaches its end. */
	@:unobservable public var onComplete:Null<Void->Void>;
	@:unobservable var scheduler:Null<AnimationScheduler>;
	final animationToken:Animation;
	@:unobservable var registration:Null<AnimationHandle>;
	@:unobservable var tween:Null<Tween>;
	@:unobservable var elapsed:Float;

	/** An idle controller at zero, advanced by `scheduler` once it has one. */
	public function new(?scheduler:AnimationScheduler, ?onUpdate:Float->Void,
			?onComplete:Void->Void) {
		this.scheduler = scheduler;
		registration = null;
		this.onUpdate = onUpdate;
		this.onComplete = onComplete;
		value = 0.0;
		running = false;
		tween = null;
		elapsed = 0.0;
		animationToken = this;
	}

	/** Moves the controller to `scheduler`, carrying a running tween over. */
	public function attach(scheduler:AnimationScheduler):Void {
		if (scheduler == null)
			throw new Exception("Animation controller requires a scheduler");
		var wasActive = active;
		if (registration != null)
			registration.cancel();
		registration = null;
		this.scheduler = scheduler;
		running = wasActive;
		if (running)
			track();
	}

	/** Tweens from `from` to `to` over `duration` seconds. A zero duration jumps to `to` and completes at once. */
	public function play(from:Float, to:Float, duration:Float,
			easing:Easing = Easing.Linear):Void {
		var next = new Tween(from, to, duration, easing);
		setValue(from);
		elapsed = 0.0;
		tween = next;
		running = duration > 0.0;
		if (running) {
			track();
		} else {
			cancelRegistration();
			setValue(to);
			var update = onUpdate;
			if (update != null)
				update(value);
			var complete = onComplete;
			if (complete != null)
				complete();
		}
	}

	/** Stops the tween where it is, without completing it. */
	public function stop():Void {
		running = false;
		cancelRegistration();
	}

	/**
	 * Sets the value untracked: starting a tween is a command a build may give, and the value's readers (painters) see it
	 * when they next run.
	 */
	function setValue(next:Float):Void
		ReactiveRuntime.withoutTracking(() -> value = next);

	public function advance(deltaSeconds:Float):Bool {
		if (!active || tween == null)
			return false;
		elapsed += deltaSeconds;
		var completed = elapsed >= tween.duration;
		value = completed ? tween.to : tween.valueAt(elapsed);
		var update = onUpdate;
		if (update != null)
			update(value);
		if (completed) {
			running = false;
			cancelRegistration();
			var complete = onComplete;
			if (complete != null)
				complete();
			return false;
		}
		return true;
	}

	function track():Void {
		if (scheduler == null)
			return;
		if (registration == null || !registration.active)
			registration = scheduler.track(animationToken);
	}

	function cancelRegistration():Void {
		if (registration != null)
			registration.cancel();
		registration = null;
	}
}

/** Immutable scalar tween sampled by an AnimationController. */
class Tween {
	/** The value at the start. */
	public final from:Float;

	/** The value at the end. */
	public final to:Float;

	/** How long it takes, in seconds. */
	public final duration:Float;

	/** How it moves between the two. */
	public final easing:Easing;

	/**
	 * A tween from `from` to `to` over `duration` seconds. Throws when a value is not finite or the duration is
	 * negative.
	 */
	public function new(from:Float, to:Float, duration:Float, easing:Easing = Easing.Linear) {
		if (!finite(from) || !finite(to) || !finite(duration) || duration < 0.0)
			throw new Exception("Tween endpoints and duration must be finite, and the duration non-negative");
		this.from = from;
		this.to = to;
		this.duration = duration;
		this.easing = easing;
	}

	/** Its value `seconds` after the start, holding `to` once the duration has passed. */
	public function valueAt(seconds:Float):Float {
		if (!finite(seconds))
			throw new Exception("Tween sample time must be finite");
		var progress = duration == 0.0 ? 1.0 : seconds / duration;
		var eased = easing.apply(progress);
		return from + (to - from) * eased;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/** An easing curve, evaluated by Haxe before each render transaction. */
enum Easing {
	/** Constant speed. */
	Linear;
	/** Starts slow and speeds up. */
	EaseIn;
	/** Starts fast and slows down. */
	EaseOut;
	/** Slow at both ends. */
	EaseInOut;

	/** The curve at `value`, clamped to 0..1. */
	public function apply(value:Float):Float {
		var t = value < 0.0 ? 0.0 : value > 1.0 ? 1.0 : value;
		return switch this {
			case EaseIn: t * t;
			case EaseOut: 1.0 - (1.0 - t) * (1.0 - t);
			case EaseInOut: t * t * (3.0 - 2.0 * t);
			case Linear: t;
		};
	}
}

/** Damped scalar spring simulated in Haxe with bounded semi-implicit steps. */
class SpringController implements Animation implements Observable {
	/** The spring's current position. */
	public var value(default, null):Float;

	/** Its current velocity, per second. */
	public var velocity(default, null):Float;

	/** Where it is settling toward. */
	public var target(default, null):Float;

	/** Whether it is still moving. */
	public var active(get, never):Bool;
	@:unobservable var running:Bool;

	function get_active():Bool
		return running && (scheduler == null || (registration != null && registration.active));

	/** Whether this spring currently has an active registration with a scheduler. */
	public function isScheduled():Bool
		return running && registration != null && registration.active;

	/** How hard it pulls toward the target. */
	public final stiffness:Float;

	/** How strongly it resists motion. */
	public final damping:Float;

	/** How heavy it is. */
	public final mass:Float;

	/** How close to the target and to rest it must be to stop. */
	public final tolerance:Float;

	/** Called with each new position. */
	@:unobservable public var onUpdate:Null<Float->Void>;
	@:unobservable var scheduler:Null<AnimationScheduler>;
	final animationToken:Animation;
	@:unobservable var registration:Null<AnimationHandle>;

	/**
	 * A spring at rest at `initial`. Throws when a parameter is not finite, or the stiffness, mass or tolerance is not
	 * positive, or the damping is negative.
	 */
	public function new(initial:Float, stiffness:Float = 180.0, damping:Float = 24.0,
			mass:Float = 1.0, tolerance:Float = 0.001,
			?scheduler:AnimationScheduler, ?onUpdate:Float->Void) {
		if (!finite(initial) || !finite(stiffness) || !finite(damping) || !finite(mass) || !finite(tolerance)
			|| stiffness <= 0.0 || damping < 0.0 || mass <= 0.0 || tolerance <= 0.0)
			throw new Exception("Spring parameters must be finite and physically valid");
		value = initial;
		velocity = 0.0;
		target = initial;
		running = false;
		this.stiffness = stiffness;
		this.damping = damping;
		this.mass = mass;
		this.tolerance = tolerance;
		this.scheduler = scheduler;
		registration = null;
		this.onUpdate = onUpdate;
		animationToken = this;
	}

	/** Sets where the spring settles, starting it with `initialVelocity`. */
	public function setTarget(value:Float, initialVelocity:Float = 0.0):Void {
		if (!finite(value) || !finite(initialVelocity))
			throw new Exception("Spring target and velocity must be finite");
		ReactiveRuntime.withoutTracking(() -> {
			// A command a build may give, as a tween's start is.
			target = value;
			velocity = initialVelocity;
		});
		running = true;
		track();
	}

	/** Moves the spring to `scheduler`, carrying its motion over. */
	public function attach(scheduler:AnimationScheduler):Void {
		if (scheduler == null)
			throw new Exception("Spring controller requires a scheduler");
		var wasActive = active;
		if (registration != null)
			registration.cancel();
		registration = null;
		this.scheduler = scheduler;
		running = wasActive;
		if (running)
			track();
	}

	/** Stops the spring where it is. */
	public function stop():Void {
		running = false;
		ReactiveRuntime.withoutTracking(() -> velocity = 0.0);
		cancelRegistration();
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!active)
			return false;
		if (!finite(deltaSeconds) || deltaSeconds < 0.0)
			throw new Exception("Spring time must be finite and non-negative");
		var remaining = deltaSeconds;
		while (remaining > 0.0) {
			var step = remaining > 1.0 / 120.0 ? 1.0 / 120.0 : remaining;
			var acceleration = (stiffness * (target - value) - damping * velocity) / mass;
			velocity += acceleration * step;
			value += velocity * step;
			remaining -= step;
		}
		if (lessThanAbsolute(value - target, tolerance) && lessThanAbsolute(velocity, tolerance)) {
			value = target;
			velocity = 0.0;
			running = false;
			cancelRegistration();
		}
		var update = onUpdate;
		if (update != null)
			update(value);
		return running;
	}

	function track():Void {
		if (scheduler == null)
			return;
		if (registration == null || !registration.active)
			registration = scheduler.track(animationToken);
	}

	function cancelRegistration():Void {
		if (registration != null)
			registration.cancel();
		registration = null;
	}

	static inline function lessThanAbsolute(value:Float, threshold:Float):Bool
		return (value < 0.0 ? -value : value) < threshold;

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}
